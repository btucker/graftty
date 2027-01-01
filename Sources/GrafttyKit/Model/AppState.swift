import Foundation
import GrafttyProtocol

public struct WindowFrame: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double = 100, y: Double = 100, width: Double = 1400, height: Double = 900) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
}

public struct AppState: Codable, Sendable, Equatable {
    /// Identifies a snapshot, including independent edits to copies of the same state.
    /// Excluded from Codable and value equality.
    public private(set) var persistenceRevision = UUID()
    public var repos: [RepoEntry] { didSet { persistenceRevision = UUID() } }
    public var selectedWorktreePath: String? {
        didSet { if selectedWorktreePath != oldValue { persistenceRevision = UUID() } }
    }
    public var windowFrame: WindowFrame {
        didSet { if windowFrame != oldValue { persistenceRevision = UUID() } }
    }
    public var sidebarNavigation: SidebarHostState? = nil {
        didSet { if sidebarNavigation != oldValue { persistenceRevision = UUID() } }
    }
    public var sidebarWidth: Double {
        didSet { if sidebarWidth != oldValue { persistenceRevision = UUID() } }
    }

    // Failed recovery is transient bookkeeping, outside the persisted value.
    private var pendingCorruptBackup: PendingCorruptBackup? = nil
    // Incomplete snapshots cannot overwrite history or routing data. Reload first.
    private var loadError: (any Error)? = nil
    private enum CodingKeys: String, CodingKey {
        case repos, selectedWorktreePath, windowFrame, sidebarNavigation, sidebarWidth
    }

    private final class PendingCorruptBackup: @unchecked Sendable {
        private let source: URL
        private let lock = NSLock()
        private var pending = true

        init(source: URL) { self.source = source }

        var isPending: Bool { lock.withLock { pending } }

