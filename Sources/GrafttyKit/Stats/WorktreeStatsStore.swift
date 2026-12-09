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

    /// Cached origin default branch name (e.g. `"main"`) per repo path.
    /// `.some(nil)` caches a "no default branch resolvable" result so we
    /// don't retry on every poll. The name (not the ref) is stored because
    /// home and linked worktrees form different refs from it.
    @ObservationIgnored
    private var defaultBranchByRepo: [String: String?] = [:]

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
    private var handOffAutoTrackingPull: @MainActor (GitAutoTracking.PullHandoff) -> Void = { _ in }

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
    private let committedStats = GitCommitStatsCache()

    @ObservationIgnored
    private let compute: ComputeFunction?

    @ObservationIgnored
    private let computeLocalDefault: LocalComputeFunction?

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

    /// Result of a background compute attempt. `defaultBranch` is cached
    /// on main regardless of whether stats landed; `stats` carries its
    /// own `upstreamRefs` so the UI tooltip shows the actual ref
    /// measured against (`WorktreeStats.upstreamRefs.displayLabel`).
    /// `stats == nil` with `defaultBranch != nil` is a transient compute
    /// failure (`DIVERGE-4.9`); `defaultBranch == nil` means the repo
    /// has no authoritative resolved default. Local-only hint stats may
    /// still be returned, without caching that hint as the origin default.
    public struct ComputeResult: Sendable {
        public let defaultBranch: String?
        public let stats: WorktreeStats?

        public init(defaultBranch: String?, stats: WorktreeStats?) {
            self.defaultBranch = defaultBranch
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
        now: @escaping () -> Date = Date.init
    ) {
        repoRefs.countLimit = 128
        self.compute = compute
        self.fetch = fetch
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
        self.autoTracking = autoTracking ?? GitAutoTracking(backgroundProcessLimiter: backgroundProcessLimiter)
        self.computeLocalDefault = computeLocalDefault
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
        defaultBranchByRepo[repoPath] = branch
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

    public func refresh(worktreePath: String, repoPath: String, branch: String) {
        repoRefs.removeObject(forKey: repoPath as NSString)
        enqueueRefresh(worktreePath: worktreePath, repoPath: repoPath, branch: branch)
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

    private func runRefresh(worktreePath: String, generation: Int) async {
        guard statsScheduler.isCurrent(worktreePath, generation: generation) else { return }
        guard let completed = await statsScheduler.run(worktreePath, generation: generation, {
            await self.computePending(worktreePath: worktreePath, generation: generation)
        }), let completed else { return }
        apply(worktreePath: worktreePath, repoPath: completed.repo, result: completed.result,
              fetchGeneration: generation)
    }

    /// Origin-ref notifications and fetch completion can arrive while a compute
    /// is waiting for a process permit. Its first Git command sees both changes.
    /// An event that arrives during that command still queues a trailing read.
    private func computePending(worktreePath: String, generation: Int) async -> (repo: String, result: ComputeResult)? {
        guard statsScheduler.isCurrent(worktreePath, generation: generation),
              let request = pendingRefresh.removeValue(forKey: worktreePath) else { return nil }
        let repo = getRepos().first(where: { $0.path == request.repoPath })
        let worktree = repo?.worktrees.first(where: { $0.path == worktreePath })
        let cached = defaultBranchByRepo[request.repoPath] ?? nil
        let result: ComputeResult
        let local = worktreePath != request.repoPath && worktree?.isPinned == true && worktree?.autoTrackEnabled == true
        if local, let computeLocalDefault {
            result = await computeLocalDefault(worktreePath, request.repoPath, request.branch, cached, repo?.defaultBranchHint)
        } else if !local, let compute {
            result = await compute(worktreePath, request.repoPath, request.branch, cached)
        } else {
            let key = request.repoPath as NSString
            let batch: GitStatsRefBatch
            if let existing = repoRefs.object(forKey: key), existing.created.duration(to: .now) < .seconds(15) {
                batch = existing
            } else {
                let active = repo.map { repo in repo.worktrees.filter { shouldPollStats(for: $0, in: repo) }.map(\.branch) } ?? []
                batch = GitStatsRefBatch(branches: Set(active + [request.branch]))
                repoRefs.setObject(batch, forKey: key)
            }
            let compute = Self.makeDefaultCompute(useLocalDefault: local, fallbackDefaultBranch: local ? repo?.defaultBranchHint : nil,
                                                  cache: committedStats, refBatch: batch)
            result = await compute(worktreePath, request.repoPath, request.branch, cached)
        }
        return (request.repoPath, result)
    }

    public func clear(worktreePath: String) {
        stats.removeValue(forKey: worktreePath)
        for repo in fetchTargets.keys {
            fetchTargets[repo]?.removeValue(forKey: worktreePath)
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
        handOffAutoTrackingPull: @escaping @MainActor (GitAutoTracking.PullHandoff) -> Void = { _ in }
    ) {
        stop()
        self.getRepos = getRepos
        self.recordAutoTrackingAttempt = recordAutoTrackingAttempt
        self.handOffAutoTrackingPull = handOffAutoTrackingPull
        self.ticker = ticker
        let repos = getRepos
        ticker.start { [weak self] in
            await self?.pollTick(repos: repos())
        }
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
        Task {
            await autoTracking.refresh(repoPath: repoPath, getRepo: {
                self.getRepos().first(where: { $0.path == repoPath })
            }, recordAttempt: recordAutoTrackingAttempt, onAttempt: { path in
                guard let current = self.getRepos().first(where: { $0.path == repoPath }) else { return }
                // A moved default branch affects every linked agent's stats.
                for worktree in current.worktrees where worktree.state.hasOnDiskWorktree
                    && (worktree.path == path || (path == repoPath && (worktree.state == .running || worktree.autoTrackEnabled))) {
                    self.refresh(worktreePath: worktree.path, repoPath: repoPath, branch: worktree.branch)
                }
            }, onHandoff: handOffAutoTrackingPull)
        }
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
            timeout: WorktreeStatsStore.fetchTimeout()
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
            let batch = refBatch ?? GitStatsRefBatch(branches: [branch], timeout: timeout)
            let deadline = GitCommandDeadline(timeout: timeout)
            let resolvedName: String?
            let name: String?
            if let cached = cachedDefault {
                resolvedName = cached
                name = cached
            } else {
                resolvedName = await GitOriginDefaultBranch.resolve(
                    repoPath: repoPath,
                    deadline: deadline,
                    using: executor
                )
                name = resolvedName ?? fallbackDefaultBranch
            }
            guard let name else {
                return ComputeResult(defaultBranch: nil, stats: nil)
            }
            let defaultRef = useLocalDefault ? "refs/heads/\(name)" : "origin/\(name)"
            let branchRef = !branch.isEmpty && (branch != name || useLocalDefault) ? "origin/\(branch)" : nil
            let fullDefault = useLocalDefault ? defaultRef : "refs/remotes/\(defaultRef)"
            let fullBranch = branchRef.map { "refs/remotes/\($0)" }
            let stats: WorktreeStats?
            do {
                let snapshot = try await batch.snapshot(at: repoPath, defaultName: name, defaultRef: fullDefault,
                                                        branch: branch, branchRef: fullBranch, using: executor)
                let pushed = fullBranch.flatMap { snapshot.tips[$0] }
                guard let base = snapshot.tips[fullDefault], GitWorktreeStats.isObjectID(base),
                      pushed.map(GitWorktreeStats.isObjectID) != false else {
                    return ComputeResult(defaultBranch: resolvedName, stats: nil)
                }
                stats = try await GitWorktreeStats.compute(worktreePath: worktreePath,
                    upstreamRefs: .init(defaultRef: defaultRef, branchRef: pushed == nil ? nil : branchRef),
                    deadline: deadline, using: executor, resolvedRefs: .init(defaultRef: base, branchRef: pushed),
                    cache: snapshot.isShallow ? nil : cache)
            } catch {
                stats = nil
            }
            // A display hint may support local-only stats, but must not
            // become an authoritative cache entry for later origin scans.
            return ComputeResult(defaultBranch: resolvedName, stats: stats)
        }
    }

    private func apply(
        worktreePath: String,
        repoPath: String,
        result: ComputeResult,
        fetchGeneration: Int
    ) {
        // Repo-level cache is path-agnostic; always update it.
        defaultBranchByRepo[repoPath] = result.defaultBranch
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
        } else if result.defaultBranch == nil {
            stats.removeValue(forKey: worktreePath)
        }
        // `DIVERGE-4.9`: nil stats with a resolved defaultBranch
        // means compute threw — preserve the last-known ↑N ↓M.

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

        let trackingRepos = repos.filter { repo in
            repo.isGitTracked && repo.worktrees.contains {
                $0.autoTrackEnabled && GitAutoTracking.menuTitle(worktree: $0, repo: repo) != nil
            }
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
        for worktree in repo.worktrees where shouldPollStats(for: worktree, in: repo) {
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
        defer {
            if fetchScheduler.release(repoPath, generation: fetchGeneration) {
                fetchTargets.removeValue(forKey: repoPath)
            }
        }

        let defaultBranchResult: String?
        if let cached = defaultBranchByRepo[repoPath] ?? nil {
            defaultBranchResult = cached
        } else {
            defaultBranchResult = await GitOriginDefaultBranch.resolve(
                repoPath: repoPath,
                timeout: Self.localCommandTimeout()
            )
        }
        guard fetchScheduler.isCurrent(repoPath, generation: fetchGeneration) else { return }
        self.defaultBranchByRepo[repoPath] = defaultBranchResult
        guard defaultBranchResult != nil else {
            fetchScheduler.recordSuccess(repoPath)
            return
        }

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

        refreshAutoTracking(repoPath: repoPath)

        repoRefs.removeObject(forKey: repoPath as NSString)
        let targets = fetchTargets.removeValue(forKey: repoPath) ?? [:]
        for (path, branch) in targets {
            enqueueRefresh(worktreePath: path, repoPath: repoPath, branch: branch)
        }
    }
}
