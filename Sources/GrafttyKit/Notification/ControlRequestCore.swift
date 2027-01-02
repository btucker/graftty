import Foundation
import GrafttyProtocol

/// The control-socket dispatcher shared by the Mac app and the headless
/// host. It owns attention, recap, team, capability, and worktree
/// create/remove messages; every other request goes to
/// `ControlPlatform.handlePlatformRequest`.
@MainActor
public enum ControlRequestCore {
    /// Captured with the handler so tests can observe the actual presence read.
    @TaskLocal static var presenceRecordsReader: @Sendable (TeamPresenceStorage) throws -> [TeamPresenceRecord] = {
        try $0.listAll()
    }

    /// Fire-and-forget path. Returns false for messages that expect a
    /// response; those are answered by `handleRequest`.
    @discardableResult
    public static func handleMessage(_ message: NotificationMessage, platform: any ControlPlatform) -> Bool {
        handleMessage(message, platform: platform, now: { .now },
                      sleepUntil: { try await Task.sleep(until: $0, clock: .continuous) })
    }

    @discardableResult
    static func handleMessage(_ message: NotificationMessage, platform: any ControlPlatform,
                              now: @escaping @MainActor () -> ContinuousClock.Instant,
                              sleepUntil: @escaping @MainActor (ContinuousClock.Instant) async throws -> Void) -> Bool {
        switch message {
        case .providerActivity(let request):
            platform.providerActivity(path: request.callerWorktree, paneSessionName: request.paneSessionName,
                                      sessionID: request.sessionID, activity: request.activity, runtime: request.runtime)
        case .notify(let path, let text, let clearAfter, let paneSessionName):
            let timestamp = Date()
            let revisionBefore = platform.state.persistenceRevision
            let autoClear = platform.state.applyUserNotify(path: path, text: text, clearAfter: clearAfter,
                                                              paneSessionName: paneSessionName, now: timestamp)
            if platform.state.persistenceRevision != revisionBefore {
                try? platform.stateDidChange()
            }
            let pane = autoClear?.pane ?? paneSessionName.flatMap { platform.state.worktree(forPath: path)?.paneSlot(forSessionName: $0) }
            platform.postUserAttention(worktreePath: autoClear?.worktreePath ?? path, pane: pane, timestamp: timestamp)
            if let autoClear {
                // Fix the deadline on arrival, as `asyncAfter(deadline:)` did:
                // the task below can start late while the main actor is busy.
                let deadline = now() + .seconds(autoClear.delay)
                Task { @MainActor [weak platform] in
                    try? await sleepUntil(deadline)
                    guard let platform else { return }
                    let beforeClear = platform.state.persistenceRevision
                    platform.state.applyAutoClear(autoClear)
                    if platform.state.persistenceRevision != beforeClear {
                        try? platform.stateDidChange()
                    }
                }
            }
        case .clear(let path, let paneSessionName):
            let revisionBefore = platform.state.persistenceRevision
            platform.state.applyUserClear(path: path, paneSessionName: paneSessionName)
            if platform.state.persistenceRevision != revisionBefore {
                try? platform.stateDidChange()
            }
        default:
            return false
        }
        return true
    }

