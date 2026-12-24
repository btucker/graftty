import Foundation
import Observation

/// Session-scoped, @MainActor-observed store of per-worktree divergence stats.
///
/// Not persisted. Git work is kicked on a child `Task` inherited from the
/// MainActor; the async CLI calls yield rather than block. Publishing back
/// to `stats` happens on the MainActor. Concurrent refresh requests for the
/// same worktree path are coalesced into one trailing refresh
/// (DIVERGE-4.4).
@MainActor
@Observable
public final class WorktreeStatsStore {

    /// Keyed by worktree path. Absent key means "not computed yet or cleared".
    public private(set) var stats: [String: WorktreeStats] = [:]

    /// Cached origin default branch outcome per repo path.
    /// Explicitly distinguishes an unknown value (missing key) from a known
    /// absence (`.absent`) so repos without an origin default branch do not
    /// repeat `GitOriginDefaultBranch` probes on every poll or fetch.
    /// Stored with a zero-subprocess metadata fingerprint so adding an origin
    /// or changing its default branch automatically invalidates prior entries.
    enum CachedDefaultBranch: Equatable, Sendable {
        case resolved(String)
        case absent

        var branchName: String? {
            if case .resolved(let name) = self { return name }
            return nil
        }

        var resolution: GitOriginDefaultBranch.Resolution {
            switch self {
            case .resolved(let name): return .resolved(name)
            case .absent: return .absent
            }
        }
    }

    private struct CachedDefaultBranchEntry: Equatable {
        let value: CachedDefaultBranch
        let fingerprint: OriginMetadataInspector.DefaultBranchFingerprint?
    }

    private struct InFlightDefaultBranchResolution {
        let generation: Int
        let fingerprint: OriginMetadataInspector.DefaultBranchFingerprint?
        let startedAt: Date
        let task: Task<GitOriginDefaultBranch.Resolution, Never>
    }

    private struct FetchOriginState {
        let fingerprint: OriginMetadataInspector.OriginRefStateFingerprint
        let completedAt: ContinuousClock.Instant
        var refreshedTargets: [String: String]
    }

    public enum OriginRefChangeDisposition: Equatable, Sendable {
        case foldedIntoActiveFetch
        case reusedFetch(completedAt: ContinuousClock.Instant)
        case refreshed
    }

    private final class WeakBox {
        weak var store: WorktreeStatsStore?
    }

    @ObservationIgnored
    private var defaultBranchByRepo: [String: CachedDefaultBranchEntry] = [:]

    /// Store-wide monotonic generation counter paired with per-active-repo
    /// generation tokens so `clearRepo` can remove keys cleanly without
    /// risking generation reuse or unbounded map growth.
    @ObservationIgnored
    private var nextDefaultBranchGeneration = 0

    @ObservationIgnored
    private var repoDefaultBranchGeneration: [String: Int] = [:]

    @ObservationIgnored
    private var inFlightDefaultBranchResolution: [String: InFlightDefaultBranchResolution] = [:]

    /// On-disk origin-ref state observed right after a successful `performRepoFetch`,
    /// along with the `(worktreePath: branch)` targets that fetch refreshed.
    /// Delayed watcher notifications (macOS FSEvents or Linux metadata polling)
    /// that observe the exact same on-disk state reuse that refresh instead of
    /// launching a duplicate pass.
    @ObservationIgnored
    private var lastFetchOriginState: [String: FetchOriginState] = [:]

    /// Fetch generation actively executing `fetch(repoPath)`. When FSEvents
    /// (`kFSEventStreamCreateFlagNoDefer`) or Linux polling delivers an
    /// origin-ref notification while `git fetch` is still exiting, we fold
    /// those targets into the fetch's single post-fetch pass rather than
    /// launching a parallel duplicate pass.
    @ObservationIgnored
    private var activeFetchGeneration: [String: Int] = [:]

    /// Targets observed by `handleOriginRefChange` while `fetch(repoPath)` was
    /// running, flushed if the fetch fails or is superseded so external ref
    /// updates are never dropped.
    @ObservationIgnored
    private var deferredOriginRefTargets: [String: [String: String]] = [:]

    /// Active off-main origin-ref fingerprint scans. Records any `clearRepo` or
    /// `clear(worktreePath:)` calls that arrive during the suspension so a
    /// resuming scan cannot resurrect cleared state (`DIVERGE-4.5` / `GIT-3.6`).
    @ObservationIgnored
    private var inFlightOriginRefScans: [UUID: (repoPath: String, clearedRepo: Bool, clearedWorktrees: Set<String>)] = [:]

    @ObservationIgnored
    private let now: () -> Date

    @ObservationIgnored
    private let monotonicNow: @Sendable () -> ContinuousClock.Instant

    /// Per-worktree compute slots. A hung prior Task (e.g., a `git`
    /// subprocess blocked on a ref-transaction lock during a concurrent
    /// `git push`) is treated as abandoned after the scheduler's
    /// abandonment threshold, at which point a new refresh is allowed
    /// through (DIVERGE-4.4). Every dispatch and every `clear` bumps the
    /// path's generation so a superseded Task's late `apply` is dropped
    /// rather than repopulating `stats` with data that no longer reflects
    /// either the user's intent or the current git state (DIVERGE-4.5).
    /// The scheduler's batch size also caps how many worktrees a polling
    /// tick recomputes.
    @ObservationIgnored
    private let statsScheduler: RepoPollScheduler

    /// Latest request received while a per-path computation is still in
    /// flight. Event-driven HEAD/origin refreshes can arrive behind a
    /// polling computation that captured older refs; retaining one
    /// trailing request prevents that authoritative final signal from
    /// being dropped. Newer requests replace older ones.
    @ObservationIgnored
    private var pendingRefresh: [String: RefreshRequest] = [:]

    /// Fetch completion and origin-ref notifications both enqueue a burst in
    /// one main-actor turn. Close each batch to new requests when work starts
    /// so a later event can still supersede a hung generation.
    @ObservationIgnored
    private var queuedByRepo: [String: RefreshBatch] = [:]

    private final class RefreshBatch {
        var jobs: [(path: String, generation: Int)] = []
        var next = 0
    }

    private struct RefreshRequest {
        let repoPath: String
        let branch: String
    }

    /// Per-repo `git fetch` slots, with the `repoFetchCadence` backoff.
    /// Although `git fetch` has a 20-second subprocess deadline, task
    /// scheduling or termination delivery can still be delayed across
    /// sleep/wake and keep `performRepoFetch` from reaching its
    /// slot-releasing `defer`. A bare in-flight `Set` would then latch the
    /// repo's path forever: every poll short-circuits at the in-flight
    /// check, Gate B is skipped, and the divergence gutter freezes until
    /// relaunch. The scheduler's abandonment threshold lets
    /// `repoFetchDisposition` treat such a slot as abandoned and dispatch a
    /// fresh fetch (DIVERGE-4.11 — the async-hang sibling of the
    /// synchronous latch closed by DIVERGE-4.10). Its round-robin cursor
    /// is separate from `statsScheduler`'s so a due tick cannot enqueue the
    /// whole workspace ahead of remote-ref, PR, or event-driven stats work.
    @ObservationIgnored
    private let fetchScheduler: RepoPollScheduler

    /// Paths awaiting a successful fetch. A clear removes its path and a
    /// checkout updates its branch even while the fetch is waiting for Git.
    @ObservationIgnored
    private var fetchTargets: [String: [String: String]] = [:]

    @ObservationIgnored
    private var ticker: PollingTickerLike?

    @ObservationIgnored
    private var getRepos: @MainActor () -> [RepoEntry] = { [] }

    @ObservationIgnored
    private var recordAutoTrackingAttempt: @MainActor (String, GitAutoTracking.Target) -> Void = { _, _ in }

    @ObservationIgnored
    private var onAutoTrackingHandoff: @MainActor (GitAutoTracking.Handoff) -> Void = { _ in }

    private struct PollCandidate {
        let worktreePath: String
        let repoPath: String
        let branch: String
    }

    private enum RepoFetchDisposition {
        case inFlight
        case due
        case notDue
    }

    /// Explicit refreshes and successful fetches discard the repo snapshot.
    /// Expiry also picks up external ref changes when a watcher misses one.
    @ObservationIgnored
    private let repoRefs = NSCache<NSString, GitStatsRefBatch>()
    @ObservationIgnored
    private let committedStats: GitCommitStatsCache

