import Foundation
import Observation
#if canImport(os)
import os
#endif

public struct BranchRef: Sendable, Equatable, Hashable {
    public let name: String
    public let lastCommitDate: Date

    public init(name: String, lastCommitDate: Date) {
        self.name = name
        self.lastCommitDate = lastCommitDate
    }
}

/// @spec PR-8.23
/// Per-repo remote-branch snapshot. `upstreams` is keyed by the
/// local branch name and resolves to the remote-side ref `git push`
/// would update — populated only for origin-tracked branches, so PR
/// lookup can ignore branches that don't map to a PR/MR head ref.
public struct RemoteBranchSnapshot: Sendable, Equatable {
    public let remoteBranches: [BranchRef]
    public let localBranches: [BranchRef]
    public let upstreams: [String: String]
    /// @spec LAYOUT-2.29
    /// Repository's default branch derived from origin/HEAD's symbolic-ref in
    /// the combined local-ref scan, with a main/master/develop ref fallback.
    /// `nil` when no default branch can be identified.
    public fileprivate(set) var defaultBranch: String?
    /// Tip commit SHA of each local branch, keyed by local branch name.
    /// @spec PR-1.3
    public let localTips: [String: String]
    public let remoteTips: [String: String]
    /// Membership index shared by branch lookups and scan callbacks.
    public let branches: Set<String>

    public init(
        remoteBranches: [BranchRef] = [],
        localBranches: [BranchRef] = [],
        upstreams: [String: String] = [:],
        defaultBranch: String? = nil,
        localTips: [String: String] = [:],
        remoteTips: [String: String] = [:]
    ) {
        self.remoteBranches = remoteBranches
        self.localBranches = localBranches
        self.upstreams = upstreams
        self.defaultBranch = defaultBranch
        self.localTips = localTips
        self.remoteTips = remoteTips
        self.branches = Set(remoteBranches.lazy.map(\.name))
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        // The name index is derived entirely from remoteBranches.
        lhs.remoteBranches == rhs.remoteBranches
            && lhs.localBranches == rhs.localBranches
            && lhs.upstreams == rhs.upstreams
            && lhs.defaultBranch == rhs.defaultBranch
            && lhs.localTips == rhs.localTips
            && lhs.remoteTips == rhs.remoteTips
    }

    /// Newly observed branches and branches whose object IDs changed during a ref scan.
    public func changedRemoteBranches(since previous: Self?) -> Set<String> {
        guard let previous else { return branches }
        return branches.filter { !previous.branches.contains($0) || remoteTips[$0] != previous.remoteTips[$0] }
    }
}

@MainActor
@Observable
public final class RemoteBranchStore {
    public private(set) var branchesByRepo: [String: RemoteBranchSnapshot] = [:]

    public typealias ListFunction = @Sendable (_ repoPath: String) async throws -> RemoteBranchSnapshot

    /// Called after every scan finishes, applied or discarded.
    @ObservationIgnored var onScanFinishedForTesting: (@MainActor () -> Void)?
    @ObservationIgnored public var onChange: (@MainActor (_ repoPath: String, _ old: Set<String>, _ new: Set<String>) -> Void)?
    /// Receives each applied ref transition once, whichever scan observed it first.
    @ObservationIgnored public var onSnapshotChange: (@MainActor (String, RemoteBranchSnapshot?, RemoteBranchSnapshot) -> Void)?
    struct ScannedSnapshot: Sendable {
        let scanID: UInt64
        let snapshot: RemoteBranchSnapshot
        let startedAt: ContinuousClock.Instant
    }

    @ObservationIgnored private let list: ListFunction
    @ObservationIgnored private let usesDefaultList: Bool
    @ObservationIgnored private let monotonicNow: @Sendable () -> ContinuousClock.Instant
    /// Per-repo scan slots, abandonment, and the polling cursor.
    @ObservationIgnored private let scheduler: RepoPollScheduler
    /// Latest completed scan per repo with its start instant (captured right
    /// before Git starts reading refs) for safe cross-store ref reuse.
    @ObservationIgnored private var scannedByRepo: [String: ScannedSnapshot] = [:]
    private struct ActiveListTask {
        let id: UUID
        let startedAt: ContinuousClock.Instant
        let deadline: ContinuousClock.Instant
        let task: Task<RemoteBranchSnapshot, Error>
    }