    /// Request/response path. Fire-and-forget messages answer nil here
    /// without applying anything; `handleMessage` applies them.
    public static func handleRequest(_ message: NotificationMessage, platform: any ControlPlatform) async -> ResponseMessage? {
        switch message {
        case .notify, .clear, .providerActivity:
            return nil
        case .agent(let request):
            return await AgentControl.handle(request, platform: platform)
        case .chatPermissionRegister, .chatPermissionPoll, .chatPermissionWithdraw:
            return await chatPermission(message, registry: platform.chatPermissions)
        case .attentionReport(let callerPath, let callerAgentID, let recap):
            guard recap.isValid, platform.state.worktree(forPath: callerPath) != nil else {
                return .error("invalid attention recap or unknown worktree")
            }
            let reportedAt = Date()
            let revisionBefore = platform.state.persistenceRevision
            platform.state.recordAgentRecap(recap, callerPath: callerPath, reportedAt: reportedAt,
                                            callerAgentID: callerAgentID,
                                            codeChurn: platform.worktreeCodeChurn(for: callerPath))
            if platform.state.persistenceRevision != revisionBefore {
                do { try platform.stateDidChange() } catch { return .error(String(describing: error)) }
            }
            platform.publishContextSnapshot(worktree: callerPath)
            await AttentionFileHandoff.finishContextWrites()
            platform.attentionRecaps.report(recap, worktree: callerPath, agentID: callerAgentID, reportedAt: reportedAt)
            return .ok
        case .teamSend(let request):
            return await teamSend(request, platform: platform)
        case .teamReply(let request):
            return await teamReply(request, platform: platform)
        case .teamBroadcast(let callerPath, let callerAgentID, let text, let priority):
            return await teamInboxOperation("failed to write team inbox broadcast", platform: platform) { handler, repos in
                _ = try handler.broadcast(callerWorktree: callerPath, callerAgentID: callerAgentID, text: text,
                                          priority: priority, repos: repos)
                return .ok
            }
        case .teamInbox(let request):
            // ATTN-2.19: the inbox page parses the full message history off the main actor.
            return await teamInboxOperation("failed to read team inbox", platform: platform) { handler, repos in
                let page = try handler.diagnosticPage(
                    callerWorktree: request.callerWorktree, callerAgentID: request.callerAgentID,
                    consuming: request.consuming, worktree: request.worktree, repo: request.repo,
                    member: request.member, unread: request.unread, all: request.all,
                    beforeID: request.beforeID, afterID: request.afterID,
                    snapshotThroughID: request.snapshotThroughID, forwardPagination: request.forwardPagination,
                    limit: request.limit, repos: repos
                )
                return .teamInbox(messages: page.messages, nextBeforeID: page.nextBeforeID,
                                  nextAfterID: page.nextAfterID, snapshotThroughID: page.snapshotThroughID)
            }
        case .teamInboxAdvance(let callerPath, let callerAgentID, let throughID):
            return await teamInboxOperation("failed to advance team inbox", platform: platform, reportsInboxErrors: true) { handler, repos in
                try handler.advanceRead(callerWorktree: callerPath, callerAgentID: callerAgentID,
                                        throughID: throughID, repos: repos)
                return .ok
            }
        case .teamMembers(let callerPath, let worktree, let repo):
            return await teamMembers(callerPath: callerPath, worktree: worktree, repo: repo, platform: platform)
        case .teamList(let callerPath):
            return await teamMembers(callerPath: callerPath, worktree: nil, repo: nil, platform: platform)
        case .teamHook(let request) where request.subagentID != nil || request.endsPrompts == true:
            return promptHook(request, platform: platform)
        case .teamHook(let request):
            platform.providerActivity(path: request.callerWorktree, paneSessionName: request.paneSessionName,
                                      sessionID: request.sessionID, activity: request.providerSleepActivity ?? .unknown,
                                      runtime: request.runtime)
            return await teamHook(callerPath: request.callerWorktree, callerAgentID: request.callerAgentID,
                                  runtime: request.runtime, event: request.event, sessionID: request.sessionID,
                                  paneSessionName: request.paneSessionName, attentionReason: request.attentionReason,
                                  prompt: request,
                                  stopHookActive: request.stopHookActive, turnID: request.turnID, fallbackReport: request.fallbackReport,
                                  subagentsRunning: request.subagentsRunning, agentsInFlight: request.agentsInFlight,
                                  contextRequired: request.contextRequired == true, platform: platform)
        case .capabilities:
            // ATTN-2.27
            let supported = platform.controlCapabilities
            return .capabilities(ControlCapability.allCases.filter(supported.contains).map(\.rawValue))
        case .agentPromptStagingCapability, .paneAgentCapability, .worktreeBaseCapability,
             .worktreeCreateIdempotencyCapability, .remoteWorktreeCapability, .worktreeRemoveCapability,
             .worktreePinnedRemovalCapability, .worktreePinCapability, .projectAddCapability:
            guard let capability = ControlCapability(legacyProbe: message),
                  platform.controlCapabilities.contains(capability) else {
                return .error("operation is unavailable on this host")
            }
            return .ok
        case .worktreeQueue(let path, let action, let agentID):
            guard let row = platform.state.worktree(forPath: path) else { return .error("Unknown worktree.") }
            guard let action else { return .worktreeQueue(row.queue) }
            do {
                if case .block(_, .some, _) = action, agentID == nil && row.queueLead == nil {
                    throw QueueChangeError.missingAgent
                }
                let previousQueue = row.queue
                let before = platform.state
                try platform.state.changeQueue(path, action, agentID: agentID)
                do { try platform.stateDidChange() }
                catch { platform.state = before; throw error }
                let updatedQueue = platform.state.worktree(forPath: path)?.queue
                let dispatcher = platform.teamEventDispatcher
                let repos = platform.state.repos
                await OffMainIO.run {
                    try? dispatcher.dispatchWorktreeQueueTransition(
                        worktreePath: path,
                        before: previousQueue,
                        after: updatedQueue,
                        action: action,
                        repos: repos
                    )
                }
                return .worktreeQueue(updatedQueue)
            } catch { return .error(error.localizedDescription) }
        case .createWorktree(let request):
            return await CLIWorktreeCreationRequestHandler.begin(request, platform: platform.worktreeCreation)
        case .worktreeCreateStatus(let operationID):
            guard let status = platform.worktreeCreation.worktreeCreationStatus(operationID: operationID) else {
                return .error("unknown or expired worktree creation operation")
            }
            return .worktreeCreate(status)
        case .removeWorktree(let worktreePath, let force, let pinned):
            return await CLIWorktreeRemovalRequestHandler.handle(
                worktreePath: worktreePath, force: force, pinned: pinned,
                dryRun: false, ifMerged: false,
                platform: platform.worktreeRemoval
            )
        case .removeWorktreeGuarded(let worktreePath, let force, let pinned, let dryRun, let ifMerged):
            return await CLIWorktreeRemovalRequestHandler.handle(
                worktreePath: worktreePath, force: force, pinned: pinned,
                dryRun: dryRun, ifMerged: ifMerged,
                platform: platform.worktreeRemoval
            )
        case .worktreeRemoveStatus(let operationID):
            guard let status = platform.worktreeRemoval.worktreeRemovals.status(operationID: operationID) else {
                return .error("unknown or expired worktree removal operation")
            }
            return .worktreeRemove(status)
        case let .listWorktrees(project, remote, localOnly, includeGit):
            return await listWorktrees(project: project, remote: remote, localOnly: localOnly, includeGit: includeGit, platform: platform)
        case let .showWorktreeContext(target, remote):
            return await showWorktreeContext(target: target, remote: remote, platform: platform)
        case let .listAttention(worktree, project, remote, localOnly):
            return await listAttention(worktree: worktree, project: project, remote: remote, localOnly: localOnly, platform: platform)
        case let .answerAttention(target, remote, paneID, occurrence, text, option, callerWorktree, callerAgentID):
            return await answerAttention(
                target: target, remote: remote, paneID: paneID, occurrence: occurrence,
                text: text, option: option, callerWorktree: callerWorktree, callerAgentID: callerAgentID,
                platform: platform
            )
        case let .dismissAttention(target, remote, paneID, occurrence, allNotices):
            return await dismissAttention(
                target: target, remote: remote, paneID: paneID, occurrence: occurrence,
                allNotices: allNotices, platform: platform
            )
        case .addProject, .listPanes, .addPane, .closePane, .showPane, .sendPane,
             .previewFiles, .previewImage, .offerResource, .setWorktreePinned,
             .remoteWorktree, .renameWorktree, .renameRemoteMac, .reconnectRemoteMac, .reconnectRemoteClient,
             .mcpConnection, .mcpBridge, .gitRelay, .hostFile, .remoteSkills, .remotePlacement, .compute, .listRemoteHosts,
             .linuxSetupIdentity, .completeLinuxSetup, .addInvitedRunner:
            return await platform.handlePlatformRequest(message)
        }
    }

    /// AGENT-6.225: the registry is an actor, so the decision bookkeeping runs
    /// off the main actor; a host without Chat answers `.unsupported`.
    static func chatPermission(_ message: NotificationMessage,
                               registry: ClaudeChatPermissionRegistry?) async -> ResponseMessage {
        guard let registry else { return .chatPermission(.unsupported) }
        switch message {
        case .chatPermissionRegister(let request):
            return .chatPermission(await registry.register(request))
        case .chatPermissionPoll(let requestID, let secret):
            return .chatPermission(await registry.poll(requestID: requestID, secret: secret))
        case .chatPermissionWithdraw(let requestID, let secret):
            await registry.withdraw(requestID: requestID, secret: secret)
            return .chatPermission(.gone)
        default:
            return .error("not a chat permission message")
        }
    }

    /// Hooks that exist only to carry attention signals. Codex PostToolUse
    /// belongs here too: Codex has no PostToolUse context channel, so the
    /// team handler would only ever render `{}` for it after scanning
    /// presence on every tool call.
    public nonisolated static func isAttentionOnlyTeamHook(runtime: TeamHookRuntime, event: TeamHookEvent) -> Bool {
        switch event {
        case .preToolUse, .permissionRequest, .userPromptSubmit, .postToolUseFailure:
            return true
        case .postToolUse:
            return runtime != .claude
        case .sessionStart, .stop:
            return false
        }
    }

    /// Publishes provider hook busy/idle state, but only for a pane tracked
    /// in the caller's worktree.
    public static func recordHookLiveness(callerPath: String, runtime: TeamHookRuntime, event: TeamHookEvent,
                                          sessionID: String?, paneSessionName: String?,
                                          attentionReason: AgentHookAttentionReason?, subagentsRunning: Bool = false,
                                          platform: any ControlPlatform) {
        guard let paneSessionName,
              OpenResourceRouting.hasPane(paneSessionName, path: callerPath, isPrompt: attentionReason != nil,
                                          state: platform.state) else { return }
        platform.recordHookLiveness(runtime: runtime, event: event, sessionID: sessionID,
                                    paneSessionName: paneSessionName, attentionReason: attentionReason,
                                    subagentsRunning: subagentsRunning)
    }