    @ObservationIgnored
    private let compute: ComputeFunction?

    @ObservationIgnored
    private let computeLocalDefault: LocalComputeFunction?

    @ObservationIgnored
    private let executor: CLIExecutor?

    @ObservationIgnored
    private let remoteBranchStore: RemoteBranchStore?

    /// Lower bound on `RemoteBranchStore` scan start instants eligible for
    /// reuse by `GitStatsRefBatch` and `GitAutoTracking`. Bumped whenever a
    /// fetch, explicit refresh, or external origin-ref change invalidates refs.
    @ObservationIgnored
    private var minRefFreshness: [String: ContinuousClock.Instant] = [:]

    /// Set when `GitAutoTracking` attempts a pull/merge so any immediate
    /// post-pull re-read bypasses cached `RemoteBranchStore` tips even under
    /// a fixed monotonic clock.
    @ObservationIgnored
    private var forceDirectAutoTrackingTipRead: Set<String> = []

    /// Safety-net polling fallback cadence for `GitAutoTracking`. Event-driven
    /// triggers (`performRepoFetch`, `flushOriginRefChange`, HEAD changes, and
    /// user toggles) still run immediately without waiting for this interval.
    private static let autoTrackingPollCadence: TimeInterval = 30

    @ObservationIgnored
    private var lastAutoTrackingPollAt: [String: Date] = [:]

    @ObservationIgnored
    private var inFlightAutoTrackingTasks: [String: [UUID: Task<Void, Never>]] = [:]

    @ObservationIgnored
    public let autoTracking: GitAutoTracking

    @ObservationIgnored
    private var autoTrackingCursor = RoundRobinBatchCursor()

    /// Signature of the compute injection point. Sendable so the
    /// detached-from-MainActor Task can invoke it safely. `branch` is
    /// the worktree's current branch name from `WorktreeEntry.branch`
    /// (empty when detached HEAD / unknown) — required so the base ref
    /// can prefer `origin/<branch>` for per-worktree origin tracking.
    public typealias ComputeFunction = @Sendable (
        _ worktreePath: String,
        _ repoPath: String,
        _ branch: String,
        _ cachedDefault: String?
    ) async -> ComputeResult

    public typealias LocalComputeFunction = @Sendable (
        _ worktreePath: String, _ repoPath: String, _ branch: String,
        _ cachedDefault: String?, _ defaultBranchHint: String?
    ) async -> ComputeResult

    /// Result of a background compute attempt. `defaultBranchResolution`
    /// distinguishes a resolved default branch, a confirmed absence (cached),
    /// and a transient Git error (retryable, never cached as absence).
    /// `stats` carries its own `upstreamRefs` so the UI tooltip shows the
    /// actual ref measured against (`WorktreeStats.upstreamRefs.displayLabel`).
    /// `stats == nil` with `.resolved` or `.failed` is a transient failure
    /// (`DIVERGE-4.9`); `.absent` with `stats == nil` means the repo has no
    /// authoritative resolved default. Local-only hint stats may still be
    /// returned without caching that hint as the origin default.
    public struct ComputeResult: Sendable {
        public let stats: WorktreeStats?
        public let defaultBranchResolution: GitOriginDefaultBranch.Resolution

        public var defaultBranch: String? {
            if case .resolved(let name) = defaultBranchResolution {
                return name
            }
            return nil
        }

        public init(defaultBranch: String?, stats: WorktreeStats?) {
            self.stats = stats
            self.defaultBranchResolution = defaultBranch.map(GitOriginDefaultBranch.Resolution.resolved) ?? .absent
        }

        public init(
            defaultBranchResolution: GitOriginDefaultBranch.Resolution,
            stats: WorktreeStats?
        ) {
            self.defaultBranchResolution = defaultBranchResolution
            self.stats = stats
        }
    }

    /// Runs `git fetch` for the repo. Throwing means the fetch failed —
    /// caller increments the repo's fetch failure streak and applies
    /// exponential backoff. Injected so tests can drive the failure path
    /// deterministically per instance.
    @ObservationIgnored
    private let fetch: FetchFunction

    /// Signature of the fetch injection point.
    public typealias FetchFunction = @Sendable (
        _ repoPath: String
    ) async throws -> Void

    /// Tests can retain each complete operation until they explicitly run it.
    @ObservationIgnored
    var dispatchWork: (@escaping @MainActor @Sendable () async -> Void) -> Void = { work in
        Task { await work() }
    }

    public init(
        compute: ComputeFunction? = nil,
        fetch: @escaping FetchFunction = WorktreeStatsStore.defaultFetch,
        backgroundProcessLimiter: BackgroundProcessLimiter = BackgroundProcessLimiter(capacity: 4),
        autoTracking: GitAutoTracking? = nil,
        computeLocalDefault: LocalComputeFunction? = nil,
        now: @escaping () -> Date = Date.init,
        executor: CLIExecutor? = nil,
        remoteBranchStore: RemoteBranchStore? = nil,
        monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        repoRefs.countLimit = 128
        self.compute = compute
        self.fetch = fetch
        self.executor = executor
        self.remoteBranchStore = remoteBranchStore
        self.now = now
        self.monotonicNow = monotonicNow
        self.committedStats = GitCommitStatsCache(monotonicNow: monotonicNow)
        // The shared limiter bounds how many five-subprocess divergence
        // pipelines run at once. Together with the schedulers' batch size,
        // a large workspace no longer turns a safety-net tick or event burst
        // into an unbounded group of `git` children competing with terminal
        // input.
        self.statsScheduler = RepoPollScheduler(limiter: backgroundProcessLimiter, now: now)
        self.fetchScheduler = RepoPollScheduler(
            limiter: backgroundProcessLimiter,
            cadence: Self.repoFetchCadence(failureStreak:),
            now: now
        )
        let weakBox = WeakBox()
        if let autoTracking {
            self.autoTracking = autoTracking
        } else {
            self.autoTracking = GitAutoTracking(
                readSnapshot: { repo in
                    guard let store = weakBox.store else {
                        return await GitAutoTracking.readSnapshot(repo, using: executor)
                    }
                    return await store.readAutoTrackingSnapshot(for: repo)
                },
                perform: { operation in
                    try await GitAutoTracking.perform(operation, using: executor)
                },
                backgroundProcessLimiter: backgroundProcessLimiter
            )
        }
        self.computeLocalDefault = computeLocalDefault
        weakBox.store = self
        statsScheduler.bind(owner: self)
        fetchScheduler.bind(owner: self)
    }

    func generationForTesting(_ worktreePath: String) -> Int {
        statsScheduler.generation(worktreePath)
    }

    /// Test-only accessor for the per-repo fetch failure streak used by
    /// `ExponentialBackoff.scale`. Exposed internal so tests can observe
    /// that a non-zero `git fetch` exit correctly increments the streak
    /// rather than being silently treated as success.
    func repoFailureStreakForTesting(_ repoPath: String) -> Int {
        fetchScheduler.failureStreak(repoPath)
    }

    /// Drives `performRepoFetch` from tests without going through the
    /// private `pollTick`. `internal` visibility avoids making the real
    /// method public; tests use `@testable import`. `fetchGeneration`
    /// defaults to the repo slot's current owner.
    func performRepoFetchForTesting(
        repoPath: String,
        worktrees: [(path: String, branch: String)] = [],
        fetchGeneration: Int? = nil
    ) async {
        let generation = fetchGeneration ?? fetchScheduler.claim(repoPath)
        if fetchScheduler.isCurrent(repoPath, generation: generation) {
            fetchTargets[repoPath] = Dictionary(worktrees.map { ($0.path, $0.branch) }, uniquingKeysWith: { _, last in last })
        }
        await performRepoFetch(repoPath: repoPath, fetchGeneration: generation)
    }

    /// Seed the repo's cached default-branch so
    /// `performRepoFetchForTesting` reaches the fetch call instead of
    /// short-circuiting at the resolve-default-branch step.
    func seedDefaultBranchForTesting(_ branch: String, forRepo repoPath: String) {
        _ = currentDefaultBranchGeneration(forRepo: repoPath)
        defaultBranchByRepo[repoPath] = CachedDefaultBranchEntry(
            value: .resolved(branch),
            fingerprint: OriginMetadataInspector.DefaultBranchFingerprint.capture(repoPath: repoPath)
        )
    }

