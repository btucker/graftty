import Foundation
import GrafttyKit
import GrafttyProtocol

/// The Mac app's side of `ControlRequestCore`. State persists through the
/// app's observers, so `stateDidChange` has nothing to do.
extension SocketRequestRouter: ControlPlatform {
    var state: AppState {
        get { appState.wrappedValue }
        set { appState.wrappedValue = newValue }
    }

    var teamPresence: TeamPresenceStorage { TeamPresenceStorage(rootDirectory: TeamPresenceStorage.defaultRoot()) }
    var attentionRecaps: AttentionRecapCoordinator { .shared }
    var cloudTeamRouting: (any ControlCloudTeamRouting)? { CloudLibrary.shared }
    var remoteTeamRouting: (any ControlRemoteTeamRouting)? { remoteTeamRouter }
    var remoteWorktreeReadPlatform: (any ControlRemoteWorktreeReadPlatform)? { self }
    var instructionsDirectory: URL { InstructionStore.defaultApplicationSupportDirectory }
    var drawingThemeContext: String? { terminalManager.drawingThemeContext() }
    var localHostIdentity: (id: String, label: String) {
        let id = (try? AppServices.localRemoteDeviceID().value) ?? "local"
        return (id, AppServices.localHostDisplayName())
    }

    func prInfo(forWorktreePath path: String) -> PRInfo? {
        worktreeManagement.prStatusStore.infos[path]
    }

    func publishQuestionPreview(_ request: QuestionPreview.Request, for occurrence: SidebarAttentionOccurrence) {
        GrafttyApp.publishQuestionPreview(request, for: occurrence, appState: appState)
    }

    func stateDidChange() { GrafttyApp.persistAppState(appState.wrappedValue) }

    func drainAttentionHandoff() async -> Bool { await drainPendingAttention() == .saved }

    func refreshPrompts(paneSessionName: String) async -> Bool { await refreshCodexPrompts(paneSessionName) }

    func worktreeCodeChurn(for path: String) -> WorktreeBrief.CodeChurn? {
        statsStore.stats[path]?.toWire().measuredCodeChurn
    }

    func providerActivity(path: String, paneSessionName: String?, sessionID: String?,
                          activity: ProviderSleepActivity, runtime: TeamHookRuntime) {
        terminalManager.autoSleep.providerActivity(path: path, session: paneSessionName, sessionID: sessionID,
                                                   activity: activity, runtime: runtime)
    }

    func recordHookLiveness(runtime: TeamHookRuntime, event: TeamHookEvent, sessionID: String?,
                            paneSessionName: String, attentionReason: AgentHookAttentionReason?,
                            subagentsRunning: Bool) {
        agentRegistry.recordHook(runtime: runtime, event: event, sessionID: sessionID,
                                 paneSessionName: paneSessionName, attentionReason: attentionReason,
                                 subagentsRunning: subagentsRunning)
    }

    func agentSessionEnded(paneSessionName: String) { agentRegistry.removePane(paneSessionName) }

    func instructionsDefaultBranch(repoPath: String, hint: String?) -> String? {
        remoteBranchStore.resolvedDefaultBranch(forRepoAt: repoPath, hint: hint)
    }

    func paneTitle(for slot: PaneSlotID, in worktree: WorktreeEntry) -> String? {
        GrafttyApp.paneTitle(for: slot, terminalManager: terminalManager)
    }

    func postUserAttention(worktreePath: String, pane: PaneSlotID?, timestamp: Date) {
        guard MacPushNotifications.service.isSignedIn, let repo = state.repo(forWorktreePath: worktreePath),
              let worktree = repo.worktrees.first(where: { $0.path == worktreePath }) else { return }
        let attention = pane.map { worktree.paneAttention[$0] } ?? worktree.attention
        guard let attention = attention?.openItems.first, attention.source == .userNotify, attention.timestamp == timestamp else { return }
        MacPushNotifications.publish(repo: repo, worktree: worktree, kind: .userNotify,
            paneSlotID: pane?.id.uuidString, timestamp: timestamp,
            title: WorktreeNameSanitizer.sanitize(worktree.branch), body: attention.text, isCurrent: { [weak self] in
                guard let current = self?.state.worktree(forPath: worktreePath) else { return false }
                return (pane.map { current.paneAttention[$0] } ?? current.attention)?.openItems.first == attention
            })
    }

    func postAgentNotification(_ content: AgentStopNotificationContent, worktreePath: String) {
        GrafttyApp.postAgentNotification(content, worktreePath: worktreePath, appState: appState)
    }

    func hookDeliveryPolicy(presence: [TeamPresenceRecord]) -> TeamHookDeliveryPolicy {
        let liveSessionNames = GrafttyApp.livePaneSessionNamesForAutomaticDelivery(
            records: presence, terminalManager: terminalManager
        )
        let liveness = AppTeamDeliveryLiveness(
            livePaneSession: { liveSessionNames.contains($0) },
            processStartTimeMicroseconds: { ProcessIdentityReader.startTimeMicroseconds(ofPID: $0) }
        )
        return TeamHookDeliveryPolicy(
            automaticDeliveryOwner: { teamID, worktree, runtime, paneSessionName in
                let resolver = TeamDeliveryOwnershipResolver(records: { presence }, liveness: liveness)
                let key = TeamDeliveryOwnerKey(teamID: teamID, worktree: worktree, runtime: runtime)
                guard let owner = resolver.owner(for: key) else {
                    // Preserve direct-shell / registration-failure fallback:
                    // only suppress a hook when another live pane is a
                    // positively identified owner.
                    return true
                }
                return owner.paneSessionName == paneSessionName
            },
            agentReachability: { record in
                // Same shared predicate as both native delivery services,
                // so the hook-side default-agent computation
                // (acceptsUntargeted) agrees with them about which agent
                // owns an untargeted head row.
                TeamAgentReachability.isReachableForNativeDelivery(record, liveness: liveness)
            }
        )
    }

