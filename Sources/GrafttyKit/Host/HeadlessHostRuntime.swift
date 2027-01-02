import Foundation
import GrafttyProtocol

/// Shared model and operations for the headless executable. The main actor
/// serializes model changes; worktree leases prevent overlapping operations
/// from racing while Git or zmx awaits run off the actor.
@MainActor
public final class HeadlessHostRuntime {
    public let configuration: HostConfiguration
    var runnerUpdates: RunnerUpdateSettings?
    public let launcher: ZmxLauncher
    public internal(set) var state: AppState {
        didSet { onPanesChanged?() }
    }
    package var onPanesChanged: (@MainActor () -> Void)?
    let terminals: any HostTerminalDriver
    let inbox: TeamInbox
    let presence: TeamPresenceStorage
    /// Captured before dispatch so tests can observe the actual presence read.
    @TaskLocal static var presenceRecordsReader: @Sendable (TeamPresenceStorage) throws -> [TeamPresenceRecord] = {
        try $0.listAll()
    }
    let recaps = AttentionRecapCoordinator()
    let attentionAnswerDeduplicator = AttentionAnswerDeduplicator()
    var projectSetup = PairedProjectSetup.shared
    let agentSetup: HostAgentSetup
    let portScanner: PortScanner
    let logPIDCache = ZmxPIDLookup.LogPIDCache()
    /// Reads what a session is running. Tests replace it.
    lazy var sessionForegroundProcess: @MainActor (String) async -> PaneForegroundProcess = { [launcher, terminals] session in
        // zmx empties a session's log at 2 MB, which drops the PID it wrote there once.
        let live = try? await terminals.sessionInventory()?.pids[session]
        guard let pid = live ?? ZmxPIDLookup.shellPID(logFile: launcher.logFile(forSession: session), sessionName: session) else { return .unknown }
        return .read(rootPID: pid)
    }
    let historySync = WorktreeHistorySyncCache()
    var portScanInFlight = false
    var portScanWaiters: [CheckedContinuation<Void, Never>] = []
    var registeredPortSessions: [PaneSlotID: String] = [:]
    var portBindingSessions: [PaneSlotID: String] = [:]
    var portBindingsByPane: [PaneSlotID: [PortBinding]] = [:]
    var projectIconRefreshTask: Task<Void, Never>?
    var originKeysCheckedAtByRepo: [String: Date] = [:]
    var projectIcons: [UUID: HostProjectIcon] = [:]
    var projectIconLoads: [UUID: HostProjectIconLoad] = [:]
    var busyPaths: Set<String> = []
    let devContainers: DevContainerPreparer
    let placements: HostPlacementLedger
    let skillTransfers: RemoteSkillTransferReceiver
    public var mcpProfiles: MCPProfileService?
    var placementTasks: [UUID: Task<Void, Never>] = [:]
    var isShuttingDown = false
    /// `graftty worktree add` / `remove` operations, shared with the Mac app.
    let worktreeCreations = CLIWorktreeCreationStore()
    let worktreeRemovals = CLIWorktreeRemovalStore()
    /// Provider hook busy/idle state per pane session, fed by the shared
    /// control core. The headless host does not poll `claude agents`.
    let agentLiveness = ClaudeSessionRegistry()
    private(set) lazy var openPrompts = OpenPromptMonitor(presence: presence)
    lazy var codexPrompts: CodexPromptMonitor = {
        let monitor = CodexPromptMonitor(storage: CodexAppServerSessionStorage(rootDirectory: presence.rootDirectory))
        monitor.onSweep = { [weak self] in
            guard let self else { return }
            ControlRequestCore.applyCodexPrompts($0, platform: self.controlPlatform)
        }
        return monitor
    }()
    var installedAgents = InstalledAgents.shared
    private let teamEventRoutingPreferencesProvider: @Sendable () -> TeamEventRoutingPreferences
    lazy var controlPlatform = HeadlessControlPlatform(
        runtime: self,
        preferencesProvider: teamEventRoutingPreferencesProvider
    )
    var deliveryTask: Task<Void, Never>?
    package var remoteTeamMembers: (@MainActor @Sendable () async -> [TeamListMember])?
    public var remoteTeamSender: (@MainActor @Sendable (TeamSendRequest) async -> ResponseMessage)?
    var maintenance: HostMaintenance?
    /// An applied agent event whose save failed. A retry may change nothing, but the event still needs a save.
    var hasUnsavedAttention = false
    var appliedPromptFiles = AppliedPromptFiles()
    let remoteBranchStore = RemoteBranchStore()
    lazy var prStatusStore = PRStatusStore(remoteBranchStore: remoteBranchStore)
    let commitStatsCache: GitCommitStatsCache
    let gitExecutor: CLIExecutor?
    var operationGeneration: UInt64 = 0
    var worktreeStats: [String: WorktreeWireStats] = [:]
    public internal(set) var hostResources: HostResourceSnapshot?
    public var origin: WorktreeOrigin?
    /// The runner's current Tailcat endpoint, reported to authenticated clients.
    public var tailcatEndpointProvider: (@MainActor @Sendable () -> TailcatEndpoint?)?
    let previewStore: RemoteOpenStore
    lazy var previewReload = FilePreviewLiveReload(store: previewStore)
    var previewPublications: [PaneSlotID: Task<ResponseMessage, Never>] = [:]
    var pendingPreviews: [PaneSlotID: UUID] = [:]
    public var displayOwnershipStore: SessionDisplayOwnershipStore?

