import SwiftUI
import AppKit
import CryptoKit
import GrafttyCommandUI
import GrafttyHostAgent
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient

 extension PaneControlRequest {
    var primaryTarget: String? {
        switch self {
        case .split(let target, _), .close(let target, _),
             .equalize(let target), .resize(let target, _, _, _):
            return target
        case .swap(let source, _):
            return source
        }
    }
}

 extension WorktreeManagementRequest {
    var targetsRelayedResource: Bool {
        switch self {
        case .runnerUpdate, .compute, .hostFile, .hostApproval, .projectSetup, .setupProject, .agentSkills, .placement, .agentCompletions, .watchAccess, .tailcatEndpoint, .wakeOnLAN, .hostPresentation, .listRepositories, .moveProject,
             .listRemoteMacConnections, .connectRemoteMac, .renameRemoteMac, .renameByAddress:
            return false
        case .create(let repositoryID, _, _, _, _, _),
             .pullDefaultBranch(let repositoryID), .projectIcon(let repositoryID, _),
             .moveWorktree(let repositoryID, _, _, _), .setWorktreeOrder(let repositoryID, _),
             .setWorktreeQueue(let repositoryID, _, _, _),
             .setPinnedRank(let repositoryID, _, _), .setWorktreePinned(let repositoryID, _, _, _),
             .setWorktreeAutoTrack(let repositoryID, _, _), .setProjectRank(let repositoryID, _, _):
            return repositoryID.hasPrefix("relay-repository-")
        case .agentModels(_, let target):
            return target?.hasPrefix("relay-repository-") == true || target?.hasPrefix("relay-worktree-") == true
        case .addAgent(let worktreeID, _, _, _), .agentConversation(let worktreeID, _, _), .worktreeAgentCompletions(let worktreeID), .openResource(let worktreeID, _), .open(let worktreeID),
             .delete(let worktreeID, _, _), .deletionPreview(let worktreeID), .rename(let worktreeID, _),
             .acknowledge(let worktreeID, _), .acknowledgeOccurrence(let worktreeID, _, _), .worktreeIcon(let worktreeID, _, _),
             .worktreeDetail(let worktreeID, _),
             .explainRequest(let worktreeID, _), .answerRequest(let worktreeID, _, _, _, _), .terminalText(let worktreeID, _, _):
            return worktreeID.hasPrefix("relay-worktree-")
        }
    }
}

extension GrafttyApp {
    /// A paired device's worktree order change (LAYOUT-2.153). The order is
    /// saved before it is applied, so a `persistence-failed` reply leaves the
    /// host unchanged. Synchronous so save and apply share one main-actor
    /// turn: a suspended save would let a newer local order change land and
    /// then be overwritten by this older request.
    @MainActor
    static func applyRemoteWorktreeOrder(
        _ mode: WorktreeOrderMode,
        repositoryID: String,
        appState: Binding<AppState>
    ) -> WorktreeManagementResponse {
        var candidate = appState.wrappedValue
        guard SidebarHostNavigation.setWorktreeOrder(mode, in: &candidate, repositoryID: repositoryID) else {
            return .error(code: "repository-unavailable", message: "The repository is no longer available for sorting.", forceAllowed: false, shortStatus: nil)
        }
        do {
            try persistAppStateSynchronously(candidate)
        } catch {
            return .error(code: "persistence-failed", message: error.localizedDescription, forceAllowed: false, shortStatus: nil)
        }
        appState.wrappedValue = candidate
        return .ok
    }

    /// Builds the paired-device `PaneControlChannelHandler` mutator. Relayed
    /// panes forward to their owning Mac; local targets map session names to
    /// `PaneSlotID`s and drive the same pane-layout statics as the sidebar.
    static func makePaneControlMutator(
        appState appStateBinding: Binding<AppState>,
        terminalManager: TerminalManager,
        services: AppServices
    ) -> PaneControlChannelHandler.Mutator {
        let paneControlMutator: PaneControlChannelHandler.Mutator = { request in
            if let target = request.primaryTarget,
               target.hasPrefix("relay-pane-") {
                return await services.remoteMacsModel.sendRelayedPaneControl(request)
                    ?? .error(
                        code: "not-found",
                        message: "unknown or disconnected relayed pane"
                    )
            }
            return await MainActor.run { () -> PaneControlResponse in
                switch request {
                case .split(let target, let direction):
                    guard let paneID = terminalManager.paneID(forSessionName: target) else {
                        return .error(
                            code: "not-found",
                            message: "no pane with session name '\(target)'"
                        )
                    }
                    let split: PaneSplit
                    switch direction {
                    case .right:
                        split = .right
                    case .down:
                        split = .down
                    case .left:
                        split = .left
                    case .up:
                        split = .up
                    }
                    let slot = PaneSlotID(id: paneID)
                    let targetWorktreePath =
                        appStateBinding.wrappedValue.repos.lazy
                        .flatMap(\.worktrees)
                        .first(where: {
                            $0.splitTree.containsLeaf(slot)
                        })?.path
                    let targetWindow = terminalManager.view(for: slot)?.window
                    let targetIsVisible =
                        NSApp?.isHidden != true
                        && targetWindow?.isExposedForTerminalRendering == true
                    guard let newID = PaneCommands.splitPane(
                        appState: appStateBinding,
                        terminalManager: terminalManager,
                        targetID: slot,
                        split: split,
                        activateNewPane: false,
                        preserveZoom: true
                    ) else {
                        return .error(
                            code: "conflict",
                            message: "split rejected (target not in a running worktree, or surface creation failed)"
                        )
                    }
                    let newPaneVisibleInLayout = targetWorktreePath.flatMap {
                        appStateBinding.wrappedValue.worktree(forPath: $0)?.visibleTerminalSlots.contains(newID)
                    } ?? false
                    if !targetIsVisible || !newPaneVisibleInLayout {
                        terminalManager.setVisible(false, for: newID)
                    }
                    if let targetWorktreePath {
                        terminalManager.surfaceBudget.noteCreated(
                            worktreePath: targetWorktreePath,
                            splitTreesByPath: appStateBinding.wrappedValue
                                .runningSplitTreesByPath()
                        )
                    }
                    guard let sessionName = terminalManager
                        .zmxSessionName(for: newID) else {
                        return .error(
                            code: "conflict",
                            message: "split succeeded without a pane session"
                        )
                    }
                    return .splitCreated(sessionName: sessionName)
                case let .close(target, confirmIfRunning):
                    guard let paneID = terminalManager.paneID(forSessionName: target) else {
                        return .error(
                            code: "not-found",
                            message: "no pane with session name '\(target)'"
                        )
                    }
                    let slot = PaneSlotID(id: paneID)
                    if confirmIfRunning, let work = PaneCommands.runningWork(appState: appStateBinding.wrappedValue,
                        terminalManager: terminalManager, targetID: slot) { return work.refusal }
                    PaneCommands.closePane(
                        appState: appStateBinding,
                        terminalManager: terminalManager,
                        targetID: slot,
                        userInitiated: true,
                        activateReplacement: terminalManager.view(for: slot)?.window?.isKeyWindow == true
                    )
                    return .ok
                case .swap:
                    // No `swapPanes` exists on the desktop side yet —
                    // the AppState splittree API doesn't expose a swap
                    // primitive, and adding one is out of scope for R5
                    // per the plan's "don't refactor AppState" guidance.
                    // Follow-up: REMOTE-7.x swap support.
                    return .error(
                        code: "unsupported",
                        message: "swap is not implemented on this host yet"
                    )
                case .equalize(let target):
                    guard let paneID = terminalManager.paneID(
                        forSessionName: target
                    ) else {
                        return .error(
                            code: "not-found",
                            message: "no pane with session name '\(target)'"
                        )
                    }
                    PaneCommands.equalizeSplits(
                        appState: appStateBinding,
                        around: PaneSlotID(id: paneID),
                        preserveZoom: true
                    )
                    return .ok
                case let .resize(
                    target,
                    direction,
                    amount,
                    viewportExtent
                ):
                    guard let paneID = terminalManager.paneID(
                        forSessionName: target
                    ) else {
                        return .error(
                            code: "not-found",
                            message: "no pane with session name '\(target)'"
                        )
                    }
                    let resizeDirection: ResizeDirection
                    switch direction {
                    case .right:
                        resizeDirection = .right
                    case .down:
                        resizeDirection = .down
                    case .left:
                        resizeDirection = .left
                    case .up:
                        resizeDirection = .up
                    }
                    let viewerBounds = viewportExtent.map { extent in
                        switch direction {
                        case .left, .right:
                            return CGRect(
                                x: 0,
                                y: 0,
                                width: CGFloat(extent),
                                height: 1
                            )
                        case .up, .down:
                            return CGRect(
                                x: 0,
                                y: 0,
                                width: 1,
                                height: CGFloat(extent)
                            )
                        }
                    }
                    guard PaneCommands.resizeSplit(
                        appState: appStateBinding,
                        target: PaneSlotID(id: paneID),
                        direction: resizeDirection,
                        pixels: amount,
                        ancestorBounds: viewerBounds,
                        preserveZoom: true
                    ) else {
                        return .error(
                            code: "no-matching-split",
                            message: "no split in that direction can be resized"
                        )
                    }
                    return .ok
                }
            }
        }
        return paneControlMutator
    }

