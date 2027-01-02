import Foundation
import GrafttyProtocol
import Observation
#if canImport(os)
import os
#endif

/// PR/MR status store. Polls per-repo (one host CLI call per repo
/// per tick) and distributes the snapshot to every worktree whose
/// branch matches a PR head. The public surface
/// (`infos[worktreePath]`, `absent`, `refresh`, `branchDidChange`,
/// `clear`) is unchanged so views keep working — only the fetch
/// path is repo-batched.
///
/// @spec PR-8.16
@MainActor
@Observable
public final class PRStatusStore {

    public private(set) var infos: [String: PRInfo] = [:]
    public private(set) var absent: Set<String> = []

    /// Per-repo, per-branch PR map. Populated alongside `infos` from the
    /// same fetcher snapshot — the picker reads this for arbitrary
    /// branches in the repo (including unmounted ones), while
    /// per-worktree consumers continue reading `infos`.
    public private(set) var prsByRepoBranch: [String: [String: PRInfo]] = [:]

    /// Resolved origin per repo path, published as detection completes.
    /// Unlike the private `hostByRepo` cache (whose nil origins mean
    /// "known no-origin"), this only ever holds successfully parsed
    /// origins — including `.unsupported` providers, which presentation
    /// filters out. Drives the sidebar forge link. @spec PROJECT-2.4
    public private(set) var originByRepo: [String: HostingOrigin] = [:]

    @ObservationIgnored private let executor: CLIExecutor
    @ObservationIgnored private let fetcherFor: (HostingProvider) -> PRFetcher?
    @ObservationIgnored private let detectHost: @Sendable (String) async throws -> HostingOrigin?
    @ObservationIgnored private let remoteBranchStore: RemoteBranchStore?

    private struct CachedHost {
        let origin: HostingOrigin?
        let config: TeamFileSignature?
    }

    @ObservationIgnored private var hostByRepo: [String: CachedHost] = [:]
    @ObservationIgnored private var observedOriginKeys: [String: String?] = [:]

    /// All per-repo polling state (in-flight timestamp, last fetch,
    /// failure streak, generation). A dispatch older than the scheduler's
    /// abandonment threshold is treated as stuck and superseded by the
    /// next one; the generation increments on every dispatch so a stuck
    /// Task's late write is dropped. The scheduler's round-robin cursor
    /// drives ordinary (unforced) polling. @spec PR-8.17
    @ObservationIgnored private let scheduler: RepoPollScheduler

    private struct PRTransitionIdentity: Equatable {
        let origin: HostingOrigin
        let number: Int
    }

    /// Evidence for continuing a known association when the forge rebases
    /// the request or prunes its source ref between two observations.
    private struct BranchMatch {
        let branch: String
        let tip: String
        let headRef: String
        let remoteTip: String?
    }

    /// @spec PR-8.24: While polling a tracked PR or MR, the application shall
    /// preserve raw `checks == .none` and `mergeable == .unknown` values for the
    /// UI but shall retain only meaningful checks and mergeability conclusions as
    /// notification baselines. When a meaningful conclusion follows transient
    /// absence for the same PR identity, the application shall notify only if it
    /// differs from the last meaningful conclusion or reports terminal CI for a new
    /// known head commit. When the PR disappears, the
    /// worktree cache is cleared, or PR identity changes, the application shall
    /// seed a new baseline without comparing distinct PR observations.
    private struct MeaningfulTransitionBaseline {
        let identity: PRTransitionIdentity
        var match: BranchMatch?
        var state: PRInfo.State
        var checks: PRInfo.Checks?
        var checksHeadSHA: String?
        var mergeable: PRInfo.Mergeable?

        init(origin: HostingOrigin, info: PRInfo) {
            self.identity = PRTransitionIdentity(
                origin: origin,
                number: info.number
            )
            self.state = info.state
            self.checks = info.checks == .none ? nil : info.checks
            self.checksHeadSHA = info.headSHA
            self.mergeable = info.mergeable == .unknown ? nil : info.mergeable
        }
    }
    @ObservationIgnored private var transitionBaselines: [String: MeaningfulTransitionBaseline] = [:]

    /// A push the forge has not reported CI for yet.
    private struct PushedCommit {
        let tip: String
        /// Heads this push replaced. The forge's status for them is out of date.
        let replacedHeads: Set<String>
        let observedAt: Date
    }

    /// Bounds the inferred status when the new commit never gets checks, such
    /// as a push that skips CI. Leaves time for one poll after the push's own refresh.
    private nonisolated static let pushedCommitTimeout: TimeInterval = 120

    /// Keyed by repo path, then by the PR/MR's head ref.
    @ObservationIgnored private var pushedCommits: [String: [String: PushedCommit]] = [:]
    /// The forge's own last answer per repo and head ref. `prsByRepoBranch`
    /// and `infos` show it with the status inferred from `pushedCommits`.
    @ObservationIgnored private var reportedPRs: [String: [String: PRInfo]] = [:]
    @ObservationIgnored private let now: () -> Date

