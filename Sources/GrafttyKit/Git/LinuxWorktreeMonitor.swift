#if os(Linux)
import Foundation

/// Linux uses a bounded polling pass over Git metadata, not the source tree.
public final class WorktreeMonitor: @unchecked Sendable {
    public weak var delegate: WorktreeMonitorDelegate?
    public var liveFdCountForTesting: Int { 0 }
    private enum Kind { case worktrees, deletion, head, refs, packedRefs, index }
    private struct Watch {
        let path: String
        let owner: String
        let kind: Kind
        var signature: Signature
    }
    private enum Signature {
        case file(String)
        case registrations(WorktreeRegistrationFingerprint)
        case refs(RefDirectoryFingerprint)
    }
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.graftty.worktree-monitor")
    private var watches: [String: Watch] = [:]
    private var timer: DispatchSourceTimer?
    private let watchContents: Bool

    public init(watchContents: Bool = false) {
        self.watchContents = watchContents
    }
    deinit { timer?.cancel() }

    public func installRepoWatchers(repo: RepoEntry) {
        watchWorktreeDirectory(repoPath: repo.path)
        watchOriginRefs(repoPath: repo.path)
        for worktree in repo.worktrees where worktree.state.hasOnDiskWorktree {
            watchWorktreePath(worktree.path)
            watchHeadRef(worktreePath: worktree.path, repoPath: repo.path)
            watchWorktreeContents(worktreePath: worktree.path)
        }
    }

    public func watchWorktreeDirectory(repoPath: String) {
        register("worktrees:\(repoPath)", path: commonGitDirectory(repoPath) + "/worktrees", owner: repoPath, kind: .worktrees)
    }
    public func watchWorktreePath(_ worktreePath: String) {
        register("path:\(worktreePath)", path: worktreePath, owner: worktreePath, kind: .deletion)
    }
    public func watchHeadRef(worktreePath: String, repoPath: String) {
        register("head:\(worktreePath)", path: gitDirectory(worktreePath) + "/HEAD", owner: worktreePath, kind: .head)
    }
    public func watchOriginRefs(repoPath: String) {
        register("origin:\(repoPath)", path: commonGitDirectory(repoPath) + "/refs/remotes", owner: repoPath, kind: .refs)
        register("packed:\(repoPath)", path: commonGitDirectory(repoPath) + "/packed-refs", owner: repoPath, kind: .packedRefs)
        register("reftable:\(repoPath)", path: commonGitDirectory(repoPath) + "/reftable/tables.list", owner: repoPath, kind: .packedRefs)
    }
    public func watchWorktreeContents(worktreePath: String) {
        guard watchContents else { return }
        register("index:\(worktreePath)", path: gitDirectory(worktreePath) + "/index", owner: worktreePath, kind: .index)
        // Commits and soft resets can move HEAD without writing the index.
        register("reflog:\(worktreePath)", path: gitDirectory(worktreePath) + "/logs/HEAD", owner: worktreePath, kind: .index)
    }
    public func stopWatchingWorktree(_ worktreePath: String) { remove(owner: worktreePath) }
    public func stopWatching(repoPath: String) { remove(owner: repoPath) }
    public func stopAll() {
        lock.lock()
        defer { lock.unlock() }
        watches.removeAll()
        timer?.cancel()
        timer = nil
    }

    private func register(_ key: String, path: String, owner: String, kind: Kind) {
        lock.lock()
        defer { lock.unlock() }
        // A worktree that reuses a moved one's path has another Git directory.
        guard watches[key]?.path != path else { return }
        watches[key] = Watch(path: path, owner: owner, kind: kind, signature: signature(path, kind: kind))
        if timer == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1))
            timer.setEventHandler { [weak self] in self?.poll() }
            timer.resume()
            self.timer = timer
        }
    }

    private func remove(owner: String) {
        lock.lock()
        defer { lock.unlock() }
        watches = watches.filter { $0.value.owner != owner && !$0.value.owner.hasPrefix(owner + "/") }
    }

    private func poll() {
        lock.lock()
        var changed: [Watch] = []
        for (key, var watch) in watches {
            guard refresh(&watch) else { continue }
            watches[key] = watch
            changed.append(watch)
        }
        lock.unlock()
        for watch in changed {
            switch watch.kind {
            case .worktrees: delegate?.worktreeMonitorDidDetectChange(self, repoPath: watch.owner)
            case .deletion:
                if !FileManager.default.fileExists(atPath: watch.path) {
                    delegate?.worktreeMonitorDidDetectDeletion(self, worktreePath: watch.owner)
                }
            case .head: delegate?.worktreeMonitorDidDetectBranchChange(self, worktreePath: watch.owner)
            case .refs, .packedRefs: delegate?.worktreeMonitorDidDetectOriginRefChange(self, repoPath: watch.owner)
            case .index: delegate?.worktreeMonitorDidDetectContentChange(self, worktreePath: watch.owner)
            }
        }
    }

    private func refresh(_ watch: inout Watch) -> Bool {
        switch watch.signature {
        case .refs(var refs):
            guard refs.refresh() else { return false }
            watch.signature = .refs(refs)
        case .registrations(let previous):
            let next = WorktreeRegistrationFingerprint(directory: watch.path)
            guard next != previous else { return false }
            watch.signature = .registrations(next)
        case .file(let previous):
            let next = fileSignature(watch.path, kind: watch.kind)
            guard next != previous else { return false }
            watch.signature = .file(next)
        }
        return true
    }

    private func signature(_ path: String, kind: Kind) -> Signature {
        switch kind {
        case .worktrees: .registrations(WorktreeRegistrationFingerprint(directory: path))
        case .refs: .refs(RefDirectoryFingerprint(root: path))
        case .deletion, .head, .packedRefs, .index: .file(fileSignature(path, kind: kind))
        }
    }

    private func fileSignature(_ path: String, kind: Kind) -> String {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return "missing" }
        if kind == .deletion { return "present" }
        let metadata = "\((attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0):\(attributes[.size] ?? "")"
        guard kind == .head, let head = try? String(contentsOfFile: path, encoding: .utf8) else { return metadata }
        return metadata + "\n" + head
    }

    private func gitDirectory(_ path: String) -> String {
        let git = path + "/.git"
        if let value = try? String(contentsOfFile: git, encoding: .utf8), value.hasPrefix("gitdir: ") {
            return GitdirResolver.resolve(rawGitdir: String(value.dropFirst(8)).trimmingCharacters(in: .whitespacesAndNewlines), worktreePath: path)
        }
        return git
    }
    private func commonGitDirectory(_ path: String) -> String {
        let git = gitDirectory(path)
        guard let relative = try? String(contentsOfFile: git + "/commondir", encoding: .utf8) else { return git }
        return GitdirResolver.resolve(rawGitdir: relative.trimmingCharacters(in: .whitespacesAndNewlines), worktreePath: git)
    }
}
#endif