    @ObservationIgnored private var nextScanID: UInt64 = 0
    /// In-flight `for-each-ref` tasks that have ALREADY acquired a permit and
    /// are actively running Git. Sharing only permit-holding tasks lets
    /// `RemoteBranchStore` and `WorktreeStatsStore` coalesce concurrent scans
    /// without any permit-pool deadlock.
    @ObservationIgnored private var activeListTasks: [String: ActiveListTask] = [:]
    /// Monotonic per-repo generation bumped on `clear(repoPath:)` so a shared
    /// scan started before teardown cannot repopulate a cleared repository.
    @ObservationIgnored private var nextClearGeneration = 0
    @ObservationIgnored private var clearGenerationByRepo: [String: Int] = [:]
    /// Request metadata for queued/live refreshes so a concurrent shared ref
    /// scan that already satisfied a refresh request avoids a duplicate `git`.
    @ObservationIgnored private var refreshRequests: [String: [Int: (requestedAt: ContinuousClock.Instant, priorScanID: UInt64?)]] = [:]
    /// Repos with one trailing scan queued behind a live one, and the
    /// completions waiting on that trailing scan.
    @ObservationIgnored private var pendingRerun: Set<String> = []
    @ObservationIgnored private var pendingCompletions: [String: [@MainActor () -> Void]] = [:]
    @ObservationIgnored private var pendingRequestedAt: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var pendingPriorScanID: [String: UInt64?] = [:]
    /// Completions keyed by the generation of the scan they wait on.
    @ObservationIgnored private var completions: [String: [Int: [@MainActor () -> Void]]] = [:]
    @ObservationIgnored private var ticker: PollingTickerLike?
    @ObservationIgnored private var getRepos: @MainActor () -> [RepoEntry] = { [] }
    @ObservationIgnored private let logger = Logger(subsystem: "com.btucker.graftty", category: "RemoteBranchStore")
    private nonisolated static let parseLogger = Logger(subsystem: "com.btucker.graftty", category: "RemoteBranchStore")

    /// Tests can retain each complete operation until they explicitly run it.
    @ObservationIgnored
    var dispatchWork: (@escaping @MainActor @Sendable () async -> Void) -> Void = { work in
        Task { await work() }
    }

    public init(
        list: ListFunction? = nil,
        backgroundProcessLimiter: BackgroundProcessLimiter = BackgroundProcessLimiter(capacity: 4),
        now: @escaping () -> Date = Date.init,
        monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        self.list = list ?? RemoteBranchStore.defaultList
        self.usesDefaultList = (list == nil)
        self.monotonicNow = monotonicNow
        self.scheduler = RepoPollScheduler(limiter: backgroundProcessLimiter, now: now)
        scheduler.bind(owner: self)
    }

    /// True iff `branch` has an upstream tracked under origin, or a
    /// same-named remote ref already exists (pushed without tracking).
    public func hasRemote(repoPath: String, branch: String) -> Bool {
        guard Self.isEligibleLocalBranch(branch) else { return false }
        guard let info = branchesByRepo[repoPath] else { return false }
        if info.upstreams[branch] != nil { return true }
        return info.branches.contains(branch)
    }

    /// `branch.<local>.merge` resolved to its origin-side ref name,
    /// or nil if the branch has no origin upstream. Callers fall
    /// back to the local branch name for PR lookup when nil.
    public func upstreamRemoteBranch(repoPath: String, branch: String) -> String? {
        branchesByRepo[repoPath]?.upstreams[branch]
    }

    /// Resolves the main-checkout label's primary text for a repo:
    /// the live `origin/HEAD`-derived value (from the latest snapshot)
    /// if available, else the hint persisted at add-repo time. Returns
    /// `nil` only when neither source is known — callers (specifically
    /// `SidebarWorktreeLabel.text`) fall back to `"main"` at the boundary.
    public func resolvedDefaultBranch(forRepoAt repoPath: String, hint: String?) -> String? {
        branchesByRepo[repoPath]?.defaultBranch ?? hint
    }

