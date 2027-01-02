import Foundation
import GrafttyProtocol

/// Identity supplied by the authenticated transport for the duration of one host RPC.
public enum PairedHostRequest {
    @TaskLocal public static var identity: RemoteMacConnectionSummary.ID?

    public static func canManageWorktrees(from device: RemoteDeviceID, in store: TrustedPeerStore) -> Bool {
        guard identity?.deviceID == device else { return false }
        return authorizedComputer(in: store) != nil
    }

    /// Only a phone or tablet held by a person may approve, never another computer.
    public static func canAnswerApprovals(in store: TrustedPeerStore) -> Bool {
        authenticatedPeer(in: store)?.canAnswerApprovals == true
    }

    static func authorizedComputer(in store: TrustedPeerStore) -> RemoteDeviceKind? {
        guard let peer = authenticatedPeer(in: store), peer.kind == .mac || peer.kind == .linux,
              peer.controlsTerminalsAndWorktrees else { return nil }
        return peer.kind
    }

    private static func authenticatedPeer(in store: TrustedPeerStore) -> TrustedPeer? {
        guard let identity, let peer = try? store.get(id: identity.deviceID),
              peer.fingerprint == identity.fingerprint else { return nil }
        return peer
    }
}

public extension HeadlessHostRuntime {
    func control(_ request: PaneControlRequest) async -> PaneControlResponse {
        do {
            switch request {
            case .split(let target, let direction):
                return .splitCreated(sessionName: try await splitPane(target: target, direction: direction))
            case let .close(target, confirmIfRunning):
                if confirmIfRunning, let work = try await runningWork(in: target) { return work.refusal }
                try await closePane(target: target)
            case .equalize(let target):
                let (path, _) = try resolve(target)
                guard !busyPaths.contains(path) else { throw HostRuntimeError.busy("worktree operation in progress") }
                let index = try indices(path)
                state.repos[index.repo].worktrees[index.worktree].splitTree = state.repos[index.repo].worktrees[index.worktree].splitTree.equalizing()
                try save()
            case .resize(let target, let direction, let amount, let extent):
                let (path, slot) = try resolve(target)
                guard !busyPaths.contains(path) else { throw HostRuntimeError.busy("worktree operation in progress") }
                guard let extent, extent > 0 else { throw HostRuntimeError.invalid("viewport extent is required") }
                let index = try indices(path)
                let resizeDirection: ResizeDirection
                switch direction { case .left: resizeDirection = .left; case .right: resizeDirection = .right
                case .up: resizeDirection = .up; case .down: resizeDirection = .down }
                state.repos[index.repo].worktrees[index.worktree].splitTree = try state.repos[index.repo].worktrees[index.worktree].splitTree.resizing(
                    target: slot, direction: resizeDirection, pixels: amount,
                    ancestorBounds: CGRect(x: 0, y: 0, width: Int(extent), height: Int(extent)))
                try save()
            case .swap: throw HostRuntimeError.invalid("pane swap is unsupported")
            }
            return .ok
        } catch { return .error(code: "host_operation_failed", message: String(describing: error)) }
    }