    @ObservationIgnored private var ticker: PollingTickerLike?
    /// Set by `pulse()`, consumed by the next `tick()`: forces that
    /// tick's per-repo dispatches past the cadence gate (see `pulse()`,
    /// PR-8.25).
    @ObservationIgnored private var forceNextTick = false
    /// Repo-scoped pulses from remote-ref changes. Keeping these paths
    /// separate from `forceNextTick` prevents one repo's initial ref scan from
    /// bypassing the cadence gate for every repo in a large workspace.
    @ObservationIgnored private var forcedRepoPaths: Set<String> = []
    @ObservationIgnored private var getRepos: @MainActor () -> [RepoEntry] = { [] }
    @ObservationIgnored private var forcedPollCursor = RoundRobinBatchCursor()
    @ObservationIgnored private let logger = Logger(subsystem: "com.btucker.graftty", category: "PRStatusStore")

    /// Fires on PR state, CI-conclusion, or mergeable-state transitions
    /// for a tracked worktree. Idempotent polls (same info twice) do not
    /// fire. The initial discovery of a PR (previous == nil) does not
    /// fire — a transition requires a previous state to transition FROM.
    /// Raw absence-of-signal values (`checks == .none` /
    /// `mergeable == .unknown`) remain visible through `infos`, but
    /// do not replace the last meaningful notification baseline.
    ///
    /// Delivers a `(RoutableEvent, worktreePath, attrs)` tuple. The body
    /// string is reconstructable from `attrs` via
    /// `RoutableEvent.defaultBody(attrs:)` — the consumer typically wraps
    /// it back into a `ChannelServerMessage.event(...)` before handing it
    /// to `TeamEventDispatcher.dispatchRoutableEvent(...)`.
    @ObservationIgnored public var onTransition: (@MainActor (_ event: RoutableEvent, _ worktreePath: String, _ attrs: [String: String]) -> Void)?

    /// Every poll's result for a worktree: its pull request, or nil when it has none.
    @ObservationIgnored public var onObservation: (@MainActor (_ worktreePath: String, _ info: PRInfo?) -> Void)?

    /// Tests can retain each complete operation until they explicitly run it.
    @ObservationIgnored
    var dispatchWork: (@escaping @MainActor @Sendable () async -> Void) -> Void = { work in
        Task { await work() }
    }

    public init(
        executor: CLIExecutor = CLIRunner(),
        fetcherFor: ((HostingProvider) -> PRFetcher?)? = nil,
        detectHost: (@Sendable (String) async throws -> HostingOrigin?)? = nil,
        remoteBranchStore: RemoteBranchStore? = nil,
        backgroundProcessLimiter: BackgroundProcessLimiter = BackgroundProcessLimiter(capacity: 4),
        now: @escaping () -> Date = Date.init
    ) {
        self.executor = executor
        self.now = now
        self.remoteBranchStore = remoteBranchStore
        self.scheduler = RepoPollScheduler(
            limiter: backgroundProcessLimiter,
            cadence: Self.cadenceFor(failureStreak:),
            now: now
        )
        if let fetcherFor {
            self.fetcherFor = fetcherFor
        } else {
            let cap = executor
            self.fetcherFor = { provider in
                switch provider {
                case .github: return GitHubPRFetcher(executor: cap)
                case .gitlab: return GitLabPRFetcher(executor: cap)
                case .unsupported: return nil
                }
            }
        }
        if let detectHost {
            self.detectHost = detectHost
        } else {
            let cap = executor
            self.detectHost = { repoPath in
                try await GitOriginHost.detect(
                    repoPath: repoPath,
                    timeout: PRStatusStore.hostDetectionTimeout(),
                    using: cap
                )
            }
        }
        scheduler.bind(owner: self)

        // A prune often follows a merge. Keep the link and its transition
        // baseline until the forge responds, even if the source ref is gone.
        remoteBranchStore?.onChange = { [weak self] repoPath, previous, current in
            guard let self else { return }
            if let previous { self.notePushedCommits(repoPath: repoPath, previous: previous, current: current) }
            if previous?.branches ?? [] != current.branches { self.pulse(repoPath: repoPath) }
        }
    }

    /// Force a fetch for the repo containing this worktree,
    /// bypassing the polling cadence. The previous per-branch
    /// refresh path is gone: a single repo fetch covers every
    /// worktree, and one in-flight fetch satisfies a refresh
    /// request for any of the repo's worktrees. Silently no-ops
    /// for git sentinel branches (`(detached)` / `(bare)` /
    /// `(unknown)` / unborn / empty) — `PR-7.5`.
    public func refresh(worktreePath: String, repoPath: String, branch: String, onSelection: Bool = false) {
        if onSelection, infos[worktreePath] != nil || absent.contains(worktreePath),
           scheduler.recentlySucceeded(repoPath, within: 5) { return }
        guard Self.isFetchableBranch(branch) else { return }
        guard hasRemoteBranch(repoPath: repoPath, branch: branch) else {
            // Use the same association rules as a poll. A pruned branch
            // can still match by tip or by its previously observed request.
            let lastSnapshot = RepoPRSnapshot(prsByBranch: prsByRepoBranch[repoPath] ?? [:])
            let wt = WorktreeView(path: worktreePath, branch: branch, hasRemote: false, prLookupBranch: branch)
            let matched = matchedHeadRef(for: wt, in: lastSnapshot, fallback: tipCommitFallback(repoPath: repoPath))
                .flatMap { lastSnapshot.prsByBranch[$0] }
            if matched == nil || infos[worktreePath]?.number != matched?.number {
                markLocallyUnpushed(worktreePath)
            }
            // An unpushed branch has no pull request: one opened with its first push is then new (CONTEXT-98).
            if matched == nil, knowsRemoteBranches(repoPath: repoPath) { onObservation?(worktreePath, nil) }
            if matched != nil {
                dispatchRepoFetch(repoPath: repoPath, force: true)
            }
            return
        }
        dispatchRepoFetch(repoPath: repoPath, force: true)
    }