    public func clear(repoPath: String) {
        nextClearGeneration += 1
        clearGenerationByRepo.removeValue(forKey: repoPath)
        scannedByRepo.removeValue(forKey: repoPath)
        activeListTasks.removeValue(forKey: repoPath)
        refreshRequests.removeValue(forKey: repoPath)
        pendingRequestedAt.removeValue(forKey: repoPath)
        pendingPriorScanID.removeValue(forKey: repoPath)
        branchesByRepo.removeValue(forKey: repoPath)
        pendingRerun.remove(repoPath)
        pendingCompletions.removeValue(forKey: repoPath)
        scheduler.invalidate(repoPath)
    }

    func currentClearGeneration(forRepo repoPath: String) -> Int {
        if let existing = clearGenerationByRepo[repoPath] {
            return existing
        }
        nextClearGeneration += 1
        clearGenerationByRepo[repoPath] = nextClearGeneration
        return nextClearGeneration
    }

    func isClearGenerationCurrent(_ generation: Int, forRepo repoPath: String) -> Bool {
        clearGenerationByRepo[repoPath] == generation
    }

    /// Returns a completed snapshot only when it began at or after
    /// `minStartedAt`, is younger than `maxAge`, and no trailing rerun is
    /// queued behind a newer ref change.
    func freshSnapshot(
        forRepo repoPath: String,
        minStartedAt: ContinuousClock.Instant?,
        maxAge: Duration
    ) -> RemoteBranchSnapshot? {
        guard let scanned = scannedByRepo[repoPath], !pendingRerun.contains(repoPath) else {
            return nil
        }
        if let minStartedAt, scanned.startedAt < minStartedAt {
            return nil
        }
        guard scanned.startedAt.duration(to: monotonicNow()) < maxAge else {
            return nil
        }
        return scanned.snapshot
    }

    /// Runs the store's ref-listing command directly under the caller's own
    /// permit and deadline, avoiding permit-pool deadlocks when sharing a scan
    /// with `WorktreeStatsStore`.
    func makeSharedListFunction(executor: CLIExecutor?, timeout: Duration) -> ListFunction {
        if let executor {
            return Self.makeDefaultList(executor: executor, timeout: timeout)
        }
        if usesDefaultList {
            return Self.makeDefaultList(timeout: timeout)
        }
        return list
    }

    /// Runs or joins an already permit-holding `for-each-ref` scan for
    /// `repoPath` when that active scan started at or after `minStartedAt` and
    /// is guaranteed to finish within the caller's `timeout` budget.
    ///
    /// If a joined scan had a shorter deadline than the caller and times out
    /// while the caller still has remaining budget, falls through to run a
    /// fresh scan with the caller's remaining budget so a tight caller cannot
    /// starve a full-budget refresh.
    func executeCoalescedList(
        repoPath: String,
        minStartedAt: ContinuousClock.Instant?,
        executor: CLIExecutor?,
        timeout: Duration
    ) async throws -> (snapshot: RemoteBranchSnapshot, startedAt: ContinuousClock.Instant) {
        let now = monotonicNow()
        let callerDeadline = now.advanced(by: timeout)
        // Allow up to 1s (capped at 25% of tight test timeouts) of deadline
        // skew so two concurrent 20s callers started milliseconds apart still
        // coalesce onto one `for-each-ref` without violating tight deadlines.
        let slack = min(timeout / 4, .seconds(1))
        if let active = activeListTasks[repoPath],
           active.deadline <= callerDeadline.advanced(by: slack),
           minStartedAt.map({ active.startedAt >= $0 }) ?? true {
            do {
                let snapshot = try await active.task.value
                return (snapshot, active.startedAt)
            } catch let err as CLIError where isTimeout(err) && active.deadline < callerDeadline {
                let remaining = monotonicNow().duration(to: callerDeadline)
                guard remaining > .zero else { throw err }
                // Fall through and run with the caller's remaining budget.
            }
        }
        let freshStart = monotonicNow()
        let remainingTimeout = freshStart.duration(to: callerDeadline)
        guard remainingTimeout > .zero else {
            let parts = timeout.components
            let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
            throw CLIError.timedOut(command: "git", seconds: seconds)
        }
        let id = UUID()
        let listFn = makeSharedListFunction(executor: executor, timeout: remainingTimeout)
        let task = Task<RemoteBranchSnapshot, Error> {
            try await listFn(repoPath)
        }
        activeListTasks[repoPath] = ActiveListTask(
            id: id,
            startedAt: freshStart,
            deadline: callerDeadline,
            task: task
        )
        defer {
            if activeListTasks[repoPath]?.id == id {
                activeListTasks.removeValue(forKey: repoPath)
            }
        }
        let snapshot = try await task.value
        return (snapshot, freshStart)
    }

