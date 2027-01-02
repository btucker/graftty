import SwiftUI
import AppKit
import GrafttyCommandUI
import GrafttyHostAgent
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient

/// Routes control-socket traffic from the `graftty` CLI and other local
/// clients into app state. `SocketServer` delivers every message to
/// `handleMessage(_:)` and also awaits `handleRequest(_:)` for messages that
/// expect a response, both on the main actor.
///
/// Collaborators are injected individually so tests can build a router
/// without `AppServices`, which touches the real application-support
/// directory.
@MainActor
final class SocketRequestRouter {
    private static let wakeFailure = "Could not resume worktree processes. Retry before interacting with this worktree."

    let appState: Binding<AppState>
    let terminalManager: TerminalManager
    let teamInbox: TeamInbox
    let teamEventDispatcher: TeamEventDispatcher
    let worktreeMonitor: WorktreeMonitor
    let statsStore: WorktreeStatsStore
    let worktreeManagement: WorktreeManagement
    let remoteBranchStore: RemoteBranchStore
    let agentRegistry: ClaudeSessionRegistry
    let remoteMacsModel: RemoteMacsModel
    let remoteTeamRouter: RemoteTeamRouter
    let attentionAnswerDeduplicator: AttentionAnswerDeduplicator
    /// AGENT-6.225: nil leaves Claude's permission hook with the terminal.
    let chatPermissions: ClaudeChatPermissionRegistry?
    var onAntigravityHook: (@MainActor () -> Void)?
    /// Where `graftty open` stores what another device opens, and how it opens the rest. Tests replace both.
    var openStore = RemoteOpenStore.shared
    var resourceOpener = LocalResourceOpener.live
    lazy var worktreeListeners = WorktreeListeners.mac(appState: appState, scanner: terminalManager.portScanner)

    init(
        appState: Binding<AppState>,
        terminalManager: TerminalManager,
        teamInbox: TeamInbox,
        teamEventDispatcher: TeamEventDispatcher,
        worktreeMonitor: WorktreeMonitor,
        statsStore: WorktreeStatsStore,
        prStatusStore: PRStatusStore,
        worktreeCreations: CLIWorktreeCreationStore,
        worktreeRemovals: CLIWorktreeRemovalStore,
        remoteBranchStore: RemoteBranchStore,
        agentRegistry: ClaudeSessionRegistry,
        remoteMacsModel: RemoteMacsModel,
        remoteTeamRouter: RemoteTeamRouter,
        attentionAnswerDeduplicator: AttentionAnswerDeduplicator = AttentionAnswerDeduplicator(),
        chatPermissions: ClaudeChatPermissionRegistry? = nil
    ) {
        self.appState = appState
        self.terminalManager = terminalManager
        self.teamInbox = teamInbox
        self.teamEventDispatcher = teamEventDispatcher
        self.worktreeMonitor = worktreeMonitor
        self.statsStore = statsStore
        self.worktreeManagement = WorktreeManagement(
            appState: appState, terminalManager: terminalManager, teamInbox: teamInbox,
            teamEventDispatcher: teamEventDispatcher, worktreeMonitor: worktreeMonitor,
            statsStore: statsStore, prStatusStore: prStatusStore, remoteBranchStore: remoteBranchStore,
            worktreeCreations: worktreeCreations, worktreeRemovals: worktreeRemovals
        )
        self.remoteBranchStore = remoteBranchStore
        self.agentRegistry = agentRegistry
        self.remoteMacsModel = remoteMacsModel
        self.remoteTeamRouter = remoteTeamRouter
        self.attentionAnswerDeduplicator = attentionAnswerDeduplicator
        self.chatPermissions = chatPermissions
    }

    /// Opens a link here because the paired Mac that controls its pane couldn't open it.
    func openOfferedLink(id: UUID, worktree: String, for device: RemoteDeviceID) async throws {
        let link = try await openStore.link(id: id, worktree: worktree, deviceID: device)
        guard let session = link.paneSessionName,
              let owner = terminalManager.displayOwnershipStore?.snapshot(sessionName: session).ownerClientID,
              BrowserTunnelApprovalStore.deviceID(for: owner) == device else { throw RemoteOpenStore.Failure.notControlling }
        try await resourceOpener.open(.web(link.url))
    }

    var parentMCPConnections: MCPConnectionSupervisor?
    var contextHandoff = AttentionFileHandoff()
    /// Applies pending Attention handoff files before an agent launch reads the caller's turn.
    var drainPendingAttention: @MainActor () async -> AttentionDrainOutcome = { .saved }
    var refreshCodexPrompts: @MainActor (String) async -> Bool = { _ in true }
    private var parentServerPublicKey: () -> String? = { nil }

    convenience init(
        appState: Binding<AppState>,
        terminalManager: TerminalManager,
        services: AppServices
    ) {
        self.init(
            appState: appState,
            terminalManager: terminalManager,
            teamInbox: services.teamInbox,
            teamEventDispatcher: services.teamEventDispatcher,
            worktreeMonitor: services.worktreeMonitor,
            statsStore: services.statsStore,
            prStatusStore: services.prStatusStore,
            worktreeCreations: services.cliWorktreeCreations,
            worktreeRemovals: services.cliWorktreeRemovals,
            remoteBranchStore: services.remoteBranchStore,
            agentRegistry: services.claudeSessionRegistry,
            remoteMacsModel: services.remoteMacsModel,
            remoteTeamRouter: services.remoteTeamRouter,
            attentionAnswerDeduplicator: services.attentionAnswerDeduplicator,
            chatPermissions: services.claudeChatPermissions
        )
        parentMCPConnections = services.parentMCPConnections
        drainPendingAttention = { [weak services] in await services?.attentionDrain?.drainAndWait() ?? .saved }
        refreshCodexPrompts = { [weak services] in await services?.codexPrompts.refresh($0) ?? true }
        parentServerPublicKey = { [weak services] in services?.hostKey()?.publicKey.rawRepresentation.base64EncodedString() }
        onAntigravityHook = { [weak services] in services?.refreshAntigravityAttention?() }
    }

    /// Fire-and-forget path (`SocketServer.onMessage`).
    func handleMessage(_ message: NotificationMessage) {
        ControlRequestCore.handleMessage(message, platform: self)
    }

    /// Scoped to one authorized `.answerAttention` request so the inner
    /// `.sendPane` delivered by `AttentionAnswerDelivery` does not prompt twice.
    @TaskLocal private static var authorizedAttentionSendPath: String?

    /// Exact authenticated remote host + canonical worktree path bound before
    /// requesting user consent, so execution never re-resolves mutable display
    /// labels or redirects if a remote Mac or worktree is renamed/re-paired.
    private struct BoundRemoteAttentionTarget: Sendable {
        let identity: RemoteMacIdentity
        let worktreePath: String
    }
    @TaskLocal private static var authorizedRemoteAttentionTarget: BoundRemoteAttentionTarget?

    /// Request/response path (`SocketServer.onAsyncRequest`). The shared
    /// core answers attention, recap, team, capability, and worktree
    /// create/remove messages (routing `graftty-mac:` recipients through
    /// `remoteTeamRouter`) and hands the rest to `handlePaneRequest`.
    func handleRequest(_ message: NotificationMessage) async -> ResponseMessage? {
        await Self.$approvalSubject.withValue(ApprovalSubject(message)) { await dispatchRequest(message) }
    }