    public init(configuration: HostConfiguration, terminals: (any HostTerminalDriver)? = nil,
                initialState: AppState? = nil, portScanner: PortScanner? = nil,
                agentSetup: HostAgentSetup? = nil, devContainers: DevContainerPreparer? = nil,
                gitExecutor: CLIExecutor? = nil,
                teamEventRoutingPreferencesProvider: (@Sendable () -> TeamEventRoutingPreferences)? = nil,
                monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) throws {
        self.gitExecutor = gitExecutor
        let stateDirectory = configuration.stateDirectory
        self.teamEventRoutingPreferencesProvider = teamEventRoutingPreferencesProvider ?? {
            HostConfiguration.loadTeamEventRoutingPreferences(stateDirectory: stateDirectory)
        }
        self.commitStatsCache = GitCommitStatsCache(monotonicNow: monotonicNow)
        placements = try HostPlacementLedger(fileURL: configuration.stateDirectory.appendingPathComponent("placements.json"))
        skillTransfers = RemoteSkillTransferReceiver(directory: configuration.stateDirectory.appendingPathComponent("agent-skills"))
        self.devContainers = devContainers ?? DevContainerPreparer(profileDirectory: configuration.stateDirectory.appendingPathComponent("agent-profiles"))
        previewStore = RemoteOpenStore(previewDirectory: configuration.stateDirectory.appendingPathComponent("WorktreePreviews"))
        self.configuration = configuration
        runnerUpdates = .container(state: configuration.stateDirectory)
        self.portScanner = portScanner ?? PortScanner()
        self.agentSetup = agentSetup ?? HostAgentSetup(configuration: configuration)
        launcher = ZmxLauncher(executable: configuration.zmxExecutable, zmxDir: configuration.zmxDirectory)
        self.terminals = terminals ?? ZmxHostTerminalDriver(launcher: launcher)
        state = try initialState ?? AppState.load(from: configuration.stateDirectory)
        if initialState == nil {
            WorktreeAgentLaunchCommand.pruneUnreferencedImages(state: state, stateDirectory: configuration.stateDirectory)
        }
        inbox = TeamInbox(rootDirectory: configuration.stateDirectory.appendingPathComponent("team-inbox"))
        presence = TeamPresenceStorage(rootDirectory: configuration.stateDirectory.appendingPathComponent("teams"))
    }

    func save() throws { try state.save(to: configuration.stateDirectory, historySync: historySync) }

    func indices(_ path: String) throws -> (repo: Int, worktree: Int) {
        guard let indices = state.indices(forWorktreePath: path) else { throw HostRuntimeError.notFound("worktree is not registered: \(path)") }
        return indices
    }

    func acquire(_ path: String) throws {
        guard !busyPaths.contains(path) else { throw HostRuntimeError.busy("worktree operation in progress: \(path)") }
        busyPaths.insert(path)
        operationGeneration &+= 1
    }

    public func registerRepository(_ rawPath: String) async throws -> RepoEntry {
        let path = CanonicalPath.canonicalize(URL(fileURLWithPath: rawPath).standardizedFileURL.path)
        try acquire(path)
        defer { busyPaths.remove(path) }
        let discovered = try await GitWorktreeDiscovery.discover(repoPath: path)
        // Normalize linked-checkout registrations to Git's main checkout.
        guard let main = discovered.first else { throw HostRuntimeError.invalid("repository has no worktrees") }
        let canonical = main.path
        if let repo = state.repos.first(where: { $0.path == canonical }) { return repo }
        let repo = RepoEntry(path: canonical, displayName: URL(fileURLWithPath: canonical).lastPathComponent,
            worktrees: discovered.map { WorktreeEntry(path: $0.path, branch: $0.branch) }, defaultBranchHint: main.branch)
        let previous = state
        state.addRepo(repo)
        do { try save() } catch { state = previous; throw error }
        return repo
    }

