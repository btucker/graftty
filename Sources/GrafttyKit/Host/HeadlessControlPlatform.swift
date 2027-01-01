import Foundation
import GrafttyProtocol

/// The headless host's side of `ControlRequestCore`. State persists after
/// each core mutation, and there is no notification center, so
/// stopped-turn notifications are dropped.
@MainActor
final class HeadlessControlPlatform: ControlPlatform, ControlRemoteTeamRouting {
    unowned let runtime: HeadlessHostRuntime
    let teamEventDispatcher: TeamEventDispatcher

    init(
        runtime: HeadlessHostRuntime,
        preferencesProvider: @escaping @Sendable () -> TeamEventRoutingPreferences = { TeamEventRoutingPreferences() },
        templateProvider: @escaping @Sendable () -> String = { "" }
    ) {
        self.runtime = runtime
        teamEventDispatcher = TeamEventDispatcher(
            inbox: runtime.inbox,
            preferencesProvider: preferencesProvider,
            templateProvider: templateProvider
        )
    }

    /// The runtime owns this platform, so retaining the platform alone doesn't keep `runtime` valid.
    var backgroundOwner: AnyObject { runtime }
    var state: AppState {
        get { runtime.state }
        set { runtime.state = newValue }
    }
    var teamInbox: TeamInbox { runtime.inbox }
    var teamPresence: TeamPresenceStorage { runtime.presence }
    var attentionRecaps: AttentionRecapCoordinator { runtime.recaps }
    var attentionAnswerDeduplicator: AttentionAnswerDeduplicator { runtime.attentionAnswerDeduplicator }
    var remoteTeamRouting: (any ControlRemoteTeamRouting)? { runtime.remoteTeamSender == nil ? nil : self }
    var instructionsDirectory: URL { runtime.configuration.stateDirectory }
    var localHostIdentity: (id: String, label: String) {
        (runtime.origin?.deviceID.value ?? "local", runtime.origin?.deviceLabel ?? "Host")
    }
    func prInfo(forWorktreePath path: String) -> PRInfo? { runtime.prStatusStore.infos[path] }

    func publishQuestionPreview(_ request: QuestionPreview.Request, for occurrence: SidebarAttentionOccurrence) {
        guard !runtime.isShuttingDown else { return }
        let configuration = runtime.configuration
        Task { [weak runtime, store = runtime.previewStore, reload = runtime.previewReload] in
            await QuestionPreview.publish(request, excluding: [configuration.stateDirectory, configuration.runtimeDirectory],
                                          store: store, reload: reload) { id in
                guard let runtime, !runtime.isShuttingDown,
                      runtime.state.updateWorktree(atPath: request.worktree, { $0.setQuestionPreview(id, for: occurrence) }) else { return }
                try runtime.save()
            }
        }
    }

    func stateDidChange() throws { try runtime.save() }
    func refreshPrompts(paneSessionName: String) async -> Bool {
        await runtime.codexPrompts.refresh(paneSessionName)
    }
    func drainAttentionHandoff() async -> Bool { drainWaitingEvents() == .saved }
    func drainWaitingEvents() -> AttentionDrainOutcome {
        guard let handoff = runtime.maintenance?.handoff else { return .saved }
        let (outcome, error) = runtime.drainAttentionActivities(handoff: handoff, drainAll: true)
        if let error { NSLog("[Graftty] Attention file handoff failed: %@", String(describing: error)) }
        return outcome
    }
    func worktreeCodeChurn(for path: String) -> WorktreeBrief.CodeChurn? {
        runtime.worktreeStats[path]?.measuredCodeChurn
    }
    func providerActivity(path: String, paneSessionName: String?, sessionID: String?,
                          activity: ProviderSleepActivity, runtime: TeamHookRuntime) {}
    func recordHookLiveness(runtime provider: TeamHookRuntime, event: TeamHookEvent, sessionID: String?,
                            paneSessionName: String, attentionReason: AgentHookAttentionReason?,
                            subagentsRunning: Bool) {
        let before = runtime.agentLiveness.livenessBySession
        runtime.agentLiveness.recordHook(runtime: provider, event: event, sessionID: sessionID,
                                         paneSessionName: paneSessionName, attentionReason: attentionReason,
                                         subagentsRunning: subagentsRunning)
        if runtime.agentLiveness.livenessBySession != before {
            runtime.onPanesChanged?()
        }
    }
    func agentSessionEnded(paneSessionName: String) {
        let before = runtime.agentLiveness.livenessBySession
        runtime.agentLiveness.removePane(paneSessionName)
        if runtime.agentLiveness.livenessBySession != before { runtime.onPanesChanged?() }
    }
    func instructionsDefaultBranch(repoPath: String, hint: String?) -> String? {
        runtime.remoteBranchStore.resolvedDefaultBranch(forRepoAt: repoPath, hint: hint)
    }
    func paneTitle(for slot: PaneSlotID, in worktree: WorktreeEntry) -> String? {
        worktree.paneTitleMetadata[slot]?.title
    }
    func postAgentNotification(_ content: AgentStopNotificationContent, worktreePath: String) {}
    func hookDeliveryPolicy(presence: [TeamPresenceRecord]) -> TeamHookDeliveryPolicy { TeamHookDeliveryPolicy() }
    /// Paired-Mac worktree creation and project registration are unavailable here.
    var controlCapabilities: Set<ControlCapability> {
        Set(ControlCapability.allCases).subtracting([.remoteWorktree, .projectAdd])
    }