    func handleProjectSetup(_ action: ProjectSetupAction, sessions: ProjectSetupSessions) async -> WorktreeManagementResponse {
        let records = placements.retainedRecords.filter { $0.state == .created && $0.owner == sessions.peer }
        if case .conversations(.waitForBackup) = action, let peer = sessions.peer,
           !records.isEmpty || state.repos.flatMap(\.worktrees).contains(where: { $0.conversationParents?.values.contains(peer.fingerprint) == true }) {
            do {
                for _ in 0..<12 {
                    try await Task.sleep(for: .seconds(5))
                    if placements.drain != nil { break }
                }
                return .ok
            } catch { return .error(code: "disconnected", message: "The parent disconnected.", forceAllowed: false, shortStatus: nil) }
        }
        if case .conversations(.delegations) = action {
            let placed = records.map { DelegatedConversationWorktree(generation: $0.operationID, path: $0.intent.worktreePath) }
            let migrated = state.repos.flatMap(\.worktrees).filter { tree in
                guard let peer = sessions.peer else { return false }
                return placements.record(for: tree.path) == nil && tree.conversationParents?.values.contains(peer.fingerprint) == true
            }
            return .projectSetup(.conversations(.delegations(placed + migrated.map { .init(generation: $0.id, path: $0.path) })))
        }
        let repositories = state.repos.map { repo in
            var permitted = repo
            permitted.worktrees = repo.worktrees.filter { worktree in
                guard let placement = placements.record(for: worktree.path) else { return true }
                return placement.owner == sessions.peer
            }
            return permitted
        }
        let containers = Dictionary(uniqueKeysWithValues: placements.retainedRecords.compactMap { record -> (String, PreparedDevContainer)? in
            guard record.state == .created, record.owner == sessions.peer, let environment = record.environment else { return nil }
            return (record.intent.worktreePath, environment)
        })
        return await sessions.handle(action, setup: projectSetup, repositories: repositories, platform: controlPlatform,
                                     claudeProfileRoot: configuration.claudeProfileDirectory, containers: containers, generations: Dictionary(uniqueKeysWithValues: records.map { ($0.intent.worktreePath, $0.operationID) }),
                                     admittedAt: Dictionary(uniqueKeysWithValues: records.map { ($0.intent.worktreePath, $0.admittedAt) }), register: registerSetupCheckout)
    }

    private func registerSetupCheckout(_ path: String) async throws -> RemoteRepositoryInfo {
        let repo = try await registerRepository(path)
        guard let info = await repositoryInfo(path: repo.path).first else {
            throw LinuxHostSetupError.invalidPlan("The project was registered but its branches could not be loaded.")
        }
        return info
    }