    public func restore() async throws {
        for record in placements.retainedRecords where record.state == .created && record.environment?.mcpConfigured == true {
            guard FileManager.default.fileExists(atPath: record.intent.worktreePath),
                  let grants = record.intent.devContainer?.mcpGrants else { continue }
            guard let mcpProfiles else { throw HostRuntimeError.invalid("Managed MCP profile service is unavailable") }
            _ = try mcpProfiles.prepare(operationID: record.operationID, configurations: grants.map { .init(parent: record.owner, scope: $0) })
        }
        let live = try await terminals.sessions()
        for ri in state.repos.indices {
            for wi in state.repos[ri].worktrees.indices {
                let path = state.repos[ri].worktrees[wi].path
                guard FileManager.default.fileExists(atPath: path) else {
                    state.repos[ri].worktrees[wi].state = .stale
                    continue
                }
                guard state.repos[ri].worktrees[wi].state == .running else { continue }
                state.repos[ri].worktrees[wi].ensurePaneSessionsForRunningRestore()
                for slot in state.repos[ri].worktrees[wi].splitTree.allLeaves {
                    let session = state.repos[ri].worktrees[wi].ensurePaneSession(for: slot)
                    let name = launcher.sessionName(for: session)
                    // A surviving daemon needs no new startup attach. Remote
                    // clients will attach when they choose this pane.
                    if !live.contains(name), let agent = state.repos[ri].worktrees[wi].agents.first(where: { $0.paneSlotID == slot && $0.status != .closed }) {
                        state.repos[ri].worktrees[wi].recordManagedSessionEnd(slot: slot, reason: "Terminal process was absent after restart",
                            preserveView: !agent.isBoundedAssignment, ending: .hostStopped)
                        if !agent.isBoundedAssignment { continue }
                        state.repos[ri].worktrees[wi].splitTree = state.repos[ri].worktrees[wi].splitTree.removing(slot)
                        state.repos[ri].worktrees[wi].clearPaneSession(for: slot)
                        if state.repos[ri].worktrees[wi].splitTree.leafCount == 0 { state.repos[ri].worktrees[wi].state = .closed }
                        _ = state.repos[ri].worktrees[wi].ensurePrimaryPane()
                        continue
                    }
                    if !live.contains(name) {
                        try await terminals.start(spawn(session: session, path: path))
                    }
                }
            }
        }
        try save()
        await AgentControl.reconcileOutbox(platform: controlPlatform)
        await refreshPortBindings()
    }

    /// Runs once the control socket accepts provider hooks. A draining host refuses new panes,
    /// so a restart there could only close the retained session.
    public func resumeHostStoppedConversations() async {
        guard drain == nil else { return }
        await AgentControl.resumeHostStoppedConversations(platform: controlPlatform)
    }

    public func openWorktree(_ path: String, command: String? = nil, selectTab: Bool = true,
                             sourcePaneSessionName: String? = nil,
                             launchPrompt: WorktreeHistory.LaunchPrompt? = nil) async throws -> String {
        try acquire(path)
        defer { busyPaths.remove(path) }
        return try await openUnlocked(path, command: command, selectTab: selectTab,
            sourcePaneSessionName: sourcePaneSessionName, launchPrompt: launchPrompt)
    }

    func openUnlocked(_ path: String, command: String? = nil, selectTab: Bool = true,
                      sourcePaneSessionName: String? = nil,
                      launchPrompt: WorktreeHistory.LaunchPrompt? = nil) async throws -> String {
        let initialIndex = try indices(path)
        let initialWorktree = state.repos[initialIndex.repo].worktrees[initialIndex.worktree]
        guard FileManager.default.fileExists(atPath: path) else { throw HostRuntimeError.notFound("worktree directory is missing") }
        if initialWorktree.state == .running, let slot = initialWorktree.splitTree.allLeaves.first,
           let session = initialWorktree.paneSessions[slot] { return launcher.sessionName(for: session) }
        let initialSize = startupWindowSize(from: sourcePaneSessionName ?? startupSession(in: state.selectedWorktreePath))
        let managed = initialWorktree.agents.first { $0.status == .starting && $0.paneSlotID != nil }
        let slot = managed?.paneSlotID ?? PaneSlotID()
        let session = managed?.paneSessionID ?? PaneSessionID()
        let index = try indices(path)
        var worktree = state.repos[index.repo].worktrees[index.worktree]
        worktree.recordPaneSession(session, for: slot)
        worktree.bindExpectedLaunch(to: session)
        if let launchPrompt { worktree.expectLaunchPrompt(launchPrompt, in: session) }
        worktree.splitTree = SplitTree(root: .leaf(slot))
        worktree.focusedPaneSlotID = slot
        worktree.primaryPaneSlotID = slot
        worktree.state = .running
        let previous = state
        state.repos[index.repo].worktrees[index.worktree] = worktree
        if selectTab { state.selectedWorktreePath = path }
        do { try save() } catch { state = previous; throw error }
        do { try await terminals.start(spawn(session: session, path: path, command: command, initialWindowSize: initialSize)) }
        catch {
            await rollbackReservedPane(path: path, slot: slot, session: session, reason: error.localizedDescription)
            throw error
        }
        await refreshPortBindings()
        return launcher.sessionName(for: session)
    }