    /// Builds the paired-device `WorktreeManagementChannelHandler` mutator.
    /// Relayed resources forward to their owning Mac; local requests run
    /// against `appState` and the shared worktree flows.
    static func makeWorktreeManagementMutator(
        appState appStateBinding: Binding<AppState>,
        workspaceWindows: WorkspaceWindows,
        terminalManager: TerminalManager,
        services appServices: @escaping @Sendable () -> AppServices,
        worktreeManagement: WorktreeManagement,
        portScanner panesPortScanner: PortScanner,
        localWorktreeOrigin: WorktreeOrigin
    ) -> WorktreeManagementChannelHandler.Mutator {
        let worktreeManagementMutator:
            WorktreeManagementChannelHandler.Mutator = { request in
            var services: AppServices { appServices() }
            if request.targetsRelayedResource {
                return await services.remoteMacsModel
                    .sendPairedClientWorktreeManagement(request)
                    ?? .error(
                        code: "not-found",
                        message: "unknown or disconnected relayed resource",
                        forceAllowed: false,
                        shortStatus: nil
                    )
            }

            switch request {
            case let .agentModels(provider, _):
                return await ViewerAgentLaunch.models(provider: provider)
            case let .addAgent(path, provider, model, operationID):
                let router = await MainActor.run { SocketRequestRouter(appState: appStateBinding, terminalManager: terminalManager, services: services) }
                return await ViewerAgentLaunch.add(path: path, provider: provider, model: model, operationID: operationID, platform: router)
            case .projectSetup:
                return .error(code: "setup-forbidden", message: "Open a paired project setup connection.", forceAllowed: false, shortStatus: nil)
            case .setupProject(let setup):
                let router = await MainActor.run { SocketRequestRouter(appState: appStateBinding, terminalManager: terminalManager, services: services) }
                return await PairedProjectSetup.shared.run(setup, repositories: appStateBinding.wrappedValue.repos,
                                                          register: router.registerPairedProject)
            case .hostFile:
                return .error(code: "file-copy-forbidden", message: "File copy requires a directly paired host connection.", forceAllowed: false, shortStatus: nil)
            case .hostApproval(let request):
                guard PairedHostRequest.canAnswerApprovals(in: services.trustedPeerStore) else {
                    return .error(code: HostApprovalRequest.forbiddenCode, message: "Only a paired iPhone or iPad can answer approvals.",
                                  forceAllowed: false, shortStatus: nil)
                }
                return await services.remoteMacsModel.socketApprovals.requests.respond(to: request)
            case .agentSkills:
                return .error(code: "skills-unavailable", message: "Skill staging is unavailable on this host.", forceAllowed: false, shortStatus: nil)
            case .compute(let action):
                return await ComputeWorker.shared.handle(action, store: services.trustedPeerStore,
                    repositories: appStateBinding.wrappedValue.repos)
            case .placement:
                return .error(code: "placement-unavailable", message: "Placement admission is unavailable on this host.", forceAllowed: false, shortStatus: nil)
            case let .agentConversation(path, agentID, action):
                let router = await MainActor.run { SocketRequestRouter(appState: appStateBinding, terminalManager: terminalManager, services: services) }
                return await AgentControl.conversation(path: path, agentID: agentID, action: action, platform: router)
            case .agentCompletions:
                return .agentCompletions(await terminalManager.agentCompletionLoader?(nil, nil) ?? [])
            case .worktreeAgentCompletions(let worktreeID):
                return .agentCompletions(await terminalManager.agentCompletionLoader?(worktreeID, nil) ?? [])
            case let .openResource(worktreeID, request):
                do {
                    switch request {
                    case .list:
                        guard let deviceID = PairedHostRequest.identity?.deviceID else { throw RemoteOpenStore.Failure.expired }
                        return .openResource(.offers(await RemoteOpenStore.shared.list(worktree: worktreeID, deviceID: deviceID)))
                    case .authenticate(let url):
                        guard let authentication = WorktreeAuthenticationURL(url: url) else {
                            return .error(code: "invalid-authentication", message: "This link has no supported local sign-in callback.", forceAllowed: false, shortStatus: nil)
                        }
                        let paneIDs = await MainActor.run { () -> [PaneSlotID] in
                            guard let worktree = appStateBinding.wrappedValue.worktree(forPath: worktreeID),
                                  worktree.state == .running else { return [] }
                            return worktree.splitTree.allLeaves
                        }
                        let bindings = await panesPortScanner.refreshedBindings(for: paneIDs)
                        let listeners = bindings.filter { $0.scope == .loopback }.map {
                            WorktreePort(port: $0.port, scope: .loopback, processName: $0.processName, host: $0.host)
                        }
                        return await MainActor.run {
                            guard let worktree = appStateBinding.wrappedValue.worktree(forPath: worktreeID),
                                  worktree.state == .running, worktree.splitTree.allLeaves == paneIDs,
                                  let callbackHost = authentication.resolveCallbackHost(in: listeners) else {
                                return .error(code: "authentication-unavailable", message: "The sign-in callback is no longer listening in this worktree. Start re-auth again.", forceAllowed: false, shortStatus: nil)
                            }
                            return .openResource(.authentication(url: url, callbackHost: callbackHost))
                        }
                    case .port(let port, let host, let session):
                        let livePanes: @MainActor @Sendable () -> [PaneSlotID] = {
                            guard let worktree = appStateBinding.wrappedValue.worktree(forPath: worktreeID),
                                  worktree.state == .running else { return [] }
                            if let session { return worktree.paneSlot(forSessionName: session).map { [$0] } ?? [] }
                            return worktree.splitTree.allLeaves
                        }
                        let paneIDs = await livePanes()
                        let bindings = await panesPortScanner.refreshedBindings(for: paneIDs)
                        let listeners = PortBinding.worktreePorts(from: bindings, requestedHost: host)
                        return await MainActor.run {
                            guard !paneIDs.isEmpty, livePanes() == paneIDs,
                                  let listener = listeners.first(where: { $0.port == port }),
                                  let url = listener.url else {
                                return PageAccess.serverStopped(port)
                            }
                            // A wildcard/LAN bind can still advertise a loopback URL.
                            guard BrowserTunnelApprovalStore.shared.admits(listener, among: bindings) else {
                                return PageAccess.needsHostApproval(port, hostHasSettings: true)
                            }
                            return .openResource(.url(url))
                        }
                    case .keepPort(let port, _):
                        return PageAccess.accessEnded(port)
                    case .openPage, .checkPage, .closePage:
                        return .error(code: "unsupported", message: "Connect directly to this worktree's host to open its pages.", forceAllowed: false, shortStatus: nil)
                    case .openOnHost(let id):
                        guard let deviceID = PairedHostRequest.identity?.deviceID else { throw RemoteOpenStore.Failure.expired }
                        let router = await MainActor.run { SocketRequestRouter(appState: appStateBinding, terminalManager: terminalManager, services: services) }
                        try await router.openOfferedLink(id: id, worktree: worktreeID, for: deviceID)
                        return .ok
                    case let .read(id, offset):
                        guard let deviceID = PairedHostRequest.identity?.deviceID else { throw RemoteOpenStore.Failure.expired }
                        return .openResource(.chunk(try await RemoteOpenStore.shared.read(id: id, worktree: worktreeID, offset: offset, deviceID: deviceID)))
                    }
                } catch {
                    return .error(code: "file-preview", message: error.localizedDescription, forceAllowed: false, shortStatus: nil)
                }

            case let .moveProject(id, relativeTo, after):
                return await MainActor.run {
                    GrafttyApp.persistingChanges(to: appStateBinding) {
                        var navigation = appStateBinding.wrappedValue.sidebarNavigation ?? .init()
                        navigation.order.discover(SidebarHostController.shared.localProjects(appStateBinding.wrappedValue.repos, owner: localWorktreeOrigin).map(\.id))
                        guard navigation.order.move(id, relativeTo: relativeTo, after: after) else {
                            return .error(code: "invalid-move", message: "Project order changed; refresh and try again.", forceAllowed: false, shortStatus: nil)
                        }
                        appStateBinding.wrappedValue.sidebarNavigation = navigation
                        return .ok
                    }
                }
            case let .setPinnedRank(repositoryID, worktreeID, rank):
                return await MainActor.run {
                    GrafttyApp.persistingChanges(to: appStateBinding) {
                        SidebarHostNavigation.setPinnedRank(rank, worktreeID: worktreeID, repositoryID: repositoryID, in: &appStateBinding.wrappedValue)
                            ? .ok : .error(code: "invalid-rank", message: "This pinned agent is no longer available.", forceAllowed: false, shortStatus: nil)
                    }
                }
            case let .setWorktreeQueue(repositoryID, worktreeID, entryID, action):
                let outcome: Result<(TeamEventDispatcher, WorktreeQueue?, WorktreeQueue?, [RepoEntry]), Error> = await MainActor.run {
                    do {
                        let previousQueue = appStateBinding.wrappedValue.worktree(forPath: worktreeID)?.queue
                        try appStateBinding.wrappedValue.applyMenuAction(action, path: worktreeID, repository: repositoryID, entryID: entryID)
                        GrafttyApp.persistAppState(appStateBinding.wrappedValue)
                        return .success((
                            services.teamEventDispatcher,
                            previousQueue,
                            appStateBinding.wrappedValue.worktree(forPath: worktreeID)?.queue,
                            appStateBinding.wrappedValue.repos
                        ))
                    } catch {
                        return .failure(error)
                    }
                }
                switch outcome {
                case .success(let (dispatcher, previousQueue, updatedQueue, repos)):
                    await OffMainIO.run {
                        try? dispatcher.dispatchWorktreeQueueTransition(
                            worktreePath: worktreeID,
                            before: previousQueue,
                            after: updatedQueue,
                            action: action,
                            repos: repos
                        )
                    }
                    return .ok
                case .failure(let error):
                    return .error(code: "invalid-queue", message: error.localizedDescription, forceAllowed: false, shortStatus: nil)
                }
            case let .setWorktreePinned(repositoryID, worktreeID, isPinned, rank):
                return await MainActor.run {
                    GrafttyApp.persistingChanges(to: appStateBinding) {
                        SidebarHostNavigation.setWorktreePinned(isPinned, repositoryID: repositoryID, worktreeID: worktreeID, rank: rank, in: &appStateBinding.wrappedValue)
                            ? .ok : .error(code: "invalid-pin", message: "This worktree's pin state could not be changed.", forceAllowed: false, shortStatus: nil)
                    }
                }
            case let .setWorktreeAutoTrack(repositoryID, worktreeID, isEnabled):
                return await MainActor.run {
                    GrafttyApp.persistingChanges(to: appStateBinding) {
                        GrafttyApp.setAutoTracking(isEnabled, repositoryID: repositoryID, worktreeID: worktreeID,
                                                   appState: appStateBinding, statsStore: services.statsStore)
                            ? .ok : .error(code: "invalid-auto-track", message: "This worktree can't be auto-tracked.", forceAllowed: false, shortStatus: nil)
                    }
                }
            case let .setProjectRank(repositoryID, rank, changedAt):
                return await MainActor.run {
                    GrafttyApp.persistingChanges(to: appStateBinding) {
                        SidebarHostNavigation.setProjectRank(rank, changedAt: changedAt, repositoryID: repositoryID, in: &appStateBinding.wrappedValue)
                            ? .ok : .error(code: "invalid-rank", message: "This project is no longer available.", forceAllowed: false, shortStatus: nil)
                    }
                }
            case let .setWorktreeOrder(repositoryID, mode):
                return await MainActor.run {
                    GrafttyApp.applyRemoteWorktreeOrder(mode, repositoryID: repositoryID, appState: appStateBinding)
                }
            case let .moveWorktree(repositoryID, worktreeID, relativeTo, after):
                return await MainActor.run {
                    GrafttyApp.persistingChanges(to: appStateBinding) {
                        guard SidebarHostNavigation.moveWorktree(in: &appStateBinding.wrappedValue, repositoryID: repositoryID, worktreeID: worktreeID, relativeTo: relativeTo, after: after) else {
                            return .error(code: "invalid-move", message: "Move worktrees within their folder, after the main checkout, while the repository uses manual order.", forceAllowed: false, shortStatus: nil)
                        }
                        return .ok
                    }
                }
            case let .worktreeIcon(worktreeID, revision, preferSVG):
                let repos = await MainActor.run { appStateBinding.wrappedValue.repos }
                if preferSVG == true,
                   let drawing = WorktreeDrawingRenderer.svgResponse(for: repos, worktreeID: worktreeID, revision: revision) {
                    return .worktreeDrawing(svg: drawing.svg, hue: drawing.hue)
                }
                return .icon(WorktreeDrawingRenderer.iconResponse(for: repos, worktreeID: worktreeID, revision: revision))
            case let .worktreeDetail(worktreeID, knownRevision):
                return await MainActor.run {
                    guard let indices = appStateBinding.wrappedValue.indices(forWorktreePath: worktreeID) else {
                        return .error(code: "not-found", message: "unknown worktree", forceAllowed: false, shortStatus: nil)
                    }
                    let repo = appStateBinding.wrappedValue.repos[indices.repo]
                    let entry = repo.worktrees[indices.worktree]
                    let row = WorktreePanes(entry: entry, repo: repo, inputs: WorktreeRowInputs(
                        origin: localWorktreeOrigin,
                        projectID: "\(localWorktreeOrigin.deviceID.value):\(repo.id.uuidString)",
                        displayName: entry.branch
                    ))
                    return .worktreeDetail(row.worktreeDetailResult(knownRevision: knownRevision))
                }
            case let .projectIcon(repositoryID, revision):
                return await MainActor.run {
                    guard let repo = appStateBinding.wrappedValue.repos.first(where: { $0.path == repositoryID }),
                          let data = SidebarHostController.shared.icons[repo.id.uuidString],
                          ProjectIconDiscovery.revision(data) == revision else { return .icon(nil) }
                    return .icon(data)
                }
            case let .explainRequest(worktreeID, paneID):
                let router = await MainActor.run { SocketRequestRouter(appState: appStateBinding, terminalManager: terminalManager, services: services) }
                return await AttentionExplainDelivery.deliver(worktreeID: worktreeID, paneID: paneID, platform: router)
            case .watchAccess(let hostID):
                guard let service = await services.watchService else {
                    return .error(code: "watch-unavailable", message: "Direct Watch access is not configured on this Mac.", forceAllowed: false, shortStatus: nil)
                }
                return await service.access(hostID: hostID, identity: PairedHostRequest.identity)
            case let .answerRequest(worktreeID, paneID, occurrence, text, sender):
                if let service = await services.watchService { return await service.host.answer(request) }
                let router = await MainActor.run { SocketRequestRouter(appState: appStateBinding, terminalManager: terminalManager, services: services) }
                return await AttentionAnswerDelivery.deliver(worktreeID: worktreeID, paneID: paneID, occurrence: occurrence,
                                                             text: text, sender: sender, platform: router)
            case let .terminalText(worktreeID, paneID, lines):
                let router = await MainActor.run { SocketRequestRouter(appState: appStateBinding, terminalManager: terminalManager, services: services) }
                return await TerminalTextDelivery.read(worktreeID: worktreeID, paneID: paneID, lines: lines, platform: router)
            case let .acknowledgeOccurrence(worktreeID, paneID, occurrence):
                return await MainActor.run {
                    GrafttyApp.persistingChanges(to: appStateBinding) {
                        guard SidebarHostNavigation.acknowledge(in: &appStateBinding.wrappedValue, worktreeID: worktreeID, paneID: paneID, occurrence: occurrence) else {
                            return .error(code: "occurrence-changed", message: "This request has changed or already cleared.", forceAllowed: false, shortStatus: nil)
                        }
                        return .ok
                    }
                }
            case .runnerUpdate:
                return .error(code: "unsupported", message: "Connect directly to a container runner.", forceAllowed: false, shortStatus: nil)
            case .tailcatEndpoint:
                return await .tailcatEndpoint(services.tailcatHost.endpoint)
            case .wakeOnLAN:
                let targets = HostWakeOnLAN.targets()
                guard !targets.isEmpty,
                      let signingKey = await MainActor.run(body: { services.hostKey() }),
                      let deviceID = try? AppServices.localRemoteDeviceID(),
                      let advertisement = try? WakeOnLANAdvertisement(
                        hostDeviceID: deviceID,
                        targets: targets,
                        signingKey: signingKey
                      ) else {
                    return .wakeOnLAN(nil)
                }
                return .wakeOnLAN(advertisement)
            case .hostPresentation:
                let presentation = await MainActor.run {
                    RemoteHostPresentation(
                        ghosttyConfig:
                            terminalManager.mobilePresentationConfig(),
                        keybindings: GhosttyKeybindingsResponse(
                            bindings: terminalManager.keybindBridge.allBindings
                        )
                    )
                }
                return .hostPresentation(presentation)

            case .listRepositories:
                let local = await MainActor.run { worktreeManagement.repositories(includingBranches: true) }
                let remote = await services.remoteMacsModel
                    .promotedRepositoriesForRelay()
                return .repositories(local + remote)

            case .listRemoteMacConnections:
                return .remoteMacConnections(
                    await services.remoteMacsModel
                        .remoteMacConnectionSummaries()
                )

            case let .connectRemoteMac(deviceID, fingerprint):
                return await services.remoteMacsModel.reconnectRemoteMac(
                    deviceID: deviceID,
                    fingerprint: fingerprint
                )

            case let .renameRemoteMac(deviceID, fingerprint, name):
                do {
                    try await services.remoteMacsModel.renameSavedRemote(
                        identity: .init(id: deviceID, fingerprint: fingerprint), name: name)
                    return .ok
                } catch { return .renameFailure(error) }

            case let .create(
                repositoryID,
                worktreeName,
                branchName,
                existingSource,
                launchDefaultAgent,
                agent
            ):
                if launchDefaultAgent {
                    let router = await MainActor.run { SocketRequestRouter(appState: appStateBinding, terminalManager: terminalManager, services: services) }
                    return await ViewerAgentLaunch.create(repository: repositoryID, name: worktreeName, branch: branchName,
                        existingSource: existingSource, agent: agent, platform: router)
                }
                let branch: BranchSelection
                if let existingSource {
                    let resolvedSource:
                        BranchSelection.ExistingSource?
                    switch existingSource {
                    case .local:
                        resolvedSource = .local
                    case .remoteOnly:
                        resolvedSource = .remoteOnly
                    case .automatic:
                        resolvedSource = try? await
                            GitExistingBranchSource.resolve(
                                repoPath: repositoryID,
                                branchName: branchName
                            )
                    }
                    guard let resolvedSource else {
                        return .error(
                            code: "branch-not-found",
                            message:
                                "No local or origin branch named "
                                + branchName + " exists.",
                            forceAllowed: false,
                            shortStatus: nil
                        )
                    }
                    branch = .useExisting(
                        name: branchName,
                        source: resolvedSource
                    )
                } else {
                    branch = .createNew(name: branchName)
                }
                return await WorktreeManagementResponse(creation: worktreeManagement.create(
                    repoPath: repositoryID, worktreeName: worktreeName, branch: branch, entryPoint: .pairedClient, launchAgent: false
                ))

            case .pullDefaultBranch(let repositoryID):
                return await WorktreeManagementResponse(defaultBranchPull: worktreeManagement.pullDefaultBranch(repoPath: repositoryID))

            case .open(let worktreeID):
                return await Task { @MainActor in
                    let result = PaneCommands.startWorktree(
                        path: worktreeID, appState: appStateBinding, terminalManager: terminalManager,
                        startSurfacesInBackground: true
                    )
                    if let opening = appStateBinding.wrappedValue.worktree(forPath: worktreeID),
                       opening.splitTree.allLeaves.contains(where: { terminalManager.pendingSurfaceRestore(for: $0) != nil }) {
                        guard await terminalManager.waitForSurfaceRestores(in: opening.splitTree),
                              let current = appStateBinding.wrappedValue.worktree(forPath: worktreeID),
                              current.id == opening.id, current.state == .running,
                              opening.paneSessions.contains(where: { current.paneSessions[$0.key] == $0.value }) else {
                            return .error(code: "unavailable", message: "worktree changed while opening",
                                          forceAllowed: false, shortStatus: nil)
                        }
                    }
                    let worktree = appStateBinding.wrappedValue.worktree(forPath: worktreeID)
                    let displayedWindow = worktree.flatMap { workspaceWindows.windowShowing($0.id)?.window }
                    let targetIsVisible = NSApp?.isHidden != true
                        && displayedWindow?.isExposedForTerminalRendering == true
                    if result == .started || result == .alreadyRunning {
                        let splitTrees = appStateBinding.wrappedValue
                            .runningSplitTreesByPath()
                        if targetIsVisible {
                            terminalManager.surfaceBudget.noteSelected(
                                worktreePath: worktreeID,
                                splitTreesByPath: splitTrees
                            )
                        } else {
                            terminalManager.surfaceBudget.noteCreated(
                                worktreePath: worktreeID,
                                splitTreesByPath: splitTrees
                            )
                        }
                    }
                    if result == .started,
                       !targetIsVisible,
                       let worktree {
                        for terminalID in worktree.splitTree.allLeaves {
                            terminalManager.setVisible(
                                false,
                                for: terminalID
                            )
                        }
                    }
                    switch result {
                    case .started, .alreadyRunning:
                        return .ok
                    case .notFound:
                        return .error(
                            code: "not-found",
                            message: "unknown worktree",
                            forceAllowed: false,
                            shortStatus: nil
                        )
                    case .unavailable:
                        return .error(
                            code: "unavailable",
                            message: "worktree cannot be opened in its current state",
                            forceAllowed: false,
                            shortStatus: nil
                        )
                    }
                }.value

            case let .rename(worktreeID, name), let .renameByAddress(worktreeID, name):
                do {
                    try await GrafttyApp.renameWorktree(target: worktreeID, name: name, appState: appStateBinding)
                    return .ok
                } catch { return .renameFailure(error) }

            case .deletionPreview(let worktreeID):
                return .deletionPreview(await worktreeManagement.deletionPreview(worktreePath: worktreeID))

            case let .delete(worktreeID, force, endProcesses):
                return await WorktreeManagementResponse(removal: worktreeManagement.delete(
                    worktreePath: worktreeID, force: force, allowPinned: false, endProcesses: endProcesses))

            case let .acknowledge(worktreeID, paneID):
                return await MainActor.run {
                    GrafttyApp.persistingChanges(to: appStateBinding) {
                        for repoIndex in appStateBinding.wrappedValue.repos.indices {
                            for worktreeIndex in appStateBinding.wrappedValue
                                .repos[repoIndex].worktrees.indices
                            where appStateBinding.wrappedValue.repos[repoIndex]
                                .worktrees[worktreeIndex].path == worktreeID {
                                if let paneID {
                                    guard let slot = appStateBinding.wrappedValue
                                        .repos[repoIndex].worktrees[worktreeIndex]
                                        .paneSlot(forSessionName: paneID) else {
                                        return .error(
                                            code: "not-found",
                                            message: "unknown pane in worktree",
                                            forceAllowed: false,
                                            shortStatus: nil
                                        )
                                    }
                                    appStateBinding.wrappedValue.repos[repoIndex]
                                        .worktrees[worktreeIndex]
                                        .acknowledgePaneAttention(slot)
                                } else {
                                    appStateBinding.wrappedValue.repos[repoIndex]
                                        .worktrees[worktreeIndex]
                                        .acknowledgeAttention()
                                }
                                return .ok
                            }
                        }
                        return .error(
                            code: "not-found",
                            message: "unknown worktree",
                            forceAllowed: false,
                            shortStatus: nil
                        )
                    }
                }
            }
        }
        return worktreeManagementMutator
    }
}