    private func isTimeout(_ error: CLIError) -> Bool {
        if case .timedOut = error { return true }
        return false
    }

    /// Publishes a ref snapshot scanned by a cooperating store (e.g.
    /// `GitStatsRefBatch`) if the repository was not cleared since
    /// `expectedClearGeneration` and the scan is at least as fresh as any
    /// stored scan.
    func recordScannedSnapshot(
        _ snapshot: RemoteBranchSnapshot,
        startedAt: ContinuousClock.Instant,
        expectedClearGeneration: Int,
        for repoPath: String
    ) {
        guard clearGenerationByRepo[repoPath] == expectedClearGeneration else { return }
        if let existing = scannedByRepo[repoPath], startedAt < existing.startedAt {
            return
        }
        nextScanID += 1
        scannedByRepo[repoPath] = ScannedSnapshot(
            scanID: nextScanID,
            snapshot: snapshot,
            startedAt: startedAt
        )
        recordSnapshot(snapshot, for: repoPath)
    }

    func isInFlightForTesting(_ repoPath: String) -> Bool {
        scheduler.isInFlight(repoPath)
    }

    /// Simulates a scan that started at `date` and is still running.
    func seedInFlightSinceForTesting(_ date: Date, forRepo repoPath: String) {
        scheduler.seedInFlightForTesting(repoPath, since: date)
    }

    public func start(
        ticker: PollingTickerLike,
        getRepos: @escaping @MainActor () -> [RepoEntry]
    ) {
        stop()
        self.ticker = ticker
        self.getRepos = getRepos
        ticker.start { [weak self] in
            self?.pollTick()
        }
    }

    public func stop() {
        ticker?.stop()
        ticker = nil
        getRepos = { [] }
    }

    public func pulse() {
        ticker?.pulse()
    }

    private func pollTick() {
        let repos = getRepos().filter(\.isGitTracked)
        let batch = scheduler.nextBatch(from: repos, path: \.path)
        for repo in batch {
            refresh(repoPath: repo.path)
        }
    }

    public func refresh(
        repoPath: String,
        minStartedAt: ContinuousClock.Instant? = nil,
        completion: (@MainActor () -> Void)? = nil
    ) {
        if let minStartedAt,
           let existing = scannedByRepo[repoPath],
           !pendingRerun.contains(repoPath),
           existing.startedAt >= minStartedAt {
            completion?()
            return
        }
        let requestedAt = minStartedAt ?? monotonicNow()
        if scheduler.isLive(repoPath) {
            // Coalesce into one trailing scan so a ref change observed
            // during the live scan is not missed. A scan past the
            // abandonment threshold no longer coalesces: the code below
            // supersedes it and starts the queued rerun now (GIT-2.12).
            if pendingRerun.insert(repoPath).inserted {
                pendingPriorScanID[repoPath] = scannedByRepo[repoPath]?.scanID
            }
            pendingRequestedAt[repoPath] = pendingRequestedAt[repoPath].map { max($0, requestedAt) } ?? requestedAt
            if let completion {
                pendingCompletions[repoPath, default: []].append(completion)
            }
            return
        }

        // A slot still in flight here holds an abandoned scan whose result
        // will be discarded, so its waiters join the fresh scan instead of
        // running on that discarded result (or never, if it stays hung).
        var callbacks: [@MainActor () -> Void] = []
        if scheduler.isInFlight(repoPath) {
            refreshRequests.removeValue(forKey: repoPath)
            if let abandoned = completions.removeValue(forKey: repoPath) {
                callbacks = abandoned.sorted { $0.key < $1.key }.flatMap(\.value)
            }
        }
        pendingRerun.remove(repoPath)
        let effectiveRequestedAt = pendingRequestedAt.removeValue(forKey: repoPath).map { max($0, requestedAt) } ?? requestedAt
        let priorScanID = pendingPriorScanID.removeValue(forKey: repoPath) ?? scannedByRepo[repoPath]?.scanID
        callbacks += pendingCompletions.removeValue(forKey: repoPath) ?? []
        if let completion {
            callbacks.append(completion)
        }
        beginRefresh(repoPath: repoPath, callbacks: callbacks, requestedAt: effectiveRequestedAt, priorScanID: priorScanID)
    }