    public func splitPane(target: String, direction: PaneControlRequest.SplitDirection, command: String? = nil,
                          managedAgent: ManagedAgent? = nil, selectTab: Bool = true,
                          sourcePaneSessionName: String? = nil,
                          launchPrompt: WorktreeHistory.LaunchPrompt? = nil) async throws -> String {
        let (path, slot) = try resolve(target)
        try acquire(path)
        defer { busyPaths.remove(path) }
        let newSlot = managedAgent?.paneSlotID ?? PaneSlotID()
        let session = managedAgent?.paneSessionID ?? PaneSessionID()
        let index = try indices(path)
        var worktree = state.repos[index.repo].worktrees[index.worktree]
        let sourceSession = worktree.paneSessions[slot].map { launcher.sessionName(for: $0) }
        let initialSize = startupWindowSize(from: sourcePaneSessionName ?? sourceSession)
        worktree.recordPaneSession(session, for: newSlot)
        if let launchPrompt { worktree.expectLaunchPrompt(launchPrompt, in: session) }
        let axis: SplitDirection = direction == .left || direction == .right ? .horizontal : .vertical
        worktree.splitTree = direction == .left || direction == .up
            ? worktree.splitTree.insertingBefore(newSlot, at: slot, direction: axis)
            : worktree.splitTree.inserting(newSlot, at: slot, direction: axis)
        if selectTab { worktree.focusedPaneSlotID = newSlot }
        else { worktree.splitTree = worktree.splitTree.withZoom(state.repos[index.repo].worktrees[index.worktree].splitTree.zoomed) }
        let previous = state
        state.repos[index.repo].worktrees[index.worktree] = worktree
        do { try save() } catch { state = previous; throw error }
        do { try await terminals.start(spawn(session: session, path: path, command: command, initialWindowSize: initialSize)) }
        catch {
            await rollbackReservedPane(path: path, slot: newSlot, session: session, reason: error.localizedDescription)
            throw error
        }
        await refreshPortBindings()
        return launcher.sessionName(for: session)
    }

    private func rollbackReservedPane(path: String, slot: PaneSlotID, session: PaneSessionID, reason: String) async {
        let name = launcher.sessionName(for: session)
        try? await terminals.kill(name)
        let stillLive = (try? await terminals.sessions().contains(name)) ?? true
        guard let index = state.indices(forWorktreePath: path) else { return }
        var worktree = state.repos[index.repo].worktrees[index.worktree]
        if !stillLive {
            worktree.splitTree = worktree.splitTree.removing(slot)
            worktree.clearPaneSession(for: slot)
            if worktree.splitTree.leafCount == 0 { worktree.state = .closed }
            if worktree.focusedPaneSlotID == slot { worktree.focusedPaneSlotID = worktree.splitTree.allLeaves.first }
            _ = worktree.ensurePrimaryPane()
        }
        if let ai = worktree.agents.firstIndex(where: { $0.paneSlotID == slot }) {
            let previous = worktree.agents[ai]
            worktree.agents[ai].launchFailed(reason: reason)
            worktree.updateEndNotice(previous: previous, current: worktree.agents[ai])
            if stillLive { worktree.agents[ai].processObservation = .disconnected }
            else { worktree.agents[ai].paneSlotID = nil }
        }
        state.repos[index.repo].worktrees[index.worktree] = worktree
        try? save()
    }

    func runningWork(in target: String) async throws -> PaneRunningWork? {
        let (path, slot) = try resolve(target)
        let process = await sessionForegroundProcess(target)
        let agent = state.worktree(forPath: path)?.agents.first { $0.paneSlotID == slot && $0.status != .closed }
        switch process {
        case .idle: return nil
        case .running(let name): return PaneRunningWork(name: agent?.name ?? name)
        case .unknown: return agent.map { PaneRunningWork(name: $0.name) }
        }
    }

    public func closePane(target: String) async throws {
        let (path, slot) = try resolve(target)
        if state.worktree(forPath: path)?.agents.contains(where: { $0.paneSlotID == slot && $0.status != .closed }) == true {
            try await AgentControl.interruptSession(path: path, slot: slot, platform: controlPlatform)
            return
        }
        try await closePaneSession(target: target)
    }

    /// The managed adapter archives first and calls this effect without re-entering the lifecycle transition.
    func closePaneSession(target: String, terminating: ManagedAgent? = nil) async throws {
        let (path, slot) = try resolve(target)
        try acquire(path)
        defer { busyPaths.remove(path) }
        try await terminals.kill(target)
        guard try await !terminals.sessions().contains(target) else {
            throw HostRuntimeError.invalid("Terminal session is still running")
        }
        let index = try indices(path)
        var worktree = state.repos[index.repo].worktrees[index.worktree]
        if let terminating { try worktree.recordTermination(terminating) }
        else { worktree.recordManagedSessionEnd(slot: slot, reason: "Terminal session ended") }
        worktree.splitTree = worktree.splitTree.removing(slot)
        worktree.clearPaneSession(for: slot)
        worktree.paneAttention[slot] = nil
        if worktree.focusedPaneSlotID == slot { worktree.focusedPaneSlotID = worktree.splitTree.allLeaves.first }
        _ = worktree.ensurePrimaryPane()
        if worktree.splitTree.leafCount == 0 { worktree.state = .closed }
        state.repos[index.repo].worktrees[index.worktree] = worktree
        try save()
        await refreshPortBindings()
    }

