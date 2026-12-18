import Foundation
#if canImport(CoreServices)
import CoreServices
#endif

public protocol WorktreeMonitorDelegate: AnyObject {
    func worktreeMonitorDidDetectChange(_ monitor: WorktreeMonitor, repoPath: String)
    func worktreeMonitorDidDetectDeletion(_ monitor: WorktreeMonitor, worktreePath: String)
    func worktreeMonitorDidDetectBranchChange(_ monitor: WorktreeMonitor, worktreePath: String)
    func worktreeMonitorDidDetectOriginRefChange(_ monitor: WorktreeMonitor, repoPath: String)
    /// Fires when any non-`.git/objects` path inside the worktree changes
    /// (working tree edit, stage/unstage via `.git/index`, untracked file
    /// added). Delivered only by monitors created with `watchContents: true`
    /// (the headless host); divergence stats use the bounded polling path
    /// because sustained build churn can otherwise launch git scans far
    /// more frequently.
    func worktreeMonitorDidDetectContentChange(_ monitor: WorktreeMonitor, worktreePath: String)
}

public extension WorktreeMonitorDelegate {
    // Default no-op: only `HostMaintenance` consumes this signal.
    func worktreeMonitorDidDetectContentChange(_ monitor: WorktreeMonitor, worktreePath: String) {}
}

#if !os(Linux)
public final class WorktreeMonitor: @unchecked Sendable {
    private var sources: [String: DispatchSourceFileSystemObject] = [:]
    private var eventStreams: [String: FSEventsSubscription] = [:]
    private let queue = DispatchQueue(label: "com.graftty.worktree-monitor")
    public weak var delegate: WorktreeMonitorDelegate?

    /// Test-only: count of fds opened by `createFileWatcher` that have
    /// not yet been closed by their DispatchSource cancel handler. Reads
    /// after `stopAll` should be zero; a non-zero residue means a caller
    /// has overridden `setCancelHandler` (the `GIT-3.11` regression).
    /// Mutated under `fdCounterLock` because the cancel handler runs on
    /// `queue` while test reads happen on the main actor.
    private let fdCounterLock = NSLock()
    private var _liveFdCount: Int = 0
    public var liveFdCountForTesting: Int {
        fdCounterLock.lock()
        defer { fdCounterLock.unlock() }
        return _liveFdCount
    }

    /// Test-only: number of armed working-tree content streams.
    var contentStreamCountForTesting: Int {
        eventStreams.keys.filter { $0.hasPrefix("content:") }.count
    }

    var membershipStreamCountForTesting: Int {
        eventStreams.keys.filter { $0.hasPrefix("worktrees:") }.count
    }

    /// `GIT-2.13`: false leaves `watchWorktreeContents` a no-op so owners
    /// that ignore content changes don't pay for a recursive stream per
    /// worktree.
    private let watchContents: Bool

    public init(watchContents: Bool = false) {
        self.watchContents = watchContents
    }

    deinit { stopAll() }

    /// Install the full watcher set for a repo and its non-stale worktrees.
    /// Used at launch (`startup`), after a relocate (LAYOUT-4.8), and
    /// whenever a repo's worktree membership changes. The per-worktree
    /// install is idempotent on the monitor's side (duplicate registers
    /// coalesce by path key), so calling this multiple times with overlapping
    /// repos is safe — it just no-ops the ones already armed.
    public func installRepoWatchers(repo: RepoEntry) {
        watchWorktreeDirectory(repoPath: repo.path)
        watchOriginRefs(repoPath: repo.path)
        for wt in repo.worktrees where wt.state.hasOnDiskWorktree {
            watchWorktreePath(wt.path)
            watchHeadRef(worktreePath: wt.path, repoPath: repo.path)
            watchWorktreeContents(worktreePath: wt.path)
        }
    }