    private func dispatchRequest(_ message: NotificationMessage) async -> ResponseMessage? {
        if case .compute(let offer) = message {
            guard let peer = SocketServer.requestPeer, let tree = await callerWorktree(peer: peer),
                  let repo = state.repo(forWorktreePath: tree.path), repo.isGitTracked else {
                return .error("Compute Expansion requires a live Graftty pane in a tracked project.")
            }
            return await remoteMacsModel.compute.submit(offer, tree: tree, repo: repo, router: self)
        }
        var effectiveMessage = message
        var authorizedLocalAnswerPath: String?
        var boundRemoteAttentionTarget: BoundRemoteAttentionTarget?
        if let peer = SocketServer.requestPeer {
            switch message {
            case .addPane(let request) where request.managedAgent != nil:
                return .error("Pane and session reservations are host-managed.")
            case .createWorktree(let request) where request.managedAgent != nil:
                return .error("Pane and session reservations are host-managed.")
            case .createWorktree(let request):
                func reason() -> ApprovalText {
                    let detail = Self.launchDetail(command: request.command, runtime: request.agentRuntime?.rawValue ?? "the configured agent",
                                                   prompt: request.agentPrompt, selection: request.selection)
                    return "Create worktree \(Self.quoted(request.worktreeName)) from \(Self.quoted(request.callerWorktree)) and launch \(detail)."
                }
                guard await authorizeSocketWorktree(request.callerWorktree, peer: peer, reason: reason()) else { return approvalRefusal(worktree: true) }
            case .agent(let request) where request.action == .add:
                let scope = request.worktree ?? request.callerWorktree
                func reason() -> ApprovalText {
                    let detail = Self.launchDetail(command: nil, runtime: request.provider?.rawValue ?? "the configured agent",
                                                   prompt: request.prompt, selection: request.selection)
                    let destination = request.worktree.map(Self.quoted) ??
                        "new worktree \(Self.quoted(request.name ?? "")) from \(Self.quoted(request.callerWorktree))"
                    return "Launch \(detail) in \(destination)."
                }
                guard await authorizeAgentLaunch(scope, peer: peer, reason: reason()) else {
                    return approvalRefusal(worktree: true)
                }
            case .agent(let request) where request.action == .resume:
                // AgentControl may close a pane and save new assignment state before its nested addPane.
                func target() -> (path: String, agent: ManagedAgent)? {
                    guard let repo = state.repo(forWorktreePath: request.callerWorktree) else { return nil }
                    for tree in repo.worktrees {
                        if let agent = tree.agents.first(where: { $0.id == request.agentID }) { return (tree.path, agent) }
                    }
                    return nil
                }
                guard let before = target() else { return .error(AgentControlError.unknownAgent.localizedDescription) }
                let reason: ApprovalText = "Resume \(Self.quoted(before.agent.name)) in \(Self.quoted(before.path))."
                let agent = "\(before.agent.id) \(before.agent.assignmentID)"
                guard await authorizeSocketWorktree(before.path, peer: peer, reason: reason, target: agent) else { return approvalRefusal(worktree: true) }
                guard let current = target(), current.path == before.path, current.agent.assignmentID == before.agent.assignmentID else {
                    return .error("The target agent changed. Retry the request.")
                }
            case let .answerAttention(target, remote, paneID, occurrence, text, option, callerWorktree, callerAgentID):
                let trimmedOccurrence = occurrence.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedOccurrence.isEmpty else {
                    return .error("An occurrence ID is required. Run `graftty attention list` first.")
                }
                if remote != nil || target.hasPrefix(WorktreeReference.remotePrefix) {
                    let resolved: (mac: RemoteMac, identity: RemoteMacIdentity, row: WorktreePanes)
                    switch await resolveRemoteTarget(target: target, remote: remote) {
                    case .success(let value): resolved = value
                    case .failure(let error): return .error(error.description)
                    }
                    guard let stop = resolved.row.sidebar?.unseenAgentStop, stop.question != nil,
                          AttentionOccurrenceToken.id(for: stop.occurrence) == trimmedOccurrence else {
                        return .error("This request has changed or already cleared.")
                    }
                    let host = RemoteMacConnectionSummary.ID(deviceID: resolved.mac.id, fingerprint: resolved.mac.fingerprint)
                    let destination = Self.hostDescription(resolved.mac.id, label: resolved.mac.label)
                    let reason: ApprovalText = "Answer Attention ask in \(Self.quoted(resolved.row.path)) on \(destination) with \(Self.quoted(option ?? text))."
                    guard await authorizeRemembered(
                        peer: peer, caller: callerWorktree, operation: .attention(host),
                        scope: "answer or dismiss Attention items on \(destination)",
                        reason: reason, target: "\(host.fingerprint.display) \(resolved.row.path)"
                    ) else { return approvalRefusal() }
                    boundRemoteAttentionTarget = BoundRemoteAttentionTarget(
                        identity: resolved.identity,
                        worktreePath: resolved.row.path
                    )
                    effectiveMessage = .answerAttention(
                        target: WorktreeReference.qualifiedAddress(host: resolved.mac.id, path: resolved.row.path),
                        remote: nil,
                        paneID: paneID,
                        occurrence: trimmedOccurrence,
                        text: text,
                        option: option,
                        callerWorktree: callerWorktree,
                        callerAgentID: callerAgentID
                    )
                } else {
                    let worktree: WorktreeEntry
                    switch WorktreeSummaryBuilder.resolveLocalWorktree(target: target, in: state.repos) {
                    case .found(_, let resolved): worktree = resolved
                    case .notFound(let msg): return .error(msg)
                    case .ambiguous(let msg, _): return .error(msg)
                    }
                    guard let stop = worktree.unseenAgentStop, stop.question != nil,
                          AttentionOccurrenceToken.id(for: stop.occurrence) == trimmedOccurrence else {
                        return .error("This request has changed or already cleared.")
                    }
                    let reason: ApprovalText = "Answer Attention ask in \(Self.quoted(worktree.path)) with \(Self.quoted(option ?? text))."
                    guard await authorizeSocketWorktree(worktree.path, peer: peer, reason: reason) else { return approvalRefusal(worktree: true) }
                    authorizedLocalAnswerPath = worktree.path
                    effectiveMessage = .answerAttention(
                        target: worktree.path,
                        remote: nil,
                        paneID: paneID,
                        occurrence: trimmedOccurrence,
                        text: text,
                        option: option,
                        callerWorktree: callerWorktree,
                        callerAgentID: callerAgentID
                    )
                }
            case let .dismissAttention(target, remote, paneID, occurrence, allNotices):
                let trimmedOccurrence = occurrence?.trimmingCharacters(in: .whitespacesAndNewlines)
                guard (trimmedOccurrence != nil && !(trimmedOccurrence?.isEmpty ?? true)) != allNotices else {
                    return .error("Specify either --occurrence <id> or --all-notices.")
                }
                if remote != nil || target.hasPrefix(WorktreeReference.remotePrefix) {
                    let resolved: (mac: RemoteMac, identity: RemoteMacIdentity, row: WorktreePanes)
                    switch await resolveRemoteTarget(target: target, remote: remote) {
                    case .success(let value): resolved = value
                    case .failure(let error): return .error(error.description)
                    }
                    let host = RemoteMacConnectionSummary.ID(deviceID: resolved.mac.id, fingerprint: resolved.mac.fingerprint)
                    let destination = Self.hostDescription(resolved.mac.id, label: resolved.mac.label)
                    let itemKind = allNotices ? "notices" : "item"
                    let reason: ApprovalText = "Dismiss Attention \(itemKind) in \(Self.quoted(resolved.row.path)) on \(destination)."
                    guard await authorizeRemembered(
                        peer: peer, caller: nil, operation: .attention(host),
                        scope: "answer or dismiss Attention items on \(destination)",
                        reason: reason, target: "\(host.fingerprint.display) \(resolved.row.path)"
                    ) else { return approvalRefusal() }
                    boundRemoteAttentionTarget = BoundRemoteAttentionTarget(
                        identity: resolved.identity,
                        worktreePath: resolved.row.path
                    )
                    effectiveMessage = .dismissAttention(
                        target: WorktreeReference.qualifiedAddress(host: resolved.mac.id, path: resolved.row.path),
                        remote: nil,
                        paneID: paneID,
                        occurrence: occurrence,
                        allNotices: allNotices
                    )
                }
            default: break
            }
        }
        let response: ResponseMessage?
        if let authorizedLocalAnswerPath {
            response = await Self.$authorizedAttentionSendPath.withValue(authorizedLocalAnswerPath) {
                await ControlRequestCore.handleRequest(effectiveMessage, platform: self)
            }
        } else if let boundRemoteAttentionTarget {
            response = await Self.$authorizedRemoteAttentionTarget.withValue(boundRemoteAttentionTarget) {
                await ControlRequestCore.handleRequest(effectiveMessage, platform: self)
            }
        } else {
            response = await ControlRequestCore.handleRequest(effectiveMessage, platform: self)
        }
        if case .teamHook(let request) = effectiveMessage, request.runtime != .antigravity,
           case .teamHookOutput(let output) = response, let repo = state.repo(forWorktreePath: request.callerWorktree) {
            return .teamHookOutput(remoteMacsModel.compute.hook(request, repo: repo, model: remoteMacsModel, output: output))
        }
        if case .teamHook(let request) = message, request.runtime == .antigravity {
            onAntigravityHook?()
        }
        return response
    }

    var confirmSocketAction: (SocketApprovalPrompt) async -> SocketApprovalPrompt.Decision = { await $0.present() }
    private var awaitingSocketConfirmation = false
    /// `worktree` marks a request that needs no approval from a pane of its own target worktree.
    private func approvalRefusal(worktree: Bool = false) -> ResponseMessage {
        if Self.approvalSubject?.hasOpenCard == true {
            return .error(SocketApprovalPrompt.openCardRefusal + (worktree ? SocketApprovalPrompt.worktreeHint : ""))
        }
        if awaitingSocketConfirmation { return .error("Another host approval is pending. Retry after it finishes.") }
        return .error(worktree ? SocketApprovalPrompt.worktreeRefusal : SocketApprovalPrompt.refusal)
    }

    /// Match the kernel peer's ancestry to a live zmx shell in the requested
    /// worktree. Neither cwd nor the caller's claimed pane session grants access.
    private func callerWorktree(peer: SocketServer.RequestPeer, in path: String? = nil) async -> WorktreeEntry? {
        guard let pid = peer.pid, let start = peer.startTime,
              let launcher = terminalManager.zmxLauncher else { return nil }
        let requested = path.flatMap { state.worktree(forPath: $0) }
        if path != nil && requested == nil { return nil }
        let sessions = requested.map { Set($0.paneSessions.values.map { ZmxLauncher.sessionName(for: $0) }) }
        let matched = await Task.detached(priority: .userInitiated) { () -> String? in
            guard ProcessIdentityReader.startTimeMicroseconds(ofPID: pid) == start,
                  let live = try? launcher.listSessionShellPIDs() else { return nil }
            var ancestor = pid
            for _ in 0..<128 {
                guard ancestor > 1 else { break }
                if let session = live.first(where: { $0.value == ancestor && (sessions?.contains($0.key) ?? true) })?.key,
                   ProcessIdentityReader.startTimeMicroseconds(ofPID: pid) == start { return session }
                guard let parent = ProcessAncestryReader.entry(forPID: ancestor)?.parentPID else { break }
                ancestor = parent
            }
            return nil
        }.value
        guard let matched else { return nil }
        if let path {
            guard let tree = state.worktree(forPath: path), tree.paneSlot(forSessionName: matched) != nil else { return nil }
            return tree
        }
        var owner: WorktreeEntry?
        for repo in state.repos {
            for tree in repo.worktrees where tree.paneSlot(forSessionName: matched) != nil {
                guard owner == nil else { return nil }
                owner = tree
            }
        }
        return owner
    }

    /// Keep action descriptions readable in the system dialog and escape embedded control characters.
    private static func quoted(_ value: String) -> ApprovalText {
        let limit = 240
        let scalars = value.unicodeScalars.map { scalar in
            if scalar.properties.generalCategory == .format { return "\\u{\(String(scalar.value, radix: 16))}" }
            return String(scalar)
        }
        let whole = scalars.joined().debugDescription
        guard scalars.count > limit else { return .init(whole: whole, brief: whole) }
        let preview = scalars.prefix(limit).joined().debugDescription
        return .init(whole: whole, brief: "\(preview) (first \(limit) of \(scalars.count) Unicode scalars)")
    }