    public func clear(worktreePath: String) {
        markLocallyUnpushed(worktreePath)
    }

    /// Notify the store that a worktree's branch has changed.
    /// Drops the cached PR info synchronously — the UI mustn't
    /// keep showing the old branch's PR through the fetch
    /// in-flight window — and forces a repo refresh.
    public func branchDidChange(worktreePath: String, repoPath: String, branch: String) {
        clear(worktreePath: worktreePath)
        refresh(worktreePath: worktreePath, repoPath: repoPath, branch: branch)
    }

    // MARK: - Test hooks

    func generationForTesting(_ repoPath: String) -> Int {
        scheduler.generation(repoPath)
    }

    func isInFlightForTesting(_ repoPath: String) -> Bool {
        scheduler.isInFlight(repoPath)
    }

    /// Seed the in-flight timestamp so tests can simulate a prior
    /// refresh Task that's been pending longer than the abandonment
    /// threshold — i.e., considered abandoned. A subsequent `refresh` call
    /// must then dispatch a fresh Task rather than silently
    /// deferring to the stuck one.
    func seedInFlightSinceForTesting(_ date: Date, forRepo repoPath: String) {
        scheduler.seedInFlightForTesting(repoPath, since: date)
    }

    /// Seed the last-fetch timestamp so tests can simulate enough
    /// wall time having passed that the polling cadence guard
    /// (`!force` branch in `dispatchRepoFetch`) won't suppress a
    /// non-forced `tick`. Pair with `seedInFlightSinceForTesting`
    /// when fast-forwarding both the in-flight cap and the cadence.
    func seedLastFetchForTesting(_ date: Date, forRepo repoPath: String) {
        scheduler.seedLastCompletionForTesting(repoPath, at: date)
    }

    func applyInfoForTesting(worktreePath: String, info: PRInfo) {
        infos[worktreePath] = info
    }

    func markAbsentForTesting(_ worktreePath: String) {
        markAbsent(worktreePath)
    }

    // MARK: - Fetch dispatch

    /// Returns true if the dispatch went through; false if it was
    /// suppressed by cadence or another in-flight dispatch.
    @discardableResult
    private func dispatchRepoFetch(repoPath: String, force: Bool) -> Bool {
        if scheduler.isLive(repoPath) {
            return false
        }
        if !force, scheduler.isCoolingDown(repoPath) {
            return false
        }

        forcedRepoPaths.remove(repoPath) // This query also satisfies a queued pulse for the same ref change.
        let gen = scheduler.claim(repoPath)
        let scheduler = self.scheduler

        dispatchWork {
            // A request may wait behind other pollers in the shared process
            // pool; the scheduler skips it if superseded meanwhile and gives
            // the host query its full abandonment window once it starts.
            await scheduler.run(repoPath, generation: gen) { [weak self] in
                await self?.performRepoFetch(repoPath: repoPath, fetchGeneration: gen)
            }
        }
        return true
    }

    private struct WorktreeView {
        let path: String
        let branch: String
        let hasRemote: Bool
        /// Snapshot key for PR lookup — the branch git would push
        /// to. Falls back to `branch` when no upstream is configured.
        /// See `PR-8.23`.
        let prLookupBranch: String
    }

    /// `PR-1.3` tip-commit fallback inputs for one repo, read from its
    /// latest local-ref scan.
    private struct TipCommitFallback {
        let localTips: [String: String]
        let remoteTips: [String: String]
        let defaultBranch: String?
        /// Head refs that belong to a local branch, by name or by tracked
        /// upstream, so another branch sharing their tip doesn't inherit
        /// their PR/MR.
        let ownedHeadRefs: Set<String>

        init(refs: RemoteBranchSnapshot?) {
            localTips = refs?.localTips ?? [:]
            remoteTips = refs?.remoteTips ?? [:]
            defaultBranch = refs?.defaultBranch
            var owned = Set(refs?.localBranches.map(\.name) ?? [])
            if let refs { owned.formUnion(refs.upstreams.values) }
            ownedHeadRefs = owned
        }