    /// Records a stopped turn and posts its request for input, if present.
    public static func recordStoppedTurn(callerPath: String, runtime: TeamHookRuntime, callerAgentID: String?,
                                         sessionID: String?, paneSessionName: String?, recap: AttentionRecap?,
                                         stoppedAt: Date, recapReportedAt: Date? = nil, turnID: String? = nil,
                                         finalMessage: AgentFinalMessage? = nil, platform: any ControlPlatform) {
        if let notification = platform.state.recordStoppedTurn(
            callerPath: callerPath, runtime: runtime, callerAgentID: callerAgentID, sessionID: sessionID,
            paneSessionName: paneSessionName, recap: recap, stoppedAt: stoppedAt, recapReportedAt: recapReportedAt, turnID: turnID,
            paneTitle: { platform.paneTitle(for: $0, in: $1) }
        ) {
            platform.postAgentNotification(notification, worktreePath: callerPath)
        }
        if let worktree = platform.state.worktree(forPath: callerPath), let stop = worktree.unseenAgentStop,
           let request = QuestionPreview.request(in: worktree, stoppedAt: stoppedAt, paneSessionName: paneSessionName,
                                                 agentID: callerAgentID, sessionID: sessionID, finalMessage: finalMessage) {
            platform.publishQuestionPreview(request, for: stop.occurrence)
        }
    }

    /// Applies what Codex app servers report about their prompts.
    public static func applyCodexPrompts(_ sweep: CodexPromptSweep, platform: any ControlPlatform) {
        applyPrompts(platform: platform) { $0.applyCodexPrompts(sweep) }
    }

    /// Applies what every Claude in Chat waits for.
    public static func applyChatPrompts(_ sweep: ClaudeChatPromptSweep, platform: any ControlPlatform) {
        applyPrompts(platform: platform) { $0.applyChatPrompts(sweep) }
    }

    private static func applyPrompts(platform: any ControlPlatform,
                                     _ apply: (inout AppState) -> [(AgentStopNotificationContent, String)]) {
        var state = platform.state
        let before = state.persistenceRevision
        let notifications = apply(&state)
        // Assigning unchanged state would republish every pane.
        guard state.persistenceRevision != before else { return }
        platform.state = state
        try? platform.stateDidChange()
        for (notification, path) in notifications { platform.postAgentNotification(notification, worktreePath: path) }
    }

    /// Applies an attention transition observed on a live Antigravity
    /// `StreamAgentStateUpdates` stream, updating liveness, pane attention,
    /// managed-agent waiting status, and desktop/push notifications.
    public static func applyAntigravityAttentionEvent(
        _ event: AntigravityAttentionEvent,
        platform: any ControlPlatform
    ) {
        guard let worktreeIndex = platform.state.indices(forWorktreePath: event.worktreePath),
              let slot = platform.state.repos[worktreeIndex.repo].worktrees[worktreeIndex.worktree]
                .paneSlot(forSessionName: event.paneSessionName) else { return }
        let revisionBefore = platform.state.persistenceRevision
        let callerAgentID = event.callerAgentID
        switch event.transition {
        case .needsAttention(let reason, let action):
            recordHookLiveness(
                callerPath: event.worktreePath,
                runtime: .antigravity,
                event: .permissionRequest,
                sessionID: event.conversationID,
                paneSessionName: event.paneSessionName,
                attentionReason: reason,
                platform: platform
            )
            if let notification = platform.state.recordAgentAttention(
                callerPath: event.worktreePath,
                callerAgentID: callerAgentID,
                runtime: .antigravity,
                reason: reason,
                sessionID: event.conversationID,
                paneSessionName: event.paneSessionName,
                action: action
            ) {
                platform.postAgentNotification(notification, worktreePath: event.worktreePath)
            }
            observeAntigravityWaiting(
                true,
                worktreeIndex: worktreeIndex,
                slot: slot,
                conversationID: event.conversationID,
                callerAgentID: callerAgentID,
                platform: platform
            )
        case .cleared(let isRunning):
            recordHookLiveness(
                callerPath: event.worktreePath,
                runtime: .antigravity,
                event: isRunning ? .postToolUse : .stop,
                sessionID: event.conversationID,
                paneSessionName: event.paneSessionName,
                attentionReason: nil,
                platform: platform
            )
            platform.state.clearAgentAttention(
                callerPath: event.worktreePath,
                callerAgentID: callerAgentID,
                runtime: .antigravity,
                sessionID: event.conversationID
            )
            observeAntigravityWaiting(
                false,
                worktreeIndex: worktreeIndex,
                slot: slot,
                conversationID: event.conversationID,
                callerAgentID: callerAgentID,
                platform: platform
            )
        }
        if platform.state.persistenceRevision != revisionBefore {
            try? platform.stateDidChange()
        }
    }

    private static func observeAntigravityWaiting(
        _ waiting: Bool,
        worktreeIndex: (repo: Int, worktree: Int),
        slot: PaneSlotID,
        conversationID: String,
        callerAgentID: String?,
        platform: any ControlPlatform
    ) {
        let agents = platform.state.repos[worktreeIndex.repo].worktrees[worktreeIndex.worktree].agents
        guard let ai = agents.firstIndex(where: {
            $0.paneSlotID == slot && (
                $0.providerSessionID == conversationID
                    || (callerAgentID != nil && $0.nativeAgentID == callerAgentID)
            )
        }) else { return }
        var agent = agents[ai]
        if agent.observeWaiting(waiting) {
            platform.state.repos[worktreeIndex.repo].worktrees[worktreeIndex.worktree].agents[ai] = agent
        }
    }

    // MARK: - Team messages

    private static func teamHandler(platform: any ControlTeamPlatform,
                                    policy: TeamHookDeliveryPolicy = TeamHookDeliveryPolicy()) -> TeamInboxRequestHandler {
        let presence = platform.teamPresence
        let readPresence = presenceRecordsReader
        return TeamInboxRequestHandler(
            inbox: platform.teamInbox,
            dispatcher: platform.teamEventDispatcher,
            automaticDeliveryOwner: policy.automaticDeliveryOwner,
            agentRecords: { (try? readPresence(presence)) ?? [] },
            agentReachability: policy.agentReachability
        )
    }

    /// ATTN-2.19: snapshots main-actor state, then runs the file-backed
    /// inbox work off the main actor so inbox contention cannot wedge the
    /// control socket.
    private static func teamInboxOperation(
        _ failure: String, platform: any ControlTeamPlatform, reportsInboxErrors: Bool = false,
        _ body: @escaping @Sendable (TeamInboxRequestHandler, [RepoEntry]) throws -> ResponseMessage
    ) async -> ResponseMessage {
        let handler = teamHandler(platform: platform)
        let repos = platform.state.repos
        do {
            return try await OffMainIO.run { try body(handler, repos) }
        } catch let error as TeamInboxRequestError {
            return .error(error.description)
        } catch let error as TeamInboxError where reportsInboxErrors {
            return .error(error.description)
        } catch {
            return .error("\(failure): \(error)")
        }
    }