    func manage(_ request: WorktreeManagementRequest) async -> WorktreeManagementResponse {
        do {
            switch request {
            case let .agentModels(provider, _):
                return await ViewerAgentLaunch.models(provider: provider)
            case let .addAgent(path, provider, model, operationID):
                return await ViewerAgentLaunch.add(path: path, provider: provider, model: model, operationID: operationID, platform: controlPlatform)
            case let .agentConversation(path, agentID, action):
                return await AgentControl.conversation(path: path, agentID: agentID, action: action, platform: controlPlatform)
            case .agentCompletions, .worktreeAgentCompletions:
                let repos = state.repos
                let presence = presence
                let readPresence = Self.presenceRecordsReader
                let reviews = prStatusStore.infos
                let hostName = origin?.deviceLabel ?? "Host"
                return await OffMainIO.run {
                    let candidates = AgentCompletionCatalog.local(repos: repos,
                        records: (try? readPresence(presence)) ?? [], isReachable: TeamAgentReachability.isReachable,
                        hostName: hostName, reviews: reviews)
                    if case .worktreeAgentCompletions(let worktreeID) = request {
                        return .agentCompletions(AgentCompletionCatalog.contextualized(
                            candidates, worktreePath: worktreeID, repos: repos))
                    }
                    return .agentCompletions(candidates)
                }
            case .setupProject(let setup):
                return await projectSetup.run(setup, repositories: state.repos, register: registerSetupCheckout)
            case .projectSetup:
                return .error(code: "setup-forbidden", message: "Open a paired project setup connection.", forceAllowed: false, shortStatus: nil)
            case .compute(let action):
                return await ComputeWorker.shared.handle(action, store: TrustedPeerStore(directory: configuration.identityDirectory),
                    repositories: state.repos, accepting: !isShuttingDown && drain == nil && placements.pendingCount == 0)
            case .listRepositories:
                return .repositories(await repositoryInfo())
            case .create(let repository, let name, let branch, let source, let launchDefaultAgent, let agent):
                if launchDefaultAgent {
                    return await ViewerAgentLaunch.create(repository: repository, name: name, branch: branch,
                        existingSource: source, agent: agent, platform: controlPlatform)
                }
                do {
                    let result = try await createWorktree(repository: repository, name: name, branch: branch,
                        existing: source != nil, remoteOnly: source == .remoteOnly)
                    return .created(worktreeID: result.path, paneID: result.session)
                } catch let error as GitWorktreeAdd.Error {
                    return .creationFailure(message: WorktreeCreationError(gitAddFailure: error).userMessage)
                } catch { return .creationFailure(message: String(describing: error)) }
            case .openResource(let path, .list):
                let worktree = try requireWorktree(path)
                if let deviceID = PairedHostRequest.identity?.deviceID {
                    return .openResource(.offers(await previewStore.list(worktree: worktree.path, deviceID: deviceID)))
                }
                return .openResource(.offers(await previewStore.list(worktree: worktree.path)))
            case let .openResource(path, .read(id, offset)):
                let worktree = try requireWorktree(path)
                if let deviceID = PairedHostRequest.identity?.deviceID {
                    return .openResource(.chunk(try await previewStore.read(id: id, worktree: worktree.path, offset: offset, deviceID: deviceID)))
                }
                return .openResource(.chunk(try await previewStore.read(id: id, worktree: worktree.path, offset: offset)))
            case .openResource(let path, .authenticate(let url)):
                return await SignInCallback.resolve(url, worktree: try requireWorktree(path).path, listeners: worktreeListeners)
            case .openResource(let path, .port(let port, let host, let session)):
                await refreshPortBindings(waitForCurrent: true)
                let worktree = try requireWorktree(path)
                let bindings: [PortBinding]
                if host != nil {
                    // The compact wire inventory can collapse IPv4 and IPv6
                    // listeners. Select from this scan's original socket rows.
                    let sessions = currentPortSessions()
                    let slots = worktree.splitTree.allLeaves.filter {
                        guard let name = sessions[$0], portBindingSessions[$0] == name else { return false }
                        return session == nil || name == session
                    }
                    bindings = await portScanner.listenerBindings(for: slots)
                    let current = currentPortSessions()
                    let live = try requireWorktree(path)
                    guard slots.allSatisfy({ live.splitTree.containsLeaf($0) && current[$0] == sessions[$0] }) else {
                        throw HostRuntimeError.notFound("The originating pane changed. Reopen the link.")
                    }
                } else {
                    bindings = wirePortBindings(for: worktree).values.flatMap { $0 }
                }
                guard !Task.isCancelled, let listener = PortBinding.worktreePorts(from: bindings, requestedHost: host)
                        .first(where: { $0.port == port }),
                      let url = listener.url else { return PageAccess.serverStopped(port) }
                guard BrowserTunnelApprovalStore.shared.admits(listener, among: bindings) else {
                    return PageAccess.needsHostApproval(port, hostHasSettings: false)
                }
                return .openResource(.url(url))
            case .open(let path): _ = try await openWorktree(path)
            case let .rename(target, name), let .renameByAddress(target, name):
                do { try renameWorktree(target: target, name: name) }
                catch { return .renameFailure(error) }
            case .deletionPreview(let path):
                return .deletionPreview(await state.deletionPreview(worktreePath: path))
            case let .delete(path, force, endProcesses):
                return await manageDeletion(path, force: force, endProcesses: endProcesses)
            case .acknowledge(let path, let pane):
                let index = try indices(path)
                if let pane {
                    guard let slot = state.repos[index.repo].worktrees[index.worktree].paneSlot(forSessionName: pane) else { throw HostRuntimeError.notFound("pane not found") }
                    state.repos[index.repo].worktrees[index.worktree].acknowledgePaneAttention(slot)
                } else { state.repos[index.repo].worktrees[index.worktree].acknowledgeAttention() }
                try save()
            case let .explainRequest(path, pane):
                return await AttentionExplainDelivery.deliver(worktreeID: path, paneID: pane, platform: controlPlatform)
            case let .terminalText(path, pane, lines):
                return await TerminalTextDelivery.read(worktreeID: path, paneID: pane, lines: lines, platform: controlPlatform)
            case let .answerRequest(path, pane, occurrence, text, sender):
                let idempotent = sender == nil && !AttentionAnswerDelivery.isPeerEnvelope(text)
                return await AttentionAnswerDelivery.deliver(
                    worktreeID: path,
                    paneID: pane,
                    occurrence: occurrence,
                    text: text,
                    sender: sender,
                    allowIdempotentRepeat: idempotent,
                    platform: controlPlatform
                )
            case .acknowledgeOccurrence(let path, let pane, let occurrence):
                guard SidebarHostNavigation.acknowledge(in: &state, worktreeID: path, paneID: pane, occurrence: occurrence) else {
                    return .error(code: "occurrence-changed", message: "This request has changed or already cleared.", forceAllowed: false, shortStatus: nil)
                }
                try save()
            case .watchAccess:
                return .error(code: "unsupported", message: "Direct Watch access requires a Mac.", forceAllowed: false, shortStatus: nil)
            case .tailcatEndpoint:
                return .tailcatEndpoint(tailcatEndpointProvider?())
            case .wakeOnLAN:
                return .wakeOnLAN(nil)
            case .hostPresentation, .runnerUpdate:
                let settings = runnerUpdates
                if case .runnerUpdate(let action) = request {
                    let store = TrustedPeerStore(directory: configuration.identityDirectory)
                    guard let settings, PairedHostRequest.authorizedComputer(in: store) == .mac else {
                        return .error(code: "unsupported", message: "Runner updates require a paired Mac with terminal and worktree control.", forceAllowed: false, shortStatus: nil)
                    }
                    try settings.apply(action)
                }
                return .hostPresentation(.init(ghosttyConfig: "", keybindings: .init(bindings: [:]), runnerUpdate: settings?.status))
            case .setWorktreeOrder(let repositoryID, let mode):
                var candidate = state
                guard SidebarHostNavigation.setWorktreeOrder(mode, in: &candidate, repositoryID: repositoryID) else {
                    return .error(code: "repository-unavailable", message: "The repository is no longer available for sorting.", forceAllowed: false, shortStatus: nil)
                }
                try candidate.save(to: configuration.stateDirectory)
                state = candidate
            case .setPinnedRank(let repo, let path, let rank):
                guard SidebarHostNavigation.setPinnedRank(rank, worktreeID: path, repositoryID: repo, in: &state) else {
                    return .error(code: "invalid-rank", message: "This pinned agent is no longer available.", forceAllowed: false, shortStatus: nil)
                }
                try save()
            case let .setWorktreeQueue(repo, path, entryID, action):
                let previousQueue = state.worktree(forPath: path)?.queue
                var candidate = state
                try candidate.applyMenuAction(action, path: path, repository: repo, entryID: entryID)
                try candidate.save(to: configuration.stateDirectory)
                state = candidate
                let updatedQueue = state.worktree(forPath: path)?.queue
                let dispatcher = controlPlatform.teamEventDispatcher
                let repos = state.repos
                await OffMainIO.run {
                    try? dispatcher.dispatchWorktreeQueueTransition(
                        worktreePath: path,
                        before: previousQueue,
                        after: updatedQueue,
                        action: action,
                        repos: repos
                    )
                }
            case .setWorktreePinned(let repo, let path, let isPinned, let rank):
                guard SidebarHostNavigation.setWorktreePinned(isPinned, repositoryID: repo, worktreeID: path, rank: rank, in: &state) else {
                    return .error(code: "invalid-pin", message: "This worktree's pin state could not be changed.", forceAllowed: false, shortStatus: nil)
                }
                try save()
            case .setProjectRank(let repo, let rank, let changedAt):
                guard SidebarHostNavigation.setProjectRank(rank, changedAt: changedAt, repositoryID: repo, in: &state) else {
                    return .error(code: "invalid-rank", message: "This project is no longer available.", forceAllowed: false, shortStatus: nil)
                }
                try save()
            case .moveWorktree(let repo, let path, let relative, let after):
                _ = SidebarHostNavigation.moveWorktree(in: &state, repositoryID: repo, worktreeID: path, relativeTo: relative, after: after)
                try save()
            case .pullDefaultBranch(let path):
                guard let repo = state.repos.first(where: { $0.path == path }), let branch = repo.defaultBranchHint else {
                    throw HostRuntimeError.notFound("repository default branch is unknown")
                }
                try acquire(path)
                defer { busyPaths.remove(path) }
                try await GitDefaultBranchPull.pull(repoPath: path, branchName: branch)
            case .listRemoteMacConnections: return .remoteMacConnections([])
            case .projectIcon(let repositoryID, let revision):
                guard let repo = state.repos.first(where: { $0.path == repositoryID }),
                      let icon = currentProjectIcon(for: repo), icon.revision == revision else { return .icon(nil) }
                return .icon(icon.data)
            case .worktreeIcon(let worktreeID, let revision, let preferSVG):
                if preferSVG == true,
                   let drawing = WorktreeDrawingRenderer.svgResponse(for: state.repos, worktreeID: worktreeID, revision: revision) {
                    return .worktreeDrawing(svg: drawing.svg, hue: drawing.hue)
                }
                #if canImport(AppKit)
                return .icon(WorktreeDrawingRenderer.iconResponse(for: state.repos, worktreeID: worktreeID, revision: revision))
                #elseif os(Linux)
                return .icon(await WorktreeDrawingRenderer.iconResponse(for: state.repos, worktreeID: worktreeID, revision: revision))
                #else
                return .icon(nil)
                #endif
            case .worktreeDetail(let worktreeID, let knownRevision):
                guard let (repoIndex, worktreeIndex) = state.indices(forWorktreePath: worktreeID) else {
                    return .error(code: "not-found", message: "unknown worktree", forceAllowed: false, shortStatus: nil)
                }
                let repo = state.repos[repoIndex]
                let entry = repo.worktrees[worktreeIndex]
                let row = WorktreePanes(entry: entry, repo: repo, inputs: WorktreeRowInputs(
                    origin: nil,
                    projectID: repo.path,
                    displayName: entry.branch
                ))
                return .worktreeDetail(row.worktreeDetailResult(knownRevision: knownRevision))
            default: return .error(code: "unsupported", message: "operation is unavailable on this host", forceAllowed: false, shortStatus: nil)
            }
            return .ok
        } catch { return .error(code: "host_operation_failed", message: String(describing: error), forceAllowed: false, shortStatus: nil) }
    }