        func recoverBeforeSaving(_ file: JSONFileStore<AppState>) throws {
            try lock.withLock {
                guard pending else { return }
                // Saving an exported copy must not clear recovery for the source.
                let destination = file.fileURL.deletingLastPathComponent().resolvingSymlinksInPath()
                    .appendingPathComponent(file.fileURL.lastPathComponent)
                let original = source.deletingLastPathComponent().resolvingSymlinksInPath()
                    .appendingPathComponent(source.lastPathComponent)
                guard destination == original else { return }
                let data: Data
                do { data = try Data(contentsOf: file.fileURL) }
                catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                    pending = false
                    return
                }
                let current: AppState
                do { current = try AppState.decode(in: destination.deletingLastPathComponent(), data: data) }
                catch is DecodingError {
                    try WorktreeHistoryStore(in: destination.deletingLastPathComponent()).backUpCorruptManifest(file, now: Date())
                    pending = false
                    return
                }
                if let error = current.loadError { throw error }
                throw CocoaError(.fileWriteFileExists, userInfo: [
                    NSLocalizedDescriptionKey: "App state was restored during recovery. Reload it before saving."
                ])
            }
        }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        if lhs.persistenceRevision == rhs.persistenceRevision { return true }
        return lhs.selectedWorktreePath == rhs.selectedWorktreePath && lhs.sidebarWidth == rhs.sidebarWidth
            && lhs.windowFrame == rhs.windowFrame && lhs.repos == rhs.repos
            && lhs.sidebarNavigation == rhs.sidebarNavigation
    }

    func canReuseSave(of saved: Self) -> Bool {
        loadError == nil && pendingCorruptBackup === saved.pendingCorruptBackup && self == saved
    }

    public init(
        repos: [RepoEntry] = [],
        selectedWorktreePath: String? = nil,
        windowFrame: WindowFrame = WindowFrame(),
        sidebarWidth: Double = 240
    ) {
        self.repos = repos
        self.selectedWorktreePath = selectedWorktreePath
        self.windowFrame = windowFrame
        self.sidebarWidth = sidebarWidth
    }

    public mutating func addRepo(_ repo: RepoEntry) {
        guard !repos.contains(where: { $0.path == repo.path }) else { return }
        repos.append(repo)
    }

    /// Reorders worktrees inside a single repository and reapplies the
    /// stale-last invariant before publishing the new array.
    ///
    /// Returns false for an unknown repo, invalid move, or no-op order.
    @discardableResult
    public mutating func moveWorktrees(
        inRepoID repoID: RepoEntry.ID,
        movingWorktreeIDs: [WorktreeEntry.ID],
        toIndex: Int
    ) -> Bool {
        guard let repoIdx = repos.firstIndex(where: { $0.id == repoID }) else { return false }
        guard let reordered = WorktreeOrdering.move(
            repos[repoIdx].worktrees,
            movingIDs: movingWorktreeIDs,
            toIndex: toIndex
        ) else { return false }
        guard reordered != repos[repoIdx].worktrees else { return false }
        repos[repoIdx].worktrees = reordered
        return true
    }

    /// Permanently moves stale Task worktrees to the bottom of a repo's
    /// saved order, preserving relative order within the non-stale and
    /// stale groups.
    ///
    /// Returns false for an unknown repo or already-normalized order.
    @discardableResult
    public mutating func moveStaleWorktreesToBottom(inRepoID repoID: RepoEntry.ID) -> Bool {
        guard let repoIdx = repos.firstIndex(where: { $0.id == repoID }) else { return false }
        let reordered = WorktreeOrdering.staleLast(repos[repoIdx].worktrees)
        guard reordered != repos[repoIdx].worktrees else { return false }
        repos[repoIdx].worktrees = reordered
        return true
    }

    /// Repository-lifecycle primitive that removes the repo at `path` and
    /// preserves the "selection never points at a vanished worktree"
    /// invariant by clearing `selectedWorktreePath` when it lives under
    /// the removed repo (across any of its worktrees, including the main
    /// checkout). Analogous to `removeWorktree(atPath:)` below, but at
    /// the repo granularity — the user-visible caller is the
    /// "Remove Repository" cascade in MainWindow (`LAYOUT-4.3`).
    ///
    /// Silent no-op for an unknown path.
    public mutating func removeRepo(atPath path: String) {
        guard let repo = repos.first(where: { $0.path == path }) else { return }
        let victimPaths = Set(repo.worktrees.map(\.path))
        repos.removeAll { $0.path == path }
        sidebarNavigation?.cachedProjects.removeAll { $0.repositoryID == path && $0.owner?.relayDepth == 0 }
        if let selected = selectedWorktreePath, victimPaths.contains(selected) {
            selectedWorktreePath = nil
        }
    }

    /// Persist "this pane had focus last" on the worktree at `path`, so
    /// `TERM-2.3`'s focus-restore contract survives a worktree switch.
    ///
    /// Every pane-focus site — sidebar pane-row click, split-tree
    /// mouse-click, new-split creation, pane-close focus promotion,
    /// PWD-migration graft — must call this rather than only
    /// `TerminalManager.setFocus`. The libghostty focus alone is
    /// ephemeral (lives on the `NSView` / surface); the model state is
    /// the persisted truth that `selectWorktree` consults when
    /// restoring focus on a return visit.
    ///
    /// Silent no-op for an unknown path — keeps the call site terse at
    /// places like `TerminalContentView.onFocusTerminal` that don't
    /// have a handy "this worktree exists" invariant.
    public mutating func setFocusedTerminal(
        _ terminalID: PaneSlotID?,
        forWorktreePath path: String
    ) {
        for repoIdx in repos.indices {
            for wtIdx in repos[repoIdx].worktrees.indices
                where repos[repoIdx].worktrees[wtIdx].path == path
                    && repos[repoIdx].worktrees[wtIdx].focusedPaneSlotID != terminalID
            {
                repos[repoIdx].worktrees[wtIdx].focusedPaneSlotID = terminalID
            }
        }
    }

    /// Viewing a pane clears its notifications without retiring agent requests.
    public mutating func viewPaneAttention(_ pane: PaneSlotID, forWorktreePath path: String) {
        updateWorktree(atPath: path) { $0.viewPaneAttention(pane) }
    }

    /// Explicitly acknowledges a pane's attention and the stopped turn.
    public mutating func acknowledgePaneAttention(
        _ pane: PaneSlotID,
        forWorktreePath path: String
    ) {
        for repoIdx in repos.indices {
            for wtIdx in repos[repoIdx].worktrees.indices
                where repos[repoIdx].worktrees[wtIdx].path == path
            {
                var wt = repos[repoIdx].worktrees[wtIdx]
                if wt.acknowledgePaneAttention(pane) {
                    repos[repoIdx].worktrees[wtIdx] = wt
                }
            }
        }
    }

    /// Applies AGENT-3.4 to the attention originally recorded for this stable
    /// provider session, even if its pane mapping changed in the meantime.
    @discardableResult
    public mutating func clearAgentStopAttention(
        worktreePath: String,
        providerSessionKey: String?,
        ended: AgentPromptEnd = .all,
        progressedAt: Date = Date()
    ) -> Bool {
        guard let providerSessionKey else { return false }
        return updateWorktree(atPath: worktreePath) {
            $0.clearAgentStopAttention(
                providerSessionKey: providerSessionKey,
                ended: ended,
                progressedAt: progressedAt
            )
        }
    }

    /// Mutates a copy of the worktree at `path` and writes it back into `repos`
    /// only when `body` reports a change, avoiding spurious `persistenceRevision` bumps.
    @discardableResult
    public mutating func updateWorktree(atPath path: String, _ body: (inout WorktreeEntry) -> Bool) -> Bool {
        guard let index = indices(forWorktreePath: path) else { return false }
        var worktree = repos[index.repo].worktrees[index.worktree]
        guard body(&worktree) else { return false }
        repos[index.repo].worktrees[index.worktree] = worktree
        return true
    }

    /// Shared primitive for the Delete Worktree (GIT-4.x) and Dismiss
    /// (GIT-3.6) paths. Removes the worktree at `path` from its
    /// enclosing repo's `worktrees` list, clears `selectedWorktreePath`
    /// if it was the removed one, and returns the removed path so the
    /// caller can pass it to `PRStatusStore.clear` /
    /// `WorktreeStatsStore.clear` to drop per-path cache entries
    /// (`GIT-4.10`).
    ///
    /// Returns nil for an unknown path — caller's "clear caches" step
    /// is then skipped naturally. Surface teardown and the git-side
    /// `git worktree remove` are the caller's responsibility; this
    /// helper owns the model + selection + "tell me what path to clean
    /// up" contract only.
    @discardableResult
    public mutating func removeWorktree(atPath path: String) -> String? {
        guard indices(forWorktreePath: path) != nil else { return nil }
        for repoIdx in repos.indices {
            repos[repoIdx].worktrees.removeAll { $0.path == path }
        }
        if selectedWorktreePath == path {
            selectedWorktreePath = nil
        }
        return path
    }

    public func worktree(forPath path: String) -> WorktreeEntry? {
        guard let index = indices(forWorktreePath: path) else { return nil }
        return repos[index.repo].worktrees[index.worktree]
    }

    /// Snapshot only panes that still belong to running worktrees. Closed
    /// panes must not revive an old process title when reopened later.
    public mutating func capturePaneTitleMetadata(_ metadata: [PaneSlotID: PaneTitleMetadata]) {
        for repoIndex in repos.indices {
            for worktreeIndex in repos[repoIndex].worktrees.indices {
                let worktree = repos[repoIndex].worktrees[worktreeIndex]
                let saved: [(PaneSlotID, PaneTitleMetadata)] = worktree.state == .running
                    ? worktree.splitTree.allLeaves.compactMap { slot in
                        guard let value = metadata[slot] else { return nil }
                        return (slot, value)
                    }
                    : []
                let next = Dictionary(uniqueKeysWithValues: saved)
                if worktree.paneTitleMetadata != next {
                    repos[repoIndex].worktrees[worktreeIndex].paneTitleMetadata = next
                }
            }
        }
    }

    public var savedPaneTitleMetadata: [PaneSlotID: PaneTitleMetadata] {
        var metadata: [PaneSlotID: PaneTitleMetadata] = [:]
        for repoIndex in repos.indices {
            for worktreeIndex in repos[repoIndex].worktrees.indices
                where repos[repoIndex].worktrees[worktreeIndex].state == .running {
                metadata.merge(repos[repoIndex].worktrees[worktreeIndex].paneTitleMetadata) { _, latest in latest }
            }
        }
        return metadata
    }

    public func repo(forWorktreePath path: String) -> RepoEntry? {
        guard let index = indices(forWorktreePath: path) else { return nil }
        return repos[index.repo]
    }

    /// `(repo, worktree)` index pair for the worktree at `path`, for
    /// callers that need to write back into `repos[...]`. The
    /// value-returning `worktree(forPath:)` helper above is sufficient
    /// for reads; mutations need the indices.
    public func indices(forWorktreePath path: String) -> (repo: Int, worktree: Int)? {
        for ri in repos.indices {
            for wi in repos[ri].worktrees.indices where repos[ri].worktrees[wi].path == path {
                return (ri, wi)
            }
        }
        return nil
    }

    /// Applies `body` to every worktree at `path`. Returns `false` when no
    /// worktree is at `path`.
    @discardableResult
    public mutating func mutateWorktrees(atPath path: String, _ body: (inout WorktreeEntry) -> Void) -> Bool {
        var matched = false
        for repoIdx in repos.indices {
            for wtIdx in repos[repoIdx].worktrees.indices where repos[repoIdx].worktrees[wtIdx].path == path {
                body(&repos[repoIdx].worktrees[wtIdx])
                matched = true
            }
        }
        return matched
    }

    /// Applies `body` to the first worktree whose split tree contains
    /// `leaf`. Returns `false` when no worktree owns the pane.
    @discardableResult
    public mutating func mutateWorktree(containing leaf: PaneSlotID, _ body: (inout WorktreeEntry) -> Void) -> Bool {
        guard let index = indicesOfWorktreeContaining(terminalID: leaf) else { return false }
        body(&repos[index.repo].worktrees[index.worktree])
        return true
    }

    /// Target worktree path for fixed forward/reverse worktree navigation.
    /// Worktrees requesting attention (any
    /// `AttentionSource`, worktree- or pane-scoped), excluding the current
    /// selection, take priority; otherwise the immediate next/previous
    /// selectable worktree. Cyclic over on-disk worktrees in sidebar order
    /// (repo order, then worktree order). Returns `nil` when there is
    /// nothing to move to (0 or 1 selectable worktrees).
    public func nextWorktreePath(forward: Bool) -> String? {
        // Selectable worktrees in sidebar order, carried as entries so the
        // attention check below is a direct property read rather than a
        // repeated `worktree(forPath:)` scan.
        let projects = sidebarNavigation.map { $0.order.sorted($0.cachedProjects) } ?? []
        let localPaths = projects.filter { ($0.owner?.relayDepth ?? 0) == 0 }.map(\.repositoryID)
        let positions = Dictionary(localPaths.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
        let orderedRepos = repos.enumerated().sorted {
            let left = positions[$0.element.path, default: .max]
            let right = positions[$1.element.path, default: .max]
            return left == right ? $0.offset < $1.offset : left < right
        }.map(\.element)
        let ordered: [WorktreeEntry] = orderedRepos.flatMap { repo in
            repo.worktrees.filter { $0.state.hasOnDiskWorktree }
        }
        let n = ordered.count
        guard n > 1 else { return nil }

        // Indices to visit, in priority order, starting just after (forward)
        // or before (reverse) the current selection. When nothing selectable
        // is selected, walk the whole list from an edge.
        let searchOrder: [Int]
        if let ci = selectedWorktreePath.flatMap({ path in ordered.firstIndex { $0.path == path } }) {
            searchOrder = (1...(n - 1)).map { step in
                forward ? (ci + step) % n : (ci - step + n) % n
            }
        } else {
            searchOrder = forward ? Array(0..<n) : Array((0..<n).reversed())
        }

        // Attention worktree wins; the current selection is never in
        // `searchOrder` (steps 1..<n), so it is excluded automatically.
        if let hit = searchOrder.first(where: { ordered[$0].hasAttention }) {
            return ordered[hit].path
        }
        return ordered[searchOrder[0]].path
    }

    private static let fileName = "state.json"

    private static func file(in directory: URL, createsDirectory: Bool = true) -> JSONFileStore<AppState> {
        JSONFileStore(
            fileURL: directory.appendingPathComponent(fileName),
            outputFormatting: [],
            createsDirectory: createsDirectory
        )
    }

    public func save(to directory: URL) throws {
        try save(to: directory, historySync: nil)
    }

    func save(to configuredDirectory: URL, historySync: WorktreeHistorySyncCache?) throws {
        if let loadError { throw loadError }
        let directory = configuredDirectory.resolvingSymlinksInPath()
        if pendingCorruptBackup?.isPending == true {
            historySync?.invalidate()
        }
        let file = Self.file(in: directory, createsDirectory: false)
        let cached = historySync?.snapshot()
        var knownSyncedRevisions = cached?.revisions
        var knownColdRevisions = cached?.coldRevisions
        var historyDirectoryEnsured = cached?.historyDirectoryEnsured ?? false
        var coldDirectoryEnsured = cached?.coldDirectoryEnsured ?? false
        let saveLocked: () throws -> Void = {
            try self.pendingCorruptBackup?.recoverBeforeSaving(file)
            let histories = WorktreeHistoryStore(in: directory)
            let cold = WorktreeColdStore(in: directory)
            let manifest = try file.encode(self) {
                $0.userInfo[WorktreeHistoryStore.key] = histories
                $0.userInfo[WorktreeColdStore.key] = cold
            }
            do {
                try histories.stageReferencedFiles(
                    knownSyncedRevisions: knownSyncedRevisions,
                    historyDirectoryEnsured: &historyDirectoryEnsured
                )
                try cold.stageReferencedFiles(
                    knownSyncedRevisions: knownColdRevisions,
                    directoryEnsured: &coldDirectoryEnsured
                )
                try file.write(manifest)
            } catch {
                histories.discardUnpublishedFiles(manifest: manifest, at: file.fileURL)
                cold.discardUnpublishedFiles(manifest: manifest, at: file.fileURL)
                historySync?.invalidate()
                throw error
            }
            // The manifest is durable. A cleanup failure leaves unused files
            // for the next successful save without invalidating this one.
            do {
                try histories.removeSupersededFiles(knownSyncedRevisions: knownSyncedRevisions)
                try cold.removeSupersededFiles(knownSyncedRevisions: knownColdRevisions)
                historySync?.recordSuccess(
                    revisions: histories.referencedRevisions,
                    coldRevisions: cold.referencedRevisions,
                    historyDirectoryEnsured: historyDirectoryEnsured,
                    coldDirectoryEnsured: coldDirectoryEnsured,
                    didScan: histories.didScanDirectory,
                    didFsync: histories.didFsyncDirectory,
                    didScanCold: cold.didScanDirectory,
                    didFsyncCold: cold.didFsyncDirectory,
                    coldEncodedSidecars: cold.encodedSidecarCount
                )
            } catch {
                historySync?.invalidate()
                NSLog("[Graftty] history cleanup failed: %@", String(describing: error))
            }
        }
        if cached?.stateDirectoryEnsured == true {
            do {
                try WorktreeHistoryStore.withLock(in: directory, exclusive: true, saveLocked)
                return
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                historySync?.invalidate()
                knownSyncedRevisions = nil
                knownColdRevisions = nil
                historyDirectoryEnsured = false
                coldDirectoryEnsured = false
            } catch let error as POSIXError where error.code == .ENOENT {
                historySync?.invalidate()
                knownSyncedRevisions = nil
                knownColdRevisions = nil
                historyDirectoryEnsured = false
                coldDirectoryEnsured = false
            }
        }
        try PrivateFile.ensureDirectory(at: directory)
        historySync?.recordStateDirectoryEnsured()
        try WorktreeHistoryStore.withLock(in: directory, exclusive: true, saveLocked)
    }

    public static func load(from directory: URL) throws -> AppState {
        let state: AppState
        do {
            state = try WorktreeHistoryStore.withLock(in: directory, exclusive: false) {
                try decode(in: directory, data: Data(contentsOf: directory.appendingPathComponent(fileName)))
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return AppState()
        }
        if let loadError = state.loadError { throw loadError }
        return state
    }

    /// CLI hooks need worktree routing and pane metadata. Read the atomically
    /// published manifest alone so unrelated timelines cannot delay a hook.
    package static func loadForLookup(from directory: URL) throws -> AppState {
        var state = try file(in: directory).load() ?? AppState()
        state.loadError = CocoaError(.fileWriteNoPermission, userInfo: [
            NSLocalizedDescriptionKey: "A metadata-only app state cannot be saved."
        ])
        return state
    }

    private static func decode(in directory: URL, data: Data) throws -> AppState {
        let histories = WorktreeHistoryStore(in: directory)
        let cold = WorktreeColdStore(in: directory)
        var state = try file(in: directory).decode(data) {
            $0.userInfo[WorktreeHistoryStore.key] = histories
            $0.userInfo[WorktreeColdStore.key] = cold
        }
        state.loadError = histories.readError ?? cold.readError
        return state
    }

    /// Tries to load `state.json` from `directory`. On decode failure
    /// (corrupt file from a crashed mid-write, a hand-edit typo, or a
    /// schema mismatch), moves the corrupted file aside to
    /// `state.json.corrupt.<ms-since-epoch>` and returns a fresh empty
    /// `AppState` so the app can still boot. The user's prior data
    /// stays on disk, recoverable by hand — vastly better than the
    /// prior behavior of `try? load ?? AppState()`, which silently let
    /// the next save overwrite the broken file with fresh-empty state.
    ///
    /// A missing file is not corruption — returns empty without a
    /// backup, matching `load`'s fresh-install behavior.
    /// Other read errors preserve the file and return a fallback that rejects
    /// saves with that error. Reload successfully before resuming persistence.
    public static func loadOrFreshBackingUpCorruption(
        from directory: URL,
        didLoad: ((AppState) -> Void)? = nil,
        now: () -> Date = { Date() }
    ) -> AppState {
        loadOrFreshBackingUpCorruption(from: directory, didLoad: didLoad, now: now, readData: { try Data(contentsOf: $0) })
    }

    static func loadOrFreshBackingUpCorruption(
        from directory: URL,
        didLoad: ((AppState) -> Void)? = nil,
        now: () -> Date = { Date() },
        readData: (URL) throws -> Data
    ) -> AppState {
        do {
            var loaded = false
            let state = try WorktreeHistoryStore.withLock(in: directory, exclusive: true) {
                let file = Self.file(in: directory)
                let data = try readData(file.fileURL)
                do {
                    let state = try decode(in: directory, data: data)
                    if let error = state.loadError {
                        NSLog("[Graftty] failed to read worktree history; saving disabled until reload: %@", String(describing: error))
                    } else {
                        loaded = true
                    }
                    return state
                } catch is DecodingError {
                    var fresh = AppState()
                    do {
                        try WorktreeHistoryStore(in: directory).backUpCorruptManifest(file, now: now())
                    } catch {
                        fresh.pendingCorruptBackup = PendingCorruptBackup(source: file.fileURL)
                        NSLog("[Graftty] failed to back up corrupt state: %@", String(describing: error))
                    }
                    return fresh
                }
            }
            if loaded { didLoad?(state) }
            return state
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return AppState()
        } catch {
            var fresh = AppState()
            fresh.loadError = error
            NSLog("[Graftty] failed to read state; saving disabled until reload: %@", String(describing: error))
            return fresh
        }
    }

    public static var defaultDirectory: URL {
        // The configured root may be a user-selected alias. Its managed
        // subdirectories still receive no-follow checks before mode changes.
        configuredDirectory.resolvingSymlinksInPath()
    }

    private static var configuredDirectory: URL {
        #if os(Linux)
        let environment = ProcessInfo.processInfo.environment
        if let override = environment["GRAFTTY_STATE_DIR"], override.hasPrefix("/") {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        if let data = environment["XDG_DATA_HOME"], data.hasPrefix("/") {
            return URL(fileURLWithPath: data, isDirectory: true).appendingPathComponent("graftty", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/graftty", isDirectory: true)
        #else
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Graftty")
        #endif
    }

    /// Snapshot of every `.running` worktree's split tree, keyed by path.
    public func runningSplitTreesByPath() -> [String: SplitTree] {
        var result: [String: SplitTree] = [:]
        for ri in repos.indices {
            for wi in repos[ri].worktrees.indices where repos[ri].worktrees[wi].state == .running {
                result[repos[ri].worktrees[wi].path] = repos[ri].worktrees[wi].splitTree
            }
        }
        return result
    }

    /// Reverse lookup from a leaf to its hosting worktree's `(repo, worktree)`
    /// indices. Returns nil when no worktree owns the pane (mid-reassignment).
    public func indicesOfWorktreeContaining(terminalID: PaneSlotID) -> (repo: Int, worktree: Int)? {
        for ri in repos.indices {
            for wi in repos[ri].worktrees.indices
                where repos[ri].worktrees[wi].splitTree.containsLeaf(terminalID) {
                return (ri, wi)
            }
        }
        return nil
    }

    /// Longest-prefix match of `path` against every worktree across every
    /// repo. Returns the matching `(repo, worktree)` indices or nil when
    /// no worktree path is a prefix of `path`. Used by both the menu's
    /// auto-detect entry (which needs the matched worktree's *name* to
    /// label the action) and the move primitive that performs the
    /// reassignment. Trailing-slash normalization on both sides prevents
    /// `/r/feat` from falsely matching `/r/feature`.
    public func worktreeIndicesMatching(path: String) -> (repo: Int, worktree: Int)? {
        var bestRepoIdx: Int?
        var bestWorktreeIdx: Int?
        var bestLen = 0
        let normalized = Self.withTrailingSlash(path)
        for ri in repos.indices {
            for wi in repos[ri].worktrees.indices {
                let candidate = Self.withTrailingSlash(repos[ri].worktrees[wi].path)
                if normalized.hasPrefix(candidate), candidate.count > bestLen {
                    bestLen = candidate.count
                    bestRepoIdx = ri
                    bestWorktreeIdx = wi
                }
            }
        }
        guard let bestRepoIdx, let bestWorktreeIdx else { return nil }
        return (bestRepoIdx, bestWorktreeIdx)
    }

    private static func withTrailingSlash(_ path: String) -> String {
        path.hasSuffix("/") ? path : path + "/"
    }
}