    private func beginRefresh(
        repoPath: String,
        callbacks: [@MainActor () -> Void],
        requestedAt: ContinuousClock.Instant,
        priorScanID: UInt64?
    ) {
        let refreshGeneration = scheduler.claim(repoPath)
        let clearGeneration = currentClearGeneration(forRepo: repoPath)
        refreshRequests[repoPath, default: [:]][refreshGeneration] = (requestedAt: requestedAt, priorScanID: priorScanID)
        if !callbacks.isEmpty {
            completions[repoPath, default: [:]][refreshGeneration] = callbacks
        }
        let scheduler = self.scheduler
        dispatchWork { [weak self] in
            do {
                let result = try await scheduler.run(repoPath, generation: refreshGeneration) { [weak self] () async throws -> (snapshot: RemoteBranchSnapshot, startedAt: ContinuousClock.Instant)? in
                    guard let self else { return nil }
                    let requestCheck: (satisfied: Bool, minStart: ContinuousClock.Instant?) = await MainActor.run {
                        let request = self.refreshRequests[repoPath]?[refreshGeneration]
                        let satisfied: Bool
                        if self.scheduler.isCurrent(repoPath, generation: refreshGeneration),
                           !self.pendingRerun.contains(repoPath),
                           let request,
                           let existing = self.scannedByRepo[repoPath],
                           existing.scanID != request.priorScanID,
                           existing.startedAt >= request.requestedAt {
                            satisfied = true
                        } else {
                            satisfied = false
                        }
                        return (satisfied, request?.requestedAt)
                    }
                    if requestCheck.satisfied { return nil }
                    return try await self.executeCoalescedList(
                        repoPath: repoPath,
                        minStartedAt: requestCheck.minStart,
                        executor: nil,
                        timeout: Self.scanTimeout()
                    )
                }
                if let scanned = result, let scanned {
                    self?.apply(
                        repoPath: repoPath,
                        snapshot: scanned.snapshot,
                        startedAt: scanned.startedAt,
                        clearGeneration: clearGeneration,
                        refreshGeneration: refreshGeneration
                    )
                } else {
                    self?.finish(
                        repoPath: repoPath,
                        refreshGeneration: refreshGeneration
                    )
                }
            } catch {
                self?.logger.info("remote branch scan failed for \(repoPath): \(String(describing: error))")
                self?.finish(repoPath: repoPath, refreshGeneration: refreshGeneration)
            }
        }
    }

    private func apply(
        repoPath: String,
        snapshot: RemoteBranchSnapshot,
        startedAt: ContinuousClock.Instant,
        clearGeneration: Int,
        refreshGeneration: Int
    ) {
        defer {
            finish(repoPath: repoPath, refreshGeneration: refreshGeneration)
        }
        guard scheduler.isCurrent(repoPath, generation: refreshGeneration) else { return }
        recordScannedSnapshot(
            snapshot,
            startedAt: startedAt,
            expectedClearGeneration: clearGeneration,
            for: repoPath
        )
    }