    private static func launchDetail(command: String?, runtime: String, prompt: String?,
                                     selection: AgentLaunchSelection? = nil) -> ApprovalText {
        var detail: ApprovalText = command.map { "command \(quoted($0))" } ?? "\(runtime)"
        if let model = selection?.model { detail = "\(detail) with model \(quoted(model))" }
        if let effort = selection?.effort { detail = "\(detail) with effort \(quoted(effort))" }
        if let role = selection?.role { detail = "\(detail) for role \(quoted(role))" }
        if let prompt { detail = "\(detail) with prompt \(quoted(prompt))" }
        return detail
    }

    private func authorizeSocketWorktree(
        _ path: String, peer: SocketServer.RequestPeer, reason: @autoclosure () -> ApprovalText, target: String? = nil
    ) async -> Bool {
        if await callerWorktree(peer: peer, in: path) != nil { return SocketServer.requestIsActive() }
        return await requestHostConfirmation(reason(), target: target ?? state.worktree(forPath: path)?.id.uuidString)
    }

    /// Only agent launches can be remembered here. Shell commands, pane input and resumes in another
    /// worktree go through `authorizeSocketWorktree` and always ask.
    private func authorizeAgentLaunch(_ path: String, peer: SocketServer.RequestPeer, reason: @autoclosure () -> ApprovalText) async -> Bool {
        if await callerWorktree(peer: peer, in: path) != nil { return SocketServer.requestIsActive() }
        guard let project = state.repo(forWorktreePath: path) else { return await requestHostConfirmation(reason()) }
        let approved = await authorizeRemembered(
            peer: peer, operation: .localAgents(project: project.id),
            scope: "launch agents with any prompt in project \(Self.quoted(project.path))",
            reason: reason(), title: "Approve agent launch?", target: state.worktree(forPath: path)?.id.uuidString)
        return approved && state.repo(forWorktreePath: path)?.id == project.id
    }

    private func authorizeRemembered(
        peer: SocketServer.RequestPeer, caller: String? = nil, operation: RemoteSocketApprovals.Operation,
        scope: String, reason: ApprovalText, title: String = SocketApprovalPrompt.remoteTitle, target: String? = nil
    ) async -> Bool {
        let approvals = remoteMacsModel.socketApprovals
        guard let tree = await callerWorktree(peer: peer), caller == nil || caller == tree.path else {
            return await requestHostConfirmation(reason, target: target)
        }
        let grant = RemoteSocketApprovals.Grant(worktree: tree.id, operation: operation)
        if approvals.grants.contains(grant) { return SocketServer.requestIsActive() }
        let generation = approvals.generation
        let prompt = SocketApprovalPrompt(reason: reason,
            scope: "Remembering allows all panes in \(Self.quoted(tree.path)) to \(scope) until Graftty quits.",
            rememberByDefault: approvals.rememberByDefault, title: title)
        let decision = await requestHostConfirmation(prompt, target: target, caller: tree, grant: grant)
        guard decision.isApproval, state.worktree(forPath: tree.path)?.id == tree.id else { return false }
        if decision == .remember { approvals.remember(grant, generation: generation) }
        return true
    }

    private func requestHostConfirmation(_ reason: ApprovalText, target: String? = nil) async -> Bool {
        await requestHostConfirmation(SocketApprovalPrompt(reason: reason), target: target).isApproval
    }

    func requestHostConfirmation(_ prompt: SocketApprovalPrompt, target: String? = nil, caller: WorktreeEntry? = nil,
                                 grant: RemoteSocketApprovals.Grant? = nil) async -> SocketApprovalPrompt.Decision {
        // The server keeps a request active until it times out, even after its command was killed.
        let commandIsWaiting = { SocketServer.requestIsActive() && SocketServer.requestPeer?.isRunning != false }
        let requests = remoteMacsModel.socketApprovals.requests
        let requester = requests.hasApprovers() ? await approvalRequester(target: target, caller: caller, grant: grant) : nil
        guard commandIsWaiting() else { return .deny }
        if let requester, let approval = requests.takeLateApproval(for: requester.key) { return approval }
        defer {
            if let requester { Self.approvalSubject?.hasOpenCard = requests.hasOpenCard(for: requester.key) }
        }
        guard !awaitingSocketConfirmation else {
            if let requester { requests.park(prompt, from: requester) }
            return .deny
        }
        awaitingSocketConfirmation = true
        defer { awaitingSocketConfirmation = false }
        SocketServer.reportHostConfirmation()
        let decision = await requests.decision(for: prompt, from: requester, isActive: commandIsWaiting) { [confirmSocketAction] in
            await confirmSocketAction(prompt)
        }
        return commandIsWaiting() ? decision : .deny
    }

    /// Nil when Graftty cannot verify which worktree asked, or the request cannot be repeated.
    private func approvalRequester(target: String?, caller: WorktreeEntry?,
                                   grant: RemoteSocketApprovals.Grant?) async -> HostApprovalRequests.Requester? {
        guard let peer = SocketServer.requestPeer, let request = Self.approvalSubject?.request else { return nil }
        let verified: WorktreeEntry? = if let caller { caller } else { await callerWorktree(peer: peer) }
        guard let tree = verified, let repo = state.repo(forWorktreePath: tree.path) else { return nil }
        let defaultBranch = remoteBranchStore.resolvedDefaultBranch(forRepoAt: repo.path, hint: repo.defaultBranchHint)
        let label = SidebarWorktreeLabel.text(for: tree, inRepoAtPath: repo.path,
            siblingPaths: repo.worktrees.map(\.path), defaultBranch: defaultBranch)
        return .init(key: .init(worktree: tree.id, request: request, target: target),
                     source: "\(repo.displayName) / \(label)",
                     grant: grant)
    }

    /// One control request, as an approval has to recognize it again.
    private final class ApprovalSubject {
        /// Nil when the request cannot be repeated.
        let request: NotificationMessage?
        var hasOpenCard = false

        init(_ message: NotificationMessage) {
            switch message {
            case .compute: request = nil
            // Each attempt to launch gets a new ID. Elsewhere the ID names what the user approves.
            case .createWorktree(var creation):
                creation.operationID = nil
                request = .createWorktree(creation)
            case .agent(var control):
                control.operationID = nil
                request = .agent(control)
            default: request = message
            }
        }
    }

    @TaskLocal private static var approvalSubject: ApprovalSubject?

    struct PaneBinding: Equatable {
        let slot: PaneSlotID
        let session: PaneSessionID?

        init?(tree: WorktreeEntry?, index: Int) {
            guard let tree, let slot = tree.splitTree.leaf(atPaneID: index) else { return nil }
            self.slot = slot
            session = tree.paneSessions[slot]
        }

        var approvalTarget: String { "\(slot.id.uuidString) \(session.map { ZmxLauncher.sessionName(for: $0) } ?? "")" }
    }

    private static func hostDescription(_ device: RemoteDeviceID, label: String?) -> ApprovalText {
        guard let label, label != device.value else { return quoted(device.value) }
        return "\(quoted(label)) (\(quoted(device.value)))"
    }

    private func fileHostDescription(_ host: RemoteMacConnectionSummary.ID) -> ApprovalText {
        let saved = remoteMacsModel.savedRemoteMacs.first { $0.id == host.deviceID && $0.fingerprint == host.fingerprint }
        return Self.hostDescription(host.deviceID, label: saved?.label)
    }

    private func authorizeSocketAction(_ message: NotificationMessage, peer: SocketServer.RequestPeer) async -> Bool {
        let reason: ApprovalText
        switch message {
        case let .hostFile(host, .openSource(path)):
            let destination = fileHostDescription(host)
            let fileScope = "read, write or replace any file on \(destination)"
            return await authorizeRemembered(peer: peer, operation: .files(host), scope: fileScope,
                reason: "Read \(Self.quoted(path)) on paired host \(destination) for a file copy.")
        case let .hostFile(host, .openDestination(path, filename, _)):
            let destination = fileHostDescription(host)
            let fileScope = "read, write or replace any file on \(destination)"
            return await authorizeRemembered(peer: peer, operation: .files(host), scope: fileScope,
                reason: "Copy \(Self.quoted(filename)) to \(Self.quoted(path)) on paired host \(destination), replacing an existing destination file.")
        case .mcpConnection(.start(let config)):
            reason = "Start a parent MCP connection for \(Self.quoted(config.provider)), enrollment \(config.operationID), using policy \(Self.quoted(config.policyPath))."
        case .mcpConnection(.stop(let provider, let id)):
            reason = "Stop the parent MCP connection for \(Self.quoted(provider)), enrollment \(id)."
        case .completeLinuxSetup(let result):
            reason = "Register Linux host \(Self.quoted(result.openSSH.hostname)) as \(Self.quoted(result.identity.deviceID)) with public key \(Self.quoted(result.identity.publicKey))."
        case .addInvitedRunner(let identity, _, let kind):
            reason = "Enroll \(kind?.rawValue ?? "linux") runner \(Self.quoted(identity.deviceID)) with public key \(Self.quoted(identity.publicKey))."
        case .addPane(let request):
            // Only AgentControl supplies reservations, after targeted add/resume passed the wire gate.
            if request.managedAgent != nil { return SocketServer.requestIsActive() }
            func reason() -> ApprovalText {
                let detail = Self.launchDetail(command: request.command, runtime: request.agentRuntime?.rawValue ?? "the default shell", prompt: request.agentPrompt)
                return "Open a pane in \(Self.quoted(request.path)) with \(detail)."
            }
            return await authorizeSocketWorktree(request.path, peer: peer, reason: reason())
        case .sendPane(let path, let index, let text, let enter):
            if Self.authorizedAttentionSendPath == path { return SocketServer.requestIsActive() }
            let pane = PaneBinding(tree: state.worktree(forPath: path), index: index)
            return await authorizeSocketWorktree(path, peer: peer,
                reason: "Send \(Self.quoted(text)) to pane \(index) in \(Self.quoted(path))\(enter ? " and press Enter" : "").",
                target: pane?.approvalTarget)
        default: return true
        }
        return await requestHostConfirmation(reason)
    }