extension GrafttyApp {
    typealias HostStreamServerFactory = @Sendable () async -> DirectSSHHostServer

    /// Builds the factory for the Tailcat host's `DirectSSHHostServer` and the
    /// channel callbacks every server it makes shares: panes-state
    /// subscriptions, pane control, worktree management, and the Chrome tab
    /// broker.
    ///
    /// `panesStateSubscribe` / `panesStateV2Subscribe`: rebuild their
    /// snapshots (local panes, plus relayed remote panes for V2) when
    /// `AppStateChanges` publishes, and send the ones that changed.
    ///
    /// `paneControlMutator`: maps session-name targets to `PaneSlotID`
    /// via `TerminalManager.paneID(forSessionName:)` and dispatches to
    /// the same `splitPane` / `closePane` static methods the Mac sidebar
    /// context menu drives. `swap` returns `unsupported` — no native
    /// implementation exists yet; tracked as a post-R5 follow-up.
    static func makeHostStreamServerFactory(
        hostKey: Curve25519.Signing.PrivateKey,
        appState appStateBinding: Binding<AppState>,
        workspaceWindows: WorkspaceWindows,
        terminalManager: TerminalManager,
        services: AppServices,
        worktreeManagement: WorktreeManagement,
        buildWorktreePanesSnapshot: @escaping @Sendable @MainActor () -> [WorktreePanes],
        localWorktreeOrigin: WorktreeOrigin,
        portScanner panesPortScanner: PortScanner,
        zmxBinary: URL,
        zmxDir: URL
    ) -> HostStreamServerFactory {
        let trustedPeerStore = services.trustedPeerStore
        let sshConnectionRegistry = services.sshConnectionRegistry
        let portScanObservers = services.portScanObservers
        let localPanesFeed = SharedPanesStateFeed(
            changes: services.appStateChanges,
            onSubscriberCountChanged: { [weak portScanObservers] count in
                portScanObservers?.setPanesFeedSubscribers(feed: .local, count: count)
            },
            snapshot: {
                let projects = SidebarHostController.shared.localProjects(appStateBinding.wrappedValue.repos, owner: localWorktreeOrigin)
                let navigation = SidebarSnapshot(projects: (appStateBinding.wrappedValue.sidebarNavigation?.order ?? .init()).sorted(projects),
                                                 approvalRevision: services.remoteMacsModel.socketApprovals.requests.revision)
                return .snapshot(buildWorktreePanesSnapshot(), sidebar: navigation)
            }
        )
        let panesStateSubscribe: PanesStateChannelHandler.Subscribe = { await localPanesFeed.subscribe($0) }

        let buildRelayedSnapshot: @Sendable @MainActor (Set<RemoteDeviceID>, Bool) async -> PanesStateMessage = { excludedDeviceIDs, mutateAppState in
            let remote = await services.remoteMacsModel.sidebarRelaySnapshot(excludingDeviceIDs: excludedDeviceIDs)
            let savedOwners = Set(services.remoteMacsModel.savedRemoteMacs.map(\.id)).subtracting(excludedDeviceIDs)
            var navigation: SidebarSnapshot
            if mutateAppState && excludedDeviceIDs.isEmpty {
                navigation = SidebarHostController.shared.snapshot(
                    state: appStateBinding,
                    owner: localWorktreeOrigin,
                    remote: remote.projects,
                    authoritativeRemoteOwners: remote.authoritativeOwnerIDs,
                    savedRemoteOwners: savedOwners
                )
            } else {
                // Read-only scratch copy so per-client directDeviceIDs exclusions never
                // mutate live appState or trigger AppStateChanges oscillation loops.
                var scratch = appStateBinding.wrappedValue
                navigation = SidebarHostController.shared.snapshot(
                    state: &scratch,
                    owner: localWorktreeOrigin,
                    remote: remote.projects,
                    authoritativeRemoteOwners: remote.authoritativeOwnerIDs,
                    savedRemoteOwners: savedOwners
                )
            }
            navigation.approvalRevision = services.remoteMacsModel.socketApprovals.requests.revision
            let worktrees = buildWorktreePanesSnapshot() + remote.worktrees
            let order = Dictionary(navigation.projects.enumerated().map { ($1.id, $0) }, uniquingKeysWith: min)
            let sorted = worktrees.enumerated().sorted {
                let a = order[SidebarProjection.projectID($0.element), default: .max]
                let b = order[SidebarProjection.projectID($1.element), default: .max]
                return a == b ? $0.offset < $1.offset : a < b
            }.map(\.element)
            return .snapshot(sorted, sidebar: navigation)
        }

        let relayedPanesFeed = SharedPanesStateFeed(
            changes: services.appStateChanges,
            onSubscriberCountChanged: { [weak portScanObservers] count in
                portScanObservers?.setPanesFeedSubscribers(feed: .relayed, count: count)
            },
            snapshot: {
                await buildRelayedSnapshot([], true)
            }
        )
        let panesStateV2Subscribe: PanesStateChannelHandler.Subscribe = { await relayedPanesFeed.subscribe($0) }

        let v3PanesFeed = SharedPanesStateV3Feed(
            localDeviceID: localWorktreeOrigin.deviceID,
            changes: services.appStateChanges,
            onSubscriberCountChanged: { [weak portScanObservers] count in
                portScanObservers?.setPanesFeedSubscribers(feed: .relayedV3, count: count)
            },
            snapshot: { excludedDeviceIDs in
                await buildRelayedSnapshot(excludedDeviceIDs, false)
            }
        )
        let panesStateV3Subscribe: PanesStateChannelHandler.V3Subscribe = { hello, onChange in
            await v3PanesFeed.subscribe(hello, onChange)
        }

        let paneControlMutator: PaneControlChannelHandler.Mutator = Self.makePaneControlMutator(
            appState: appStateBinding,
            terminalManager: terminalManager,
            services: services
        )
        let worktreeManagementMutator: WorktreeManagementChannelHandler.Mutator =
            Self.makeWorktreeManagementMutator(
                appState: appStateBinding,
                workspaceWindows: workspaceWindows,
                terminalManager: terminalManager,
                services: { services },
                worktreeManagement: worktreeManagement,
                portScanner: panesPortScanner,
                localWorktreeOrigin: localWorktreeOrigin
            )

        let authorizeChrome: ChromeTabBroker.Authorize = { target, peerID in
            await MainActor.run {
                let deviceID = RemoteDeviceID(value: peerID)
                guard let peer = try? trustedPeerStore.get(id: deviceID),
                      peer.capabilities.terminalControl == .allowed,
                      peer.capabilities.worktreeManagement == .allowed,
                      peer.capabilities.portTunnel != .disabled,
                      terminalManager.paneID(forSessionName: target) != nil,
                      let path = terminalManager.worktreePath(forSessionName: target) else { return nil }
                let owner = services.displayOwnershipStore.snapshot(sessionName: target).ownerClientID?.rawValue
                return ChromeTabBroker.ownsDisplay(clientID: owner, peerID: peerID) ? path : nil
            }
        }
        let authorizeCallback: ChromeTabBroker.AuthorizeOfferCallback = { path, target, peerID, offerID, rawURL in
            let device = RemoteDeviceID(value: peerID)
            let revision = BrowserTunnelApprovalStore.shared.revision(for: device)
            let offers = await RemoteOpenStore.shared.list(worktree: path, deviceID: device)
            guard let offer = offers.first(where: { $0.id == offerID }),
                  offer.paneSessionName == target, offer.browserOwnerDeviceID == device,
                  let url = offer.url, url.absoluteString == rawURL, let createdAt = offer.createdAt,
                  let authentication = WorktreeAuthenticationURL(url: url),
                  let destination = BrowserDestination(url: authentication.callbackURL) else { return nil }
            let request = WorktreeManagementRequest.openResource(worktreeID: path, request: .authenticate(url))
            let response = await worktreeManagementMutator(request)
            guard case .openResource(.authentication(let original, let host)) = response, original == url,
                  let resolved = BrowserDestination(host: host, port: Int(destination.port)),
                  resolved.isLoopback, let address = resolved.numericHost else { return nil }
            return ChromeTabBroker.CallbackApproval(
                destination: destination, numericHost: address, expires: createdAt.addingTimeInterval(900),
                peerRevision: revision
            )
        }
        let chromeBroker = ChromeTabBroker(authorize: authorizeChrome, authorizeLocalDestination: { _, peerID, destination in
            let deviceID = RemoteDeviceID(value: peerID)
            if !destination.isLoopback {
                guard let peer = try? trustedPeerStore.get(id: deviceID), peer.capabilities.portTunnel == .askEachTime else {
                    return false
                }
            }
            if destination.isLoopback, let peer = try? trustedPeerStore.get(id: deviceID) {
                return await BrowserTunnelApprovalStore.shared.access(by: peer, host: destination.host,
                    port: Int(destination.port), pageIsOpen: true, resolve: worktreeManagementMutator) == .ok
            }
            return BrowserTunnelApprovalStore.shared.isApproved(deviceID: deviceID, host: destination.host,
                port: Int(destination.port), requiresHostConfirmation: !destination.isLoopback)
        }, authorizeOfferCallback: authorizeCallback, scopeExists: { path in
            await MainActor.run {
                appStateBinding.wrappedValue.worktree(forPath: path) != nil
                    && FileManager.default.fileExists(atPath: path)
            }
        }, makeBackend: { DedicatedChromeBackend(worktreePath: $0) })
        let chromeTabMutator: ChromeTabChannelHandler.Mutator = { request, peer, viewer in
            await chromeBroker.handle(request, peerID: peer.value, viewerID: viewer)
        }
        let chromeTabOnDisconnect: ChromeTabChannelHandler.OnDisconnect = { viewer in
            await chromeBroker.disconnect(viewerID: viewer)
        }
        let chromeTabRegisterFrameSink: ChromeTabChannelHandler.RegisterFrameSink = { viewer, sink in
            await chromeBroker.setFrameSink(viewerID: viewer, sink: sink)
        }
        let agentChatService = services.agentChatService
        let agentChatOpener: AgentChatChannelHandler.Opener = { _, worktreePath, agentID, features in
            await MainActor.run {
                if agentID.hasPrefix(CloudSessionInfo.prefix) {
                    return CloudLibrary.shared.chat(path: worktreePath, id: agentID, paired: true)
                }
                return agentChatService.connection(worktreePath: worktreePath, agentID: agentID, features: features)
            }
        }

        // Every device gets a fully configured connection agent. Shared
        // registries keep revocation and routing consistent across devices.
        let activeRemotePeers = ActiveRemotePeerRegistry()
        activeRemotePeers.onCountChanged = { [weak portScanObservers, weak activeRemotePeers] in
            Task { @MainActor in
                portScanObservers?.setActiveRemotePeerCount(activeRemotePeers?.count ?? 0)
            }
        }
        let streamFactory: @Sendable (String, DisplayGrid?) async throws -> GrafttyKit.TerminalByteStream = {
            [registry = services.remoteAttachmentRegistry, terminalManager, remoteMacsModel = services.remoteMacsModel, zmxExe = zmxBinary, zmxDir] sessionName, initialGrid in
            if sessionName.hasPrefix("relay-pane-") {
                return try await remoteMacsModel.openRelayedTerminal(
                    alias: sessionName, initialGrid: initialGrid
                )
            }
            let launch = try await Self.remoteLaunch(forSessionName: sessionName, terminalManager: terminalManager)
            let engine = ZmxAttachEngine(config: ZmxAttachEngine.Config(
                zmxExecutable: zmxExe,
                zmxDir: zmxDir,
                sessionName: sessionName,
                workingDirectory: launch.workingDirectory,
                spawnConfiguration: launch.spawnConfiguration,
                initialWindowSize: initialGrid.map { .init(cols: $0.cols, rows: $0.rows) }
            ))
            engine.attachmentRegistry = registry
            try engine.start()
            return engine
        }
        let pagedFactory: PagedTerminalStreamFactory = {
            [registry = services.remoteAttachmentRegistry, terminalManager, remoteMacsModel = services.remoteMacsModel, zmxExe = zmxBinary, zmxDir] sessionName, initialGrid in
            if sessionName.hasPrefix("relay-pane-") {
                return try await remoteMacsModel.openRelayedPagedTerminal(alias: sessionName, initialGrid: initialGrid)
            }
            let launch = try await Self.remoteLaunch(forSessionName: sessionName, terminalManager: terminalManager)
            // Paging attaches only to existing daemons. A newly
            // created mobile pane must first spawn its shell.
            var bootstrap: ZmxAttachEngine?
            defer { bootstrap?.close() }
            let socket = zmxDir.appendingPathComponent(sessionName).path
            if !FileManager.default.fileExists(atPath: socket) {
                let session = ZmxAttachEngine(config: .init(
                    zmxExecutable: zmxExe, zmxDir: zmxDir, sessionName: sessionName,
                    workingDirectory: launch.workingDirectory,
                    spawnConfiguration: launch.spawnConfiguration,
                    initialWindowSize: initialGrid.map { .init(cols: $0.cols, rows: $0.rows) }
                ))
                // Discard bootstrap output. The paged channel will
                // obtain its own checkpoint once the daemon exists.
                session.onPTYData = { _ in }
                bootstrap = session
                try session.start()
                let deadline = ContinuousClock.now + .seconds(5)
                while !FileManager.default.fileExists(atPath: socket), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
            }
            let engine = PagedZmxAttachEngine(config: .init(
                zmxExecutable: zmxExe, zmxDir: zmxDir, sessionName: sessionName,
                workingDirectory: launch.workingDirectory
            ))
            engine.attachmentRegistry = registry
            try await engine.start()
            return engine
        }
        let teamHandler: TeamChannelHandler.Handler = { [remoteTeamRouter = services.remoteTeamRouter] deviceID, data in
            await remoteTeamRouter.receive(from: deviceID, data: data)
        }
        let teamOnConnect: TeamChannelHandler.OnConnect = { [trustedPeerStore, remoteTeamRouter = services.remoteTeamRouter] deviceID, session in
            let label = (try? trustedPeerStore.get(id: deviceID))?.displayName ?? deviceID.value
            await remoteTeamRouter.register(
                deviceID: deviceID,
                connectionID: session.id,
                label: label,
                closeForReconnect: { await session.close() }
            ) { data in try await session.send(data) }
        }
        let teamOnDisconnect: TeamChannelHandler.OnDisconnect = { [remoteTeamRouter = services.remoteTeamRouter] deviceID, connectionID in
            await remoteTeamRouter.unregister(deviceID: deviceID, connectionID: connectionID)
        }
        let displayOwnershipStore = services.displayOwnershipStore
        let pairingRequests = services.pairingRequests
        let inviteEnrollment = TailcatMacHost.inviteEnrollment(
            book: services.tailcatHost.inviteBook,
            trustedPeerStore: trustedPeerStore,
            // The public half of a valid private key is always 32 bytes.
            hostKey: try! RemoteIdentityPublicKey(rawRepresentation: hostKey.publicKey.rawRepresentation),
            isAccepting: { pairingRequests.isAccepting },
            approve: { request in await pairingRequests.submit(request) },
            withdraw: { id in Task { @MainActor in pairingRequests.withdraw(id) } },
            onEnrolled: { Task { @MainActor in pairingRequests.noteEnrolled() } }
        )

        let validateWarmTarget: WarmSessionTargetValidator = { [terminalManager, remoteMacsModel = services.remoteMacsModel] sessionName in
            if sessionName.hasPrefix("relay-pane-") {
                _ = try await remoteMacsModel.relayTerminalTarget(alias: sessionName)
            } else if await terminalManager.worktreePath(forSessionName: sessionName) == nil {
                throw HostRuntimeError.notFound(sessionName)
            }
        }

        let makeStreamServer: @Sendable () async -> DirectSSHHostServer = {
            let server = DirectSSHHostServer(
                hostKey: hostKey,
                trustedPeerStore: trustedPeerStore,
                activeRemotePeers: activeRemotePeers,
                streamFactory: streamFactory,
                pagedFactory: pagedFactory,
                validateWarmTarget: validateWarmTarget,
                panesStateSubscribe: panesStateSubscribe,
                panesStateV2Subscribe: panesStateV2Subscribe,
                panesStateV3Subscribe: panesStateV3Subscribe,
                paneControlMutator: paneControlMutator,
                worktreeManagementMutator: worktreeManagementMutator,
                projectSetupMutator: { action, sessions in
                    let router = await MainActor.run { SocketRequestRouter(appState: appStateBinding, terminalManager: terminalManager, services: services) }
                    return await sessions.handle(action, setup: .shared, repositories: appStateBinding.wrappedValue.repos, platform: router, pluginDirectory: ProjectSetupSessions.macPluginDirectory,
                                                 backupClientIdentity: AppServices.conversationBackupClientKey,
                                                 register: router.registerPairedProject)
                },
                chromeTabMutator: chromeTabMutator,
                chromeTabOnDisconnect: chromeTabOnDisconnect,
                chromeTabRegisterFrameSink: chromeTabRegisterFrameSink,
                agentChatOpener: agentChatOpener,
                agentLinkRows: { target in
                    guard localWorktreeOrigin.deviceID == target.device else { return [] }
                    let repos = appStateBinding.wrappedValue.repos
                    var matches: [WorktreePanes] = []
                    for repo in repos {
                        let project = "\(target.device.value):\(repo.id.uuidString)"
                        for entry in SidebarHostNavigation.displayedWorktrees(in: repo)
                        where SidebarHostNavigation.worktreeID(for: entry, projectID: project) == target.sidebar {
                            matches.append(WorktreePanes(entry: entry, repo: repo, inputs: WorktreeRowInputs(
                                origin: localWorktreeOrigin, projectID: project, displayName: "")))
                        }
                    }
                    guard matches.count == 1, let path = matches.first?.path,
                          repos.flatMap(\.worktrees).filter({ $0.path == path }).count == 1 else { return [] }
                    return matches
                },
                agentLinkRelay: { route, viewer in
                    let connection = try await services.remoteMacsModel.agentLinkDownstream(route)
                    let stream = try await connection.openAgentLinkOrigin(target: route.target, viewer: viewer)
                    guard (try? await services.remoteMacsModel.agentLinkDownstream(route)) === connection else {
                        stream.close(promise: nil)
                        throw AgentLink.Failure.unavailable
                    }
                    return stream
                },
                worktreeListeners: .mac(appState: appStateBinding, scanner: panesPortScanner),
                displayOwnershipStore: displayOwnershipStore,
                sshConnectionRegistry: sshConnectionRegistry,
                onTerminalActivity: { [remoteActivity = services.remoteTerminalActivity] event in
                    remoteActivity.record(event)
                }
            )
            await server.setTeamMessaging(
                handler: teamHandler,
                onConnect: teamOnConnect,
                onDisconnect: teamOnDisconnect
            )
            await server.setInviteEnrollment(inviteEnrollment)
            return server
        }
        return makeStreamServer
    }

    /// What a remote attach needs if it creates the zmx daemon before any
    /// Mac renderer: the pane's worktree as the shell's working directory,
    /// and the pane's spawn configuration.
    @MainActor
    private static func remoteLaunch(
        forSessionName sessionName: String,
        terminalManager: TerminalManager
    ) async throws -> (workingDirectory: URL?, spawnConfiguration: ZmxSpawnConfiguration?) {
        let configuration = try await terminalManager.remoteSpawnConfiguration(forSessionName: sessionName)
        let directory = terminalManager.worktreePath(forSessionName: sessionName).map { URL(fileURLWithPath: $0, isDirectory: true) }
        return (directory, configuration)
    }
}