    /// Hosted and paired addresses are explicit. A failed lookup in either
    /// namespace must never fall back to a local agent.
    private static func teamSend(_ request: TeamSendRequest, platform: any ControlTeamPlatform) async -> ResponseMessage {
        if request.recipient.hasPrefix("graftty-cloud:") {
            guard let team = TeamLookup.team(for: request.callerWorktree, in: platform.state.repos),
                  let routing = platform.cloudTeamRouting else { return .error("Hosted inbox unavailable for this team.") }
            return await routing.enqueue(request, from: team)
        }
        guard request.recipient.hasPrefix("graftty-mac:") else {
            return await teamInboxOperation("failed to write team inbox message", platform: platform) { handler, repos in
                _ = try handler.send(callerWorktree: request.callerWorktree, callerAgentID: request.callerAgentID,
                                     recipient: request.recipient, text: request.text, priority: request.priority,
                                     repos: repos)
                return .ok
            }
        }
        guard platform.state.worktree(forPath: request.callerWorktree) != nil else {
            return .error(TeamInboxRequestError.callerNotTracked.description)
        }
        guard let routing = platform.remoteTeamRouting else { return .error("remote team connection is unavailable") }
        return await routing.send(callerWorktree: request.callerWorktree, callerAgentID: request.callerAgentID,
                                  recipient: request.recipient, text: request.text, priority: request.priority)
    }

    /// Resolves a reply to its stored sender, then sends it locally or to a paired Mac.
    public static func teamReply(_ reply: TeamReplyRequest, platform: any ControlTeamPlatform) async -> ResponseMessage {
        let inbox = platform.teamInbox
        let repos = platform.state.repos
        let presence = platform.teamPresence
        let readPresence = presenceRecordsReader
        do {
            let send = try await OffMainIO.run {
                try TeamReplyResolver(inbox: inbox, agentRecords: { (try? readPresence(presence)) ?? [] }).resolve(
                    callerWorktree: reply.callerWorktree, callerAgentID: reply.callerAgentID,
                    messageID: reply.messageID, fallback: reply.fallback, text: reply.text,
                    priority: reply.priority, repos: repos
                )
            }
            return await teamSend(send, platform: platform)
        } catch {
            return .error(String(describing: error))
        }
    }

    private static func teamMembers(callerPath: String?, worktree: String?, repo: String?,
                                    platform: any ControlTeamPlatform) async -> ResponseMessage {
        let response = await teamInboxOperation("failed to list team members", platform: platform) { handler, repos in
            let result = try handler.members(
                callerWorktree: callerPath, worktree: worktree, repo: repo, repos: repos
            )
            return .teamList(teamName: result.teamName, members: result.members)
        }
        guard case .teamList(let name, var localMembers) = response else { return response }
        if let routing = platform.cloudTeamRouting, let callerPath,
           localMembers.contains(where: { $0.worktreePath == callerPath }) {
            for index in localMembers.indices {
                let agents = routing.cloudAgents(path: localMembers[index].worktreePath)
                localMembers[index].agents += agents
            }
        }
        if worktree != nil || repo != nil { return .teamList(teamName: name, members: localMembers) }
        let remoteMembers = await platform.remoteTeamRouting?.members() ?? []
        return .teamList(teamName: name, members: localMembers + remoteMembers)
    }

    // MARK: - Team hooks

    /// AGENT-3.61: a subagent's hook only raises or clears its own prompt. It
    /// carries the parent's session ID, so the full path would report parent
    /// activity and could register the subagent as the pane's agent. An agent's
    /// own finished batch likewise only ends its prompts.
    private static func promptHook(_ request: TeamHookRequest, platform: any ControlPlatform) -> ResponseMessage {
        let revisionBefore = platform.state.persistenceRevision
        if let (notification, path) = platform.state.applyPromptHook(request) {
            platform.postAgentNotification(notification, worktreePath: path)
        }
        if platform.state.persistenceRevision != revisionBefore {
            do { try platform.stateDidChange() } catch { return .error(String(describing: error)) }
        }
        return .teamHookOutput("{}")
    }