    /// Mac-specific dispatch for requests the shared core does not own.
    func handlePaneRequest(_ message: NotificationMessage) async -> ResponseMessage? {
        var targetBinding: PaneBinding?
        if case .sendPane(let path, let index, _, _) = message {
            targetBinding = PaneBinding(tree: state.worktree(forPath: path), index: index)
        }
        if let peer = SocketServer.requestPeer {
            if case .sendPane = message, targetBinding == nil {
                return .error("No such pane in this worktree.")
            }
            guard await authorizeSocketAction(message, peer: peer) else {
                switch message {
                case .addPane, .sendPane: return approvalRefusal(worktree: true)
                default: return approvalRefusal()
                }
            }
        }
        if case .sendPane = message {
            if !PaneSendPromptGuard.promptsAreRead {
                guard await drainPendingAttention() != .readFailed else { return await PaneSendPromptGuard.drainFailure(in: contextHandoff) }
                // The decision uses the provider's newest prompts.
                if let session = targetBinding?.session {
                    guard await refreshPrompts(paneSessionName: ZmxLauncher.sessionName(for: session)) else {
                        return PaneSendPromptGuard.unreadProvider
                    }
                }
            }
            guard SocketServer.requestIsActive() else { return .error("The socket request expired.") }
        }
        if case .addProject(let path) = message {
            do {
                let repoPath = try await registerProject(path: path)
                remoteBranchStore.refresh(repoPath: repoPath)
                return .ok
            } catch {
                return .error("Could not add project at \(path): \(error.localizedDescription)")
            }
        }
        if case .mcpConnection(let request) = message {
            guard let parentMCPConnections else { return .error("Parent MCP service is unavailable") }
            return await parentMCPConnections.handle(request)
        }
        let response = await Self.handlePaneRequest(
            message,
            appState: appState,
            terminalManager: terminalManager,
            teamInbox: teamInbox,
            remoteMacsModel: remoteMacsModel,
            remoteTeamRouter: remoteTeamRouter,
            openStore: openStore,
            worktreeListeners: worktreeListeners,
            resourceOpener: resourceOpener,
            expectedSendTarget: targetBinding
        )
        if case .linuxSetupIdentity(let identity) = response {
            return .linuxSetupIdentity(.init(deviceID: identity.deviceID, displayName: identity.displayName,
                publicKey: identity.publicKey, serverPublicKey: parentServerPublicKey()))
        }
        return response
    }

    func registerProject(
        path: String,
        prepare: (String) async throws -> ProjectRegistration = { try await ProjectRegistration.prepare(path: $0) },
        now: () -> ContinuousClock.Instant = { .now }
    ) async throws -> String {
        // SocketServer releases an expired request without cancelling its task.
        // Reserve time for persistence and discard slow preparation before it
        // can register a project after the CLI has reported a lost connection.
        let deadline = now() + .seconds(SocketServer.defaultRequestTimeoutSeconds - 1)
        let registration = try await prepare(path)
        try Task.checkCancellation()
        guard now() < deadline, SocketServer.requestIsActive() else {
            throw ProjectDiscoveryTimeout()
        }
        registration.apply(to: &appState.wrappedValue)
        let repoPath = registration.repo.path
        if let repo = appState.wrappedValue.repos.first(where: { $0.path == repoPath }) {
            worktreeMonitor.installRepoWatchers(repo: repo)
        }
        try await GrafttyApp.persistAppStateNow(appState.wrappedValue)
        return repoPath
    }

    private struct ProjectDiscoveryTimeout: LocalizedError {
        var errorDescription: String? { "Project discovery timed out. Retry when the directory is responsive." }
    }

    func registerPairedProject(path: String) async throws -> RemoteRepositoryInfo {
        let repoPath = try await registerProject(path: path)
        await withCheckedContinuation { continuation in
            remoteBranchStore.refresh(repoPath: repoPath) { continuation.resume() }
        }
        guard let repo = worktreeManagement.repositories(includingBranches: true, path: repoPath).first else {
            throw LinuxHostSetupError.invalidPlan("The project was registered but its branches could not be loaded.")
        }
        return repo
    }
}

extension SocketRequestRouter {
    /// Dispatcher for request-style messages from the CLI. Returns a
    /// `ResponseMessage` the server writes back to the client. Must run
    /// on the main actor because it touches `appState` and `terminalManager`.
    @MainActor
    static func handlePaneRequest(
        _ message: NotificationMessage,
        appState: Binding<AppState>,
        terminalManager: TerminalManager,
        teamInbox: TeamInbox,
        remoteMacsModel: RemoteMacsModel,
        remoteTeamRouter: RemoteTeamRouter,
        openStore: RemoteOpenStore,
        worktreeListeners: WorktreeListeners,
        resourceOpener: LocalResourceOpener,
        expectedSendTarget: PaneBinding? = nil
    ) async -> ResponseMessage? {
        if case .sendPane(let path, let index, _, _) = message, let expectedSendTarget,
           PaneBinding(tree: appState.wrappedValue.worktree(forPath: path), index: index) != expectedSendTarget {
            return .error("The target pane changed. Retry the request.")
        }
        switch message {
        case .offerResource(let path, _, let session), .previewImage(let path, _, let session), .previewFiles(let path, _, let session):
            guard let worktree = OpenResourceRouting.worktree(path: path, paneSessionName: session, state: appState.wrappedValue) else {
                return .error("The originating pane is unavailable. Run graftty open from a tracked worktree.")
            }
            guard terminalManager.wakeWorktree(worktree.path) else { return .error(Self.wakeFailure) }
        case .addPane(let request):
            guard terminalManager.wakeWorktree(request.path) else { return .error(Self.wakeFailure) }
        case .closePane(let path, _), .showPane(let path, _, _), .sendPane(let path, _, _, _):
            guard terminalManager.wakeWorktree(path) else { return .error(Self.wakeFailure) }
        default: break
        }
        switch message {
        case .linuxSetupIdentity:
            do {
                let store = ClientIdentityStore(directory: ClientIdentityStore.defaultDirectory)
                let key = try store.loadOrGenerateAndPersist()
                return .linuxSetupIdentity(LinuxHostTrustRequest(
                    deviceID: try AppServices.localRemoteDeviceID().value,
                    displayName: AppServices.localHostDisplayName(),
                    publicKey: key.publicKey.rawRepresentation.base64EncodedString()
                ))
            } catch { return .error(LinuxHostSetupError.message(for: error)) }
        case .completeLinuxSetup(let result):
            do {
                // Load persisted identities before checking for conflicting pins.
                await remoteMacsModel.loadSavedRemotes()
                try Task.checkCancellation()
                guard SocketServer.requestIsActive() else { return .error("The socket request expired.") }
                let controller = LinuxHostSetupConnectionController(
                    pinnedHostStore: PinnedHostStore(directory: PinnedHostStore.defaultDirectory)
                )
                let saved = try controller.save(result, model: remoteMacsModel)
                // Acknowledge the save before waiting on the network connection.
                Task { _ = try? await remoteMacsModel.connect(to: saved) }
                return .ok
            } catch { return .error(LinuxHostSetupError.message(for: error)) }
        case let .addInvitedRunner(identity, endpoint, hostKind):
            do {
                await remoteMacsModel.loadSavedRemotes()
                try Task.checkCancellation()
                guard SocketServer.requestIsActive() else { return .error("The socket request expired.") }
                let client = TailcatInviteClient(pinnedHostStore: PinnedHostStore(directory: PinnedHostStore.defaultDirectory))
                let saved = try RunnerInviteRedemption(client: client).save(identity: identity, endpoint: endpoint, hostKind: hostKind ?? .linux, model: remoteMacsModel)
                // Connection progress is reflected by the model after acknowledging the save.
                Task { _ = try? await remoteMacsModel.connect(to: saved) }
                return .ok
            } catch { return .error(LinuxHostSetupError.message(for: error)) }
        case let .previewFiles(path, targets, paneSessionName):
            return await FilePreviewRequest.handle(path: path, targets: targets, paneSessionName: paneSessionName,
                                                   state: { appState.wrappedValue }, terminalManager: terminalManager)
        case let .previewImage(path, target, paneSessionName):
            return await ImagePreviewRequest.handle(path: path, target: target, paneSessionName: paneSessionName,
                                                    state: { appState.wrappedValue }, terminalManager: terminalManager)
        case let .offerResource(path, target, paneSessionName):
            guard let worktree = OpenResourceRouting.worktree(path: path, paneSessionName: paneSessionName, state: appState.wrappedValue) else {
                return .error("Run graftty open from a tracked worktree.")
            }
            do {
                let resource = try await OffMainIO.run { try OpenResourceTarget.prepare(target) }
                let belongsToWorktree = paneSessionName.flatMap { worktree.paneSlot(forSessionName: $0) } != nil
                let currentDestination = { @Sendable [ownershipStore = terminalManager.displayOwnershipStore] in
                    ownershipStore.map {
                        OpenResourceRouting.destination(paneSessionName: paneSessionName, belongsToWorktree: belongsToWorktree,
                                                        ownershipStore: $0)
                    } ?? .host
                }
                let destination = currentDestination()
                switch destination {
                case let .device(client, fileRecipient, controlEpoch):
                    try await openStore.offer(
                        resource, to: client, fileRecipient: fileRecipient,
                        worktree: worktree.path, paneSessionName: paneSessionName, controlEpoch: controlEpoch,
                        listeners: worktreeListeners, stillControls: { currentDestination() == destination }
                    )
                case .host:
                    try await resourceOpener.open(resource)
                }
                return .ok
            } catch {
                return .error(error.localizedDescription)
            }

        case let .hostFile(host, request):
            let identity = RemoteMacIdentity(id: host.deviceID, fingerprint: host.fingerprint)
            do {
                switch try await remoteMacsModel.sendWorktreeManagement(identity: identity, request: .hostFile(request)) {
                case .hostFile(let reply): return .hostFile(reply)
                case .error(_, let message, _, _): return .error(message)
                default: return .error("Unexpected file copy response. Update Graftty on both hosts.")
                }
            } catch { return .error(error.localizedDescription) }
        case .remoteSkills(let host, let request):
            return await remoteMacsModel.transferSkills(on: host, request: request)
        case .gitRelay(let parent, let request):
            return await remoteTeamRouter.relayGit(request, to: RemoteDeviceID(value: parent))
        case .remotePlacement(let host, let request):
            return await remoteMacsModel.place(on: host, request: request)
        case .listRemoteHosts:
            return .remoteHosts(await remoteMacsModel.remoteMacConnectionSummaries())
        case .renameRemoteMac(let target, let name):
            return await remoteMacsModel.renameSavedRemote(target: target, name: name)
        case .reconnectRemoteMac(let target):
            return await remoteMacsModel.reconnectRemoteMac(target: target)
        case .remoteWorktree(let target, let request):
            return await remoteTeamRouter.worktree(target: target, request: request, repos: appState.wrappedValue.repos)
        case .reconnectRemoteClient(let target):
            return await remoteTeamRouter.reconnectClient(target: target)
        case .listPanes(let path):
            return listPanes(path: path, appState: appState, terminalManager: terminalManager)
        case .addPane(let request):
            return await addPane(path: request.path, direction: request.direction, command: request.command,
                                 agentRuntime: request.agentRuntime, agentPrompt: request.agentPrompt, managedAgent: request.managedAgent, selectTab: request.selectTab, teamInbox: teamInbox,
                                 appState: appState, terminalManager: terminalManager, sourcePaneSessionName: request.sourcePaneSessionName)
        case .closePane(let path, let index):
            return closePaneByIndex(path: path, index: index,
                                    appState: appState, terminalManager: terminalManager)
        case .showPane(let path, let index, let lines):
            guard let launcher = terminalManager.zmxLauncher else {
                return .error("zmx unavailable")
            }
            guard let wt = appState.wrappedValue.worktree(forPath: path) else {
                return .error("not tracked")
            }
            guard wt.state == .running else {
                return .error("worktree not running")
            }
            guard let terminalID = wt.splitTree.leaf(atPaneID: index) else {
                return .error("no pane with id \(index) in this worktree")
            }
            guard let sessionID = wt.paneSessions[terminalID] else {
                return .error("pane has no session")
            }
            let reader = ZmxHistorySubprocessReader(launcher: launcher)
            let sessionName = ZmxLauncher.sessionName(for: sessionID)
            return await Task.detached(priority: .utility) {
                showPaneResponse(sessionName: sessionName, lines: lines, reader: reader)
            }.value
        case .sendPane(let path, let index, let text, let pressEnter):
            return await handleSendPane(
                path: path, index: index, text: text, pressEnter: pressEnter,
                appState: appState, terminalManager: terminalManager
            )
        case .renameWorktree(let target, let name, let remote):
            do {
                if let remote {
                    try await remoteMacsModel.renameWorktree(target: target, name: name, on: remote)
                } else {
                    try GrafttyApp.renameWorktree(target: target, name: name, appState: appState)
                }
                return .ok
            } catch { return .error(error.localizedDescription) }
        case .setWorktreePinned(let path, let isPinned):
            let response = WorktreePinRequestHandler.handle(
                worktreePath: path, isPinned: isPinned, state: &appState.wrappedValue
            )
            if response == .ok { GrafttyApp.persistAppState(appState.wrappedValue) }
            return response
        default:
            // ControlRequestCore answers attention, recap, team,
            // capability, and worktree create/remove messages before
            // platform dispatch.
            return .error("This request is not handled by the Mac app")
        }
    }