    private func manageDeletion(_ path: String, force: Bool, endProcesses: [DetachedProcess]) async -> WorktreeManagementResponse {
        guard let (repoIndex, worktreeIndex) = state.indices(forWorktreePath: path) else {
            return .init(removal: .failure(.notFound))
        }
        let repo = state.repos[repoIndex]
        let worktree = repo.worktrees[worktreeIndex]
        guard path != repo.path else {
            return .init(removal: .failure(.mainCheckoutRejected))
        }
        // REMOTE-22.60: a CLI creation's row exists before its Git task takes the lease.
        guard !worktree.state.isInFlight else {
            return .init(removal: .failure(.gitFailedFinal(WorktreeRemovalError.operationInProgressMessage)))
        }
        guard !worktree.isPinned else {
            return .init(removal: .failure(.gitFailedFinal(WorktreeRemovalError.unpinBeforeDeletionMessage)))
        }
        return .init(removal: await controlPlatform.worktreeRemoval.removeWorktree(
            path,
            force: force,
            endProcesses: endProcesses,
            beforeGitRemove: { [weak self] in
                guard let self, let (r, w) = self.state.indices(forWorktreePath: path) else {
                    return .notFound
                }
                let currentRepo = self.state.repos[r]
                let currentWorktree = currentRepo.worktrees[w]
                guard path != currentRepo.path else { return .mainCheckoutRejected }
                guard !currentWorktree.state.isInFlight else {
                    return .gitFailedFinal(WorktreeRemovalError.operationInProgressMessage)
                }
                guard !currentWorktree.isPinned else {
                    return .gitFailedFinal(WorktreeRemovalError.unpinBeforeDeletionMessage)
                }
                return nil
            }
        ))
    }