        /// Recent activity can bring a historical request back onto the
        /// first page after its branch name has been reused (PR-1.6).
        func conflictsWithTips(_ pr: PRInfo, for wt: WorktreeView) -> Bool {
            guard pr.state.isTerminal, let head = pr.headSHA,
                  let remote = remoteTips[wt.prLookupBranch] else { return false }
            return head != remote && head != localTips[wt.branch]
        }

        /// Head ref of the PR/MR in `snapshot` whose head commit is
        /// `branch`'s tip. A PR/MR whose head ref is `branch` itself wins.
        /// Nil for the default branch and for any branch still at the
        /// default branch's tip.
        func headRef(for branch: String, in snapshot: RepoPRSnapshot) -> String? {
            guard let tip = localTips[branch], branch != defaultBranch,
                  tip != defaultBranch.flatMap({ localTips[$0] }) else { return nil }
            if snapshot.prsByBranch[branch]?.headSHA == tip { return branch }
            return snapshot.headRef(forHeadCommit: tip, excludingHeadRefs: ownedHeadRefs)
        }
    }

    private func tipCommitFallback(repoPath: String) -> TipCommitFallback {
        TipCommitFallback(refs: remoteBranchStore?.branchesByRepo[repoPath])
    }

    /// Prefer a live name or tip match over a historical association.
    private func matchedHeadRef(
        for wt: WorktreeView,
        in snapshot: RepoPRSnapshot,
        fallback: TipCommitFallback
    ) -> String? {
        let tip = fallback.localTips[wt.branch]
        if wt.hasRemote, let pr = snapshot.prsByBranch[wt.prLookupBranch],
           !fallback.conflictsWithTips(pr, for: wt) {
            return wt.prLookupBranch
        }
        if let headRef = fallback.headRef(for: wt.branch, in: snapshot) {
            return headRef
        }

        // A server-side rebase can change the request head before pruning.
        // Continue only the same request on an unchanged local branch.
        guard let previous = transitionBaselines[wt.path], let match = previous.match,
              match.branch == wt.branch, match.tip == tip,
              let pr = snapshot.prsByBranch[match.headRef], pr.number == previous.identity.number else { return nil }
        if let current = fallback.remoteTips[match.headRef],
           current != match.remoteTip, current != pr.headSHA { return nil }
        if match.headRef != wt.prLookupBranch {
            guard !wt.hasRemote, wt.branch != fallback.defaultBranch,
                  !fallback.ownedHeadRefs.contains(match.headRef) else { return nil }
        }
        return match.headRef
    }

    /// Worktrees for `repoPath` from the current model. Re-read at
    /// apply time (not snapshotted at dispatch) so a
    /// `branchDidChange` between dispatch and result lands on the
    /// new branch rather than writing the old branch's stale PR
    /// back into the worktree's cache. @spec PR-8.18
    private func currentWorktreeViews(repoPath: String) -> [WorktreeView] {
        guard let repo = getRepos().first(where: { $0.path == repoPath }) else { return [] }
        return repo.worktrees
            .filter { $0.state.hasOnDiskWorktree }
            .map { wt in
                let upstream = remoteBranchStore?.upstreamRemoteBranch(repoPath: repoPath, branch: wt.branch)
                return WorktreeView(
                    path: wt.path,
                    branch: wt.branch,
                    hasRemote: hasRemoteBranch(repoPath: repoPath, branch: wt.branch),
                    prLookupBranch: upstream ?? wt.branch
                )
            }
    }

    /// Shows CI as running for each open PR/MR whose head ref just advanced,
    /// without waiting for the forge to notice the push. @spec PR-8.33
    private func notePushedCommits(repoPath: String, previous: RemoteBranchSnapshot, current: RemoteBranchSnapshot) {
        guard let prs = reportedPRs[repoPath] else { return }
        var pushed = pushedCommits[repoPath] ?? [:]
        for (headRef, tip) in current.remoteTips {
            guard let previousTip = previous.remoteTips[headRef], previousTip != tip else { continue }
            let unanswered = pushed.removeValue(forKey: headRef)
            let replaced = (unanswered?.replacedHeads ?? []).union([previousTip])
            // A forge head we never had locally is newer than this ref, as
            // when a fetch catches up with a collaborator's push.
            guard let pr = prs[headRef], pr.state == .open, pr.checks != .none || unanswered != nil,
                  let head = pr.headSHA, head != tip, replaced.contains(head) else { continue }
            pushed[headRef] = PushedCommit(tip: tip, replacedHeads: replaced.subtracting([tip]), observedAt: now())
        }
        pushedCommits[repoPath] = pushed.isEmpty ? nil : pushed
        showPushedCommits(repoPath: repoPath)
    }

    /// Publishes the forge's last answer again after a push or an expiry.
    private func showPushedCommits(repoPath: String) {
        guard let reported = reportedPRs[repoPath] else { return }
        let shown = showingPushedCommits(RepoPRSnapshot(prsByBranch: reported), repoPath: repoPath).prsByBranch
        guard shown != prsByRepoBranch[repoPath] else { return }
        prsByRepoBranch[repoPath] = shown
        for wt in currentWorktreeViews(repoPath: repoPath) {
            guard let info = infos[wt.path],
                  let pr = shown.values.first(where: { $0.number == info.number }), pr != info else { continue }
            infos[wt.path] = pr
        }
    }