    var controlCapabilities: Set<ControlCapability> { Set(ControlCapability.allCases) }

    /// All local destructive pane entry points share this interception, including remote controls.
    func installManagedPaneClose() {
        terminalManager.managedSessionMissing = { [weak self] slot in
            guard let self, let worktree = self.state.repos.flatMap(\.worktrees).first(where: {
                $0.agents.contains { $0.paneSlotID == slot && $0.status != .closed }
            }), let agent = worktree.agents.first(where: { $0.paneSlotID == slot && $0.status != .closed }) else { return }
            try AgentControl.sessionEnded(path: worktree.path, slot: slot,
                reason: "Terminal process was absent after restart", preserveView: !agent.isBoundedAssignment,
                ending: .hostStopped, platform: self)
        }
        terminalManager.managedPaneClose = { [weak self] slot, userInitiated in
            guard let self, let worktree = self.state.repos.flatMap(\.worktrees).first(where: {
                $0.agents.contains { $0.paneSlotID == slot && $0.status != .closed }
            }), let agent = worktree.agents.first(where: { $0.paneSlotID == slot && $0.status != .closed }) else { return false }
            if AgentControl.isClosing(agent) { return true }
            Task { @MainActor in
                do {
                    if userInitiated {
                        try await AgentControl.interruptSession(path: worktree.path, slot: slot, platform: self)
                    } else if try await !self.agentSessionIsAlive(worktree: worktree.path, slot: slot) {
                        guard !AgentControl.isClosing(agent), let current = self.state.worktree(forPath: worktree.path),
                              current.paneSessions[slot] == worktree.paneSessions[slot],
                              let currentAgent = current.agents.first(where: {
                                  $0.id == agent.id && $0.assignmentID == agent.assignmentID && $0.paneSlotID == slot && $0.status != .closed
                              }) else { return }
                        let bounded = currentAgent.isBoundedAssignment
                        try await AgentControl.terminalExited(path: worktree.path, slot: slot,
                            preserveView: !bounded, platform: self)
                        if bounded {
                            PaneCommands.removeEndedPane(appState: self.appState, terminalManager: self.terminalManager,
                                targetID: slot, activateReplacement: false)
                        }
                        await AgentControl.reconcileOutbox(platform: self)
                    }
                    // A dead attachment with a live daemon is not a provider exit.
                } catch {
                    NSLog("[Graftty] Managed terminal close remains retryable: %@", error.localizedDescription)
                }
            }
            return true
        }
    }

    func agentSessionNames() async throws -> Set<String> {
        guard let launcher = terminalManager.zmxLauncher, launcher.isAvailable else { throw AgentControlError.unavailable }
        return try await launcher.liveSessionNames()
    }

    func agentSessionIsAlive(worktree path: String, slot: PaneSlotID) async throws -> Bool {
        guard let session = state.worktree(forPath: path)?.paneSessions[slot], let launcher = terminalManager.zmxLauncher else { return false }
        return try await launcher.confirmedSessionNames().contains(ZmxLauncher.sessionName(for: session))
    }

    func recentAgentOutput(session: PaneSessionID) async -> String? {
        await terminalManager.recentAgentOutput(session: session)
    }

    func closeAgentSession(worktree path: String, slot: PaneSlotID, terminating: ManagedAgent?) async throws {
        guard let worktree = state.worktree(forPath: path),
              let session = worktree.paneSessions[slot] else { return }
        guard let launcher = terminalManager.zmxLauncher, launcher.isAvailable else {
            throw AgentControlError.unavailable
        }
        let name = ZmxLauncher.sessionName(for: session)
        let history = try await ZmxRunner.offload {
            guard try launcher.listSessions().contains(name) else { return nil as String? }
            return try ZmxHistorySubprocessReader(launcher: launcher).history(sessionName: name) as String?
        }
        if let history {
            try await AgentControl.archiveTranscript(history, path: path, slot: slot, session: session, platform: self, terminating: terminating)
        }
        if let terminating {
            guard let tree = state.worktree(forPath: path) else { throw AgentControlError.unknownAgent }
            try tree.validateTermination(terminating)
        }
        try await ZmxRunner.offload {
            if try launcher.listSessions().contains(name) {
                let result = try ZmxRunner.captureAll(executable: launcher.executable, args: ["kill", "--force", name],
                    env: launcher.subprocessEnv(from: ProcessInfo.processInfo.environment), timeout: 2)
                launcher.invalidateLiveSessionCache()
                guard try !launcher.listSessions().contains(name) else {
                    throw NSError(domain: "AgentCleanup", code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "Could not end agent session: \(result.stderr)"])
                }
            }
        }
        if let terminating {
            guard let index = state.indices(forWorktreePath: path) else { throw AgentControlError.unknownAgent }
            try state.repos[index.repo].worktrees[index.worktree].recordTermination(terminating)
        }
        // A slot is immutable. Do not resolve a pane index after the subprocess await.
        PaneCommands.removeEndedPane(appState: appState, terminalManager: terminalManager, targetID: slot,
                                    userInitiated: true, activateReplacement: false)
        try GrafttyApp.persistAppStateSynchronously(state)
    }

    func handlePlatformRequest(_ message: NotificationMessage) async -> ResponseMessage? {
        await handlePaneRequest(message)
    }
}

extension RemoteTeamRouter: ControlRemoteTeamRouting {}