    /// Control-socket entry point. Attention, recap, team, capability, and
    /// worktree create/remove messages go through the dispatcher shared with
    /// the Mac app; the rest reach `hostRequest`.
    func handle(_ message: NotificationMessage) async -> ResponseMessage {
        if ControlRequestCore.handleMessage(message, platform: controlPlatform) { return .ok }
        return await ControlRequestCore.handleRequest(message, platform: controlPlatform) ?? .ok
    }

    internal func hostRequest(_ message: NotificationMessage) async -> ResponseMessage {
        do {
            switch message {
            case let .previewFiles(path, targets, session):
                return await previewFiles(path: path, targets: targets, session: session)
            case let .offerResource(path, target, session):
                return await offerResource(path: path, target: target, session: session)
            case let .previewImage(path, target, session):
                return await previewFiles(path: path, targets: [target], session: session)
            case .listPanes(let path):
                let worktree = try requireWorktree(path)
                return .paneList(worktree.splitTree.allLeaves.enumerated().map { offset, slot in
                    PaneInfo(id: offset + 1, title: worktree.paneTitleMetadata[slot]?.title, focused: worktree.focusedPaneSlotID == slot)
                })
            case .addPane(let request):
                guard !isShuttingDown, placements.drain == nil else {
                    throw HostRuntimeError.busy("Host is shutting down or draining")
                }
                if let error = CLIWorktreeCreationPolicy.paneAddError(agentRuntime: request.agentRuntime,
                    command: request.command, agentPrompt: request.agentPrompt) { throw HostRuntimeError.invalid(error) }
                let launch = try WorktreeAgentLaunchCommand.prepare(agent: request.agentRuntime, prompt: request.agentPrompt,
                    exactCommand: request.command, managedAgent: request.managedAgent,
                    promptDirectory: configuration.stateDirectory.appendingPathComponent("agent-launch-prompts"))
                do {
                    let worktree = try requireWorktree(request.path)
                    let created: String
                    if worktree.state == .running, let slot = worktree.focusedPaneSlotID ?? worktree.splitTree.allLeaves.first,
                       let session = worktree.paneSessions[slot] {
                        created = try await splitPane(target: launcher.sessionName(for: session),
                            direction: PaneControlRequest.SplitDirection(rawValue: request.direction.rawValue) ?? .right,
                            command: launch.command, managedAgent: request.managedAgent,
                            selectTab: request.selectTab ?? (request.managedAgent == nil),
                            sourcePaneSessionName: request.sourcePaneSessionName, launchPrompt: launch.historyPrompt)
                    } else { created = try await openWorktree(request.path, command: launch.command,
                        selectTab: request.selectTab ?? (request.managedAgent == nil),
                        sourcePaneSessionName: request.sourcePaneSessionName, launchPrompt: launch.historyPrompt) }
                    // The exact binding was persisted before terminals.start.
                    if request.selectTab == true {
                        let (path, slot) = try resolve(created)
                        let index = try indices(path)
                        state.repos[index.repo].worktrees[index.worktree].ensureWorkspaceLayout()
                        state.repos[index.repo].worktrees[index.worktree].workspaceLayout?.select(slot)
                        state.selectedWorktreePath = path
                        try save()
                    }
                } catch { launch.discardPromptFile(); throw error }
                return .ok
            case .closePane(let path, let index): try await closePane(target: paneSession(path, index: index))
            case .sendPane(let path, let index, let text, let enter):
                let target = try paneSession(path, index: index)
                if !PaneSendPromptGuard.promptsAreRead {
                    guard controlPlatform.drainWaitingEvents() != .readFailed else {
                        return await PaneSendPromptGuard.drainFailure(in: maintenance?.handoff ?? AttentionFileHandoff())
                    }
                    // The decision uses the provider's newest prompts.
                    guard await controlPlatform.refreshPrompts(paneSessionName: target) else {
                        return PaneSendPromptGuard.unreadProvider
                    }
                }
                guard SocketServer.requestIsActive() else { return .error("The socket request expired.") }
                let worktree = try requireWorktree(path)
                guard let pane = worktree.paneSlot(forSessionName: target) else {
                    return .error("The target pane changed. Retry the request.")
                }
                if let refusal = PaneSendPromptGuard.refusal(in: worktree, pane: pane) { return refusal }
                try await terminals.send(text + (enter ? "\r" : ""), to: target)
            case .showPane(let path, let index, let lines):
                return .paneShow(try await terminals.show(paneSession(path, index: index), lines: lines))
            case .renameWorktree(let target, let name, let remote):
                guard remote == nil else { return .error("remote worktree renaming is unavailable on this host") }
                do { try renameWorktree(target: target, name: name) }
                catch { return .error(error.localizedDescription) }
            case .setWorktreePinned(let path, let pinned):
                let index = try indices(path)
                state.repos[index.repo].worktrees[index.worktree].isPinned = pinned
                try save()
            default: return .error("operation is unavailable on this host")
            }
            return .ok
        } catch { return .error(String(describing: error)) }
    }