    public func watchWorktreeDirectory(repoPath: String) {
        let key = "worktrees:\(repoPath)"
        guard sources[key] == nil, eventStreams[key] == nil else { return }
        let gitWorktreesDir = "\(repoPath)/.git/worktrees"
        try? FileManager.default.createDirectory(atPath: gitWorktreesDir, withIntermediateDirectories: true)
        let root = CanonicalPath.canonicalize(gitWorktreesDir)
        let changed: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            self.delegate?.worktreeMonitorDidDetectChange(self, repoPath: repoPath)
        }
        // Git creates <id>/ before it publishes gitdir and HEAD. A parent-only
        // notification can arrive while git worktree list still omits the row.
        // Observe completion too, without scanning on index or reflog writes.
        if let stream = FSEventsSubscription.make(
            paths: [root], queue: queue, latency: 0.1,
            shouldIgnore: { path in
                if path == root { return false }
                guard path.hasPrefix(root + "/") else { return true }
                let relative = path.dropFirst(root.count + 1)
                guard let slash = relative.firstIndex(of: "/") else { return false }
                switch relative[slash...] {
                case "/gitdir", "/HEAD", "/locked": return false
                default: return true
                }
            },
            onChange: changed
        ) {
            eventStreams[key] = stream
            return
        }
        // Keep directory notifications on volumes where a stream cannot start.
        guard let source = createFileWatcher(path: root, events: [.write, .link]) else { return }
        source.setEventHandler(handler: changed)
        source.resume()
        sources[key] = source
    }

    public func watchWorktreePath(_ worktreePath: String) {
        let key = "path:\(worktreePath)"
        guard sources[key] == nil else { return }
        guard let source = createFileWatcher(path: worktreePath, events: [.delete, .rename]) else { return }
        source.setEventHandler { [weak self] in
            guard let self else { return }
            if !FileManager.default.fileExists(atPath: worktreePath) {
                self.delegate?.worktreeMonitorDidDetectDeletion(self, worktreePath: worktreePath)
            }
        }
        source.resume()
        sources[key] = source
    }

    /// Drop the path / head / content watchers for `worktreePath` and
    /// close their fds. Narrower than `stopWatching(repoPath:)`: matches
    /// exactly the three worktree-scoped keys (`path:` / `head:` /
    /// `content:`), leaving repo-scoped watchers (`worktrees:` /
    /// `originrefs:`) alone.
    ///
    /// Called by the app's `worktreeMonitorDidDetectDeletion` handler
    /// so a subsequent `git worktree add` at the same path (reconcile
    /// → resurrect) reopens fresh fds rather than re-register-no-op'ing
    /// against zombie fds bound to the reaped inode. `GIT-3.15`.
    public func stopWatchingWorktree(_ worktreePath: String) {
        for tag in ["path", "head", "content"] {
            let key = "\(tag):\(worktreePath)"
            sources.removeValue(forKey: key)?.cancel()
            eventStreams.removeValue(forKey: key)?.cancel()
        }
    }

    /// Watches the HEAD reflog (`logs/HEAD`) rather than the HEAD file itself:
    /// `git commit` updates the branch ref via atomic rename and leaves HEAD's
    /// inode/mtime alone, so a `.write` watcher on HEAD silently misses local
    /// commits. The reflog is appended in place for every HEAD movement.
    public func watchHeadRef(worktreePath: String, repoPath: String) {
        let reflogPath = CanonicalPath.canonicalize(resolveHeadLogPath(worktreePath: worktreePath, repoPath: repoPath))
        let key = "head:\(worktreePath)"
        guard sources[key] == nil, eventStreams[key] == nil else { return }
        if let source = createFileWatcher(path: reflogPath, events: [.write, .extend]) {
            source.setEventHandler { [weak self] in
                guard let self else { return }
                self.delegate?.worktreeMonitorDidDetectBranchChange(self, worktreePath: worktreePath)
            }
            source.resume()
            sources[key] = source
        } else {
            // An unborn repository has no HEAD reflog yet. Observe its log
            // directory so the first commit and subsequent branch switches
            // still reach the model. Keep this stream until normal teardown,
            // avoiding a gap while swapping it for a file watcher.
            let logDirectory = URL(fileURLWithPath: reflogPath).deletingLastPathComponent().path
            guard let stream = FSEventsSubscription.make(
                paths: [logDirectory], queue: queue, latency: 0.1,
                shouldIgnore: { $0 != reflogPath },
                onChange: { [weak self] in
                    guard let self else { return }
                    self.delegate?.worktreeMonitorDidDetectBranchChange(self, worktreePath: worktreePath)
                }
            ) else { return }
            eventStreams[key] = stream
        }
    }

    /// Recursively watches `<repoPath>/.git/logs/refs/remotes/origin/`,
    /// where git appends on every remote-tracking-ref movement (push,
    /// fetch, prune). Catches the `gh pr create` / `git push` flow,
    /// which doesn't move HEAD and is therefore invisible to the
    /// per-worktree HEAD watcher. One watch per repo covers every
    /// linked worktree, since they share the main repo's git dir.
    ///
    /// The directory is created if missing so the watch can arm before
    /// the first push ever creates a reflog file inside it. A packed-
    /// refs regime (`git gc`) leaves the `logs/` side of refs intact.
    public func watchOriginRefs(repoPath: String) {
        let dir = "\(repoPath)/.git/logs/refs/remotes/origin"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let key = "originrefs:\(repoPath)"
        guard eventStreams[key] == nil else { return }
        guard let stream = FSEventsSubscription.make(
            paths: [dir],
            queue: queue,
            latency: 0.1,
            shouldIgnore: { _ in false },
            onChange: { [weak self] in
                guard let self else { return }
                self.delegate?.worktreeMonitorDidDetectOriginRefChange(self, repoPath: repoPath)
            }
        ) else { return }
        eventStreams[key] = stream
    }

    /// Recursively watches the worktree's working tree using FSEvents, so
    /// edits, stages (`.git/index`), and untracked-file creation that the
    /// HEAD-reflog and origin-refs watchers can't see surface as content-
    /// change events. Events under `.git/objects/` are
    /// filtered out — object churn from `git gc` / pack writes doesn't
    /// affect `git status` or `git diff --shortstat` output and would
    /// otherwise fire thousands of no-op refreshes. One stream per
    /// worktree, coalesced with a 0.5s latency. No-op unless the monitor
    /// was created with `watchContents: true` (`GIT-2.13`).
    public func watchWorktreeContents(worktreePath: String) {
        guard watchContents else { return }
        let key = "content:\(worktreePath)"
        guard eventStreams[key] == nil else { return }
        let filter = WorktreeContentFilter(worktreePath: worktreePath)
        guard let stream = FSEventsSubscription.make(
            paths: [worktreePath],
            queue: queue,
            latency: 0.5,
            shouldIgnore: { filter.shouldIgnore($0) },
            onChange: { [weak self] in
                guard let self else { return }
                self.delegate?.worktreeMonitorDidDetectContentChange(self, worktreePath: worktreePath)
            }
        ) else { return }
        eventStreams[key] = stream
    }

    public func stopWatching(repoPath: String) {
        // Keys have the shape `<tag>:<path>` where path is either the
        // repoPath itself (for repo-scoped watchers like `worktrees:` /
        // `originrefs:`) or a descendant (for worktree-scoped watchers
        // `path:` / `head:` / `content:`). A plain `key.contains(repoPath)`
        // would also match sibling repos whose path is a proper prefix —
        // e.g. stopping `/projects/foo` would wrongly cancel watchers for
        // `/projects/foobar` too, because the stringified key
        // `"worktrees:/projects/foobar"` contains `"/projects/foo"` as
        // a substring. Test: `stopWatchingDoesNotAffectPrefixCollidingSiblingRepos`.
        let matches: (String) -> Bool = { key in
            guard let colonIdx = key.firstIndex(of: ":") else { return false }
            let path = key[key.index(after: colonIdx)...]
            return path == repoPath || path.hasPrefix(repoPath + "/")
        }
        for key in sources.keys.filter(matches) {
            sources[key]?.cancel()
            sources.removeValue(forKey: key)
        }
        for key in eventStreams.keys.filter(matches) {
            eventStreams[key]?.cancel()
            eventStreams.removeValue(forKey: key)
        }
    }

    public func stopAll() {
        for source in sources.values { source.cancel() }
        sources.removeAll()
        for stream in eventStreams.values { stream.cancel() }
        eventStreams.removeAll()
    }

    /// Opens an fd on `path` and wraps it in a dispatch source that
    /// closes the fd on cancel. Callers MUST NOT call
    /// `source.setCancelHandler(...)` on the returned source — doing so
    /// silently replaces the fd-close handler and leaks the fd. `GIT-3.11`.
    private func createFileWatcher(path: String, events: DispatchSource.FileSystemEvent) -> DispatchSourceFileSystemObject? {
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        fdCounterLock.lock(); _liveFdCount += 1; fdCounterLock.unlock()
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: events, queue: queue)
        let lock = fdCounterLock
        source.setCancelHandler { [weak self] in
            close(fd)
            lock.lock()
            self?._liveFdCount -= 1
            lock.unlock()
        }
        return source
    }

    /// `GIT-3.20`: true iff `st` describes a regular file whose bytes are
    /// actually on disk. `SF_DATALESS` marks an iCloud-evicted placeholder:
    /// its metadata is local but read(2) blocks — unbounded, on the network —
    /// while the fileprovider materializes the contents. `stat` itself is
    /// metadata-only and never triggers materialization, so gating reads on
    /// this predicate is safe.
    static func isMaterializedRegularFile(_ st: stat) -> Bool {
        MaterializedFilesystemEntry.isRegularFile(st)
    }

    /// Reads `path` only when a stat-check says the read cannot block on
    /// iCloud materialization (`GIT-3.20`). Callers on the main thread
    /// (`startup()` → `installRepoWatchers`) must never issue a plain
    /// `String(contentsOfFile:)` against worktree `.git` entries: one
    /// evicted file under `~/Documents` hangs the app at launch.
    private static func contentsIfMaterialized(_ path: String) -> String? {
        var st = stat()
        guard stat(path, &st) == 0, isMaterializedRegularFile(st) else { return nil }
        return try? String(contentsOfFile: path, encoding: .utf8)
    }

    func resolveHeadLogPath(worktreePath: String, repoPath: String) -> String {
        if worktreePath == repoPath { return "\(repoPath)/.git/logs/HEAD" }
        let gitFilePath = "\(worktreePath)/.git"
        if let contents = Self.contentsIfMaterialized(gitFilePath),
           contents.hasPrefix("gitdir: ") {
            let raw = String(contents
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .dropFirst("gitdir: ".count))
            let absolute = GitdirResolver.resolve(rawGitdir: raw, worktreePath: worktreePath)
            return URL(fileURLWithPath: absolute).appendingPathComponent("logs/HEAD").path
        }
        let name = URL(fileURLWithPath: worktreePath).lastPathComponent
        return "\(repoPath)/.git/worktrees/\(name)/logs/HEAD"
    }
}