    private static func teamHook(callerPath: String, callerAgentID: String?, runtime: TeamHookRuntime,
                                 event: TeamHookEvent, sessionID: String?, paneSessionName: String?,
                                 attentionReason: AgentHookAttentionReason?, prompt: TeamHookRequest, stopHookActive: Bool, turnID: String?,
                                 fallbackReport: AttentionFileRecapEvent?, subagentsRunning: Bool, agentsInFlight: Bool?,
                                 contextRequired: Bool,
                                 platform: any ControlPlatform) async -> ResponseMessage {
        if event != .sessionStart {
            // Identity enrichment must not block activity, attention, or inbox delivery.
            // Failed persistence leaves the session unbound for the next hook to retry.
            try? await AgentControl.recoverObservedSession(path: callerPath, agentID: callerAgentID,
                paneSessionName: paneSessionName, provider: runtime, providerSessionID: sessionID, platform: platform)
        }
        // A following prompt can beat the host's asynchronous Stop drain.
        // Consult its confirmation only when the retained brief looks stale.
        var fileConfirmation: Double?
        if event == .userPromptSubmit || event == .stop, let callerAgentID,
           let brief = platform.state.worktree(forPath: callerPath)?.brief,
           ContextReporting.required(brief: brief, confirmedAt: nil, now: Date()) {
            let handoff = platform.contextHandoff
            fileConfirmation = await OffMainIO.run {
                handoff.confirmedAt(worktree: callerPath, agentID: callerAgentID)
            }
        }
        let staysWaiting = attentionReason == nil && paneSessionName.map {
            platform.state.staysWaiting(after: event, toolCall: prompt.toolCall, subagentsRunning: subagentsRunning,
                                        callerAgentID: callerAgentID, runtime: runtime, sessionID: sessionID, paneSessionName: $0)
        } == true
        if !staysWaiting {
            recordHookLiveness(callerPath: callerPath, runtime: runtime, event: event, sessionID: sessionID ?? callerAgentID,
                               paneSessionName: paneSessionName, attentionReason: attentionReason,
                               subagentsRunning: subagentsRunning, platform: platform)
        }
        let revisionBefore = platform.state.persistenceRevision
        func checkDue() -> Bool {
            let worktree = platform.state.worktree(forPath: callerPath)
            let owner = AgentHookAttentionIdentity.key(runtime: runtime, sessionID: sessionID, callerAgentID: callerAgentID)
            let confirmed = owner.flatMap { worktree?.consumedAgentReports[$0]?.reportedAt }
            let latest = max(confirmed ?? -.infinity, fileConfirmation ?? -.infinity)
            return ContextReporting.required(brief: worktree?.brief, confirmedAt: latest, now: Date())
        }
        let action = AgentHookAttentionTransition.action(event: event, reason: attentionReason)
        switch action {
        case .recordStoppedTurn:
            // Saved here because a Stop that asks for a recap returns before the save below.
            // The turn is finished even if this save fails, so record it; the next save includes the clear.
            if platform.state.endStoppedTurnPrompts(callerAgentID: callerAgentID, runtime: runtime, sessionID: sessionID,
                                                    paneSessionName: paneSessionName, subagentsRunning: subagentsRunning,
                                                    agentsInFlight: agentsInFlight) {
                try? platform.stateDidChange()
            }
            var consumedFallbackReportedAt: Date?
            if let report = fallbackReport, report.worktree == callerPath,
               report.agentID == callerAgentID, report.recap.isValid {
                if platform.state.hasConsumedAgentReport(callerPath: callerPath, runtime: runtime,
                    callerAgentID: callerAgentID, sessionID: sessionID, reportedAt: report.reportedAt, receiptID: report.recap.contextUpdate?.receiptID) {
                    let key = AgentHookAttentionIdentity.key(runtime: runtime, sessionID: sessionID, callerAgentID: callerAgentID)
                    let consumed = key.flatMap { platform.state.worktree(forPath: callerPath)?.consumedAgentReports[$0] }
                    if turnID == nil || consumed?.turnID == turnID { return .teamHookOutput("{}") }
                    consumedFallbackReportedAt = report.reportedAt
                } else if platform.attentionRecaps.report(report.recap, worktree: callerPath, agentID: report.agentID, reportedAt: report.reportedAt) {
                    platform.state.recordAgentRecap(report.recap, callerPath: callerPath, reportedAt: report.reportedAt,
                                                    callerAgentID: report.agentID,
                                                    codeChurn: platform.worktreeCodeChurn(for: callerPath))
                }
            }
            let reportedAt = platform.attentionRecaps.reportedAt(worktree: callerPath, agentID: callerAgentID)
                ?? consumedFallbackReportedAt
            switch platform.attentionRecaps.stop(worktree: callerPath, agentID: callerAgentID,
                                                 stopHookActive: stopHookActive || runtime == .antigravity, turnID: turnID,
                                                 reportRequired: contextRequired || checkDue()) {
            case .requestRecap:
                return .teamHookOutput(TeamHookRenderer.requestRecap())
            case .alreadyRecorded:
                return .teamHookOutput("{}")
            case .record(let recap):
                // The file handoff's stop clears the turn when it applies; this socket fallback must too (CONTEXT-106).
                platform.state.updateWorktree(atPath: callerPath) { $0.recordTurnStop(agentID: callerAgentID) }
                recordStoppedTurn(callerPath: callerPath, runtime: runtime, callerAgentID: callerAgentID,
                                  sessionID: sessionID, paneSessionName: paneSessionName, recap: recap,
                                  stoppedAt: Date(), recapReportedAt: reportedAt, turnID: turnID, platform: platform)
            }
        case .record(let reason):
            if let (notification, path) = platform.state.recordOwnPrompt(
                prompt, reason: reason, at: min(prompt.askedAt ?? .distantFuture, Date())) {
                platform.postAgentNotification(notification, worktreePath: path)
            }
        case .clear:
            if event == .sessionStart || event == .userPromptSubmit {
                platform.attentionRecaps.beginTurn(worktree: callerPath, agentID: callerAgentID)
            }
            if event == .sessionStart, runtime == .claude {
                platform.state.clearSupersededSubagentAttention(callerAgentID: callerAgentID, runtime: runtime,
                    sessionID: sessionID, paneSessionName: paneSessionName)
            }
            // The hook carries no prompt text, so it cannot tell the user's prompt from a teammate's
            // delivered message: the staged progress event dismisses notices instead (CONTEXT-103).
            platform.state.clearAgentAttention(callerPath: callerPath, callerAgentID: callerAgentID,
                                                  runtime: runtime, sessionID: sessionID,
                                                  ended: AgentHookAttentionTransition.endedPrompts(event: event, toolCall: prompt.toolCall))
        case .none:
            break
        }
        switch action {
        case .record, .clear:
            platform.state.observePromptWaiting(callerAgentID: callerAgentID, runtime: runtime,
                                                sessionID: sessionID, paneSessionName: paneSessionName)
        case .none, .recordStoppedTurn: break
        }
        // Only persist when the hook actually mutated AppState, so no-op tool
        // hooks neither bump persistenceRevision nor schedule a save.
        if platform.state.persistenceRevision != revisionBefore {
            do { try platform.stateDidChange() } catch { return .error(String(describing: error)) }
        }
        if event == .sessionStart || event == .userPromptSubmit || action == .recordStoppedTurn {
            platform.publishContextSnapshot(worktree: callerPath)
            await AttentionFileHandoff.finishContextWrites()
        }

        // These hooks skip full inbox wake scans. Turn start adds current lifetime
        // guidance and delivers any queued `.quiet` inbox rows (preserving any
        // earlier unconsumed `.wake` rows in `pendingBeforeWatermarkIDs`).
        if isAttentionOnlyTeamHook(runtime: runtime, event: event) {
            guard event == .userPromptSubmit, platform.state.worktree(forPath: callerPath) != nil else {
                return .teamHookOutput("{}")
            }
            let assignmentContext = AgentControl.currentSessionInstructions(
                path: callerPath, agentID: callerAgentID, paneSessionName: paneSessionName,
                provider: runtime, platform: platform)
            let drawingRedraw = WorktreeDrawing.turnStartRequest(forWorktreePath: callerPath, in: platform.state.repos)
            let drawingThemeContext = platform.drawingThemeContext
            let drawingsInUse = WorktreeDrawing.descriptionsInUse(besidesWorktreePath: callerPath,
                                                                 in: platform.state.repos)
            let isCheckDue = checkDue()
            let quietMessages = await claimQuietMessagesForUserPromptSubmit(
                callerPath: callerPath, callerAgentID: callerAgentID, runtime: runtime,
                sessionID: sessionID, paneSessionName: paneSessionName, platform: platform
            )
            return .teamHookOutput((try? TeamHookRenderer.userPromptSubmit(
                assignmentContext: assignmentContext,
                drawingRedraw: drawingRedraw,
                drawingThemeContext: drawingThemeContext,
                drawingsInUse: drawingsInUse,
                checkDue: isCheckDue,
                messages: quietMessages
            )) ?? "{}")
        }

        do {
            // Snapshotted before the instruction render's `await`; the
            // ownership decision below therefore reads presence as it stood
            // at hook entry. A stale snapshot at worst hands delivery to a
            // pane that has just gone away.
            // ATTN-2.19: the presence read is file I/O, so it runs off the
            // main actor like the inbox work below.
            let presence = platform.teamPresence
            let presenceRecords = await OffMainIO.run { (try? presence.listAll()) ?? [] }
            let repos = platform.state.repos
            // The wrapper-launched CLI knows its own canonical identity
            // (GRAFTTY_AGENT_ID / pane presence), so a caller-supplied agent
            // ID wins; the session-based resolver covers older CLIs, and the
            // handler's hash fallback remains behind both.
            let currentAgentID = callerAgentID
                ?? TeamLookup.team(for: callerPath, in: repos).flatMap { team in
                    TeamAgentSessionIdentityResolver.agentID(
                        records: presenceRecords, teamID: TeamLookup.id(of: team), worktree: callerPath,
                        runtime: runtime, sessionID: sessionID, paneSessionName: paneSessionName
                    )
                }
            let policy = platform.hookDeliveryPolicy(presence: presenceRecords)
            var instructions = ""
            if event == .sessionStart,
               let team = TeamLookup.team(for: callerPath, in: platform.state.repos),
               let viewer = team.members.first(where: { $0.worktreePath == callerPath }) {
                instructions = await InstructionSessionText.render(
                    team: team,
                    viewer: viewer,
                    defaultBranch: platform.instructionsDefaultBranch(
                        repoPath: team.repoPath,
                        hint: platform.state.repo(forWorktreePath: callerPath)?.defaultBranchHint
                    ),
                    applicationSupportDirectory: platform.instructionsDirectory
                )
                instructions += "\n\n" + (try await AgentControl.sessionContext(path: callerPath, agentID: currentAgentID,
                    paneSessionName: paneSessionName, provider: runtime, providerSessionID: sessionID, isSessionStart: true,
                    isSubagent: presenceRecords.contains { $0.isSubagent == true && TeamAgentDirectory.identity(for: $0).rawValue == currentAgentID },
                    platform: platform))
            }
            let handler = teamHandler(platform: platform, policy: policy)
            // ATTN-2.19: hook delivery parses the full inbox history and
            // can wait on the inter-process watermark lock; it fires on
            // every PostToolUse of every agent, so on the main actor it
            // wedged the control socket under agent activity.
            let output = try await OffMainIO.run { [instructions] in
                try handler.hook(
                    callerWorktree: callerPath, runtime: runtime, event: event, sessionID: sessionID,
                    paneSessionName: paneSessionName, repos: repos, instructions: instructions, agentID: currentAgentID
                )
            }
            return .teamHookOutput(output)
        } catch let error as TeamInboxRequestError {
            // The CLI decides whether an unrendered SessionStart still gets
            // skill guidance (AGENT-6.49): only inside a Graftty terminal.
            return .error(error.description)
        } catch {
            return .error("failed to render team hook context: \(error)")
        }
    }