    /// `snapshot` with CI running for pushes the forge has yet to catch up with.
    /// Forgets each push once the forge answers for it or its time runs out.
    private func showingPushedCommits(_ snapshot: RepoPRSnapshot, repoPath: String) -> RepoPRSnapshot {
        guard let pushed = pushedCommits[repoPath] else { return snapshot }
        var prs = snapshot.prsByBranch
        let waiting = pushed.filter { headRef, commit in
            guard !isExpired(commit),
                  let pr = prs[headRef], pr.state == .open, let head = pr.headSHA else { return false }
            return commit.replacedHeads.contains(head) || (head == commit.tip && pr.checks == .none)
        }
        for headRef in waiting.keys { prs[headRef] = prs[headRef]?.withChecks(.pending) }
        pushedCommits[repoPath] = waiting.isEmpty ? nil : waiting
        return RepoPRSnapshot(prsByBranch: prs)
    }

    private func isExpired(_ commit: PushedCommit) -> Bool {
        now().timeIntervalSince(commit.observedAt) >= Self.pushedCommitTimeout
    }

    private func clearOrigin(repoPath: String) {
        pushedCommits.removeValue(forKey: repoPath)
        reportedPRs.removeValue(forKey: repoPath)
        hostByRepo.removeValue(forKey: repoPath)
        originByRepo.removeValue(forKey: repoPath)
        prsByRepoBranch.removeValue(forKey: repoPath)
        guard let repo = getRepos().first(where: { $0.path == repoPath }) else { return }
        for worktree in repo.worktrees {
            clear(worktreePath: worktree.path)
        }
    }

    /// A config edit can also be an unrelated upstream change. Recheck Git
    /// before dropping published PRs and their notification baselines.
    private func resolveHost(_ path: String, generation: Int) async -> CachedHost? {
        let config = await OriginMetadataInspector.configSignature(repoPath: path)
        guard scheduler.isCurrent(path, generation: generation) else { return nil }
        if let cached = hostByRepo[path], cached.config == config { return cached }

        let origin: HostingOrigin?
        do {
            origin = try await detectHost(path)
        } catch {
            guard scheduler.isCurrent(path, generation: generation) else { return nil }
            logger.debug("host detect failed for \(path): \(String(describing: error))")
            if originByRepo[path] == nil {
                applySnapshot(RepoPRSnapshot(prsByBranch: [:]), repoPath: path, origin: nil)
            }
            scheduler.recordCompletion(path)
            return nil
        }
        let latest = await OriginMetadataInspector.configSignature(repoPath: path)
        guard scheduler.isCurrent(path, generation: generation) else { return nil }
        guard latest == config else {
            forcedRepoPaths.insert(path)
            return nil
        }
        if originByRepo[path] != origin {
            clearOrigin(repoPath: path)
            if let origin { originByRepo[path] = origin }
        }
        let host = CachedHost(origin: origin, config: config)
        hostByRepo[path] = host
        return host
    }

    private func performRepoFetch(repoPath: String, fetchGeneration: Int) async {
        defer {
            // An expired push ends here even if the poll never reached the forge.
            showPushedCommits(repoPath: repoPath)
            if scheduler.release(repoPath, generation: fetchGeneration) {
                if !forcedRepoPaths.isEmpty {
                    ticker?.pulse()
                }
            }
        }

        guard let host = await resolveHost(repoPath, generation: fetchGeneration) else { return }
        guard let origin = host.origin, origin.provider != .unsupported,
              let fetcher = fetcherFor(origin.provider) else {
            applySnapshot(RepoPRSnapshot(prsByBranch: [:]), repoPath: repoPath, origin: nil)
            scheduler.recordCompletion(repoPath)
            return
        }

        let views = currentWorktreeViews(repoPath: repoPath)
            .filter { Self.isFetchableBranch($0.branch) }
        // PR-1.3: head refs matched by tip commit last time join the hint
        // so GitLab's per-MR detail fan-out covers them too.
        let lastSnapshot = RepoPRSnapshot(prsByBranch: prsByRepoBranch[repoPath] ?? [:])
        let fallback = tipCommitFallback(repoPath: repoPath)
        let branchesOfInterest = Set(views.filter(\.hasRemote).map(\.prLookupBranch))
            .union(views.compactMap { matchedHeadRef(for: $0, in: lastSnapshot, fallback: fallback) })

        let result: Result<RepoPRSnapshot, Error>
        do {
            result = .success(try await fetcher.fetch(origin: origin, branchesOfInterest: branchesOfInterest))
        } catch {
            result = .failure(error)
        }

        guard let current = await resolveHost(repoPath, generation: fetchGeneration) else { return }
        guard current.origin == origin else {
            forcedRepoPaths.insert(repoPath)
            return
        }
        switch result {
        case .success(let snapshot):
            scheduler.recordSuccess(repoPath)
            applySnapshot(snapshot, repoPath: repoPath, origin: origin)
        case .failure(let error):
            logger.info("PR fetch failed for repo \(repoPath): \(String(describing: error))")
            // PR-7.10: preserve the last good snapshot for this origin.
            scheduler.recordFailure(repoPath)
        }
    }