    @MainActor
    private static func listPanes(
        path: String,
        appState: Binding<AppState>,
        terminalManager: TerminalManager
    ) -> ResponseMessage {
        guard let wt = appState.wrappedValue.worktree(forPath: path) else {
            return .error("not tracked")
        }
        // Symmetric with `addPane` / `closePaneByIndex`: a .closed worktree
        // has no panes by construction, and returning an empty `.paneList`
        // looks like a silent success to scripts. Surface the state
        // explicitly instead (ATTN-3.5).
        guard wt.state == .running else {
            return .error("worktree not running")
        }
        let leaves = wt.splitTree.allLeaves
        let panes = leaves.enumerated().map { (i, terminalID) -> PaneInfo in
            // Use the derived label (title → PWD basename → nil) so the
            // CLI sees the same fallback chain the sidebar renders. Map
            // the view-level empty sentinel back to nil for the CLI
            // contract "title is nil when unknown".
            let display = terminalManager.displayTitle(for: terminalID)
            return PaneInfo(
                id: i + 1,
                title: display.isEmpty ? nil : display,
                focused: terminalID == wt.focusedPaneSlotID
            )
        }
        return .paneList(panes)
    }

    @MainActor
    static func addPane(
        path: String,
        direction: PaneSplit,
        command: String?,
        agentRuntime: TeamHookRuntime?,
        agentPrompt: String?,
        managedAgent: ManagedAgent?,
        selectTab: Bool?,
        teamInbox: TeamInbox,
        appState: Binding<AppState>,
        terminalManager: TerminalManager,
        sourcePaneSessionName: String? = nil
    ) async -> ResponseMessage {
        let sourcePaneID = sourcePaneSessionName.flatMap { terminalManager.paneID(forSessionName: $0) }.map(PaneSlotID.init(id:))
        if let error = CLIWorktreeCreationPolicy.paneAddError(
            agentRuntime: agentRuntime,
            command: command,
            agentPrompt: agentPrompt
        ) {
            return .error(error)
        }
        if let managedAgent, let index = appState.wrappedValue.indices(forWorktreePath: path) {
            appState.wrappedValue.repos[index.repo].worktrees[index.worktree]
                .releaseStoppedAgentSlots(startingAgent: managedAgent)
        }
        // A stopped layout still holds the slot of an agent that resumes in it.
        func reopensAgentSlot() -> Bool {
            guard let slot = managedAgent?.paneSlotID,
                  let worktree = appState.wrappedValue.worktree(forPath: path) else { return false }
            return worktree.state == .closed && worktree.splitTree.containsLeaf(slot)
        }
        if managedAgent != nil, !reopensAgentSlot(), let worktree = appState.wrappedValue.worktree(forPath: path),
           worktree.state == .closed, worktree.firstPane != nil {
            _ = PaneCommands.startWorktree(path: path, appState: appState, terminalManager: terminalManager,
                inheritingGridFrom: sourcePaneID)
        }
        func splitTargetError() -> String? {
            guard let wt = appState.wrappedValue.worktree(forPath: path) else { return "not tracked" }
            if reopensAgentSlot() { return nil }
            if managedAgent != nil, wt.firstPane == nil, [.running, .closed].contains(wt.state) { return nil }
            guard wt.state == .running else { return "worktree not running" }
            return wt.firstPane == nil ? "no panes to split" : nil
        }
        if let error = splitTargetError() {
            return .error(error)
        }
        var launch = PreparedWorktreeAgentLaunch(command: command, promptFile: nil)
        var savedTask: TeamInboxMessage?
        // A durable task saved for an agent that never launches would reach
        // the next agent of that runtime, possibly the implementer.
        func abandonLaunch() async {
            launch.discardPromptFile()
            if let savedTask {
                _ = await OffMainIO.run { try? PaneAgentLaunch.withdrawInitialPrompt(savedTask, inbox: teamInbox) }
            }
        }
        if let agentRuntime {
            do {
                launch = try WorktreeAgentLaunchCommand.prepare(agent: agentRuntime, prompt: agentPrompt, exactCommand: nil, managedAgent: managedAgent)
            } catch {
                return .error("could not stage agent prompt: \(error.localizedDescription)")
            }
            if managedAgent == nil, let repo = appState.wrappedValue.repo(forWorktreePath: path),
               let branch = appState.wrappedValue.worktree(forPath: path)?.branch {
                // Map pane sessions on the main actor; read presence inside the
                // off-main save, after its pending-task check (AGENT-6.57).
                let paneSessionNames = terminalManager.paneSessionNames
                let liveness = AppTeamDeliveryLiveness(
                    livePaneSession: { paneSessionNames.contains($0) },
                    processStartTimeMicroseconds: { ProcessIdentityReader.startTimeMicroseconds(ofPID: $0) }
                )
                do {
                    // ATTN-2.19: presence and inbox access are file I/O.
                    savedTask = try await OffMainIO.run {
                        try PaneAgentLaunch.saveInitialPrompt(
                            agentPrompt, runtime: agentRuntime, repo: repo, worktreePath: path,
                            branchName: branch, inbox: teamInbox,
                            presenceRecords: {
                                try TeamPresenceStorage(rootDirectory: TeamPresenceStorage.defaultRoot()).list(
                                    teamID: TeamLookup.id(forRepoPath: repo.path), worktree: path, runtime: agentRuntime
                                )
                            },
                            liveness: liveness
                        )
                    }
                } catch {
                    launch.discardPromptFile()
                    return .error("could not save initial agent task: \(error.localizedDescription)")
                }
                // The worktree can stop while the file I/O is suspended.
                if let error = splitTargetError() {
                    await abandonLaunch()
                    return .error(error)
                }
            }
        }
        // ATTN-1.25: hand the command to surface creation, which runs it
        // once the shell is ready; typing after the split could arrive first.
        let newPaneID: PaneSlotID
        if let managedAgent, let reserved = managedAgent.paneSlotID,
           reopensAgentSlot() || appState.wrappedValue.worktree(forPath: path)?.firstPane == nil {
            guard PaneCommands.startWorktree(path: path, appState: appState, terminalManager: terminalManager,
                extraInitialInput: PaneAgentLaunch.initialInput(launch.command), initialAgent: managedAgent,
                inheritingGridFrom: sourcePaneID) == .started else {
                await abandonLaunch()
                return .error("Could not start the agent's pane.")
            }
            newPaneID = reserved
            guard terminalManager.handle(for: newPaneID) != nil else {
                PaneCommands.removeEndedPane(appState: appState, terminalManager: terminalManager,
                    targetID: newPaneID, userInitiated: true)
                await abandonLaunch()
                return .error("Could not create the agent's terminal surface.")
            }
        } else if let targetID = appState.wrappedValue.worktree(forPath: path)?.firstPane,
              let splitPaneID = PaneCommands.splitPane(
                  appState: appState,
                  terminalManager: terminalManager,
                  targetID: targetID,
                  split: direction,
                  extraInitialInput: PaneAgentLaunch.initialInput(launch.command),
                  activateNewPane: selectTab ?? (managedAgent == nil),
                  preserveZoom: selectTab != true && managedAgent != nil,
                  reservedSlot: managedAgent?.paneSlotID,
                  reservedSession: managedAgent?.paneSessionID,
                  inheritingGridFrom: sourcePaneID
              ) {
            newPaneID = splitPaneID
        } else {
            await abandonLaunch()
            return .error("split failed")
        }
        if let index = appState.wrappedValue.indices(forWorktreePath: path), agentRuntime != nil {
            if let prompt = launch.historyPrompt,
               let session = appState.wrappedValue.repos[index.repo].worktrees[index.worktree].paneSessions[newPaneID] {
                appState.wrappedValue.repos[index.repo].worktrees[index.worktree].expectLaunchPrompt(prompt, in: session)
            }
            if let managedAgent, let ai = appState.wrappedValue.repos[index.repo].worktrees[index.worktree].agents.firstIndex(where: { $0.id == managedAgent.id }) {
                appState.wrappedValue.repos[index.repo].worktrees[index.worktree].agents[ai].paneSlotID = newPaneID
            }
            do { try GrafttyApp.persistAppStateSynchronously(appState.wrappedValue) }
            catch {
                PaneCommands.removeEndedPane(appState: appState, terminalManager: terminalManager, targetID: newPaneID, userInitiated: true)
                await abandonLaunch()
                return .error("Could not save agent session: \(error.localizedDescription)")
            }
        }
        // ATTN-1.28: destroying the pane removes a prompt file its loader never
        // ran and withdraws the durable task. Both are no-ops once the agent
        // has started and taken its task.
        if agentRuntime != nil {
            // Like `worktree add`, start the agent even if the worktree's
            // views never mount; otherwise it waits until someone opens it.
            let handle = terminalManager.handle(for: newPaneID)
            func failedStartup(_ message: String) async -> ResponseMessage {
                // Readiness can suspend while the user closes or replaces this pane.
                if let handle, terminalManager.handle(for: newPaneID) === handle {
                    PaneCommands.removeEndedPane(appState: appState, terminalManager: terminalManager,
                        targetID: newPaneID, userInitiated: true)
                }
                await abandonLaunch()
                return .error(message)
            }
            guard let handle, handle.startForBackgroundLaunch() else {
                return await failedStartup("Could not start the agent's terminal backend.")
            }
            guard await handle.waitForBackendStartup(),
                  await terminalManager.waitForExplicitInitialInputDelivery(for: newPaneID) else {
                return await failedStartup("The terminal did not become ready to accept the agent launch command.")
            }
            guard terminalManager.handle(for: newPaneID) === handle else {
                return await failedStartup("The agent's terminal was closed while starting.")
            }
            let staged = launch
            let task = savedTask
            terminalManager.trackStagedLaunch(for: newPaneID) {
                staged.discardPromptFile()
                if let task {
                    Task { _ = await OffMainIO.run { try? PaneAgentLaunch.withdrawInitialPrompt(task, inbox: teamInbox) } }
                }
            }
        }
        if selectTab == true, let agentRuntime,
           let session = appState.wrappedValue.worktree(forPath: path)?.paneSessions[newPaneID] {
            AgentNotificationActivation.shared.enqueue(.init(runtime: agentRuntime, worktreePath: path,
                sessionID: managedAgent?.id ?? "", paneSessionName: ZmxLauncher.sessionName(for: session), attentionTimestamp: Date()))
        }
        return .ok
    }