    /// Claims any deliverable `.quiet` rows queued for `callerPath` so they
    /// ride along on the next `UserPromptSubmit` turn without waking an idle
    /// agent. Preserves all `TEAM-11.7`/`11.12`/`11.13`/`11.14` watermark
    /// invariants by acknowledging only the claimed quiet IDs so any earlier
    /// unconsumed `.wake` rows stay in `pendingBeforeWatermarkIDs`.
    private static func claimQuietMessagesForUserPromptSubmit(
        callerPath: String,
        callerAgentID: String?,
        runtime: TeamHookRuntime,
        sessionID: String?,
        paneSessionName: String?,
        platform: any ControlPlatform
    ) async -> [TeamInboxMessage] {
        guard let repo = platform.state.repo(forWorktreePath: callerPath) else { return [] }
        let teamID = TeamLookup.id(forRepoPath: repo.path)
        let inbox = platform.teamInbox
        // Fast path: reuse the inbox parse cache (TEAM-11.11) and skip
        // presence scans and watermark locks when no quiet rows are pending.
        let hasQuiet = await OffMainIO.run {
            ((try? inbox.worktreePendingMessages(
                teamID: teamID,
                recipientWorktree: callerPath
            )) ?? []).contains(where: \.isQuiet)
        }
        guard hasQuiet else { return [] }

        let presence = platform.teamPresence
        let readPresence = presenceRecordsReader
        let presenceRecords = await OffMainIO.run { (try? readPresence(presence)) ?? [] }
        let policy = platform.hookDeliveryPolicy(presence: presenceRecords)
        if let ownerCheck = policy.automaticDeliveryOwner,
           !ownerCheck(teamID, callerPath, runtime, paneSessionName) {
            return []
        }
        let memberName = WorktreeNameSanitizer.sanitize(
            platform.state.worktree(forPath: callerPath)?.branch ?? ""
        )
        let effectiveSessionID = sessionID ?? "\(runtime.rawValue):\(memberName):\(callerPath)"
        let currentAgentID = callerAgentID
            ?? TeamAgentSessionIdentityResolver.agentID(
                records: presenceRecords,
                teamID: teamID,
                worktree: callerPath,
                runtime: runtime,
                sessionID: sessionID,
                paneSessionName: paneSessionName
            )
            ?? TeamAgentIdentity(runtime: runtime, nativeSessionID: effectiveSessionID).rawValue
        let agentReachability = policy.agentReachability

        return await OffMainIO.run {
            let directory = TeamAgentDirectory(
                records: presenceRecords.filter { $0.teamID == teamID },
                isReachable: agentReachability
            )
            let defaultAgent = try? directory.resolve(worktreePath: callerPath, explicitAgentID: nil)
            let acceptsUntargeted = defaultAgent == nil
                || (defaultAgent?.runtime == runtime && defaultAgent?.id.rawValue == currentAgentID)
            return (try? inbox.claimPendingMessages(teamID: teamID, worktree: callerPath) { pending in
                TeamInbox.runtimeDeliverableMessages(
                    pending.filter(\.isQuiet),
                    runtime: runtime.rawValue,
                    agentID: currentAgentID,
                    acceptsUntargeted: acceptsUntargeted
                )
            }) ?? []
        }
    }

    // MARK: - Cross-worktree reads & Attention control

    private static let remoteUnavailableMessage = "Remote host operations are unavailable on this host."

