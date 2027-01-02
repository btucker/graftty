import Foundation
import GrafttyProtocol

@MainActor
final class HostMaintenance: WorktreeMonitorDelegate {
    weak var runtime: HeadlessHostRuntime?
    private let pollRepos: @MainActor () -> [RepoEntry]
    let handoff: AttentionFileHandoff
    let monitor = WorktreeMonitor(watchContents: true)
    var task: Task<Void, Never>?
    var portTask: Task<Void, Never>?
    var promptTask: Task<Void, Never>?
    var codexPromptTask: Task<Void, Never>?
    var resourceTask: Task<Void, Never>?
    /// Repositories with a reported change.
    var dirty: Set<String> = []
    /// Repositories due for a periodic check, with no reported change.
    var dueSweeps: Set<String> = []
    /// Worktrees whose index changed.
    var dirtyWorktrees: Set<String> = []
    /// Worktrees that were running in the previous pass.
    var runningWorktrees: Set<String> = []
    init(runtime: HeadlessHostRuntime, handoff: AttentionFileHandoff) {
        self.runtime = runtime
        self.handoff = handoff
        pollRepos = { [weak runtime] in
            guard let runtime, !runtime.isShuttingDown else { return [] }
            return runtime.state.repos
        }
        monitor.delegate = self
        runtime.prStatusStore.routeTransitions(to: runtime.controlPlatform.teamEventDispatcher, repos: pollRepos)
    }
    func start() {
        guard let runtime else { return }
        for repo in runtime.state.repos { monitor.installRepoWatchers(repo: repo); dirty.insert(repo.path) }
        resourceTask = Task { [weak self] in
            let sampler = HostResourceSampler()
            while !Task.isCancelled {
                guard let runtime = self?.runtime else { return }
                let active = runtime.state.repos.flatMap(\.worktrees).filter { $0.state == .running }.count
                var sample = await sampler.sample(diskPath: runtime.configuration.stateDirectory.path,
                    activeWorktrees: active, pendingOperations: runtime.busyPaths.count)
                guard !Task.isCancelled else { return }
                sample.pendingPlacements = runtime.placements.pendingCount
                sample.acceptingPlacements = runtime.drain == nil
                runtime.hostResources = sample
                try? await Task.sleep(for: .seconds(5))
            }
        }
        portTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let runtime = self?.runtime else { return }
                await runtime.refreshPortBindings()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        promptTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let runtime = self?.runtime else { return }
                await runtime.endFinishedPrompts()
                try? await Task.sleep(for: .seconds(1))
            }
        }
        codexPromptTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let runtime = self?.runtime else { return }
                _ = await runtime.codexPrompts.poll()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        task = Task { [weak self] in
            var iteration = 0
            while !Task.isCancelled {
                guard let self, self.runtime != nil else { return }
                await self.runPass(iteration: iteration)
                guard !Task.isCancelled else { return }
                iteration += 1
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
    /// Reported repository changes rescan everything. A changed index rescans
    /// only its worktree, and the periodic sweep skips closed worktrees except
    /// on every eighth sweep.
    func runPass(iteration: Int) async {
        guard let runtime else { return }
        try? runtime.consumeAttentionActivities(handoff: handoff)
        if iteration % 120 == 0 { dirty.formUnion(runtime.state.repos.map(\.path)) }
        else if iteration % 15 == 0 { dueSweeps.formUnion(runtime.state.repos.map(\.path)) }
        // Sweeps skip a worktree once it closes, so pick up its last edits now.
        let running = Set(runtime.state.repos.flatMap(\.worktrees).filter { $0.state == .running }.map(\.path))
        dirtyWorktrees.formUnion(runningWorktrees.subtracting(running))
        runningWorktrees = running
        let changed = dirty
        let sweeps = dueSweeps.subtracting(changed)
        // A full rescan covers every worktree in its repository.
        let worktrees = dirtyWorktrees.filter { path in
            runtime.state.repo(forWorktreePath: path).map { !changed.contains($0.path) } ?? false
        }
        dirty.removeAll()
        dueSweeps.removeAll()
        dirtyWorktrees.removeAll()
        for path in changed where await !refresh(path, runningOnly: false) { dirty.insert(path) }
        for path in sweeps where await !refresh(path, runningOnly: true) { dueSweeps.insert(path) }
        for path in worktrees {
            do { try await runtime.refreshWorktree(path) } catch { dirtyWorktrees.insert(path) }
        }
        guard !Task.isCancelled else { return }
        runtime.prStatusStore.poll(getRepos: pollRepos)
    }
    private func refresh(_ path: String, runningOnly: Bool) async -> Bool {
        guard let runtime else { return true }
        do { try await runtime.refreshRepository(path, runningOnly: runningOnly) } catch { return false }
        if let repo = runtime.state.repos.first(where: { $0.path == path }) { monitor.installRepoWatchers(repo: repo) }
        return true
    }
    func repositoryChanged(_ path: String) { dirty.insert(path) }
    func worktreeContentChanged(_ path: String) { dirtyWorktrees.insert(path) }
    func stop() { resourceTask?.cancel(); resourceTask = nil; runtime?.hostResources = nil; task?.cancel(); task = nil; portTask?.cancel(); portTask = nil; promptTask?.cancel(); promptTask = nil; codexPromptTask?.cancel(); codexPromptTask = nil; monitor.stopAll() }
    nonisolated func worktreeMonitorDidDetectChange(_ monitor: WorktreeMonitor, repoPath: String) {
        Task { @MainActor [weak self] in self?.repositoryChanged(repoPath) }
    }
    nonisolated func worktreeMonitorDidDetectOriginRefChange(_ monitor: WorktreeMonitor, repoPath: String) {
        Task { @MainActor [weak self] in self?.repositoryChanged(repoPath) }
    }
    nonisolated func worktreeMonitorDidDetectDeletion(_ monitor: WorktreeMonitor, worktreePath: String) { markWorktree(worktreePath) }
    nonisolated func worktreeMonitorDidDetectBranchChange(_ monitor: WorktreeMonitor, worktreePath: String) { markWorktree(worktreePath) }
    nonisolated func worktreeMonitorDidDetectContentChange(_ monitor: WorktreeMonitor, worktreePath: String) {
        Task { @MainActor [weak self] in self?.worktreeContentChanged(worktreePath) }
    }
    private nonisolated func markWorktree(_ path: String) {
        Task { @MainActor [weak self] in
            guard let self, let repo = self.runtime?.state.repo(forWorktreePath: path) else { return }
            self.dirty.insert(repo.path)
        }
    }
}

public extension HeadlessHostRuntime {
    func startMaintenance(handoff: AttentionFileHandoff = AttentionFileHandoff()) {
        guard maintenance == nil else { return }
        state.publishContextSnapshots(handoff: handoff)
        let coordinator = HostMaintenance(runtime: self, handoff: handoff)
        maintenance = coordinator
        coordinator.start()
        _ = InstalledAgents.shared.current()
    }

    internal func endFinishedPrompts() async {
        let observed = await openPrompts.observations(in: state)
        // Mutating `state` in place would republish every pane, even when no prompt ends.
        var updated = state
        guard updated.endPrompts(observed: observed) else { return }
        state = updated
        try? save()
    }

    func refreshRepository(_ path: String) async throws {
        try await refreshRepository(path, runningOnly: false)
    }

    /// `runningOnly` keeps a closed worktree's existing stats unless this scan
    /// finds that its refs moved. The monitor cannot see every repository's refs.
    internal func refreshRepository(_ path: String, runningOnly: Bool) async throws {
        guard let repo = state.repos.first(where: { $0.path == path }) else { throw HostRuntimeError.notFound("repository is not registered") }
        guard !busyPaths.contains(where: { $0 == path || $0.hasPrefix(path + "/") }), !repo.worktrees.contains(where: { busyPaths.contains($0.path) }) else {
            throw HostRuntimeError.busy("repository operations in progress")
        }
        let generation = operationGeneration
        let registered = try await GitWorktreeDiscovery.discover(repoPath: path, using: gitExecutor)
        // A vanished checkout can retain its Git registration when locked.
        // Treat it as absent so a dismissed row stays gone across refreshes.
        let discovered = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: registered.filter {
                    !$0.isLocked || FileManager.default.fileExists(atPath: $0.path)
                })
            }
        }
        let branches = try await RemoteBranchStore.makeDefaultList(executor: gitExecutor)(path)
        guard generation == operationGeneration, !busyPaths.contains(where: { $0 == path || $0.hasPrefix(path + "/") }),
              !repo.worktrees.contains(where: { busyPaths.contains($0.path) }) else { throw HostRuntimeError.busy("repository changed during discovery") }
        guard let ri = state.repos.firstIndex(where: { $0.path == path }) else { return }
        // Reconcile against the latest state, preserving pane and attention
        // mutations accepted while the read-only Git scans were suspended.
        let previousWorktrees = state.repos[ri].worktrees
        let previousDefaultBranchHint = state.repos[ri].defaultBranchHint
        let reconciled = WorktreeReconciler.reconcile(existing: previousWorktrees, discovered: discovered)
        state.repos[ri].worktrees = reconciled.merged
        state.repos[ri].defaultBranchHint = branches.defaultBranch ?? state.repos[ri].defaultBranchHint
        let previousRefs = remoteBranchStore.branchesByRepo[path]
        remoteBranchStore.recordSnapshot(branches, for: path)
        let previousBranches = Dictionary(uniqueKeysWithValues: previousWorktrees
            .filter { $0.state.hasOnDiskWorktree }.map { ($0.path, $0.branch) })
        let currentBranches = Dictionary(uniqueKeysWithValues: reconciled.merged
            .filter { $0.state.hasOnDiskWorktree }.map { ($0.path, $0.branch) })
        for (worktree, branch) in previousBranches where currentBranches[worktree] != branch {
            prStatusStore.clear(worktreePath: worktree)
        }
        if previousBranches != currentBranches || previousRefs?.upstreams != branches.upstreams
            || !branches.changedRemoteBranches(since: previousRefs).isEmpty {
            prStatusStore.pulse(repoPath: path)
        }
        if state.repos[ri].worktrees != previousWorktrees
            || state.repos[ri].defaultBranchHint != previousDefaultBranchHint {
            try save()
        }
        let refreshed = state.repos[ri]
        let baseMoved = previousRefs?.remoteTips != branches.remoteTips || refreshed.defaultBranchHint != previousDefaultBranchHint
        await refreshStats(for: refreshed.worktrees.filter {
            !runningOnly || baseMoved || $0.state == .running || worktreeStats[$0.path] == nil
                || previousBranches[$0.path] != $0.branch
                || previousRefs?.localTips[$0.branch] != branches.localTips[$0.branch]
        }, in: refreshed, branches: branches)
    }

    /// Recomputes one worktree from the repository's latest ref snapshot.
    internal func refreshWorktree(_ path: String) async throws {
        guard let repo = state.repo(forWorktreePath: path), let worktree = state.worktree(forPath: path) else { return }
        guard !busyPaths.contains(repo.path), !busyPaths.contains(path) else {
            throw HostRuntimeError.busy("worktree operation in progress")
        }
        guard let branches = remoteBranchStore.branchesByRepo[repo.path] else {
            return try await refreshRepository(repo.path, runningOnly: false)
        }
        await refreshStats(for: [worktree], in: repo, branches: branches)
    }

    private func refreshStats(for worktrees: [WorktreeEntry], in repo: RepoEntry, branches: RemoteBranchSnapshot) async {
        if let defaultBranch = repo.defaultBranchHint {
            let defaultIsASCII = defaultBranch.utf8.allSatisfy { $0 < 128 }
            let defaultRef = "origin/\(defaultBranch)"
            let defaultTip = defaultIsASCII ? branches.remoteTips[defaultBranch] : nil
            let hasSnapshotRefs = !branches.localBranches.isEmpty || !branches.remoteBranches.isEmpty
            // When for-each-ref succeeded and ASCII origin/<defaultBranch> is absent,
            // every per-worktree rev-list against origin/<defaultBranch> would fail.
            if !(defaultIsASCII && defaultTip == nil && hasSnapshotRefs) {
                let isShallow = await OffMainIO.run {
                    OriginMetadataInspector.isShallowRepository(repoPath: repo.path)
                }
                let statsCache = (isShallow == false) ? commitStatsCache : nil
                for worktree in worktrees where worktree.state.hasOnDiskWorktree {
                    let branchIsASCII = worktree.branch.utf8.allSatisfy { $0 < 128 }
                    let refs: UpstreamRefs
                    let resolvedRefs: UpstreamRefs?
                    if defaultIsASCII, branchIsASCII {
                        let hasBranchRemote = RemoteBranchStore.isEligibleLocalBranch(worktree.branch)
                            && worktree.branch != defaultBranch
                            && branches.branches.contains(worktree.branch)
                        let branchRef = hasBranchRemote ? "origin/\(worktree.branch)" : nil
                        refs = UpstreamRefs(defaultRef: defaultRef, branchRef: branchRef)
                        if let defaultTip, GitWorktreeStats.isObjectID(defaultTip) {
                            if branchRef != nil {
                                if let branchTip = branches.remoteTips[worktree.branch], GitWorktreeStats.isObjectID(branchTip) {
                                    resolvedRefs = UpstreamRefs(defaultRef: defaultTip, branchRef: branchTip)
                                } else {
                                    resolvedRefs = nil
                                }
                            } else {
                                resolvedRefs = UpstreamRefs(defaultRef: defaultTip)
                            }
                        } else {
                            resolvedRefs = nil
                        }
                    } else {
                        refs = await GitWorktreeStats.resolveUpstreamRefs(
                            worktreePath: worktree.path,
                            branch: worktree.branch,
                            defaultBranch: defaultBranch,
                            deadline: GitCommandDeadline(timeout: .seconds(5)),
                            using: gitExecutor
                        )
                        resolvedRefs = nil
                    }
                    let deadline = GitCommandDeadline(timeout: .seconds(5))
                    if let stats = try? await GitWorktreeStats.compute(
                        worktreePath: worktree.path,
                        upstreamRefs: refs,
                        deadline: deadline,
                        using: gitExecutor,
                        resolvedRefs: resolvedRefs,
                        cache: statsCache
                    ) {
                        if state.worktree(forPath: worktree.path)?.state.hasOnDiskWorktree == true {
                            worktreeStats[worktree.path] = stats.toWire()
                        } else {
                            commitStatsCache.remove(at: worktree.path)
                        }
                    }
                }
            }
        }
    }

    func repositoryInfo(path: String? = nil) async -> [RemoteRepositoryInfo] {
        var matchingRepositories: [RepoEntry] {
            guard let path else { return state.repos }
            return state.repos.filter { $0.path == path }
        }
        for repo in matchingRepositories where remoteBranchStore.branchesByRepo[repo.path] == nil {
            try? await refreshRepository(repo.path)
        }
        // Refresh may have discovered or removed worktree mounts.
        let worktreeRequests = prStatusStore.infos
        return matchingRepositories.map { repo in
            let snapshot = remoteBranchStore.branchesByRepo[repo.path] ?? RemoteBranchSnapshot()
            let localNames = Set(snapshot.localBranches.map(\.name))
            let requests = prStatusStore.prsByRepoBranch[repo.path] ?? [:]
            func describe(_ branch: BranchRef, source: RemoteRepositoryInfo.Branch.Source) -> RemoteRepositoryInfo.Branch {
                let mounted = repo.branchMountedPath(branch.name)
                let head = source == .local ? snapshot.upstreams[branch.name] ?? branch.name : branch.name
                let request = mounted.flatMap { worktreeRequests[$0] } ?? requests[head]
                return RemoteRepositoryInfo.Branch(name: branch.name, source: source, lastCommitDate: branch.lastCommitDate,
                    mountedWorktreeID: mounted, pullRequest: request.map { .init(number: $0.number, title: $0.title) })
            }
            let branches = snapshot.localBranches.map { branch in
                describe(branch, source: .local)
            } + snapshot.remoteBranches.filter { !localNames.contains($0.name) }.map { branch in
                describe(branch, source: .remoteOnly)
            }
            var info = RemoteRepositoryInfo(id: repo.path, displayName: repo.displayName, origin: origin,
                defaultBranchStatus: nil, branches: branches, originKey: repo.originKey)
            info.reservedWorktreeNames = repo.reservedWorktreeNames
            info.defaultAgentProvider = AgentPreference.currentHostDefault()
            info.installedAgents = InstalledAgents.shared.latest.map { Set($0.map(\.rawValue)) }
            info.supportsRunnerEnvironment = true
            info.supportsRunnerClaudeProfile = true
            return info
        }
    }

    func consumeAttentionActivities(handoff: AttentionFileHandoff = AttentionFileHandoff(), drainAll: Bool = false) throws {
        if let error = drainAttentionActivities(handoff: handoff, drainAll: drainAll).error { throw error }
    }

    /// Applies every event before it saves, so a failed save cannot hide a later prompt.
    internal func drainAttentionActivities(
        handoff: AttentionFileHandoff, drainAll: Bool
    ) -> (outcome: AttentionDrainOutcome, error: (any Error)?) {
        var outcome = AttentionDrainOutcome.readFailed
        do {
            var events: [AttentionFileActivityEvent] = []
            let files = try handoff.takeActivities(
                drainAll: drainAll, acceptingWorktree: { state.worktree(forPath: $0) != nil }
            ) { events.append($0) }
            for event in appliedPromptFiles.unapplied(events, from: files) {
                if applyAttentionActivity(event) { hasUnsavedAttention = true }
            }
            outcome = .saveFailed
            if hasUnsavedAttention {
                try save()
                hasUnsavedAttention = false
            }
            for event in events where event.publishesContextSnapshot {
                try? state.publishContextSnapshot(worktree: event.worktreePath, handoff: handoff)
            }
            try handoff.remove(files)
            appliedPromptFiles.forget(files)
            return (.saved, nil)
        } catch {
            return (outcome, error)
        }
    }

    /// Returns whether the state needs a save.
    private func applyAttentionActivity(_ event: AttentionFileActivityEvent) -> Bool {
        agentLiveness.recordFileActivity(event, in: state)
        switch event {
        case .prompt(let child):
            let before = state.persistenceRevision
            state.applyPromptHook(child.request, at: child.occurredAt)
            return state.persistenceRevision != before
        case .recap(let report):
            let churn = worktreeStats[report.worktree]?.measuredCodeChurn
            state.recordAgentRecap(report.recap, callerPath: report.worktree, reportedAt: report.reportedAt,
                                   callerAgentID: report.agentID, codeChurn: churn)
        case .response(let response):
            guard let index = state.indices(forWorktreePath: response.worktree) else { return false }
            state.repos[index.repo].worktrees[index.worktree].recordAgentResponse(response.response)
        case .stop(let stop):
            guard let index = state.indices(forWorktreePath: stop.worktree) else { return false }
            state.repos[index.repo].worktrees[index.worktree].recordTurnStop(agentID: stop.agentID)
            state.endStoppedTurnPrompts(callerAgentID: stop.agentID, runtime: stop.runtime, sessionID: stop.sessionID,
                paneSessionName: stop.paneSessionName, subagentsRunning: stop.subagentsRunning == true,
                agentsInFlight: stop.agentsInFlight, at: stop.stoppedAt)
            ControlRequestCore.recordStoppedTurn(callerPath: stop.worktree, runtime: stop.runtime,
                callerAgentID: stop.agentID, sessionID: stop.sessionID, paneSessionName: stop.paneSessionName,
                recap: stop.recap, stoppedAt: stop.stoppedAt, recapReportedAt: stop.recapReportedAt, turnID: stop.turnID,
                finalMessage: stop.finalMessage, platform: controlPlatform)
        case .progress(let progress):
            guard let index = state.indices(forWorktreePath: progress.worktree) else { return false }
            let userPrompted = state.repos[index.repo].worktrees[index.worktree].recordTurnProgress(
                input: progress.userInput, agentID: progress.agentID, sessionID: progress.sessionID,
                hookEvent: progress.hookEvent, paneSessionName: progress.paneSessionName ?? progress.inputPaneSessionName)
            if progress.clearsAttention {
                state.clearAgentAttention(callerPath: progress.worktree, callerAgentID: progress.agentID,
                    runtime: progress.runtime, sessionID: progress.sessionID,
                    userPrompted: userPrompted, ended: progress.endedPrompts, progressedAt: progress.progressedAt)
                state.observePromptWaiting(callerAgentID: progress.agentID, runtime: progress.runtime,
                    sessionID: progress.sessionID, paneSessionName: progress.paneSessionName)
            }
            // The socket hook does the same, but it is lost while the host restarts or is busy.
            if progress.hookEvent == .sessionStart, progress.runtime == .claude {
                state.clearSupersededSubagentAttention(callerAgentID: progress.agentID, runtime: progress.runtime,
                    sessionID: progress.sessionID, paneSessionName: progress.paneSessionName ?? progress.inputPaneSessionName,
                    progressedAt: progress.progressedAt)
            }
        }
        return true
    }
}