    @MainActor
    private static func closePaneByIndex(
        path: String,
        index: Int,
        appState: Binding<AppState>,
        terminalManager: TerminalManager
    ) -> ResponseMessage {
        guard let wt = appState.wrappedValue.worktree(forPath: path) else {
            return .error("not tracked")
        }
        // Symmetric with `addPane`. A .closed worktree's splitTree is
        // empty; the "no pane with id N" error would technically be
        // correct but misleads about the root cause (ATTN-3.5).
        guard wt.state == .running else {
            return .error("worktree not running")
        }
        guard let targetID = wt.splitTree.leaf(atPaneID: index) else {
            return .error("no pane with id \(index) in this worktree")
        }
        PaneCommands.closePane(
            appState: appState,
            terminalManager: terminalManager,
            targetID: targetID,
            userInitiated: true
        )
        return .ok
    }

    /// The `.showPane` route's read-and-tail step, after the worktree and
    /// pane guards have resolved `sessionName`. Nonisolated so the route can
    /// run it off the main actor while the reader spawns `zmx history`.
    nonisolated static func showPaneResponse(
        sessionName: String, lines: Int,
        reader: ZmxHistoryReader
    ) -> ResponseMessage {
        do {
            let body = try reader.history(sessionName: sessionName)
            return .paneShow(ScrollbackTail.tail(body, lines: lines))
        } catch {
            return .error("zmx history failed: \(error.localizedDescription)")
        }
    }

    @MainActor
    fileprivate static func handleSendPane(
        path: String,
        index: Int,
        text: String,
        pressEnter: Bool,
        appState: Binding<AppState>,
        terminalManager: TerminalManager
    ) async -> ResponseMessage {
        guard let wt = appState.wrappedValue.worktree(forPath: path) else {
            return .error("not tracked")
        }
        guard wt.state == .running else {
            return .error("worktree not running")
        }
        guard let terminalID = wt.splitTree.leaf(atPaneID: index) else {
            return .error("no pane with id \(index) in this worktree")
        }
        if let refusal = PaneSendPromptGuard.refusal(in: wt, pane: terminalID) { return refusal }
        if let handle = terminalManager.handle(for: terminalID) {
            return handleSendPane_forTesting(
                text: text,
                pressEnter: pressEnter,
                sink: SurfaceHandlePaneInputSink(handle: handle)
            )
        }

        guard let sessionID = wt.paneSessions[terminalID] else {
            return .error("pane has no session")
        }
        guard let launcher = terminalManager.zmxLauncher else {
            return .error("pane has no surface and zmx is unavailable")
        }
        let sessionName = ZmxLauncher.sessionName(for: sessionID)
        guard terminalManager.autoSleep.coordinator.wakeForInput(session: sessionName) else {
            return .error("pane could not be resumed")
        }
        let writer = ZmxPaneInputSubprocessWriter(launcher: launcher)
        return await Task.detached(priority: .utility) {
            handleSendPaneWithoutSurface_forTesting(
                text: text,
                pressEnter: pressEnter,
                sessionName: sessionName,
                writer: writer
            )
        }.value
    }

    /// Test seam: lets the spec test exercise acknowledged delivery without
    /// driving a libghostty surface. Production callers
    /// go through `handleSendPane` which performs worktree/pane validation
    /// before constructing a `SurfaceHandlePaneInputSink`.
    @MainActor
    internal static func handleSendPane_forTesting(
        text: String,
        pressEnter: Bool,
        sink: PaneInputSink
    ) -> ResponseMessage {
        guard sink.send(text: text, pressEnter: pressEnter) else {
            return .error("pane input was not accepted")
        }
        return .ok
    }

    nonisolated internal static func handleSendPaneWithoutSurface_forTesting(
        text: String,
        pressEnter: Bool,
        sessionName: String,
        writer: ZmxPaneInputWriter
    ) -> ResponseMessage {
        do {
            try writer.send(
                sessionName: sessionName,
                text: text + (pressEnter ? "\r" : "")
            )
            return .ok
        } catch {
            return .error("zmx send failed: \(error.localizedDescription)")
        }
    }
}

// MARK: - Multi-host worktree read & Attention forwarding

extension SocketRequestRouter: ControlRemoteWorktreeReadPlatform {
    private func savedRemotesLoaded() async -> [RemoteMac] {
        if remoteMacsModel.savedRemoteMacs.isEmpty {
            await remoteMacsModel.loadSavedRemotes()
        }
        return remoteMacsModel.savedRemoteMacs
    }

    private func resolveRemoteMac(_ selector: String, in remotes: [RemoteMac]) -> Result<RemoteMac, ControlRemoteReadError> {
        let byID = remotes.filter { $0.id.value == selector }
        let matches = byID.isEmpty ? remotes.filter { $0.label == selector } : byID
        guard !matches.isEmpty else {
            return .failure(.init("Unknown Remote Host '\(selector)'. Use a saved name or device ID from the Remote Hosts sidebar."))
        }
        guard matches.count == 1 else {
            let choices = matches.map { "\($0.label): \($0.id.value)" }.joined(separator: ", ")
            return .failure(.init("Ambiguous remote host '\(selector)'; use a unique device ID or name: \(choices)"))
        }
        return .success(matches[0])
    }