    private static func listWorktrees(
        project: String?,
        remote: String?,
        localOnly: Bool,
        includeGit: Bool,
        platform: any ControlPlatform
    ) async -> ResponseMessage {
        if localOnly, (remote != nil || project?.hasPrefix(WorktreeReference.remotePrefix) == true) {
            return .error("--local-only cannot be combined with a remote target.")
        }
        if let remote {
            guard let remotePlatform = platform.remoteWorktreeReadPlatform else {
                return .error(remoteUnavailableMessage)
            }
            switch await remotePlatform.remoteWorktreeList(
                matchingLocalRepos: [],
                projectSelector: project,
                remote: remote,
                includeGit: includeGit
            ) {
            case .success(let result): return .worktreeList(result)
            case .failure(let error): return .error(error.description)
            }
        }
        let localIdentity = platform.localHostIdentity
        let localHost = WorktreeListHostStatus(id: localIdentity.id, label: localIdentity.label, isLocal: true, status: .connected)
        let matchedRepos: [RepoEntry]
        switch WorktreeSummaryBuilder.resolveLocalRepos(project: project, in: platform.state.repos) {
        case .success(let repos):
            matchedRepos = repos
        case .failure(let error):
            // When querying across paired hosts, a project selector may match only a remote host.
            if !localOnly, let remotePlatform = platform.remoteWorktreeReadPlatform {
                switch await remotePlatform.remoteWorktreeList(
                    matchingLocalRepos: [],
                    projectSelector: project,
                    remote: nil,
                    includeGit: includeGit
                ) {
                case .success(let remoteResult) where !remoteResult.worktrees.isEmpty:
                    return .worktreeList(WorktreeListResult(hosts: [localHost] + remoteResult.hosts, worktrees: remoteResult.worktrees))
                case .failure(let remoteError):
                    return .error(remoteError.description)
                default:
                    break
                }
            }
            return .error(error.description)
        }

        let presence = platform.teamPresence
        let readPresence = presenceRecordsReader
        let presenceRecords = await OffMainIO.run { (try? readPresence(presence)) ?? [] }
        let policy = platform.hookDeliveryPolicy(presence: presenceRecords)

        // Compute bounded `--git` summaries off the main actor in parallel when requested.
        var gitByPath: [String: WorktreeGitStatus] = [:]
        if includeGit {
            let repoHints: [(repoPath: String, hint: String?, worktreePaths: [String])] = matchedRepos.map { repo in
                let defaultBranch = platform.instructionsDefaultBranch(repoPath: repo.path, hint: repo.defaultBranchHint)
                let paths = repo.worktrees.filter { $0.state.hasOnDiskWorktree }.map(\.path)
                return (repo.path, defaultBranch, paths)
            }
            let defaultRefByRepo: [String: String] = await withTaskGroup(of: (String, String?).self) { group in
                for item in repoHints where !item.worktreePaths.isEmpty {
                    group.addTask {
                        let ref = await GitOriginDefaultBranch.resolveQualifiedRef(
                            repoPath: item.repoPath,
                            defaultBranchHint: item.hint
                        )?.fullRef
                        return (item.repoPath, ref)
                    }
                }
                var resolved: [String: String] = [:]
                for await (repoPath, ref) in group {
                    if let ref { resolved[repoPath] = ref }
                }
                return resolved
            }
            let targets: [(path: String, defaultRef: String?)] = repoHints.flatMap { item in
                let ref = defaultRefByRepo[item.repoPath]
                return item.worktreePaths.map { ($0, ref) }
            }
            gitByPath = await withTaskGroup(of: (String, WorktreeGitStatus?).self) { group in
                for target in targets {
                    group.addTask {
                        (target.path, await WorktreeGitStatus.capture(at: target.path, defaultRef: target.defaultRef))
                    }
                }
                var collected: [String: WorktreeGitStatus] = [:]
                for await (path, status) in group {
                    if let status { collected[path] = status }
                }
                return collected
            }
        }

        var items: [WorktreeListItem] = []
        for repo in matchedRepos {
            for worktree in SidebarHostNavigation.displayedWorktrees(in: repo) {
                items.append(WorktreeSummaryBuilder.listItem(
                    for: worktree,
                    in: repo,
                    hostID: localIdentity.id,
                    hostLabel: localIdentity.label,
                    isLocal: true,
                    prInfo: platform.prInfo(forWorktreePath: worktree.path),
                    presenceRecords: presenceRecords,
                    isReachable: policy.agentReachability,
                    gitStatus: gitByPath[worktree.path]
                ))
            }
        }

        var hosts = [localHost]
        if !localOnly, let remotePlatform = platform.remoteWorktreeReadPlatform {
            switch await remotePlatform.remoteWorktreeList(
                matchingLocalRepos: matchedRepos,
                projectSelector: project,
                remote: nil,
                includeGit: includeGit
            ) {
            case .success(let remoteResult):
                hosts += remoteResult.hosts
                items += remoteResult.worktrees
            case .failure(let error):
                return .error(error.description)
            }
        }
        return .worktreeList(WorktreeListResult(hosts: hosts, worktrees: items))
    }

    private static func showWorktreeContext(
        target: String,
        remote: String?,
        platform: any ControlPlatform
    ) async -> ResponseMessage {
        if remote != nil || target.hasPrefix(WorktreeReference.remotePrefix) {
            guard let remotePlatform = platform.remoteWorktreeReadPlatform else {
                return .error(remoteUnavailableMessage)
            }
            return await remotePlatform.showRemoteWorktreeContext(target: target, remote: remote)
        }
        switch WorktreeSummaryBuilder.resolveLocalWorktree(target: target, in: platform.state.repos) {
        case .found(let repo, let worktree):
            let localIdentity = platform.localHostIdentity
            return .worktreeContext(WorktreeSummaryBuilder.contextResult(
                for: worktree,
                in: repo,
                hostID: localIdentity.id,
                hostLabel: localIdentity.label,
                isLocal: true
            ))
        case .notFound(let message):
            return .error(message)
        case .ambiguous(let message, _):
            return .error(message)
        }
    }

    private static func listAttention(
        worktree targetWorktree: String?,
        project: String?,
        remote: String?,
        localOnly: Bool,
        platform: any ControlPlatform
    ) async -> ResponseMessage {
        let targetsRemote = remote != nil
            || (targetWorktree?.hasPrefix(WorktreeReference.remotePrefix) == true)
            || (project?.hasPrefix(WorktreeReference.remotePrefix) == true)
        if targetsRemote {
            if localOnly {
                return .error("--local-only cannot be combined with a remote target.")
            }
            guard let remotePlatform = platform.remoteWorktreeReadPlatform else {
                return .error(remoteUnavailableMessage)
            }
            switch await remotePlatform.remoteAttentionItems(
                worktree: targetWorktree,
                matchingLocalRepos: [],
                projectSelector: project,
                remote: remote
            ) {
            case .success(let items): return .attentionList(sortAttentionItems(items))
            case .failure(let error): return .error(error.description)
            }
        }

        let localIdentity = platform.localHostIdentity
        var items: [AttentionListItem] = []
        if let targetWorktree {
            switch WorktreeSummaryBuilder.resolveLocalWorktree(target: targetWorktree, in: platform.state.repos) {
            case .found(let repo, let worktree):
                let summary = WorktreeSummaryBuilder.attentionSummary(for: worktree)
                items += WorktreeSummaryBuilder.attentionItems(
                    from: summary,
                    worktreePath: worktree.path,
                    worktreeName: worktree.customName ?? WorktreeNameSanitizer.sanitize(worktree.branch),
                    projectName: repo.displayName,
                    hostID: localIdentity.id,
                    hostLabel: localIdentity.label,
                    isLocal: true
                )
            case .notFound(let message):
                return .error(message)
            case .ambiguous(let message, _):
                return .error(message)
            }
            return .attentionList(sortAttentionItems(items))
        }

        let matchedRepos: [RepoEntry]
        switch WorktreeSummaryBuilder.resolveLocalRepos(project: project, in: platform.state.repos) {
        case .success(let repos):
            matchedRepos = repos
        case .failure(let error):
            // A project selector may match only a paired remote host.
            if !localOnly, let remotePlatform = platform.remoteWorktreeReadPlatform {
                switch await remotePlatform.remoteWorktreeList(
                    matchingLocalRepos: [],
                    projectSelector: project,
                    remote: nil,
                    includeGit: false
                ) {
                case .success(let remoteResult) where !remoteResult.worktrees.isEmpty:
                    switch await remotePlatform.remoteAttentionItems(
                        worktree: nil,
                        matchingLocalRepos: [],
                        projectSelector: project,
                        remote: nil
                    ) {
                    case .success(let remoteItems):
                        return .attentionList(sortAttentionItems(remoteItems))
                    case .failure(let remoteError):
                        return .error(remoteError.description)
                    }
                case .failure(let remoteError):
                    return .error(remoteError.description)
                default:
                    break
                }
            }
            return .error(error.description)
        }
        for repo in matchedRepos {
            for worktree in SidebarHostNavigation.displayedWorktrees(in: repo) {
                let summary = WorktreeSummaryBuilder.attentionSummary(for: worktree)
                items += WorktreeSummaryBuilder.attentionItems(
                    from: summary,
                    worktreePath: worktree.path,
                    worktreeName: worktree.customName ?? WorktreeNameSanitizer.sanitize(worktree.branch),
                    projectName: repo.displayName,
                    hostID: localIdentity.id,
                    hostLabel: localIdentity.label,
                    isLocal: true
                )
            }
        }
        if !localOnly, let remotePlatform = platform.remoteWorktreeReadPlatform {
            switch await remotePlatform.remoteAttentionItems(
                worktree: nil,
                matchingLocalRepos: matchedRepos,
                projectSelector: project,
                remote: nil
            ) {
            case .success(let remoteItems):
                items += remoteItems
            case .failure(let error):
                return .error(error.description)
            }
        }
        return .attentionList(sortAttentionItems(items))
    }