    private func renameWorktree(target: String, name: String) throws {
        var candidate = state
        try candidate.renameWorktree(target: target, name: name)
        guard candidate.persistenceRevision != state.persistenceRevision else { return }
        try candidate.save(to: configuration.stateDirectory)
        state = candidate
    }

    func remoteTeam(_ request: RemoteTeamRequest, deviceID: RemoteDeviceID) async -> RemoteTeamResponse {
        if case .worktree(let operation) = request {
            let store = TrustedPeerStore(directory: configuration.identityDirectory)
            guard PairedHostRequest.canManageWorktrees(from: deviceID, in: store) else {
                return .error("Worktree management requires a currently authorized computer.")
            }
            return await RemoteCLIWorktreeService.handle(operation, from: deviceID, repos: state.repos,
                platform: HeadlessWorktreeLifecycle(runtime: self))
        }
        if case .offerGitRelay(let origin) = request {
            guard PairedHostRequest.canManageWorktrees(from: deviceID, in: TrustedPeerStore(directory: configuration.identityDirectory)) else {
                return .error("Worktree management requires a currently authorized computer.")
            }
            return GitRelayCheckout.accept(origin, repos: state.repos, parent: deviceID, cliPath: HostSetup.cliPath)
        }
        let repos = state.repos
        let inbox = inbox
        let presence = presence
        let readPresence = Self.presenceRecordsReader
        let reviews = prStatusStore.infos
        return await OffMainIO.run {
            RemoteTeamService(inbox: inbox, agentRecords: { (try? readPresence(presence)) ?? [] },
                agentReachability: { TeamAgentReachability.isReachable($0) })
                .handle(request, from: deviceID, repos: repos, reviews: reviews)
        }
    }
}

extension HeadlessHostRuntime {
    func requireWorktree(_ path: String) throws -> WorktreeEntry {
        guard let worktree = state.worktree(forPath: path) else { throw HostRuntimeError.notFound("worktree is not registered") }
        return worktree
    }

    func paneSession(_ path: String, index: Int) throws -> String {
        let worktree = try requireWorktree(path)
        guard let slot = worktree.splitTree.leaf(atPaneID: index), let session = worktree.paneSessions[slot] else {
            throw HostRuntimeError.notFound("pane index is out of range")
        }
        return launcher.sessionName(for: session)
    }
}