    /// Distributes `snapshot` to each worktree of `repoPath`. When
    /// `origin` is nil the snapshot is treated as authoritatively
    /// empty (unsupported host) — every fetchable, pushed worktree
    /// is marked absent.
    private func applySnapshot(
        _ snapshot: RepoPRSnapshot,
        repoPath: String,
        origin: HostingOrigin?
    ) {
        let fallback = tipCommitFallback(repoPath: repoPath)
        reportedPRs[repoPath] = snapshot.prsByBranch
        // Events and observations below use the forge's own `snapshot`.
        let shown = showingPushedCommits(snapshot, repoPath: repoPath).prsByBranch
        for wt in currentWorktreeViews(repoPath: repoPath) {
            if !Self.isFetchableBranch(wt.branch) {
                clear(worktreePath: wt.path)
                continue
            }
            guard let headRef = matchedHeadRef(for: wt, in: snapshot, fallback: fallback),
                  let pr = snapshot.prsByBranch[headRef] else {
                // CONTEXT-101: a snapshot made without a hosting provider, or before the
                // remote branches are listed, is no evidence that a pull request is missing.
                if !wt.hasRemote {
                    markLocallyUnpushed(wt.path)
                    if origin != nil, knowsRemoteBranches(repoPath: repoPath) { onObservation?(wt.path, nil) }
                    continue
                }
                if infos[wt.path] != nil {
                    infos.removeValue(forKey: wt.path)
                }
                markAbsent(wt.path)
                if origin != nil { onObservation?(wt.path, nil) }
                continue
            }
            onObservation?(wt.path, pr)
            let prev = infos[wt.path]
            if let origin {
                reconcileAndFireTransitions(
                    worktreePath: wt.path,
                    current: pr,
                    origin: origin
                )
                transitionBaselines[wt.path]?.match = fallback.localTips[wt.branch].map {
                    BranchMatch(branch: wt.branch, tip: $0, headRef: headRef, remoteTip: fallback.remoteTips[headRef])
                }
            }
            let shownPR = shown[headRef] ?? pr
            if prev != shownPR {
                infos[wt.path] = shownPR
            }
            if absent.contains(wt.path) {
                absent.remove(wt.path)
            }
        }

        // Publish the per-branch view for the picker.
        if prsByRepoBranch[repoPath] != shown {
            prsByRepoBranch[repoPath] = shown
        }
    }

    private func markAbsent(_ worktreePath: String) {
        transitionBaselines.removeValue(forKey: worktreePath)
        // Set.insert is idempotent; the contains-check is only
        // here so an idempotent poll doesn't fire `@Observable`
        // notifications and re-render every SidebarView row.
        if !absent.contains(worktreePath) {
            absent.insert(worktreePath)
        }
    }

    private func markLocallyUnpushed(_ worktreePath: String) {
        transitionBaselines.removeValue(forKey: worktreePath)
        if infos[worktreePath] != nil {
            infos.removeValue(forKey: worktreePath)
        }
        if absent.contains(worktreePath) {
            absent.remove(worktreePath)
        }
    }

    private func hasRemoteBranch(repoPath: String, branch: String) -> Bool {
        guard let remoteBranchStore else { return true }
        return remoteBranchStore.hasRemote(repoPath: repoPath, branch: branch)
    }

    /// Until a repository's remote branches are listed, `hasRemoteBranch` is
    /// false for every branch, pushed or not.
    private func knowsRemoteBranches(repoPath: String) -> Bool {
        guard let remoteBranchStore else { return true }
        return remoteBranchStore.branchesByRepo[repoPath] != nil
    }

    private func reconcileAndFireTransitions(
        worktreePath: String,
        current: PRInfo,
        origin: HostingOrigin
    ) {
        let identity = PRTransitionIdentity(
            origin: origin,
            number: current.number
        )
        guard var baseline = transitionBaselines[worktreePath],
              baseline.identity == identity else {
            transitionBaselines[worktreePath] = MeaningfulTransitionBaseline(
                origin: origin,
                info: current
            )
            return
        }

        let previousState = baseline.state
        let previousChecks = baseline.checks
        let previousMergeable = baseline.mergeable
        let stateChanged = previousState != current.state
        let newChecksHead = baseline.checksHeadSHA != nil && current.headSHA != nil
            && baseline.checksHeadSHA != current.headSHA
        let newTerminalChecks = newChecksHead && (current.checks == .failure || current.checks == .success)
        let checksChanged = current.checks != .none
            && previousChecks.map { $0 != current.checks || newTerminalChecks } == true
        let mergeableChanged = current.mergeable != .unknown
            && previousMergeable.map { $0 != current.mergeable } == true

        baseline.state = current.state
        if current.checks != .none {
            baseline.checks = current.checks
            if let headSHA = current.headSHA { baseline.checksHeadSHA = headSHA }
        }
        if current.mergeable != .unknown {
            baseline.mergeable = current.mergeable
        }
        transitionBaselines[worktreePath] = baseline

        guard stateChanged || checksChanged || mergeableChanged else { return }
        guard let onTransition else { return }

        let common: [String: String] = [
            "pr_number": String(current.number),
            "pr_url": current.url.absoluteString,
            "provider": origin.provider.rawValue,
            "repo": origin.slug,
            "worktree": worktreePath,
        ]

        if stateChanged {
            var attrs = common
            attrs["from"] = previousState.rawValue
            attrs["to"] = current.state.rawValue
            attrs["pr_title"] = current.title
            let routable: RoutableEvent = (current.state == .merged) ? .prMerged : .prStateChanged
            onTransition(routable, worktreePath, attrs)
        }
        if checksChanged, let previousChecks {
            var attrs = common
            attrs["from"] = previousChecks.rawValue
            attrs["to"] = current.checks.rawValue
            attrs["head_sha"] = current.headSHA
            onTransition(.ciConclusionChanged, worktreePath, attrs)
        }
        if mergeableChanged, let previousMergeable {
            var attrs = common
            attrs["from"] = previousMergeable.rawValue
            attrs["to"] = current.mergeable.rawValue
            onTransition(.mergabilityChanged, worktreePath, attrs)
        }
    }