    var worktreeCreation: any CLIWorktreeCreationPlatform { HeadlessWorktreeLifecycle(runtime: runtime) }
    var worktreeRemoval: any CLIWorktreeRemovalPlatform { HeadlessWorktreeLifecycle(runtime: runtime) }

    func agentSessionNames() async throws -> Set<String> { try await runtime.terminals.sessions() }

    func agentSessionIsAlive(worktree path: String, slot: PaneSlotID) async throws -> Bool {
        guard let session = state.worktree(forPath: path)?.paneSessions[slot] else { return false }
        return try await runtime.terminals.sessions().contains(runtime.launcher.sessionName(for: session))
    }

    func recentAgentOutput(session: PaneSessionID) async -> String? {
        try? await runtime.terminals.show(runtime.launcher.sessionName(for: session), lines: 200)
    }

    func closeAgentSession(worktree path: String, slot: PaneSlotID, terminating: ManagedAgent?) async throws {
        guard let worktree = state.worktree(forPath: path), let session = worktree.paneSessions[slot] else { return }
        let name = runtime.launcher.sessionName(for: session)
        if try await runtime.terminals.sessions().contains(name) {
            let history = try await runtime.terminals.show(name, lines: Int.max)
            try await AgentControl.archiveTranscript(history, path: path, slot: slot, session: session, platform: self, terminating: terminating)
        }
        if let terminating {
            guard let tree = state.worktree(forPath: path) else { throw AgentControlError.unknownAgent }
            try tree.validateTermination(terminating)
        }
        try await runtime.closePaneSession(target: name, terminating: terminating)
        guard try await !runtime.terminals.sessions().contains(name) else {
            throw HostRuntimeError.invalid("Agent session is still running")
        }
    }

    func handlePlatformRequest(_ message: NotificationMessage) async -> ResponseMessage? {
        await runtime.hostRequest(message)
    }

    func members() async -> [TeamListMember] {
        await runtime.remoteTeamMembers?() ?? []
    }

    func send(callerWorktree: String, callerAgentID: String?, recipient: String,
              text: String, priority: TeamInboxPriority) async -> ResponseMessage {
        guard let sender = runtime.remoteTeamSender else { return .error("remote team connection is unavailable") }
        return await sender(TeamSendRequest(callerWorktree: callerWorktree, callerAgentID: callerAgentID,
                                            recipient: recipient, text: text, priority: priority))
    }
}

/// `graftty worktree add` / `remove` effects. Unlike the platform, which
/// the runtime owns, this retains the runtime until background Git work
/// finishes.
@MainActor
final class HeadlessWorktreeLifecycle: CLIWorktreeCreationPlatform, CLIWorktreeRemovalPlatform {
    let runtime: HeadlessHostRuntime

    init(runtime: HeadlessHostRuntime) { self.runtime = runtime }

    var state: AppState {
        get { runtime.state }
        set { runtime.state = newValue }
    }
    var teamInbox: TeamInbox { runtime.inbox }
    var worktreeCreations: CLIWorktreeCreationStore { runtime.worktreeCreations }
    var worktreeRemovals: CLIWorktreeRemovalStore { runtime.worktreeRemovals }
    var agentPromptDirectory: URL {
        runtime.configuration.stateDirectory.appendingPathComponent("agent-launch-prompts", isDirectory: true)
    }

    func stateDidChange() throws { try runtime.save() }
    func saveStateNow() throws { try runtime.save() }
    func creationDestinationError(worktreePath: String, repo: RepoEntry) -> String? {
        runtime.creationDestinationError(worktreePath: worktreePath, repo: repo)
    }
    func finishWorktreeCreation(_ plan: CLIWorktreeCreationPlan) async -> String? {
        do {
            _ = try await runtime.finishCreatingWorktree(plan)
            return nil
        } catch let error as GitWorktreeAdd.Error {
            return WorktreeCreationError(gitAddFailure: error).operationFailureMessage
        } catch {
            return String(describing: error)
        }
    }
    /// Headless panes never sleep.
    func wakeWorktree(_ path: String) -> Bool { true }
    /// The Mac's `DeleteWorktreeFlow` results, from the runtime's raw errors.
    func removeWorktree(
        _ path: String,
        force: Bool,
        endProcesses: [DetachedProcess],
        beforeGitRemove: (@MainActor () async -> WorktreeRemovalError?)?
    ) async -> Result<WorktreeRemovalOutcome, WorktreeRemovalError> {
        do {
            return .success(try await runtime.removeWorktree(
                path,
                force: force,
                endProcesses: endProcesses,
                pruneVanished: true,
                beforeGitRemove: beforeGitRemove
            ))
        } catch let rejection as HeadlessHostRuntime.WorktreeRemovalGuardRejection {
            return .failure(rejection.error)
        } catch GitWorktreeRemove.Error.gitFailed(_, let stderr) {
            if force { return .failure(.gitFailedFinal(stderr.isEmpty ? "git worktree remove --force failed" : stderr)) }
            return .failure(.gitFailedForceable(stderr: stderr.isEmpty ? "git worktree remove failed" : stderr,
                                                shortStatus: await GitStatusCapture.shortStatus(at: path)))
        } catch {
            return .failure(.gitFailedFinal(String(describing: error)))
        }
    }

    func prInfo(for worktreePath: String) -> PRInfo? {
        runtime.prStatusStore.infos[worktreePath]
    }

    func defaultBranchHint(for repo: RepoEntry) -> String? {
        runtime.remoteBranchStore.resolvedDefaultBranch(forRepoAt: repo.path, hint: repo.defaultBranchHint)
    }
}