    private static let remoteGitOmittedReason = "Git summaries are only collected for local on-disk worktrees."

    private func hostStatus(
        for mac: RemoteMac,
        sleepingHostIDs: Set<RemoteDeviceID>,
        includeGit: Bool = false
    ) -> WorktreeListHostStatus {
        let identity = RemoteMacIdentity(mac)
        let connState = remoteMacsModel.connectionState(for: identity)
        let failure = remoteMacsModel.paneFeedFailure(for: identity)
        let status: WorktreeListHostStatus.Status
        if connState == .connected {
            if let failure {
                let lowered = failure.lowercased()
                status = (lowered.contains("unsupported") || lowered.contains("version") || lowered.contains("protocol"))
                    ? .unsupported : .unreachable
            } else if remoteMacsModel.worktreePanesByRemote[identity] == nil {
                status = .awaitingSnapshot
            } else {
                status = .connected
            }
        } else if sleepingHostIDs.contains(mac.id) {
            status = .asleep
        } else {
            status = .unreachable
        }
        return WorktreeListHostStatus(
            id: mac.id.value,
            label: mac.label,
            isLocal: false,
            status: status,
            gitStatusOmittedReason: includeGit ? Self.remoteGitOmittedReason : nil
        )
    }

    private func directRemoteRows(
        for mac: RemoteMac,
        matchingLocalRepos: [RepoEntry],
        localOriginKeys: Set<String>,
        projectSelector: String?
    ) -> [WorktreePanes] {
        let identity = RemoteMacIdentity(mac)
        let allDirect = (remoteMacsModel.worktreePanesByRemote[identity] ?? [])
            .filter { ($0.origin?.relayDepth ?? 0) == 0 }
        // Unfiltered queries (no --project, outside a worktree) include every direct
        // remote worktree, including remote-only and origin-less projects.
        guard let projectSelector else {
            return allDirect
        }
        let remoteRepos = remoteMacsModel.repositoriesByRemote[identity] ?? []
        if !localOriginKeys.isEmpty, !remoteRepos.isEmpty {
            let matchingRepoIDs = Set(remoteRepos.filter { repo in
                repo.originKey.map { localOriginKeys.contains($0) } == true
            }.map(\.id))
            return allDirect.filter { row in
                row.repositoryID.map { matchingRepoIDs.contains($0) } == true
            }
        }
        if !matchingLocalRepos.isEmpty {
            let localNames = Set(matchingLocalRepos.map(\.displayName))
            let repoOriginByID = Dictionary(remoteRepos.map { ($0.id, $0.originKey) }, uniquingKeysWith: { first, _ in first })
            return allDirect.filter { row in
                guard localNames.contains(row.repoDisplayName) else { return false }
                // When the local repo has no Git origin, do not merge it with a remote repo
                // that belongs to a different explicit Git origin.
                if let repoID = row.repositoryID, let remoteOrigin = repoOriginByID[repoID] ?? nil,
                   !localOriginKeys.contains(remoteOrigin) {
                    return false
                }
                return true
            }
        }
        let matchingRepoIDs = Set(remoteRepos.filter {
            $0.id == projectSelector || $0.displayName == projectSelector
        }.map(\.id))
        return allDirect.filter { row in
            row.repoDisplayName == projectSelector
                || row.repositoryID == projectSelector
                || row.repositoryID.map { matchingRepoIDs.contains($0) } == true
        }
    }

    private func resolveLocalOriginKeys(for repos: [RepoEntry]) async -> Set<String> {
        var keys = Set(repos.compactMap(\.originKey))
        let missing = repos.filter { $0.originKey == nil && $0.isGitTracked }
        for repo in missing {
            if let key = try? await GitRepositoryOrigin.advertised(repoPath: repo.path)?.identityKey {
                keys.insert(key)
            }
        }
        return keys
    }

    private func resolveRemoteTarget(
        target: String,
        remote: String?
    ) async -> Result<(mac: RemoteMac, identity: RemoteMacIdentity, row: WorktreePanes), ControlRemoteReadError> {
        let remotes = await savedRemotesLoaded()
        if let bound = Self.authorizedRemoteAttentionTarget {
            guard let currentMac = remotes.first(where: { RemoteMacIdentity($0) == bound.identity }) else {
                return .failure(.init("The target host changed during approval. Retry the request."))
            }
            let sleeping = remoteMacsModel.sleepingSnapshot().hostIDs
            let status = hostStatus(for: currentMac, sleepingHostIDs: sleeping).status
            guard status == .connected else {
                return .failure(.init("Remote host '\(currentMac.label)' is \(status.rawValue)."))
            }
            let directRows = (remoteMacsModel.worktreePanesByRemote[bound.identity] ?? [])
                .filter { ($0.origin?.relayDepth ?? 0) == 0 }
            let standardizedBound = URL(fileURLWithPath: bound.worktreePath).standardizedFileURL.path
            guard let row = directRows.first(where: {
                URL(fileURLWithPath: $0.path).standardizedFileURL.path == standardizedBound
            }) else {
                return .failure(.init("The approved worktree '\(bound.worktreePath)' is no longer available on '\(currentMac.label)'."))
            }
            return .success((currentMac, bound.identity, row))
        }

        let mac: RemoteMac
        let lookupTarget: String
        if let address = RemoteTeamAddress(rawValue: target) {
            if let remote {
                switch resolveRemoteMac(remote, in: remotes) {
                case .success(let explicit) where explicit.id == address.deviceID:
                    mac = explicit
                case .success(let explicit):
                    return .failure(.init("Target address belongs to host '\(address.deviceID.value)', not '\(explicit.label)'."))
                case .failure(let error):
                    return .failure(error)
                }
            } else if let found = remotes.first(where: { $0.id == address.deviceID }) {
                mac = found
            } else {
                return .failure(.init("Unknown Remote Host '\(address.deviceID.value)'."))
            }
            lookupTarget = address.worktreePath
        } else if let remote {
            switch resolveRemoteMac(remote, in: remotes) {
            case .success(let resolved): mac = resolved
            case .failure(let error): return .failure(error)
            }
            lookupTarget = target
        } else {
            return .failure(.init("Specify --remote <host> or a graftty-mac:// address for remote targets."))
        }

        let identity = RemoteMacIdentity(mac)
        let sleeping = remoteMacsModel.sleepingSnapshot().hostIDs
        let status = hostStatus(for: mac, sleepingHostIDs: sleeping).status
        guard status == .connected else {
            return .failure(.init("Remote host '\(mac.label)' is \(status.rawValue)."))
        }
        let directRows = (remoteMacsModel.worktreePanesByRemote[identity] ?? [])
            .filter { ($0.origin?.relayDepth ?? 0) == 0 }
        let matches: [WorktreePanes]
        if lookupTarget.hasPrefix("/") {
            let standardized = URL(fileURLWithPath: lookupTarget).standardizedFileURL.path
            matches = directRows.filter {
                URL(fileURLWithPath: $0.path).standardizedFileURL.path == standardized
            }
        } else {
            matches = directRows.filter { row in
                row.displayName == lookupTarget
                    || row.sidebar?.originalDisplayName == lookupTarget
                    || WorktreeNameSanitizer.sanitize(row.displayBranch) == lookupTarget
            }
        }
        guard !matches.isEmpty else {
            return .failure(.init("Unknown worktree '\(lookupTarget)' on host '\(mac.label)'."))
        }
        guard matches.count == 1 else {
            let choices = matches.map { WorktreeReference.qualifiedAddress(host: mac.id, path: $0.path) }.joined(separator: ", ")
            return .failure(.init("Ambiguous worktree '\(lookupTarget)' on host '\(mac.label)'. Use a canonical address: \(choices)"))
        }
        return .success((mac, identity, matches[0]))
    }

    func remoteWorktreeList(
        matchingLocalRepos: [RepoEntry],
        projectSelector: String?,
        remote: String?,
        includeGit: Bool
    ) async -> Result<WorktreeListResult, ControlRemoteReadError> {
        let remotes = await savedRemotesLoaded()
        let sleepingHostIDs = remoteMacsModel.sleepingSnapshot().hostIDs
        let targetRemotes: [RemoteMac]
        if let remote {
            switch resolveRemoteMac(remote, in: remotes) {
            case .success(let mac): targetRemotes = [mac]
            case .failure(let error): return .failure(error)
            }
        } else {
            targetRemotes = remotes
        }

        let localOriginKeys = await resolveLocalOriginKeys(for: matchingLocalRepos)
        var hostStatuses: [WorktreeListHostStatus] = []
        var connectedTargets: [RemoteMac] = []
        for mac in targetRemotes {
            let status = hostStatus(for: mac, sleepingHostIDs: sleepingHostIDs, includeGit: includeGit)
            hostStatuses.append(status)
            if status.status == .connected {
                connectedTargets.append(mac)
            }
        }
        var rosterByWorktreePath: [String: [TeamListAgent]] = [:]
        if !connectedTargets.isEmpty {
            let rosterMembers = await remoteTeamRouter.members()
            for member in rosterMembers {
                rosterByWorktreePath[member.worktreePath, default: []].append(contentsOf: member.agents)
            }
        }

        var items: [WorktreeListItem] = []
        for mac in connectedTargets {
            let rows = directRemoteRows(
                for: mac,
                matchingLocalRepos: matchingLocalRepos,
                localOriginKeys: localOriginKeys,
                projectSelector: projectSelector
            )
            items += rows.map { row in
                let canonical = WorktreeReference.qualifiedAddress(host: mac.id, path: row.path)
                return WorktreeSummaryBuilder.listItem(
                    fromRemote: row,
                    hostID: mac.id,
                    hostLabel: mac.label,
                    rosterAgents: rosterByWorktreePath[canonical] ?? []
                )
            }
        }
        return .success(WorktreeListResult(hosts: hostStatuses, worktrees: items))
    }