    /// Creates a linked worktree and starts its first pane, as a paired
    /// client's worktree-management request does.
    public func createWorktree(repository: String, name: String, branch: String,
        existing: Bool = false, remoteOnly: Bool = false, command: String? = nil, relativeGitPaths: Bool = false,
        prepareEnvironment: (@MainActor @Sendable (String) async throws -> Void)? = nil) async throws -> (path: String, session: String) {
        guard !isShuttingDown, placements.drain == nil else { throw HostRuntimeError.busy("Host is shutting down or draining") }
        guard let repo = state.repos.first(where: { $0.path == repository }) else { throw HostRuntimeError.notFound("repository is not registered") }
        // Validate the name before probing the destination it names.
        if let error = WorktreeCreationInput.validationError(worktreeName: name, branchName: branch, existing: existing) {
            throw HostRuntimeError.invalid(error)
        }
        let selection: BranchSelection = existing ? .useExisting(name: branch, source: remoteOnly ? .remoteOnly : .local) : .createNew(name: branch)
        let path = AppState.linkedWorktreePath(repoPath: repo.path, worktreeName: name)
        // The paired-client envelope has always reported a tracked
        // destination as an invalid one.
        if state.worktree(forPath: path) != nil { throw HostRuntimeError.invalid("worktree destination already exists or is invalid") }
        if let error = creationDestinationError(worktreePath: path, repo: repo) { throw HostRuntimeError.invalid(error) }
        switch state.insertCreatingWorktree(repoPath: repo.path, worktreeName: name, branch: selection) {
        case .success: try? save()
        case .failure(let error): throw HostRuntimeError.invalid(error.userMessage ?? "could not begin worktree creation")
        }
        let session = try await finishCreatingWorktree(CLIWorktreeCreationPlan(repoPath: repo.path, worktreePath: path,
            branch: selection, base: nil, initialCommand: command, agentRuntime: nil),
            relativeGitPaths: relativeGitPaths, prepareEnvironment: prepareEnvironment)
        return (path, session)
    }

    /// Rejects destinations the placeholder check cannot see: an existing
    /// directory or a symlink anywhere under `.worktrees`.
    func creationDestinationError(worktreePath path: String, repo: RepoEntry) -> String? {
        guard !isShuttingDown, placements.drain == nil else { return "Host is shutting down or draining" }
        let container = (repo.path as NSString).appendingPathComponent(".worktrees")
        guard path.hasPrefix(container + "/"), !FileManager.default.fileExists(atPath: path) else {
            return "worktree destination already exists or is invalid"
        }
        // Reject existing symlink parents, including .worktrees itself.
        var ancestor = (path as NSString).deletingLastPathComponent
        while ancestor.hasPrefix(container) {
            if let attributes = try? FileManager.default.attributesOfItem(atPath: ancestor),
               attributes[.type] as? FileAttributeType == .typeSymbolicLink {
                return "worktree destination contains a symlink"
            }
            let parent = (ancestor as NSString).deletingLastPathComponent
            if parent == ancestor { break }
            ancestor = parent
        }
        return nil
    }

    /// Phase two for a `.creating` row: Git, then the first pane. A Git
    /// failure retains a stale diagnostic row; a pane failure leaves it closed.
    func finishCreatingWorktree(_ plan: CLIWorktreeCreationPlan, relativeGitPaths: Bool = false,
        prepareEnvironment: (@MainActor @Sendable (String) async throws -> Void)? = nil) async throws -> String {
        let path = plan.worktreePath
        let operationID = state.worktree(forPath: path)?.creationProgress?.operationID
        do { try acquire(path) } catch {
            state.transitionCreation(at: path, to: .failed, error: error.localizedDescription, operationID: operationID)
            try? save()
            throw error
        }
        defer { busyPaths.remove(path) }
        do {
            if let peer = RunnerClaudeSetup.client, let index = try? indices(path), prepareEnvironment == nil,
               let revision = try RunnerClaudeProfile.selectedRevision(root: configuration.claudeProfileDirectory,
                   repository: state.repos[index.repo].id, peer: peer) {
                let directory = configuration.claudeProfileDirectory.appendingPathComponent(state.repos[index.repo].id.uuidString).appendingPathComponent(revision)
                guard FileManager.default.isExecutableFile(atPath: directory.appendingPathComponent("bin/claude").path) else {
                    throw RemoteSkillError("The runner's selected Claude profile is missing or damaged. Copy the profile again.")
                }
                state.repos[index.repo].worktrees[index.worktree].runnerClaudeRevision = revision
            }
            if let agent = plan.agentRuntime { try await agentSetup.ensure(agent) }
            guard !isShuttingDown, placements.drain == nil else { throw HostRuntimeError.busy("Host is shutting down or draining") }
            let startPoint = await GitWorktreeAdd.startPoint(for: plan.branch, base: plan.base, repoPath: plan.repoPath)
            state.transitionCreation(at: path, to: .git, operationID: operationID)
            try? save()
            try await GitWorktreeAdd.add(repoPath: plan.repoPath, worktreePath: path, branch: plan.branch,
                startPoint: startPoint, relativePaths: relativeGitPaths, onOutput: { [self] output in
                    state.recordCreationOutput(output, at: path, operationID: operationID)
                    try? save()
                })
        } catch {
            state.transitionCreation(at: path, to: .failed, error: WorktreeCreationError(gitAddFailure: error).userMessage ?? error.localizedDescription, operationID: operationID)
            try? save()
            throw error
        }
        state.transitionCreation(at: path, to: .startingPane, operationID: operationID)
        do {
            try save() // Retain successful Git creation even if shell startup fails.
        } catch {
            closeCreatingRow(path)
            state.transitionCreation(at: path, to: .failed, error: error.localizedDescription, operationID: operationID)
            try? save()
            throw error
        }
        if let handoff = maintenance?.handoff {
            try? state.publishContextSnapshot(worktree: path, handoff: handoff)
        }
        if let repo = state.repo(forWorktreePath: path) {
            TeamMembershipEvents.fireJoined(repo: repo, joinerWorktreePath: path, dispatcher: controlPlatform.teamEventDispatcher)
        }
        do {
            try Task.checkCancellation()
            try await prepareEnvironment?(path)
            try Task.checkCancellation()
            guard !isShuttingDown, placements.drain == nil else { throw HostRuntimeError.busy("Host is shutting down or draining") }
            let session = try await openUnlocked(path, command: plan.initialCommand, selectTab: plan.selectTab ?? true,
                sourcePaneSessionName: plan.sourcePaneSessionName ?? startupSession(in: plan.sourceWorktreePath))
            state.transitionCreation(at: path, to: .ready, operationID: operationID)
            try? save()
            return session
        } catch {
            closeCreatingRow(path)
            state.transitionCreation(at: path, to: .failed, error: error.localizedDescription, operationID: operationID)
            try? save()
            throw error
        }
    }