    /// Inspects the raw cached default-branch state for tests without
    /// triggering re-resolution.
    func cachedDefaultBranchForTesting(_ repoPath: String) -> CachedDefaultBranch? {
        cachedDefaultBranch(forRepo: repoPath).value
    }

    func isInFlightForTesting(_ worktreePath: String) -> Bool {
        statsScheduler.isInFlight(worktreePath)
    }

    /// Seed the per-repo in-flight `git fetch` marker so tests can
    /// simulate a prior fetch Task that hung past the abandonment
    /// threshold — i.e., considered abandoned. A subsequent `pollTick`
    /// must then dispatch a fresh fetch rather than latching forever on
    /// the stuck slot. DIVERGE-4.11. Returns the slot's owning generation.
    @discardableResult
    func seedInFlightRepoForTesting(_ date: Date, forRepo repoPath: String) -> Int {
        fetchScheduler.seedInFlightForTesting(repoPath, since: date)
        return fetchScheduler.generation(repoPath)
    }

    func isInFlightRepoForTesting(_ repoPath: String) -> Bool {
        fetchScheduler.isInFlight(repoPath)
    }

    /// Seed the in-flight timestamp so tests can simulate a prior
    /// refresh Task that's been pending longer than the abandonment
    /// threshold — i.e., considered abandoned. A subsequent `refresh`
    /// call must then dispatch a fresh Task rather than silently
    /// deferring to the stuck one.
    func seedInFlightSinceForTesting(_ date: Date, forWorktree worktreePath: String) {
        statsScheduler.seedInFlightForTesting(worktreePath, since: date)
    }

    /// Drives `pollTick` from tests so the per-tick refresh behavior
    /// can be exercised end-to-end. `pollTick` remains private so
    /// production callers go through `start(ticker:)`, but a
    /// controllable entry point is required to test that the per-repo
    /// fetch cooldown does not gate the per-worktree stats recompute.
    func pollTickForTesting(repos: [RepoEntry]) async {
        await pollTick(repos: repos)
    }

    /// Seed the per-repo fetch timestamp so `pollTick`'s fetch gate
    /// treats the repo as "already fetched recently" and falls through
    /// to the per-worktree refresh branch.
    func seedLastRepoFetchForTesting(_ date: Date, forRepo repoPath: String) {
        fetchScheduler.seedLastCompletionForTesting(repoPath, at: date)
    }

    func waitForAutoTrackingForTesting(repoPath: String) async {
        while let tasks = inFlightAutoTrackingTasks[repoPath]?.values, !tasks.isEmpty {
            for task in Array(tasks) {
                await task.value
            }
        }
    }

    public func refresh(worktreePath: String, repoPath: String, branch: String) {
        invalidateRepoRefs(forRepo: repoPath)
        enqueueRefresh(worktreePath: worktreePath, repoPath: repoPath, branch: branch)
    }

    private func invalidateRepoRefs(forRepo repoPath: String) {
        minRefFreshness[repoPath] = monotonicNow()
        repoRefs.removeObject(forKey: repoPath as NSString)
    }

    /// Invalidates any cached origin default branch (resolved or absent) for
    /// `repoPath` so the next refresh or fetch re-probes Git.
    func invalidateDefaultBranch(forRepo repoPath: String) {
        bumpDefaultBranchGeneration(forRepo: repoPath)
        defaultBranchByRepo.removeValue(forKey: repoPath)
        inFlightDefaultBranchResolution.removeValue(forKey: repoPath)?.task.cancel()
        invalidateRepoRefs(forRepo: repoPath)
    }

    /// Drops repository-scoped caches (default-branch resolution, fetch-origin
    /// deduplication state, in-flight fetch slot, and shared ref batch) when a
    /// repository is removed or relocated.
    public func clearRepo(repoPath: String) {
        nextDefaultBranchGeneration += 1
        repoDefaultBranchGeneration.removeValue(forKey: repoPath)
        defaultBranchByRepo.removeValue(forKey: repoPath)
        inFlightDefaultBranchResolution.removeValue(forKey: repoPath)?.task.cancel()
        fetchScheduler.invalidate(repoPath)
        activeFetchGeneration.removeValue(forKey: repoPath)
        deferredOriginRefTargets.removeValue(forKey: repoPath)
        for id in inFlightOriginRefScans.keys where inFlightOriginRefScans[id]?.repoPath == repoPath {
            inFlightOriginRefScans[id]?.clearedRepo = true
        }
        lastFetchOriginState.removeValue(forKey: repoPath)
        fetchTargets.removeValue(forKey: repoPath)
        queuedByRepo.removeValue(forKey: repoPath)
        minRefFreshness.removeValue(forKey: repoPath)
        forceDirectAutoTrackingTipRead.remove(repoPath)
        lastAutoTrackingPollAt.removeValue(forKey: repoPath)
        repoRefs.removeObject(forKey: repoPath as NSString)
    }

    /// Handles a watcher notification that remote-tracking refs under `origin`
    /// changed (macOS FSEvents or Linux metadata poll).
    ///
    /// If `performRepoFetch` is actively running `git fetch`, targets are folded
    /// into that fetch's single post-fetch pass (and flushed if the fetch fails).
    /// If the on-disk origin-ref state still matches the snapshot captured right
    /// after a completed `performRepoFetch`, worktrees already refreshed by that
    /// fetch are skipped so the delayed watcher signal does not launch a second
    /// pass. Any subsequent ref change (including one that lands while Git is
    /// still running) alters the snapshot and schedules a full refresh (or
    /// trailing refresh for in-flight worktrees).
    @discardableResult
    public func handleOriginRefChange(
        repoPath: String,
        worktrees: [(path: String, branch: String)]
    ) async -> OriginRefChangeDisposition {
        if hasLiveActiveFetch(forRepo: repoPath) {
            foldOriginRefIntoActiveFetch(repoPath: repoPath, worktrees: worktrees)
            return .foldedIntoActiveFetch
        }

        let scanID = UUID()
        inFlightOriginRefScans[scanID] = (repoPath: repoPath, clearedRepo: false, clearedWorktrees: [])
        defer { inFlightOriginRefScans.removeValue(forKey: scanID) }

        let currentOriginState = await OriginMetadataInspector.OriginRefStateFingerprint.captureOffMain(repoPath: repoPath)
        guard let scanState = inFlightOriginRefScans[scanID], !scanState.clearedRepo else { return .refreshed }
        let liveWorktrees = worktrees.filter { !scanState.clearedWorktrees.contains($0.path) }

        if hasLiveActiveFetch(forRepo: repoPath) {
            foldOriginRefIntoActiveFetch(repoPath: repoPath, worktrees: liveWorktrees)
            return .foldedIntoActiveFetch
        }

        if let currentOriginState,
           let lastFetch = lastFetchOriginState[repoPath],
           lastFetch.fingerprint == currentOriginState {
            let uncovered = liveWorktrees.filter { lastFetch.refreshedTargets[$0.path] != $0.branch }
            if !uncovered.isEmpty {
                for target in uncovered {
                    lastFetchOriginState[repoPath]?.refreshedTargets[target.path] = target.branch
                    enqueueRefresh(worktreePath: target.path, repoPath: repoPath, branch: target.branch)
                }
            }
            return .reusedFetch(completedAt: lastFetch.completedAt)
        }

        flushOriginRefChange(repoPath: repoPath, worktrees: liveWorktrees)
        return .refreshed
    }

    private func hasLiveActiveFetch(forRepo repoPath: String) -> Bool {
        guard let activeGen = activeFetchGeneration[repoPath] else { return false }
        return fetchScheduler.isCurrent(repoPath, generation: activeGen) && fetchScheduler.isLive(repoPath)
    }

    private func foldOriginRefIntoActiveFetch(
        repoPath: String,
        worktrees: [(path: String, branch: String)]
    ) {
        var targets = fetchTargets[repoPath] ?? [:]
        var deferred = deferredOriginRefTargets[repoPath] ?? [:]
        for wt in worktrees {
            targets[wt.path] = wt.branch
            deferred[wt.path] = wt.branch
        }
        fetchTargets[repoPath] = targets
        deferredOriginRefTargets[repoPath] = deferred
    }