    /// Test seam.
    internal func detectAndFireTransitionsForTesting(
        worktreePath: String,
        previous: PRInfo?,
        current: PRInfo,
        origin: HostingOrigin
    ) {
        if let previous {
            transitionBaselines[worktreePath] = MeaningfulTransitionBaseline(
                origin: origin,
                info: previous
            )
        } else {
            transitionBaselines.removeValue(forKey: worktreePath)
        }
        reconcileAndFireTransitions(
            worktreePath: worktreePath,
            current: current,
            origin: origin
        )
    }
}

extension PRStatusStore {

    /// Branches wrapped in parens (`(detached)`, `(bare)`,
    /// `(unknown)`, `(unborn)`) are git sentinels — none of them
    /// correspond to a real `refs/heads/` value, so they can't
    /// appear in any PR snapshot.
    public nonisolated static func isFetchableBranch(_ branch: String) -> Bool {
        if branch.hasPrefix("(") && branch.hasSuffix(")") { return false }
        return !branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Local host detection performs Git repository setup before reading
    /// the origin URL, so File Provider-backed metadata can block it just
    /// like divergence probes. Finish before the 30-second replacement cap.
    nonisolated static func hostDetectionTimeout() -> Duration {
        .seconds(20)
    }

    /// Per-repo polling eligibility floor. Base value 60s: GitHub's GraphQL
    /// API has a separate 5,000-point hourly budget, and PR/CI/merge state
    /// changes on a minute scale, so a
    /// tighter cadence only burns quota — a 5s cadence exhausted the
    /// entire GraphQL budget on a single repo. Window focus and push
    /// events still `pulse()` an immediate fetch, so perceived
    /// freshness is unaffected. Ordinary polling visits four repositories per
    /// 30-second tick, so workspaces larger than eight repositories can revisit
    /// a repo later than this floor. Failures back off exponentially up to 300s
    /// so a `403` rate-limit rejection is eligible no more often than every five
    /// minutes. @spec PR-8.19
    nonisolated static func cadenceFor(failureStreak: Int) -> Duration {
        ExponentialBackoff.scale(
            base: .seconds(60),
            streak: failureStreak,
            cap: .seconds(300)
        )
    }

    package func routeTransitions(
        to dispatcher: TeamEventDispatcher,
        repos: @escaping @MainActor () -> [RepoEntry]
    ) {
        onTransition = { routable, subjectWorktreePath, attrs in
            let event = ChannelServerMessage.event(
                type: routable.wireType,
                attrs: attrs,
                body: routable.defaultBody(attrs: attrs)
            )
            do {
                try dispatcher.dispatchRoutableEvent(
                    event,
                    subjectWorktreePath: subjectWorktreePath,
                    repos: repos()
                )
            } catch {
                NSLog("[Graftty] dispatchRoutableEvent failed: %@", String(describing: error))
            }
        }
    }

    public func start(
        ticker: PollingTickerLike,
        getRepos: @escaping @MainActor () -> [RepoEntry]
    ) {
        stop()
        self.getRepos = getRepos
        self.ticker = ticker
        ticker.start { [weak self] in
            self?.tick()
        }
    }

    /// The headless host drives polls from its existing repository maintenance loop.
    func poll(getRepos: @escaping @MainActor () -> [RepoEntry]) {
        self.getRepos = getRepos
        tick()
    }

    public func stop() {
        ticker?.stop()
        ticker = nil
    }

    /// A pulse is an explicit "refresh now" signal (window focus, the
    /// add-worktree picker opening, a newly-pushed remote branch). It
    /// forces the *next* tick past the per-repo cadence gate so fresh
    /// data is fetched even while the background cadence sits in a long
    /// backoff (up to 300s) — otherwise the pulse would wake the ticker
    /// only to have the gate suppress the fetch, silently rendering
    /// stale PR data. The in-flight guard still applies, so a pulse
    /// can't stack a duplicate fetch on top of one already running.
    /// @spec PR-8.25
    public func pulse() {
        forceNextTick = true
        ticker?.pulse()
    }

    /// Force the next tick for one repository. Remote-ref scans use this path
    /// because a newly observed branch can make that repo eligible for PR/MR
    /// lookup without making unrelated repositories stale. @spec PR-8.28
    public func pulse(repoPath: String) {
        forcedRepoPaths.insert(repoPath)
        ticker?.pulse()
    }

    private func tick() {
        let force = forceNextTick
        forceNextTick = false
        let scopedForcePaths = forcedRepoPaths
        forcedRepoPaths.removeAll()
        let repos = getRepos()
        pruneStaleRepoState(currentRepoPaths: Set(repos.map(\.path)))

        // The existing project identity scan can supersede a live request
        // even before a config check runs. A nil key is also an observation.
        for repo in repos {
            if let previous = observedOriginKeys.updateValue(repo.originKey, forKey: repo.path),
               previous != repo.originKey {
                scheduler.invalidate(repo.path)
                hostByRepo.removeValue(forKey: repo.path)
                forcedRepoPaths.insert(repo.path)
            }
        }

        // Ask once more when a push's time runs out, even during a failure
        // backoff. The inferred status ends whether or not the forge answers.
        for (repoPath, pushed) in pushedCommits where pushed.values.contains(where: isExpired) {
            forcedRepoPaths.insert(repoPath)
        }

        let candidates = repos.filter {
            $0.isGitTracked
                && $0.worktrees.contains(where: { $0.state.hasOnDiskWorktree })
        }

        // An all-repo pulse retains its force-through-cadence semantics, but
        // joins repo-scoped pulses in the same bounded selection path.
        if force {
            forcedRepoPaths.formUnion(candidates.map(\.path))
        }

        forcedRepoPaths.formUnion(scopedForcePaths)
        let candidatePaths = Set(candidates.map(\.path))
        forcedRepoPaths.formIntersection(candidatePaths)

        let liveInFlightPaths = scheduler.liveKeys()
        let availableDispatches = scheduler.availableDispatchSlots()
        let forcedCandidates = candidates.filter {
            forcedRepoPaths.contains($0.path)
                && !liveInFlightPaths.contains($0.path)
        }
        let forcedBatch: [RepoEntry] = availableDispatches > 0
            ? forcedPollCursor.nextBatch(
                from: forcedCandidates,
                maximumCount: availableDispatches,
                path: \.path
            )
            : []
        let forcedBatchPaths = Set(forcedBatch.map(\.path))
        forcedRepoPaths.subtract(forcedBatchPaths)
        for repo in forcedBatch {
            dispatchRepoFetch(repoPath: repo.path, force: true)
        }

        let ordinaryBudget = availableDispatches - forcedBatch.count
        if ordinaryBudget > 0 {
            let ordinaryCandidates = candidates.filter {
                !forcedBatchPaths.contains($0.path)
                    && !liveInFlightPaths.contains($0.path)
            }
            let batch = scheduler.nextBatch(
                from: ordinaryCandidates,
                maximumCount: ordinaryBudget,
                path: \.path
            )
            for repo in batch {
                dispatchRepoFetch(repoPath: repo.path, force: false)
            }
        }

        // A single ticker wake can coalesce changes from more repositories
        // than fit in one batch. The completion path pulses the ticker to
        // drain the remainder only after a host-query slot becomes available,
        // preventing forced refreshes from filling the shared FIFO queue.
    }

    /// Drop bookkeeping for repos no longer in the model. Without
    /// this, the per-repo fetch slots and `hostByRepo` grow unbounded
    /// as the user adds and removes repos over a long-running
    /// session. @spec PR-8.22
    private func pruneStaleRepoState(currentRepoPaths: Set<String>) {
        scheduler.prune(keeping: currentRepoPaths)
        for path in observedOriginKeys.keys where !currentRepoPaths.contains(path) {
            observedOriginKeys.removeValue(forKey: path)
        }
        for repoPath in hostByRepo.keys where !currentRepoPaths.contains(repoPath) {
            hostByRepo.removeValue(forKey: repoPath)
        }
        for repoPath in prsByRepoBranch.keys where !currentRepoPaths.contains(repoPath) {
            prsByRepoBranch.removeValue(forKey: repoPath)
        }
        for repoPath in pushedCommits.keys where !currentRepoPaths.contains(repoPath) {
            pushedCommits.removeValue(forKey: repoPath)
        }
        for repoPath in reportedPRs.keys where !currentRepoPaths.contains(repoPath) {
            reportedPRs.removeValue(forKey: repoPath)
        }
        for repoPath in originByRepo.keys where !currentRepoPaths.contains(repoPath) {
            originByRepo.removeValue(forKey: repoPath)
        }
    }
}

private extension PRInfo {
    func withChecks(_ checks: Checks) -> PRInfo {
        PRInfo(number: number, title: title, url: url, state: state, checks: checks,
               mergeable: mergeable, headSHA: headSHA, fetchedAt: fetchedAt)
    }
}