    /// A worktree Git created whose first pane did not start stays registered, closed.
    private func closeCreatingRow(_ path: String) {
        guard let index = state.indices(forWorktreePath: path),
              state.repos[index.repo].worktrees[index.worktree].state == .creating else { return }
        state.repos[index.repo].worktrees[index.worktree].state = .closed
        try? save()
    }

    struct WorktreeRemovalGuardRejection: Error {
        let error: WorktreeRemovalError
    }

    /// Removes a linked worktree. The row reads `.deleting` while Git runs
    /// and gets its prior state back if Git refuses. Git's and the final
    /// save's errors are thrown unchanged, so each caller keeps its own wire:
    /// `graftty worktree remove` and the paired-client envelope map them to
    /// the Mac's failure responses. `pruneVanished` is GIT-4.13: when Git
    /// refuses a worktree whose directory is already gone, attempt a prune
    /// and report a dismissal. Git can retain a locked registration.
    /// `beforeGitRemove` runs after any dev-container stop and immediately
    /// before Git worktree deletion so pin / `--if-merged` guards cannot be
    /// bypassed while awaiting container stop.
    func removeWorktree(
        _ path: String,
        force: Bool,
        endProcesses: [DetachedProcess] = [],
        pruneVanished: Bool = false,
        beforeGitRemove: (@MainActor () async -> WorktreeRemovalError?)? = nil
    ) async throws -> WorktreeRemovalOutcome {
        let index = try indices(path)
        let repo = state.repos[index.repo]
        let worktree = repo.worktrees[index.worktree]
        guard path != repo.path else { throw HostRuntimeError.invalid("cannot delete the main checkout") }
        try acquire(path)
        defer { busyPaths.remove(path) }
        let placement = placements.record(for: path)
        let containerID: String?
        if let placement, placement.intent.devContainer != nil {
            // Refuse an already-dirty deletion before interrupting its running processes.
            if !force, FileManager.default.fileExists(atPath: path) {
                guard let porcelain = await WorktreeGitStatus.capturePorcelainZ(at: path) else {
                    throw HostRuntimeError.invalid("could not verify working tree status")
                }
                if !porcelain.isEmpty {
                    throw GitWorktreeRemove.Error.gitFailed(
                        exitCode: 128,
                        stderr: "Worktree contains modified or untracked files; use --force to delete it"
                    )
                }
            }
            if let retained = placement.environment?.containerID { containerID = retained }
            else { containerID = try await devContainers.findPlacementContainer(operationID: placement.operationID, workspace: path) }
        } else { containerID = nil }
        let restartContainer: Bool
        if let containerID { restartContainer = try await devContainers.stopForDeletion(containerID: containerID) }
        else { restartContainer = false }
        var priorState = worktree.state
        var markedDeleting = false
        var dismissed = false
        let sessionNames = Set(worktree.paneSessions.values.map(ZmxLauncher.sessionName(for:)))
        let detached = await WorktreeProcesses.DetachedCleanup(worktreePath: path, sessionNames: sessionNames, ending: endProcesses)
        do {
            // Preflight and Docker suspend. Revalidate removal guards after
            // container stop and before touching `.deleting` or running Git.
            if let rejection = await beforeGitRemove?() {
                throw WorktreeRemovalGuardRejection(error: rejection)
            }
            // Another worktree can be deleted or reordered while this path is
            // leased, invalidating its old index.
            let current = try indices(path)
            priorState = state.repos[current.repo].worktrees[current.worktree].state
            state.repos[current.repo].worktrees[current.worktree].state = .deleting
            markedDeleting = true
            try? save()
            try await GitWorktreeRemove.remove(repoPath: repo.path, worktreePath: path, force: force)
        } catch GitWorktreeRemove.Error.gitFailed where pruneVanished && !FileManager.default.fileExists(atPath: path) {
            try? await GitWorktreePrune.run(repoPath: repo.path)
            dismissed = true
        } catch {
            let deletionError = error
            if markedDeleting, let current = state.indices(forWorktreePath: path) {
                state.repos[current.repo].worktrees[current.worktree].state = priorState
                try? save()
            }
            if restartContainer, let containerID {
                do {
                    // Restore the environment even if the requesting channel was
                    // canceled. This compensation still uses the Docker timeout.
                    try await Task { [devContainers] in
                        try await devContainers.restartAfterRejectedDeletion(containerID: containerID)
                    }.value
                }
                catch { throw HostRuntimeError.invalid("Worktree deletion failed: \(deletionError). Container restart also failed: \(error)") }
            }
            throw error
        }
        if let placement { await mcpProfiles?.stop(operationID: placement.operationID) }
        for session in sessionNames { try? await terminals.killEndingProcesses(session) }
        // Before the steps that can throw: the worktree is gone, so nobody could choose again.
        let remainingProcesses = await detached.finish()
        worktreeStats[path] = nil
        commitStatsCache.remove(at: path)
        state.recordDeletion(worktree, repository: repo.path, pr: prStatusStore.infos[path]?.state)
        prStatusStore.clear(worktreePath: path)
        state.removeWorktree(atPath: path)
        displayOwnershipStore?.removeWorktree(atPath: path)
        previewReload.stop(worktreePath: path)
        await previewStore.worktreeRemoved(path)
        WorktreePageAccessStore.shared.removeWorktree(path)
        if let repo = state.repo(forWorktreePath: repo.path) {
            TeamMembershipEvents.fireLeft(repo: repo, leaverBranch: worktree.branch, leaverPath: path,
                reason: .removed, dispatcher: controlPlatform.teamEventDispatcher)
        }
        try save()
        try placements.releaseDeletedWorktree(path)
        await refreshPortBindings()
        if let containerID, let placement {
            do { try await devContainers.removeStoppedContainer(containerID: containerID) }
            catch {
                try placements.recordCleanupFailure(operationID: placement.operationID, containerID: containerID, message: String(describing: error))
                throw error
            }
        }
        return WorktreeRemovalOutcome(dismissed: dismissed, remainingProcesses: remainingProcesses)
    }