    private func flushOriginRefChange(
        repoPath: String,
        worktrees: [(path: String, branch: String)]
    ) {
        lastFetchOriginState.removeValue(forKey: repoPath)
        if GitdirResolver.resolveCommonGitDirectory(repoPath: repoPath) == nil {
            // In-memory / non-existent repo path (e.g. unit-test stubs) has no
            // on-disk metadata to fingerprint; invalidate explicitly so origin
            // ref events still re-probe default-branch state without spuriously
            // wiping caches for large real repositories.
            invalidateDefaultBranch(forRepo: repoPath)
        }
        invalidateRepoRefs(forRepo: repoPath)
        refreshAutoTracking(repoPath: repoPath)
        for wt in worktrees {
            enqueueRefresh(worktreePath: wt.path, repoPath: repoPath, branch: wt.branch)
        }
    }

    private func enqueueRefresh(worktreePath: String, repoPath: String, branch: String) {
        // Defer to an in-flight refresh only while its Task is plausibly
        // still running. A normal compute completes in milliseconds, so
        // anything older than the abandonment threshold is assumed
        // abandoned (the common path is a `git` subprocess blocked on a
        // ref-transaction lock during a concurrent `git push`, which
        // doesn't respond to Task cancellation). Beyond the threshold
        // we fall through and dispatch a new Task; claiming a new
        // generation ensures the stuck Task's late `apply` is dropped if
        // it ever returns.
        if fetchTargets[repoPath]?[worktreePath] != nil {
            fetchTargets[repoPath]?[worktreePath] = branch
        }
        pendingRefresh[worktreePath] = RefreshRequest(repoPath: repoPath, branch: branch)
        guard !statsScheduler.isLive(worktreePath) else { return }
        let batch = queuedByRepo[repoPath] ?? RefreshBatch()
        queuedByRepo[repoPath] = batch
        batch.jobs.append((worktreePath, statsScheduler.claim(worktreePath)))
        guard batch.jobs.count <= statsScheduler.batchSize else { return }
        dispatchWork {
            if self.queuedByRepo[repoPath] === batch { self.queuedByRepo.removeValue(forKey: repoPath) }
            while batch.next < batch.jobs.count {
                let job = batch.jobs[batch.next]
                batch.next += 1
                await self.runRefresh(worktreePath: job.path, generation: job.generation)
            }
        }
    }

    private struct CompletedCompute: Sendable {
        let repo: String
        let result: ComputeResult
        let defaultBranchGeneration: Int
        let defaultBranchFingerprint: OriginMetadataInspector.DefaultBranchFingerprint?
        let shouldUpdateDefaultBranchCache: Bool
    }

    private func runRefresh(worktreePath: String, generation: Int) async {
        guard statsScheduler.isCurrent(worktreePath, generation: generation) else { return }
        guard let completed = await statsScheduler.run(worktreePath, generation: generation, {
            await self.computePending(worktreePath: worktreePath, generation: generation)
        }), let completed else { return }
        apply(worktreePath: worktreePath, completed: completed, fetchGeneration: generation)
    }

    /// Origin-ref notifications and fetch completion can arrive while a compute
    /// is waiting for a process permit. Its first Git command sees both changes.
    /// An event that arrives during that command still queues a trailing read.
    private func computePending(worktreePath: String, generation: Int) async -> CompletedCompute? {
        guard statsScheduler.isCurrent(worktreePath, generation: generation),
              let request = pendingRefresh.removeValue(forKey: worktreePath) else { return nil }
        let repo = getRepos().first(where: { $0.path == request.repoPath })
        let worktree = repo?.worktrees.first(where: { $0.path == worktreePath })
        let lookup = cachedDefaultBranch(forRepo: request.repoPath)
        let dbGeneration = currentDefaultBranchGeneration(forRepo: request.repoPath)
        let local = worktreePath != request.repoPath && worktree?.isPinned == true && worktree?.autoTrackEnabled == true
        if local, let computeLocalDefault {
            let result = await computeLocalDefault(worktreePath, request.repoPath, request.branch, lookup.value?.branchName, repo?.defaultBranchHint)
            return CompletedCompute(
                repo: request.repoPath,
                result: result,
                defaultBranchGeneration: dbGeneration,
                defaultBranchFingerprint: lookup.fingerprint,
                shouldUpdateDefaultBranchCache: true
            )
        }
        if !local, let compute {
            let result = await compute(worktreePath, request.repoPath, request.branch, lookup.value?.branchName)
            return CompletedCompute(
                repo: request.repoPath,
                result: result,
                defaultBranchGeneration: dbGeneration,
                defaultBranchFingerprint: lookup.fingerprint,
                shouldUpdateDefaultBranchCache: true
            )
        }

        // DIVERGE-4.12: share one end-to-end subprocess budget across default-
        // branch resolution and divergence stats computation so the combined
        // pipeline stays below the 30-second abandonment threshold.
        let deadline = GitCommandDeadline(timeout: Self.localCommandTimeout())
        let resolved: CachedDefaultBranch
        let resolvedFingerprint: OriginMetadataInspector.DefaultBranchFingerprint?
        let cameFromCache: Bool
        if let cached = lookup.value {
            resolved = cached
            resolvedFingerprint = lookup.fingerprint
            cameFromCache = true
        } else {
            switch await resolveDefaultBranch(
                forRepo: request.repoPath,
                prefetchedFingerprint: lookup.fingerprint,
                hasPrefetchedFingerprint: true,
                deadline: deadline
            ) {
            case .resolved(let name):
                resolved = .resolved(name)
                resolvedFingerprint = lookup.fingerprint
                cameFromCache = false
            case .absent:
                resolved = .absent
                resolvedFingerprint = lookup.fingerprint
                cameFromCache = false
            case .failed:
                return CompletedCompute(
                    repo: request.repoPath,
                    result: ComputeResult(defaultBranchResolution: .failed, stats: nil),
                    defaultBranchGeneration: dbGeneration,
                    defaultBranchFingerprint: nil,
                    shouldUpdateDefaultBranchCache: false
                )
            }
        }
        if case .absent = resolved, !local {
            return CompletedCompute(
                repo: request.repoPath,
                result: ComputeResult(defaultBranchResolution: .absent, stats: nil),
                defaultBranchGeneration: currentDefaultBranchGeneration(forRepo: request.repoPath),
                defaultBranchFingerprint: nil,
                shouldUpdateDefaultBranchCache: false
            )
        }
        let remainingTimeout: Duration
        do {
            remainingTimeout = try deadline.remaining()
        } catch {
            return CompletedCompute(
                repo: request.repoPath,
                result: ComputeResult(defaultBranchResolution: resolved.resolution, stats: nil),
                defaultBranchGeneration: currentDefaultBranchGeneration(forRepo: request.repoPath),
                defaultBranchFingerprint: nil,
                shouldUpdateDefaultBranchCache: false
            )
        }
        let key = request.repoPath as NSString
        let batchNow = monotonicNow()
        let batch: GitStatsRefBatch
        if let existing = repoRefs.object(forKey: key), existing.created.duration(to: batchNow) < .seconds(15) {
            batch = existing
        } else {
            let active = repo.map { repo in repo.worktrees.filter { shouldPollStats(for: $0, in: repo) }.map(\.branch) } ?? []
            batch = GitStatsRefBatch(
                branches: Set(active + [request.branch]),
                timeout: remainingTimeout,
                created: batchNow,
                sharedRefSource: makeSharedRefSource(forRepo: request.repoPath)
            )
            if remainingTimeout >= .seconds(15) {
                repoRefs.setObject(batch, forKey: key)
            }
        }
        let postResolveGeneration = currentDefaultBranchGeneration(forRepo: request.repoPath)
        let outcome = await Self.runDefaultCompute(
            worktreePath: worktreePath,
            repoPath: request.repoPath,
            branch: request.branch,
            cachedDefault: resolved,
            cachedFingerprint: resolvedFingerprint,
            allowReprobeOnMissingBase: cameFromCache,
            executor: executor,
            deadline: deadline,
            useLocalDefault: local,
            fallbackDefaultBranch: local ? repo?.defaultBranchHint : nil,
            cache: committedStats,
            refBatch: batch
        )
        let didChangeResolution = outcome.result.defaultBranchResolution != resolved.resolution
        return CompletedCompute(
            repo: request.repoPath,
            result: outcome.result,
            defaultBranchGeneration: postResolveGeneration,
            defaultBranchFingerprint: outcome.reprobedFingerprint ?? resolvedFingerprint,
            shouldUpdateDefaultBranchCache: didChangeResolution
        )
    }