/// Filters recursive worktree events down to paths that can affect
/// `git status` / divergence output.
fileprivate final class WorktreeContentFilter {
    let objectsDir: String
    let gitDir: String
    let worktreeRoot: String

    init(worktreePath: String) {
        // FSEvents reports canonical (symlink-resolved) paths — on
        // macOS `/var` is a symlink to `/private/var`, so a worktree at
        // `/var/folders/...` receives events prefixed with
        // `/private/var/folders/...`. `URL.resolvingSymlinksInPath()`
        // does NOT collapse the `/var` → `/private/var` system symlink;
        // only `realpath(3)` does, which is what FSEvents uses
        // internally. Without this, the filter's `hasPrefix` check
        // misses every event and everything falls through to `onChange`.
        let resolved: String = {
            guard let cStr = realpath(worktreePath, nil) else { return worktreePath }
            defer { free(cStr) }
            return String(cString: cStr)
        }()
        let rootWithoutSlash = resolved.hasSuffix("/") ? String(resolved.dropLast()) : resolved
        self.worktreeRoot = rootWithoutSlash
        self.gitDir = rootWithoutSlash + "/.git"
        // Filter `.git/objects` and every descendant. Use two checks
        // (exact match OR `<dir>/` prefix) because FSEvents delivers
        // directory-level events without a trailing slash; a plain
        // `hasPrefix("<dir>/")` would miss the event fired on the
        // `objects/` directory itself when a child is created.
        self.objectsDir = rootWithoutSlash + "/.git/objects"
    }

    func shouldIgnore(_ path: String) -> Bool {
        // Ignore bare-directory events for the worktree root and the
        // `.git` directory itself. These fire as parent-mtime bumps
        // alongside a more specific descendant event (e.g. a write to
        // `.git/index` delivers BOTH `<root>/.git/index` AND `<root>/.git`),
        // so dropping them loses no signal. We need to drop them
        // explicitly because otherwise a pure `.git/objects/` churn —
        // which should be fully filtered — slips through via the bare
        // `.git` parent event that it also triggers.
        if path == worktreeRoot { return true }
        if path == gitDir { return true }
        if path == objectsDir { return true }
        if path.hasPrefix(objectsDir + "/") { return true }
        return false
    }
}