    public func deleteWorktree(_ path: String, force: Bool = false, allowPinned: Bool = false) async throws {
        let index = try indices(path)
        let repo = state.repos[index.repo]
        guard path != repo.path else { throw HostRuntimeError.invalid("cannot delete the main checkout") }
        guard !repo.worktrees[index.worktree].isPinned || allowPinned else {
            throw HostRuntimeError.invalid(WorktreeRemovalError.unpinBeforeDeletionMessage)
        }
        let beforeGitRemove: (@MainActor () async -> WorktreeRemovalError?)? = allowPinned ? nil : { [weak self] in
            guard let self, let worktree = self.state.worktree(forPath: path) else { return .notFound }
            guard !worktree.isPinned else {
                return .gitFailedFinal(WorktreeRemovalError.unpinBeforeDeletionMessage)
            }
            return nil
        }
        do {
            _ = try await removeWorktree(path, force: force, beforeGitRemove: beforeGitRemove)
        } catch let rejection as WorktreeRemovalGuardRejection {
            switch rejection.error {
            case .notFound: throw HostRuntimeError.invalid("unknown worktree")
            case .mainCheckoutRejected: throw HostRuntimeError.invalid("cannot delete the main checkout")
            case .gitFailedFinal(let message): throw HostRuntimeError.invalid(message)
            case .gitFailedForceable(let stderr, _): throw HostRuntimeError.invalid(stderr)
            }
        }
    }

    public func shutdown() async throws {
        isShuttingDown = true
        pendingPreviews.removeAll()
        previewReload.stopAll()
        await skillTransfers.discardIncomplete()
        deliveryTask?.cancel(); deliveryTask = nil
        maintenance?.stop(); maintenance = nil
        let jobs = Array(placementTasks.values)
        for job in jobs { job.cancel() }
        for job in jobs { await job.value }
        await mcpProfiles?.stop()
        try save()
        terminals.detachAll()
    }

    private func startupSession(in path: String?) -> String? {
        guard let path, let worktree = state.worktree(forPath: path),
              let slot = worktree.focusedPaneSlotID ?? worktree.splitTree.allLeaves.first else { return nil }
        return worktree.paneSessions[slot].map { launcher.sessionName(for: $0) }
    }

    private func startupWindowSize(from sessionName: String?) -> PtyProcess.WindowSize? {
        guard let sessionName, let displayOwnershipStore else { return nil }
        let snapshot = displayOwnershipStore.snapshot(sessionName: sessionName)
        guard snapshot.ownerClientID != nil else { return nil }
        return .init(cols: snapshot.grid.cols, rows: snapshot.grid.rows)
    }