    public func clear(worktreePath: String) {
        stats.removeValue(forKey: worktreePath)
        committedStats.remove(at: worktreePath)
        for repo in fetchTargets.keys {
            fetchTargets[repo]?.removeValue(forKey: worktreePath)
        }
        for repo in deferredOriginRefTargets.keys {
            deferredOriginRefTargets[repo]?.removeValue(forKey: worktreePath)
        }
        for repo in lastFetchOriginState.keys {
            lastFetchOriginState[repo]?.refreshedTargets.removeValue(forKey: worktreePath)
        }
        for id in inFlightOriginRefScans.keys {
            inFlightOriginRefScans[id]?.clearedWorktrees.insert(worktreePath)
        }
        pendingRefresh.removeValue(forKey: worktreePath)
        // Release the in-flight gate so a subsequent `refresh` isn't
        // silently suppressed while the prior Task drains, and supersede
        // that Task so its late apply drops the write instead of
        // repopulating stats for a dismissed worktree. DIVERGE-4.5.
        statsScheduler.invalidate(worktreePath)
    }

    /// Start the polling loop with a caller-provided ticker. The ticker
    /// lives in the app target (it needs AppKit) and is injected so this
    /// store can live in GrafttyKit without dragging in AppKit. Enables
    /// unit-testing DIVERGE-4.5 via a stub PollingTickerLike + stubbed
    /// GitRunner executor.
    public func start(
        ticker: PollingTickerLike,
        getRepos: @escaping @MainActor () -> [RepoEntry],
        recordAutoTrackingAttempt: @escaping @MainActor (String, GitAutoTracking.Target) -> Void = { _, _ in },
        onAutoTrackingHandoff: @escaping @MainActor (GitAutoTracking.Handoff) -> Void = { _ in }
    ) {
        stop()
        self.getRepos = getRepos
        self.recordAutoTrackingAttempt = recordAutoTrackingAttempt
        self.onAutoTrackingHandoff = onAutoTrackingHandoff
        self.ticker = ticker
        let repos = getRepos
        ticker.start { [weak self] in
            await self?.pollTick(repos: repos())
        }
    }

    /// Keep the original callback pull-only for clients that assume a main checkout.
    @available(*, deprecated, message: "Use onAutoTrackingHandoff to receive both pull and merge failures.")
    public func start(
        ticker: PollingTickerLike,
        getRepos: @escaping @MainActor () -> [RepoEntry],
        recordAutoTrackingAttempt: @escaping @MainActor (String, GitAutoTracking.Target) -> Void = { _, _ in },
        handOffAutoTrackingPull: @escaping @MainActor (GitAutoTracking.PullHandoff) -> Void
    ) {
        start(ticker: ticker, getRepos: getRepos, recordAutoTrackingAttempt: recordAutoTrackingAttempt,
              onAutoTrackingHandoff: { if !$0.isMerge { handOffAutoTrackingPull($0) } })
    }

    public func stop() {
        ticker?.stop()
        ticker = nil
    }