    func showRemoteWorktreeContext(
        target: String,
        remote: String?
    ) async -> ResponseMessage {
        let resolved: (mac: RemoteMac, identity: RemoteMacIdentity, row: WorktreePanes)
        switch await resolveRemoteTarget(target: target, remote: remote) {
        case .success(let value): resolved = value
        case .failure(let error): return .error(error.description)
        }
        var row = resolved.row
        if let reply = try? await remoteMacsModel.sendWorktreeManagement(
            identity: resolved.identity,
            request: .worktreeDetail(worktreeID: row.path, knownRevision: nil)
        ), case .worktreeDetail(.detail(let detail)) = reply {
            row = row.applying(detail: detail)
        }
        return .worktreeContext(WorktreeSummaryBuilder.contextResult(
            fromRemote: row,
            hostID: resolved.mac.id,
            hostLabel: resolved.mac.label
        ))
    }

    func remoteAttentionItems(
        worktree: String?,
        matchingLocalRepos: [RepoEntry],
        projectSelector: String?,
        remote: String?
    ) async -> Result<[AttentionListItem], ControlRemoteReadError> {
        if let worktree {
            switch await resolveRemoteTarget(target: worktree, remote: remote) {
            case .success(let resolved):
                let summary = WorktreeSummaryBuilder.attentionSummary(forRemote: resolved.row)
                let canonical = WorktreeReference.qualifiedAddress(host: resolved.mac.id, path: resolved.row.path)
                return .success(WorktreeSummaryBuilder.attentionItems(
                    from: summary,
                    worktreePath: canonical,
                    worktreeName: resolved.row.displayName,
                    projectName: resolved.row.repoDisplayName,
                    hostID: resolved.mac.id.value,
                    hostLabel: resolved.mac.label,
                    isLocal: false
                ))
            case .failure(let error):
                return .failure(error)
            }
        }

        let remotes = await savedRemotesLoaded()
        let sleepingHostIDs = remoteMacsModel.sleepingSnapshot().hostIDs
        let targetRemotes: [RemoteMac]
        if let remote {
            switch resolveRemoteMac(remote, in: remotes) {
            case .success(let mac):
                let status = hostStatus(for: mac, sleepingHostIDs: sleepingHostIDs).status
                guard status == .connected else {
                    return .failure(.init("Remote host '\(mac.label)' is \(status.rawValue)."))
                }
                targetRemotes = [mac]
            case .failure(let error):
                return .failure(error)
            }
        } else {
            targetRemotes = remotes
        }

        let localOriginKeys = await resolveLocalOriginKeys(for: matchingLocalRepos)
        var items: [AttentionListItem] = []
        for mac in targetRemotes {
            guard hostStatus(for: mac, sleepingHostIDs: sleepingHostIDs).status == .connected else { continue }
            let rows = directRemoteRows(
                for: mac,
                matchingLocalRepos: matchingLocalRepos,
                localOriginKeys: localOriginKeys,
                projectSelector: projectSelector
            )
            for row in rows {
                let summary = WorktreeSummaryBuilder.attentionSummary(forRemote: row)
                let canonical = WorktreeReference.qualifiedAddress(host: mac.id, path: row.path)
                items += WorktreeSummaryBuilder.attentionItems(
                    from: summary,
                    worktreePath: canonical,
                    worktreeName: row.displayName,
                    projectName: row.repoDisplayName,
                    hostID: mac.id.value,
                    hostLabel: mac.label,
                    isLocal: false
                )
            }
        }
        return .success(items)
    }

    func answerRemoteAttention(
        target: String,
        remote: String?,
        paneID: String?,
        occurrence: String,
        text: String,
        option: String?,
        sender: String
    ) async -> ResponseMessage {
        let resolved: (mac: RemoteMac, identity: RemoteMacIdentity, row: WorktreePanes)
        switch await resolveRemoteTarget(target: target, remote: remote) {
        case .success(let value): resolved = value
        case .failure(let error): return .error(error.description)
        }
        guard let stop = resolved.row.sidebar?.unseenAgentStop, stop.question != nil,
              AttentionOccurrenceToken.id(for: stop.occurrence) == occurrence else {
            return .error("This request has changed or already cleared.")
        }
        let effectiveText: String
        if let option {
            guard let liveOptions = stop.recap?.options, !liveOptions.isEmpty else {
                return .error("This ask does not offer predefined options; use --text or --stdin.")
            }
            guard let matched = liveOptions.first(where: { $0.label == option }) else {
                let choices = liveOptions.map { "'\($0.label)'" }.joined(separator: ", ")
                return .error("Option '\(option)' does not match any live option on this ask. Available options: \(choices).")
            }
            effectiveText = matched.label
        } else {
            effectiveText = text
        }
        let resolvedPaneID: String
        if let paneID, !paneID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolvedPaneID = paneID
        } else if let askerSlotID = stop.paneSlotID,
                  let session = resolved.row.sidebar?.paneIDs?.first(where: { $0.value == askerSlotID })?.key {
            resolvedPaneID = session
        } else {
            return .error("This agent isn't in a Graftty pane. Answer in its terminal.")
        }
        // Pre-wrap here and pass sender: nil so both older remote hosts (without
        // `sender` support) and newer hosts record `.agent` provenance without
        // double-wrapping or clipping the closing tag.
        guard let wrapped = AttentionAnswerDelivery.formatAnswer(effectiveText, sender: sender) else {
            return .error("Type an answer first.")
        }
        do {
            let reply = try await remoteMacsModel.sendWorktreeManagement(
                identity: resolved.identity,
                request: .answerRequest(
                    worktreeID: resolved.row.path,
                    paneID: resolvedPaneID,
                    occurrence: stop.occurrence,
                    text: wrapped,
                    sender: nil
                )
            )
            switch reply {
            case .ok: return .ok
            case .error(_, let message, _, _): return .error(message)
            default: return .error("Unexpected response while answering remote Attention request.")
            }
        } catch {
            return .error("Couldn't reach '\(resolved.mac.label)' to answer: \(error.localizedDescription)")
        }
    }

    func dismissRemoteAttention(
        target: String,
        remote: String?,
        paneID: String?,
        occurrence: String?,
        allNotices: Bool
    ) async -> ResponseMessage {
        let resolved: (mac: RemoteMac, identity: RemoteMacIdentity, row: WorktreePanes)
        switch await resolveRemoteTarget(target: target, remote: remote) {
        case .success(let value): resolved = value
        case .failure(let error): return .error(error.description)
        }
        if allNotices {
            let notices = resolved.row.sidebar?.unreadAgentNotices ?? []
            guard !notices.isEmpty else { return .ok }
            for notice in notices {
                do {
                    let reply = try await remoteMacsModel.sendWorktreeManagement(
                        identity: resolved.identity,
                        request: .acknowledgeOccurrence(
                            worktreeID: resolved.row.path,
                            paneID: nil,
                            occurrence: notice.occurrence
                        )
                    )
                    if case .error(_, let message, _, _) = reply {
                        return .error(message)
                    }
                } catch {
                    return .error("Couldn't reach '\(resolved.mac.label)' to dismiss notices: \(error.localizedDescription)")
                }
            }
            return .ok
        }
        guard let token = occurrence else {
            return .error("Specify either --occurrence <id> or --all-notices.")
        }
        func paneMatches(_ stop: SidebarAgentStop) -> Bool {
            guard let paneID else { return true }
            guard let slotID = stop.paneSlotID else { return false }
            return resolved.row.sidebar?.paneIDs?[paneID] == slotID
        }
        // Asks, notices, and worktree-level userNotify are acknowledged with
        // `paneID: nil` (`SidebarHostNavigation.acknowledge`); non-nil `paneID`
        // is forwarded only for pane-scoped `paneAttention`.
        var matchedOccurrence: SidebarAttentionOccurrence?
        var ackPaneID: String?
        if let stop = resolved.row.sidebar?.unseenAgentStop,
           AttentionOccurrenceToken.id(for: stop.occurrence) == token,
           paneMatches(stop) {
            matchedOccurrence = stop.occurrence
            ackPaneID = nil
        } else if let notice = resolved.row.sidebar?.unreadAgentNotices?.first(where: {
            AttentionOccurrenceToken.id(for: $0.occurrence) == token && paneMatches($0)
        }) {
            matchedOccurrence = notice.occurrence
            ackPaneID = nil
        } else if paneID == nil, let att = resolved.row.attention,
                  AttentionOccurrenceToken.id(for: att) == token {
            matchedOccurrence = att
            ackPaneID = nil
        } else if let paneID,
                  let leaf = resolved.row.layout?.leaves.first(where: { $0.sessionName == paneID }),
                  let text = leaf.attentionText {
            let occ = SidebarAttentionOccurrence(
                timestamp: leaf.attentionTimestamp,
                text: text,
                source: leaf.attentionSource
            )
            if AttentionOccurrenceToken.id(for: occ) == token {
                matchedOccurrence = occ
                ackPaneID = paneID
            }
        }
        guard let matchedOccurrence else {
            return .error("This request has changed or already cleared.")
        }
        do {
            let reply = try await remoteMacsModel.sendWorktreeManagement(
                identity: resolved.identity,
                request: .acknowledgeOccurrence(
                    worktreeID: resolved.row.path,
                    paneID: ackPaneID,
                    occurrence: matchedOccurrence
                )
            )
            switch reply {
            case .ok: return .ok
            case .error(_, let message, _, _): return .error(message)
            default: return .error("Unexpected response while dismissing remote Attention item.")
            }
        } catch {
            return .error("Couldn't reach '\(resolved.mac.label)' to dismiss: \(error.localizedDescription)")
        }
    }
}