/// Retained by the native stream through FSEventStreamContext's ownership
/// hooks. The predicate lets worktree-content and origin-ref streams
/// share the same lifecycle implementation without applying worktree-
/// specific `.git/objects` filtering to origin reflogs.
fileprivate final class FSEventsContextBox {
    let onChange: () -> Void
    let shouldIgnore: (String) -> Bool

    init(onChange: @escaping () -> Void, shouldIgnore: @escaping (String) -> Bool) {
        self.onChange = onChange
        self.shouldIgnore = shouldIgnore
    }
}

/// Owns one stream reference. The stream owns its callback context until
/// native deallocation, which can occur after cancel returns if a callback
/// is still executing. Releasing the context in cancel would race even the
/// callback's first Swift retain of the raw info pointer.
final class FSEventsSubscription {
    private let lock = NSLock()
    private var stream: FSEventStreamRef?

    private init(stream: FSEventStreamRef) {
        self.stream = stream
    }

    deinit { cancel() }

    static func make(
        paths: [String],
        queue: DispatchQueue,
        latency: CFTimeInterval,
        shouldIgnore: @escaping (String) -> Bool,
        onChange: @escaping () -> Void,
        callback: FSEventStreamCallback = fileEventsCallback,
        startStream: (FSEventStreamRef) -> Bool = FSEventStreamStart
    ) -> FSEventsSubscription? {
        let ctxObj = FSEventsContextBox(onChange: onChange, shouldIgnore: shouldIgnore)
        var ctx = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(ctxObj).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                _ = Unmanaged<FSEventsContextBox>.fromOpaque(info).retain()
                return info
            },
            release: { info in
                guard let info else { return }
                Unmanaged<FSEventsContextBox>.fromOpaque(info).release()
            },
            copyDescription: nil
        )

        let watchedPaths = paths as CFArray
        // Note: no `kFSEventStreamCreateFlagIgnoreSelf`. That flag drops
        // events whose writer PID matches our own; Graftty itself
        // generally doesn't write to worktree files, but any future code
        // that does (e.g. a future in-process `git` binding) must still
        // trigger a stats refresh just like an external editor would.
        // Subprocess writes (`git worktree add`, user shell commands)
        // have different PIDs and are therefore never filtered.
        let flags = UInt32(
            kFSEventStreamCreateFlagNoDefer
                | kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagUseCFTypes
        )
        // The local reference must survive until Create has invoked retain.
        let stream = withExtendedLifetime(ctxObj) {
            FSEventStreamCreate(
                kCFAllocatorDefault,
                callback,
                &ctx,
                watchedPaths,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                latency,
                flags
            )
        }
        guard let stream else { return nil }

        FSEventStreamSetDispatchQueue(stream, queue)
        guard startStream(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        return FSEventsSubscription(stream: stream)
    }

    func cancel() {
        lock.lock()
        let stream = self.stream
        self.stream = nil
        lock.unlock()
        guard let stream else { return }

        // Do not hold the lock during native teardown. A callback may cancel
        // its own subscription, including while another caller tears it down.
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}

/// FSEventStream C callback. With `kFSEventStreamCreateFlagUseCFTypes`
/// set, `eventPaths` is a `CFArray` of `CFString`. Fires `onChange` once
/// per callback as long as at least one path passes the subscription's
/// filter. Worktree streams filter `.git/objects`; origin-ref streams
/// accept every path below their watched directory.
let fileEventsCallback: FSEventStreamCallback = { _, clientCallBackInfo, _, eventPaths, _, _ in
    guard let clientCallBackInfo else { return }
    let ctx = Unmanaged<FSEventsContextBox>.fromOpaque(clientCallBackInfo).takeUnretainedValue()

    let cfPaths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
    for case let path as String in (cfPaths as NSArray) {
        if ctx.shouldIgnore(path) { continue }
        ctx.onChange()
        return
    }
}

#endif