    private static func sortAttentionItems(_ items: [AttentionListItem]) -> [AttentionListItem] {
        func priority(_ kind: AttentionListItem.Kind) -> Int {
            switch kind {
            case .ask: 0
            case .notice: 1
            case .userNotify: 2
            }
        }
        return items.sorted { lhs, rhs in
            let lp = priority(lhs.kind), rp = priority(rhs.kind)
            if lp != rp { return lp < rp }
            let lt = lhs.createdAt ?? .distantPast, rt = rhs.createdAt ?? .distantPast
            if lt != rt { return lt > rt }
            return lhs.worktreePath < rhs.worktreePath
        }
    }

    private static func answerAttention(
        target: String,
        remote: String?,
        paneID: String?,
        occurrence: String,
        text: String,
        option: String?,
        callerWorktree: String?,
        callerAgentID: String?,
        platform: any ControlPlatform
    ) async -> ResponseMessage {
        let trimmedOccurrence = occurrence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedOccurrence.isEmpty else {
            return .error("An occurrence ID is required. Run `graftty attention list` first.")
        }
        let sender = AttentionAnswerDelivery.cliSender(callerWorktree: callerWorktree, callerAgentID: callerAgentID)
        if remote != nil || target.hasPrefix(WorktreeReference.remotePrefix) {
            guard let remotePlatform = platform.remoteWorktreeReadPlatform else {
                return .error(remoteUnavailableMessage)
            }
            return await remotePlatform.answerRemoteAttention(
                target: target, remote: remote, paneID: paneID, occurrence: trimmedOccurrence,
                text: text, option: option, sender: sender
            )
        }
        let worktree: WorktreeEntry
        switch WorktreeSummaryBuilder.resolveLocalWorktree(target: target, in: platform.state.repos) {
        case .found(_, let resolved): worktree = resolved
        case .notFound(let message): return .error(message)
        case .ambiguous(let message, _): return .error(message)
        }
        guard let stop = worktree.unseenAgentStop, stop.question != nil,
              AttentionOccurrenceToken.id(for: stop.occurrence) == trimmedOccurrence else {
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
                  let session = worktree.paneSessions.first(where: { $0.key.id.uuidString == askerSlotID })?.value {
            resolvedPaneID = ZmxLauncher.sessionName(for: session)
        } else {
            return .error("This agent isn't in a Graftty pane. Answer in its terminal.")
        }
        switch await AttentionAnswerDelivery.deliver(
            worktreeID: worktree.path,
            paneID: resolvedPaneID,
            occurrence: stop.occurrence,
            text: effectiveText,
            sender: sender,
            platform: platform
        ) {
        case .ok: return .ok
        case .error(_, let message, _, _): return .error(message)
        default: return .error("Could not deliver answer to the asking agent.")
        }
    }

    private static func dismissAttention(
        target: String,
        remote: String?,
        paneID: String?,
        occurrence: String?,
        allNotices: Bool,
        platform: any ControlPlatform
    ) async -> ResponseMessage {
        let trimmedOccurrence = occurrence?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (trimmedOccurrence != nil && !(trimmedOccurrence?.isEmpty ?? true)) != allNotices else {
            return .error("Specify either --occurrence <id> or --all-notices.")
        }
        if remote != nil || target.hasPrefix(WorktreeReference.remotePrefix) {
            guard let remotePlatform = platform.remoteWorktreeReadPlatform else {
                return .error(remoteUnavailableMessage)
            }
            return await remotePlatform.dismissRemoteAttention(
                target: target, remote: remote, paneID: paneID,
                occurrence: trimmedOccurrence, allNotices: allNotices
            )
        }
        let worktree: WorktreeEntry
        switch WorktreeSummaryBuilder.resolveLocalWorktree(target: target, in: platform.state.repos) {
        case .found(_, let resolved): worktree = resolved
        case .notFound(let message): return .error(message)
        case .ambiguous(let message, _): return .error(message)
        }
        if allNotices {
            let notices = worktree.unreadAgentNotices
            guard !notices.isEmpty else { return .ok }
            var changed = false
            for notice in notices {
                if SidebarHostNavigation.acknowledge(in: &platform.state, worktreeID: worktree.path, paneID: nil, occurrence: notice.occurrence) {
                    changed = true
                }
            }
            if changed {
                do { try platform.stateDidChange() } catch { return .error(String(describing: error)) }
            }
            return .ok
        }
        guard let token = trimmedOccurrence else {
            return .error("Specify either --occurrence <id> or --all-notices.")
        }
        func paneMatches(_ stop: SidebarAgentStop) -> Bool {
            guard let paneID else { return true }
            guard let slotID = stop.paneSlotID,
                  let session = worktree.paneSessions.first(where: { $0.key.id.uuidString == slotID })?.value else {
                return false
            }
            return ZmxLauncher.sessionName(for: session) == paneID
        }
        // Asks, notices, and worktree-level userNotify are acknowledged with
        // `paneID: nil` (`SidebarHostNavigation.acknowledge`); non-nil `paneID`
        // is passed only for pane-scoped `paneAttention`.
        var matchedOccurrence: SidebarAttentionOccurrence?
        var ackPaneID: String?
        if let stop = worktree.unseenAgentStop,
           AttentionOccurrenceToken.id(for: stop.occurrence) == token,
           paneMatches(stop) {
            matchedOccurrence = stop.occurrence
            ackPaneID = nil
        } else if let notice = worktree.unreadAgentNotices.first(where: {
            AttentionOccurrenceToken.id(for: $0.occurrence) == token && paneMatches($0)
        }) {
            matchedOccurrence = notice.occurrence
            ackPaneID = nil
        } else if paneID == nil, let att = worktree.attention {
            let occ = SidebarAttentionOccurrence(timestamp: att.timestamp, text: att.text, source: att.source)
            if AttentionOccurrenceToken.id(for: occ) == token {
                matchedOccurrence = occ
                ackPaneID = nil
            }
        } else if let paneID, let slot = worktree.paneSlot(forSessionName: paneID),
                  let att = worktree.paneAttention[slot] {
            let occ = SidebarAttentionOccurrence(timestamp: att.timestamp, text: att.text, source: att.source)
            if AttentionOccurrenceToken.id(for: occ) == token {
                matchedOccurrence = occ
                ackPaneID = paneID
            }
        }
        guard let matchedOccurrence,
              SidebarHostNavigation.acknowledge(in: &platform.state, worktreeID: worktree.path, paneID: ackPaneID, occurrence: matchedOccurrence) else {
            return .error("This request has changed or already cleared.")
        }
        do { try platform.stateDidChange() } catch { return .error(String(describing: error)) }
        return .ok
    }
}