    /// Event-driven checks share the same coordinator as the polling fallback.
    public func refreshAutoTracking(repoPath: String) {
        guard let repo = getRepos().first(where: { $0.path == repoPath }),
              repo.isGitTracked,
              repo.worktrees.contains(where: { $0.autoTrackEnabled && GitAutoTracking.menuTitle(worktree: $0, repo: repo) != nil }) else { return }
        lastAutoTrackingPollAt[repoPath] = now()
        let taskID = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                self?.inFlightAutoTrackingTasks[repoPath]?.removeValue(forKey: taskID)
                if self?.inFlightAutoTrackingTasks[repoPath]?.isEmpty == true {
                    self?.inFlightAutoTrackingTasks.removeValue(forKey: repoPath)
                }
            }
            guard let self else { return }
            await self.autoTracking.refresh(repoPath: repoPath, getRepo: {
                self.getRepos().first(where: { $0.path == repoPath })
            }, recordAttempt: self.recordAutoTrackingAttempt, onAttempt: { path in
                if path == repoPath {
                    self.forceDirectAutoTrackingTipRead.insert(repoPath)
                    self.invalidateRepoRefs(forRepo: repoPath)
                }
                guard let current = self.getRepos().first(where: { $0.path == repoPath }) else { return }
                // A moved default branch affects every linked agent's stats.
                for worktree in current.worktrees where worktree.state.hasOnDiskWorktree
                    && (worktree.path == path || (path == repoPath && (worktree.state == .running || worktree.autoTrackEnabled))) {
                    self.enqueueRefresh(worktreePath: worktree.path, repoPath: repoPath, branch: worktree.branch)
                }
            }, onHandoff: self.onAutoTrackingHandoff)
        }
        inFlightAutoTrackingTasks[repoPath, default: [:]][taskID] = task
    }

    private func makeSharedRefSource(forRepo repoPath: String) -> GitStatsRefBatch.SharedRefSource? {
        guard let remoteBranchStore else { return nil }
        let executor = self.executor
        let minFreshness = self.minRefFreshness[repoPath]
        let clearGeneration = remoteBranchStore.currentClearGeneration(forRepo: repoPath)
        return GitStatsRefBatch.SharedRefSource(
            freshSnapshot: { [weak remoteBranchStore] repo in
                remoteBranchStore?.freshSnapshot(forRepo: repo, minStartedAt: minFreshness, maxAge: .seconds(15))
            },
            scanAndPublish: { [weak remoteBranchStore] repo, timeout in
                guard let remoteBranchStore else {
                    return try await RemoteBranchStore.makeDefaultList(executor: executor, timeout: timeout)(repo)
                }
                let isStillCurrent = await MainActor.run {
                    remoteBranchStore.isClearGenerationCurrent(clearGeneration, forRepo: repo)
                }
                guard isStillCurrent else { throw CancellationError() }
                let (snapshot, startedAt) = try await remoteBranchStore.executeCoalescedList(
                    repoPath: repo,
                    minStartedAt: minFreshness,
                    executor: executor,
                    timeout: timeout
                )
                await MainActor.run {
                    remoteBranchStore.recordScannedSnapshot(
                        snapshot,
                        startedAt: startedAt,
                        expectedClearGeneration: clearGeneration,
                        for: repo
                    )
                }
                return snapshot
            }
        )
    }

    private func readAutoTrackingSnapshot(for repo: RepoEntry) async -> GitAutoTracking.Snapshot? {
        let deadline = GitCommandDeadline(timeout: Self.localCommandTimeout())
        let resolution = await resolveDefaultBranch(forRepo: repo.path, deadline: deadline)
        let resolvedName: String?
        if case .resolved(let name) = resolution {
            resolvedName = name
        } else {
            resolvedName = nil
        }
        guard let branch = resolvedName ?? repo.defaultBranchHint, !branch.isEmpty else { return nil }
        let forceDirect = forceDirectAutoTrackingTipRead.remove(repo.path) != nil
        if !forceDirect,
           branch.utf8.allSatisfy({ $0 < 128 }),
           let remoteBranchStore,
           let shared = remoteBranchStore.freshSnapshot(
               forRepo: repo.path,
               minStartedAt: minRefFreshness[repo.path],
               maxAge: .seconds(15)
           ),
           !(shared.localTips.isEmpty && shared.remoteTips.isEmpty) {
            let localTip = shared.localTips[branch].flatMap { GitWorktreeStats.isObjectID($0) ? $0 : nil }
            let remoteTip = shared.remoteTips[branch].flatMap { GitWorktreeStats.isObjectID($0) ? $0 : nil }
            return GitAutoTracking.Snapshot(branch: branch, localCommit: localTip, remoteCommit: remoteTip)
        }
        return await GitAutoTracking.readTips(
            branch: branch,
            repoPath: repo.path,
            deadline: deadline,
            using: executor
        )
    }

    /// Display label for the upstream refs the most recent successful
    /// compute measured against, for the sidebar tooltip. Nil until the
    /// first successful compute lands.
    public func baseRef(worktreePath: String, repoPath: String) -> String? {
        stats[worktreePath]?.upstreamRefs?.displayLabel
    }

    // MARK: - Private

    /// Production `FetchFunction` — runs `git fetch` via `GitRunner.run`
    /// with no explicit refspec, so the remote's configured fetch rules
    /// (`remote.origin.fetch` = `+refs/heads/*:refs/remotes/origin/*` on
    /// a clone) advance every tracked branch. Passing only
    /// `<defaultBranch>` — the pre-fix shape — left `origin/<feature>`
    /// frozen at whatever commit it was during the last manual fetch, so
    /// polling couldn't surface teammate pushes on a linked worktree's
    /// own branch. `run` throws on non-zero exit so the caller's backoff
    /// (streak++) still fires on offline / auth / rate-limit failures.
    public nonisolated static let defaultFetch: FetchFunction = { repoPath in
        _ = try await GitRunner.run(
            args: ["fetch", "--no-tags", "--prune", "origin"],
            at: repoPath,
            // Bound the network fetch below the in-flight abandonment
            // threshold (30s) so a wedged socket is SIGTERMed and throws
            // here — releasing the repo's fetch slot via `defer` and
            // feeding the backoff — rather than being silently superseded
            // and leaking the hung subprocess (DIVERGE-4.11).
            timeout: WorktreeStatsStore.fetchTimeout(),
            allowSSH: true
        )
    }

    /// Subprocess timeout for the poll-driven `git fetch`. Comfortably
    /// above a healthy incremental fetch (sub-second to a few seconds)
    /// yet below `RepoPollScheduler.abandonmentThreshold` (30s) so a hung fetch
    /// fails and releases its slot before the abandonment path would
    /// otherwise have to supersede it.
    nonisolated static func fetchTimeout() -> Duration {
        .seconds(20)
    }

    /// Local Git can also block indefinitely when repository metadata is
    /// an iCloud placeholder or another filesystem provider stalls a read.
    /// Keep the deadline below the 30-second in-flight replacement threshold
    /// so the child is terminated before a later poll may supersede it.
    nonisolated static func localCommandTimeout() -> Duration {
        .seconds(20)
    }

    /// Production `ComputeFunction` — resolves the default branch,
    /// picks the per-worktree upstream refs, and computes divergence
    /// via `GitRunner`. `nonisolated` so `init`'s default-parameter
    /// evaluation can reference it.
    public nonisolated static let defaultCompute: ComputeFunction = makeDefaultCompute()
    private nonisolated static let localCommitCache = GitCommitStatsCache()
    public nonisolated static let defaultLocalCompute: LocalComputeFunction = { path, repo, branch, cached, hint in
        await makeDefaultCompute(useLocalDefault: true, fallbackDefaultBranch: hint, cache: localCommitCache)(path, repo, branch, cached)
    }

    /// Builds the production compute pipeline around one absolute deadline.
    /// `executor` lets timeout-propagation tests substitute the git
    /// subprocess runner.
    nonisolated static func makeDefaultCompute(
        executor: CLIExecutor? = nil,
        timeout: Duration = localCommandTimeout(),
        useLocalDefault: Bool = false,
        fallbackDefaultBranch: String? = nil,
        cache: GitCommitStatsCache = GitCommitStatsCache(),
        refBatch: GitStatsRefBatch? = nil
    ) -> ComputeFunction {
        { worktreePath, repoPath, branch, cachedDefault in
            await runDefaultCompute(
                worktreePath: worktreePath,
                repoPath: repoPath,
                branch: branch,
                cachedDefault: cachedDefault.map(CachedDefaultBranch.resolved),
                cachedFingerprint: nil,
                allowReprobeOnMissingBase: cachedDefault != nil,
                executor: executor,
                deadline: GitCommandDeadline(timeout: timeout),
                useLocalDefault: useLocalDefault,
                fallbackDefaultBranch: fallbackDefaultBranch,
                cache: cache,
                refBatch: refBatch
            ).result
        }
    }

    private struct DefaultComputeOutcome: Sendable {
        let result: ComputeResult
        let reprobedFingerprint: OriginMetadataInspector.DefaultBranchFingerprint?
    }

    private nonisolated static func runDefaultCompute(
        worktreePath: String,
        repoPath: String,
        branch: String,
        cachedDefault: CachedDefaultBranch?,
        cachedFingerprint: OriginMetadataInspector.DefaultBranchFingerprint?,
        allowReprobeOnMissingBase: Bool,
        executor: CLIExecutor? = nil,
        deadline: GitCommandDeadline,
        useLocalDefault: Bool = false,
        fallbackDefaultBranch: String? = nil,
        cache: GitCommitStatsCache = GitCommitStatsCache(),
        refBatch: GitStatsRefBatch? = nil
    ) async -> DefaultComputeOutcome {
        let batchTimeout = (try? deadline.remaining()) ?? .zero
        let batch = refBatch ?? GitStatsRefBatch(branches: [branch], timeout: batchTimeout)
        let resolution: GitOriginDefaultBranch.Resolution
        switch cachedDefault {
        case .resolved(let cached):
            resolution = .resolved(cached)
        case .absent:
            resolution = .absent
        case nil:
            resolution = await GitOriginDefaultBranch.resolveResult(
                repoPath: repoPath,
                deadline: deadline,
                using: executor
            )
        }

        func effectiveName(for res: GitOriginDefaultBranch.Resolution) -> String? {
            switch res {
            case .resolved(let name): return name
            case .absent: return fallbackDefaultBranch
            case .failed: return nil
            }
        }

        guard let name = effectiveName(for: resolution) else {
            return DefaultComputeOutcome(
                result: ComputeResult(defaultBranchResolution: resolution, stats: nil),
                reprobedFingerprint: nil
            )
        }

        func computeWith(
            name: String,
            resolution: GitOriginDefaultBranch.Resolution,
            allowReprobe: Bool,
            reprobedFingerprint: OriginMetadataInspector.DefaultBranchFingerprint?
        ) async -> DefaultComputeOutcome {
            let defaultRef = useLocalDefault ? "refs/heads/\(name)" : "origin/\(name)"
            let branchRef = !branch.isEmpty && (branch != name || useLocalDefault) ? "origin/\(branch)" : nil
            let fullDefault = useLocalDefault ? defaultRef : "refs/remotes/\(defaultRef)"
            let fullBranch = branchRef.map { "refs/remotes/\($0)" }
            do {
                let snapshot = try await batch.snapshot(at: repoPath, defaultName: name, defaultRef: fullDefault,
                                                        branch: branch, branchRef: fullBranch, using: executor)
                let pushed = fullBranch.flatMap { snapshot.tip(for: $0) }
                guard let base = snapshot.tip(for: fullDefault), GitWorktreeStats.isObjectID(base),
                      pushed.map(GitWorktreeStats.isObjectID) != false else {
                    if allowReprobe, snapshot.tip(for: fullDefault) == nil, !useLocalDefault {
                        let freshFingerprint = OriginMetadataInspector.DefaultBranchFingerprint.capture(repoPath: repoPath)
                        // On a real repository with an unchanged on-disk
                        // fingerprint (e.g., dangling `origin/HEAD`), re-probing
                        // cannot produce a different default branch.
                        if cachedFingerprint == nil || freshFingerprint != cachedFingerprint {
                            let refreshed = await GitOriginDefaultBranch.resolveResult(
                                repoPath: repoPath,
                                deadline: deadline,
                                using: executor
                            )
                            switch refreshed {
                            case .resolved(let updatedName) where updatedName != name:
                                return await computeWith(
                                    name: updatedName,
                                    resolution: refreshed,
                                    allowReprobe: false,
                                    reprobedFingerprint: freshFingerprint
                                )
                            case .resolved, .absent, .failed:
                                return DefaultComputeOutcome(
                                    result: ComputeResult(defaultBranchResolution: refreshed, stats: nil),
                                    reprobedFingerprint: freshFingerprint
                                )
                            }
                        }
                    }
                    return DefaultComputeOutcome(
                        result: ComputeResult(defaultBranchResolution: resolution, stats: nil),
                        reprobedFingerprint: reprobedFingerprint
                    )
                }
                let stats = try await GitWorktreeStats.compute(worktreePath: worktreePath,
                    upstreamRefs: .init(defaultRef: defaultRef, branchRef: pushed == nil ? nil : branchRef),
                    deadline: deadline, using: executor, resolvedRefs: .init(defaultRef: base, branchRef: pushed),
                    cache: snapshot.isShallow ? nil : cache)
                // A display hint may support local-only stats, but must not
                // become an authoritative cache entry for later origin scans.
                return DefaultComputeOutcome(
                    result: ComputeResult(defaultBranchResolution: resolution, stats: stats),
                    reprobedFingerprint: reprobedFingerprint
                )
            } catch {
                return DefaultComputeOutcome(
                    result: ComputeResult(defaultBranchResolution: resolution, stats: nil),
                    reprobedFingerprint: reprobedFingerprint
                )
            }
        }

        return await computeWith(
            name: name,
            resolution: resolution,
            allowReprobe: allowReprobeOnMissingBase,
            reprobedFingerprint: nil
        )
    }

    private func currentDefaultBranchGeneration(forRepo repoPath: String) -> Int {
        if let existing = repoDefaultBranchGeneration[repoPath] {
            return existing
        }
        nextDefaultBranchGeneration += 1
        repoDefaultBranchGeneration[repoPath] = nextDefaultBranchGeneration
        return nextDefaultBranchGeneration
    }

    @discardableResult
    private func bumpDefaultBranchGeneration(forRepo repoPath: String) -> Int {
        nextDefaultBranchGeneration += 1
        repoDefaultBranchGeneration[repoPath] = nextDefaultBranchGeneration
        return nextDefaultBranchGeneration
    }

    private func cachedDefaultBranch(
        forRepo repoPath: String
    ) -> (value: CachedDefaultBranch?, fingerprint: OriginMetadataInspector.DefaultBranchFingerprint?) {
        let currentFingerprint = OriginMetadataInspector.DefaultBranchFingerprint.capture(repoPath: repoPath)
        guard let entry = defaultBranchByRepo[repoPath] else {
            return (nil, currentFingerprint)
        }
        guard entry.fingerprint == currentFingerprint else {
            defaultBranchByRepo.removeValue(forKey: repoPath)
            invalidateRepoRefs(forRepo: repoPath)
            return (nil, currentFingerprint)
        }
        return (entry.value, currentFingerprint)
    }

    private func storeDefaultBranch(
        _ resolution: GitOriginDefaultBranch.Resolution,
        fingerprint: OriginMetadataInspector.DefaultBranchFingerprint?,
        generation: Int,
        forRepo repoPath: String
    ) {
        guard repoDefaultBranchGeneration[repoPath] == generation else { return }
        switch resolution {
        case .resolved(let name):
            defaultBranchByRepo[repoPath] = CachedDefaultBranchEntry(
                value: .resolved(name),
                fingerprint: fingerprint
            )
        case .absent:
            defaultBranchByRepo[repoPath] = CachedDefaultBranchEntry(
                value: .absent,
                fingerprint: fingerprint
            )
        case .failed:
            // Transient Git errors are retryable; never cache absence.
            defaultBranchByRepo.removeValue(forKey: repoPath)
        }
    }

    /// Resolves and caches a repository's origin default branch, sharing one
    /// in-flight probe across concurrent worktrees or fetch/stats overlap.
    /// Enforces the abandonment threshold and fingerprint freshness so a hung
    /// or pre-mutation probe can never latch or poison a newer caller.
    private func resolveDefaultBranch(
        forRepo repoPath: String,
        prefetchedFingerprint: OriginMetadataInspector.DefaultBranchFingerprint? = nil,
        hasPrefetchedFingerprint: Bool = false,
        deadline: GitCommandDeadline
    ) async -> GitOriginDefaultBranch.Resolution {
        let currentFingerprint: OriginMetadataInspector.DefaultBranchFingerprint?
        if hasPrefetchedFingerprint {
            currentFingerprint = prefetchedFingerprint
        } else {
            let lookup = cachedDefaultBranch(forRepo: repoPath)
            if let cached = lookup.value {
                return cached.resolution
            }
            currentFingerprint = lookup.fingerprint
        }

        var generation = currentDefaultBranchGeneration(forRepo: repoPath)
        let currentTime = now()
        if let inFlight = inFlightDefaultBranchResolution[repoPath] {
            let abandonmentSeconds: TimeInterval = {
                let (seconds, attoseconds) = RepoPollScheduler.abandonmentThreshold.components
                return Double(seconds) + Double(attoseconds) / 1e18
            }()
            let isLive = currentTime.timeIntervalSince(inFlight.startedAt) < abandonmentSeconds
            if inFlight.generation == generation,
               inFlight.fingerprint == currentFingerprint,
               isLive {
                return await inFlight.task.value
            }
            // Supersede an abandoned or pre-mutation probe so its late finish
            // cannot overwrite the cache or clear the replacement slot.
            inFlight.task.cancel()
            generation = bumpDefaultBranchGeneration(forRepo: repoPath)
        }

        let executor = self.executor
        let task = Task<GitOriginDefaultBranch.Resolution, Never> {
            await GitOriginDefaultBranch.resolveResult(
                repoPath: repoPath,
                deadline: deadline,
                using: executor
            )
        }
        inFlightDefaultBranchResolution[repoPath] = InFlightDefaultBranchResolution(
            generation: generation,
            fingerprint: currentFingerprint,
            startedAt: currentTime,
            task: task
        )
        let resolution = await task.value
        if inFlightDefaultBranchResolution[repoPath]?.generation == generation {
            inFlightDefaultBranchResolution.removeValue(forKey: repoPath)
        }
        storeDefaultBranch(
            resolution,
            fingerprint: currentFingerprint,
            generation: generation,
            forRepo: repoPath
        )
        return resolution
    }

    private func apply(
        worktreePath: String,
        completed: CompletedCompute,
        fetchGeneration: Int
    ) {
        let repoPath = completed.repo
        let result = completed.result
        // Repo-level cache is path-agnostic; update it when the compute produced
        // a fresh or changed resolution (never caching transient `.failed` errors).
        if completed.shouldUpdateDefaultBranchCache {
            storeDefaultBranch(
                result.defaultBranchResolution,
                fingerprint: completed.defaultBranchFingerprint,
                generation: completed.defaultBranchGeneration,
                forRepo: repoPath
            )
        }
        // DIVERGE-4.5: drop the stats write if the caller's clear() or
        // a superseding `refresh` invalidated us while the git
        // subprocess was running. The slot is left untouched in that
        // case — the live Task owns it and will release it when its own
        // apply lands. Otherwise release the in-flight gate so the next
        // cadence tick can dispatch again.
        guard statsScheduler.release(worktreePath, generation: fetchGeneration) else { return }
        let pending = pendingRefresh.removeValue(forKey: worktreePath)

        // Publish every generation-valid completion before starting its
        // trailing refresh. If a normal computation takes longer than the
        // polling interval, another tick can otherwise perpetually queue a
        // successor and suppress every completed snapshot.
        if let s = result.stats {
            if stats[worktreePath] != s {
                stats[worktreePath] = s
            }
        } else if case .absent = result.defaultBranchResolution {
            stats.removeValue(forKey: worktreePath)
        }
        // `DIVERGE-4.9`: nil stats with `.resolved` or `.failed` means a
        // transient error — preserve the last-known ↑N ↓M.

        if let pending {
            enqueueRefresh(
                worktreePath: worktreePath,
                repoPath: pending.repoPath,
                branch: pending.branch
            )
        }
    }

    nonisolated static func repoFetchCadence(failureStreak: Int) -> Duration {
        ExponentialBackoff.scale(
            base: .seconds(30),
            streak: failureStreak,
            cap: .seconds(30 * 60)
        )
    }

    private func pollTick(repos: [RepoEntry]) async {
        var fetchCandidates: [RepoEntry] = []
        var statsCandidates: [PollCandidate] = []

        let currentTime = now()
        let trackingRepos = repos.filter { repo in
            guard repo.isGitTracked, repo.worktrees.contains(where: {
                $0.autoTrackEnabled && GitAutoTracking.menuTitle(worktree: $0, repo: repo) != nil
            }) else { return false }
            guard let lastPoll = lastAutoTrackingPollAt[repo.path] else { return true }
            return currentTime.timeIntervalSince(lastPoll) >= Self.autoTrackingPollCadence
        }
        for repo in autoTrackingCursor.nextBatch(from: trackingRepos, maximumCount: statsScheduler.batchSize, path: \.path) {
            refreshAutoTracking(repoPath: repo.path)
        }

        for repo in repos where repo.isGitTracked {
            // Pin changes can arrive through the menu, CLI, or a drop. A
            // closed row that was unpinned is no longer polled, so discard
            // cached stats from its former local-default comparison here.
            for worktree in repo.worktrees where worktree.state.hasOnDiskWorktree {
                guard let refs = stats[worktree.path]?.upstreamRefs else { continue }
                let shouldUseLocal = worktree.path != repo.path && worktree.isPinned && worktree.autoTrackEnabled
                if refs.defaultRef.hasPrefix("refs/heads/") != shouldUseLocal {
                    clear(worktreePath: worktree.path)
                }
            }
            switch repoFetchDisposition(repo: repo) {
            case .inFlight:
                // The live fetch will recompute this repo's worktrees.
                continue
            case .due:
                fetchCandidates.append(repo)
            case .notDue:
                appendStatsCandidates(for: repo, to: &statsCandidates)
            }
        }

        let availableFetchSlots = fetchScheduler.availableDispatchSlots()
        let fetchBatch = availableFetchSlots > 0
            ? fetchScheduler.nextBatch(
                from: fetchCandidates,
                maximumCount: availableFetchSlots,
                path: \.path
            )
            : []
        let fetchedRepoPaths = Set(fetchBatch.map(\.path))
        for repo in fetchBatch {
            dispatchRepoFetch(repo: repo)
        }

        // A due repo outside this tick's network batch remains eligible for a
        // cheap local recompute. Only repos with an active or newly dispatched
        // fetch are skipped because their fetch handler owns the recompute.
        for repo in fetchCandidates where !fetchedRepoPaths.contains(repo.path) {
            appendStatsCandidates(for: repo, to: &statsCandidates)
        }

        let statsBatch = statsScheduler.nextBatch(
            from: statsCandidates,
            path: \.worktreePath
        )
        for candidate in statsBatch {
            enqueueRefresh(
                worktreePath: candidate.worktreePath,
                repoPath: candidate.repoPath,
                branch: candidate.branch
            )
        }
    }

    private func appendStatsCandidates(
        for repo: RepoEntry,
        to candidates: inout [PollCandidate]
    ) {
        // No event reports some aborts, so follow a marked merge until it ends.
        for worktree in repo.worktrees where shouldPollStats(for: worktree, in: repo)
            || (worktree.state.hasOnDiskWorktree && stats[worktree.path]?.mergeInProgress == true) {
            candidates.append(PollCandidate(
                worktreePath: worktree.path,
                repoPath: repo.path,
                branch: worktree.branch
            ))
        }
    }

    private func repoFetchDisposition(repo: RepoEntry) -> RepoFetchDisposition {
        // Defer to an in-flight fetch only while it's plausibly still
        // running. Although `git fetch` has a 20-second subprocess
        // deadline, task scheduling or termination delivery can still be
        // delayed across sleep/wake and keep `performRepoFetch` from
        // reaching its slot-releasing `defer`. Past the abandonment
        // threshold we treat the slot as dead and fall through to
        // dispatch a fresh fetch — otherwise the repo latches here
        // permanently, Gate B is skipped every tick, and the divergence
        // gutter freezes until relaunch (DIVERGE-4.11).
        if fetchScheduler.isLive(repo.path) {
            return .inFlight
        }
        if fetchScheduler.isCoolingDown(repo.path) {
            return .notDue
        }
        // DIVERGE-4.10: claiming a repo fetch slot here without a
        // matching `performRepoFetch` (whose `defer` releases the slot)
        // permanently latches the repo — every subsequent poll then classifies
        // it as active and Gate B never re-fires for a worktree the user later
        // opens.
        guard repo.worktrees.contains(where: { shouldPollStats(for: $0, in: repo) }) else {
            return .notDue
        }
        return .due
    }

    private func dispatchRepoFetch(repo: RepoEntry) {
        let fetchGeneration = fetchScheduler.claim(repo.path)
        let repoPath = repo.path
        let eligible = repo.worktrees.filter { shouldPollStats(for: $0, in: repo) }
        fetchTargets[repoPath] = Dictionary(eligible.map { ($0.path, $0.branch) }, uniquingKeysWith: { _, last in last })
        let fetchScheduler = self.fetchScheduler

        dispatchWork {
            // Skipped if a later tick superseded the slot while this fetch
            // waited behind other background work.
            await fetchScheduler.run(repoPath, generation: fetchGeneration) { [weak self] in
                await self?.performRepoFetch(
                    repoPath: repoPath,
                    fetchGeneration: fetchGeneration
                )
            }
        }
    }

    private func shouldPollStats(for worktree: WorktreeEntry, in repo: RepoEntry) -> Bool {
        worktree.state == .running || (worktree.autoTrackEnabled && GitAutoTracking.menuTitle(worktree: worktree, repo: repo) != nil)
    }

    private func performRepoFetch(repoPath: String, fetchGeneration: Int) async {
        // Release the slot only if it's still the one this Task claimed:
        // if this fetch hung past the abandonment threshold and a later
        // tick superseded it, the stale Task declines to clear the live
        // slot. Same intent as `apply`'s generation guard (DIVERGE-4.5).
        var shouldFlushDeferredOriginRef = true
        defer {
            let wasActiveOwner = activeFetchGeneration[repoPath] == fetchGeneration
            if wasActiveOwner {
                activeFetchGeneration.removeValue(forKey: repoPath)
            }
            let deferred = (shouldFlushDeferredOriginRef && wasActiveOwner)
                ? deferredOriginRefTargets.removeValue(forKey: repoPath)
                : nil
            if fetchScheduler.release(repoPath, generation: fetchGeneration) {
                fetchTargets.removeValue(forKey: repoPath)
            }
            if let deferred, !deferred.isEmpty {
                flushOriginRefChange(
                    repoPath: repoPath,
                    worktrees: deferred.map { (path: $0.key, branch: $0.value) }
                )
            }
        }

        let defaultBranchResult = await resolveDefaultBranch(
            forRepo: repoPath,
            deadline: GitCommandDeadline(timeout: Self.localCommandTimeout())
        )
        guard fetchScheduler.isCurrent(repoPath, generation: fetchGeneration) else { return }
        switch defaultBranchResult {
        case .resolved:
            break
        case .absent:
            fetchScheduler.recordSuccess(repoPath)
            return
        case .failed:
            fetchScheduler.recordFailure(repoPath)
            return
        }

        activeFetchGeneration[repoPath] = fetchGeneration
        do {
            try await fetch(repoPath)
            guard fetchScheduler.isCurrent(repoPath, generation: fetchGeneration) else { return }
            fetchScheduler.recordSuccess(repoPath)
        } catch {
            if fetchScheduler.isCurrent(repoPath, generation: fetchGeneration) {
                fetchScheduler.recordFailure(repoPath)
            }
            return
        }

        let originState = await OriginMetadataInspector.OriginRefStateFingerprint.captureOffMain(repoPath: repoPath)
        guard fetchScheduler.isCurrent(repoPath, generation: fetchGeneration) else { return }

        if activeFetchGeneration[repoPath] == fetchGeneration {
            activeFetchGeneration.removeValue(forKey: repoPath)
        }
        shouldFlushDeferredOriginRef = false
        deferredOriginRefTargets.removeValue(forKey: repoPath)

        let targets = fetchTargets.removeValue(forKey: repoPath) ?? [:]
        let completedAt = monotonicNow()
        if let originState {
            lastFetchOriginState[repoPath] = FetchOriginState(
                fingerprint: originState,
                completedAt: completedAt,
                refreshedTargets: targets
            )
        } else {
            lastFetchOriginState.removeValue(forKey: repoPath)
        }

        invalidateRepoRefs(forRepo: repoPath)
        refreshAutoTracking(repoPath: repoPath)

        for (path, branch) in targets {
            enqueueRefresh(worktreePath: path, repoPath: repoPath, branch: branch)
        }
    }
}