    /// A host that already scanned its refs can publish the same snapshot
    /// without launching a second Git process.
    func recordSnapshot(_ snapshot: RemoteBranchSnapshot, for repoPath: String) {
        let oldSnapshot = branchesByRepo[repoPath]
        guard oldSnapshot != snapshot else { return }
        branchesByRepo[repoPath] = snapshot
        let oldBranches = oldSnapshot?.branches ?? []
        if let onChange, oldBranches != snapshot.branches {
            onChange(repoPath, oldBranches, snapshot.branches)
        }
        onSnapshotChange?(repoPath, oldSnapshot, snapshot)
    }

    private func finish(repoPath: String, refreshGeneration: Int) {
        let ownedSlot = scheduler.release(repoPath, generation: refreshGeneration)

        refreshRequests[repoPath]?[refreshGeneration] = nil
        if refreshRequests[repoPath]?.isEmpty == true {
            refreshRequests.removeValue(forKey: repoPath)
        }

        let callbacks = completions[repoPath]?[refreshGeneration] ?? []
        completions[repoPath]?[refreshGeneration] = nil
        if completions[repoPath]?.isEmpty == true {
            completions.removeValue(forKey: repoPath)
        }

        var extraCallbacks: [@MainActor () -> Void] = []
        if ownedSlot, pendingRerun.remove(repoPath) != nil {
            let nextRequestedAt = pendingRequestedAt.removeValue(forKey: repoPath) ?? monotonicNow()
            let nextPriorScanID = pendingPriorScanID.removeValue(forKey: repoPath) ?? scannedByRepo[repoPath]?.scanID
            let nextCallbacks = pendingCompletions.removeValue(forKey: repoPath) ?? []
            if let existing = scannedByRepo[repoPath],
               existing.scanID != nextPriorScanID,
               existing.startedAt >= nextRequestedAt {
                extraCallbacks = nextCallbacks
            } else {
                beginRefresh(
                    repoPath: repoPath,
                    callbacks: nextCallbacks,
                    requestedAt: nextRequestedAt,
                    priorScanID: nextPriorScanID
                )
            }
        }

        for callback in callbacks + extraCallbacks {
            callback()
        }
        onScanFinishedForTesting?()
    }

    nonisolated static func isEligibleLocalBranch(_ branch: String) -> Bool {
        if branch.utf8.first == 0x2D { return false }
        if branch.hasPrefix("(") && branch.hasSuffix(")") { return false }
        return branch.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
    }

    /// Parses the single `for-each-ref` result used by `defaultList`.
    /// Commit dates are integer Unix seconds (`%(committerdate:unix)`).
    /// Full ref names make heads and origin refs unambiguous; the upstream
    /// and symbolic-ref columns provide the remaining snapshot metadata
    /// without launching separate Git probes.
    nonisolated static func parseCombinedRefs(_ output: String) -> RemoteBranchSnapshot {
        let localPrefix = "refs/heads/"
        let remotePrefix = "refs/remotes/origin/"
        var remoteBranches: [BranchRef] = []
        var localBranches: [BranchRef] = []
        var upstreams: [String: String] = [:]
        var localTips: [String: String] = [:]
        var remoteTips: [String: String] = [:]
        var defaultBranch: String?

        forEachRefRow(in: output) { parts in
            if let localName = branchName(parts[0], under: localPrefix) {
                guard isEligibleLocalBranch(localName) else { return }
                localBranches.append(BranchRef(
                    name: localName,
                    lastCommitDate: parseCommitDate(parts[1], refName: localName)
                ))
                if parts.count >= 5, !parts[4].isEmpty {
                    localTips[localName] = String(decoding: parts[4], as: UTF8.self)
                }

                if let remoteName = branchName(parts[2], under: remotePrefix),
                   !remoteName.isEmpty, remoteName != "HEAD" {
                    upstreams[localName] = remoteName
                }
                return
            }

            guard let remoteName = branchName(parts[0], under: remotePrefix), !remoteName.isEmpty else { return }
            if remoteName == "HEAD" {
                if let name = branchName(parts[3], under: remotePrefix), !name.isEmpty, name != "HEAD" {
                    defaultBranch = name
                }
                return
            }
            if parts.count >= 5, !parts[4].isEmpty {
                remoteTips[remoteName] = String(decoding: parts[4], as: UTF8.self)
            }
            remoteBranches.append(BranchRef(
                name: remoteName,
                lastCommitDate: parseCommitDate(parts[1], refName: remoteName)
            ))
        }

        var snapshot = RemoteBranchSnapshot(
            remoteBranches: remoteBranches,
            localBranches: localBranches,
            upstreams: upstreams,
            defaultBranch: defaultBranch,
            localTips: localTips,
            remoteTips: remoteTips
        )
        if defaultBranch == nil {
            snapshot.defaultBranch = ["main", "master", "develop"].first(where: snapshot.branches.contains)
        }
        return snapshot
    }