    public func spawn(session: PaneSessionID, path: String, command: String? = nil,
                      initialWindowSize: PtyProcess.WindowSize? = nil) -> ZmxSpawnConfiguration {
        let container = placements.environment(for: path)
        let command = container.map { DevContainerPreparer.shellCommand(for: $0, command: command) } ?? command
        var environment = ProcessInfo.processInfo.environment
        for key in ZmxLauncher.leakyEnvKeysToStripAtAppLaunch { environment.removeValue(forKey: key) }
        #if os(Linux)
        environment["PATH"] = HostAgentEnvironment.path(
            inheritedPath: environment["PATH"] ?? "/usr/local/bin:/usr/bin:/bin", home: NSHomeDirectory())
        #endif
        environment["SHELL"] = configuration.shell
        if let inherited = environment.removeValue(forKey: "GRAFTTY_CLAUDE_PROFILE"), let path = environment["PATH"] {
            environment["PATH"] = path.components(separatedBy: ":").filter { $0 != inherited + "/bin" }.joined(separator: ":")
        }
        if container == nil, let index = try? indices(path),
           let revision = state.repos[index.repo].worktrees[index.worktree].runnerClaudeRevision, RunnerClaudeProfile.valid(revision) {
            let profile = configuration.claudeProfileDirectory.appendingPathComponent(state.repos[index.repo].id.uuidString).appendingPathComponent(revision)
            environment["GRAFTTY_CLAUDE_PROFILE"] = profile.path
            environment["PATH"] = profile.appendingPathComponent("bin").path + ":" + (environment["PATH"] ?? "/usr/bin:/bin")
        }
        environment["GRAFTTY_STATE_DIR"] = configuration.stateDirectory.path
        var config = ZmxSpawnConfiguration.make(launcher: launcher, paneSessionID: session, worktreePath: path,
            socketPath: configuration.socketPath, processEnv: environment,
            bundleURL: URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent(),
            ghosttyResourcesDir: nil, agentHooksDisabled: false, agentHooksRoot: configuration.hooksDirectory,
            initialCommand: command)
        if let command, !config.runsInitialCommand {
            let script = command + "\nexec " + WorktreeAgentLaunchCommand.shellLiteral(configuration.shell) + " -l"
            config = ZmxSpawnConfiguration(sessionName: config.sessionName,
                argv: [launcher.executable.path, "attach", config.sessionName, "/bin/sh", "-c", script],
                env: config.env, workingDirectory: config.workingDirectory, shellReadySignalAvailable: false)
        }
        config.initialWindowSize = initialWindowSize
        config.sharesHostFileSystem = container == nil
        return config
    }

    public func resolve(_ target: String) throws -> (path: String, slot: PaneSlotID) {
        for repo in state.repos {
            for worktree in repo.worktrees where worktree.state == .running {
                if let slot = worktree.paneSlot(forSessionName: target), worktree.splitTree.containsLeaf(slot) {
                    displayOwnershipStore?.register(sessionName: target, worktreePath: worktree.path)
                    return (worktree.path, slot)
                }
            }
        }
        throw HostRuntimeError.notFound("pane session is not registered: \(target)")
    }

    public func sessionConfiguration(_ target: String) throws -> ZmxSpawnConfiguration {
        let (path, slot) = try resolve(target)
        guard let session = state.worktree(forPath: path)?.paneSessions[slot] else { throw HostRuntimeError.notFound("pane session is missing") }
        return spawn(session: session, path: path)
    }

    public func sessions() -> [SessionInfo] {
        state.repos.flatMap { repo in
            repo.worktrees.filter { $0.state == .running }.flatMap { worktree in
                worktree.splitTree.allLeaves.compactMap { slot in
                    worktree.paneSessions[slot].map { SessionInfo(name: launcher.sessionName(for: $0), worktreePath: worktree.path,
                        repoDisplayName: repo.displayName, worktreeDisplayName: worktree.displayName(amongSiblingPaths: repo.worktrees.map(\.path))) }
                }
            }
        }
    }

    public func snapshot() -> [WorktreePanes] {
        let liveness = agentLiveness.livenessBySession
        let installed = installedAgents.current()
        return state.repos.flatMap { repo in
            let siblingPaths = repo.worktrees.map(\.path)
            return SidebarHostNavigation.displayedWorktrees(in: repo).map { worktree in
                WorktreePanes(entry: worktree, repo: repo, inputs: WorktreeRowInputs(
                    origin: origin, projectID: projectID(for: repo),
                    displayName: worktree.displayName(amongSiblingPaths: siblingPaths),
                    prBadge: worktree.state.hasOnDiskWorktree ? prStatusStore.infos[worktree.path].map(PRBadge.init(from:)) : nil,
                    stats: worktreeStats[worktree.path],
                    paneTitles: worktree.paneTitleMetadata.compactMapValues(\.title), liveness: liveness,
                    portBindings: wirePortBindings(for: worktree),
                    // Agents in a container run its CLIs, which this host's PATH says nothing about.
                    installedAgents: placements.environment(for: worktree.path) == nil ? installed : nil),
                    originalDisplayName: worktree.customName.map { _ in worktree.defaultDisplayName(amongSiblingPaths: siblingPaths) })
            }
        }
    }
}