    private typealias RefField = Slice<UnsafeBufferPointer<UInt8>>

    nonisolated private static func branchName(_ field: RefField, under prefix: String) -> String? {
        guard field.starts(with: prefix.utf8) else { return nil }
        let name = field.dropFirst(prefix.utf8.count)
        guard name.first != 0x2D else { return nil } // '-'
        // A leading combining mark can join the prefix's slash. Preserve
        // String.hasPrefix's character boundary for non-ASCII initials.
        if let first = name.first, first >= 0x80, !String(decoding: field, as: UTF8.self).hasPrefix(prefix) {
            return nil
        }
        return String(decoding: name, as: UTF8.self)
    }

    nonisolated private static func forEachRefRow(in output: String, _ visit: ([RefField]) -> Void) {
        var output = output
        output.withUTF8 { bytes in
            var fields: [RefField] = []
            fields.reserveCapacity(5)
            var start = 0
            var index = 0
            while index <= bytes.count {
                // A synthetic LF flushes an unterminated final row.
                let byte = index == bytes.count ? 0x0A : bytes[index]
                let length: Int
                switch byte {
                case 0x09, 0x0A...0x0D: length = 1 // TAB, LF, VT, FF, CR
                // Also match Character.isNewline's NEL, line and paragraph separators.
                case 0xC2 where bytes[index + 1] == 0x85: length = 2
                case 0xE2 where bytes[index + 1] == 0x80 && (0xA8...0xA9).contains(bytes[index + 2]): length = 3
                default:
                    index += 1
                    continue
                }
                if fields.count < 5 { fields.append(bytes[start..<index]) }
                if byte != 0x09 {
                    if fields.count >= 4 { visit(fields) }
                    fields.removeAll(keepingCapacity: true)
                }
                index += length
                start = index
            }
        }
    }

    nonisolated private static func parseCommitDate(
        _ field: RefField,
        refName: String
    ) -> Date {
        let dateString = String(decoding: field, as: UTF8.self)
        if let seconds = Int64(dateString) {
            return Date(timeIntervalSince1970: TimeInterval(seconds))
        }
        Self.parseLogger.info("RemoteBranchStore: failed to parse committerdate '\(dateString, privacy: .public)' for ref '\(refName, privacy: .public)'")
        return .distantPast
    }

    public nonisolated static let defaultList: ListFunction = makeDefaultList()

    nonisolated static func scanTimeout() -> Duration {
        .seconds(20)
    }

    /// Builds the recurring local-ref scan with one shared deadline and an
    /// executor seam for race-free timeout propagation tests.
    nonisolated static func makeDefaultList(
        executor: CLIExecutor? = nil,
        timeout: Duration = scanTimeout()
    ) -> ListFunction {
        { repoPath in
            let deadline = GitCommandDeadline(timeout: timeout)
            let output = try await GitRunner.run(
                args: [
                    "for-each-ref",
                    "--format=%(refname)\t%(committerdate:unix)\t%(upstream)\t%(symref)\t%(objectname)",
                    "refs/heads/",
                    "refs/remotes/origin",
                ],
                at: repoPath,
                timeout: try deadline.remaining(),
                using: executor
            )
            return parseCombinedRefs(output)
        }
    }

}
