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
        case .teamHook(let request):
            platform.providerActivity(path: request.callerWorktree, paneSessionName: request.paneSessionName,
                                      sessionID: request.sessionID, activity: request.providerSleepActivity ?? .unknown,
                                      runtime: request.runtime)
            return await teamHook(callerPath: request.callerWorktree, callerAgentID: request.callerAgentID,
                                  runtime: request.runtime, event: request.event, sessionID: request.sessionID,
                                  paneSessionName: request.paneSessionName, attentionReason: request.attentionReason,
                                  stopHookActive: request.stopHookActive, turnID: request.turnID, fallbackReport: request.fallbackReport,
                                  subagentsRunning: request.subagentsRunning, contextRequired: request.contextRequired == true, platform: platform)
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
            let removal = platform.worktreeRemoval
            return CLIWorktreeRemovalRequestHandler.begin(
                worktreePath: worktreePath, force: force, pinned: pinned,
                state: { removal.state },
                worktreeRemovals: removal.worktreeRemovals,
                wakeWorktree: { removal.wakeWorktree($0) },
                deleteWorktree: { await removal.removeWorktree($0, force: $1) }
            )
        case .worktreeRemoveStatus(let operationID):
            guard let status = platform.worktreeRemoval.worktreeRemovals.status(operationID: operationID) else {
                return .error("unknown or expired worktree removal operation")
            }
            return .worktreeRemove(status)
        case .addProject, .listPanes, .addPane, .closePane, .showPane, .sendPane,
             .previewFiles, .previewImage, .offerResource, .setWorktreePinned,
             .remoteWorktree, .renameWorktree, .renameRemoteMac, .reconnectRemoteMac, .reconnectRemoteClient,
             .mcpConnection, .mcpBridge, .hostFile, .remoteSkills, .remotePlacement, .listRemoteHosts,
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
              platform.state.worktree(forPath: callerPath)?.paneSlot(forSessionName: paneSessionName) != nil else { return }
        platform.recordHookLiveness(runtime: runtime, event: event, sessionID: sessionID,
                                    paneSessionName: paneSessionName, attentionReason: attentionReason,
                                    subagentsRunning: subagentsRunning)
    }

    /// Records a stopped turn and posts its request for input, if present.
    public static func recordStoppedTurn(callerPath: String, runtime: TeamHookRuntime, callerAgentID: String?,
                                         sessionID: String?, paneSessionName: String?, recap: AttentionRecap?,
                                         stoppedAt: Date, recapReportedAt: Date? = nil, turnID: String? = nil, platform: any ControlPlatform) {
        if let notification = platform.state.recordStoppedTurn(
            callerPath: callerPath, runtime: runtime, callerAgentID: callerAgentID, sessionID: sessionID,
            paneSessionName: paneSessionName, recap: recap, stoppedAt: stoppedAt, recapReportedAt: recapReportedAt, turnID: turnID,
            paneTitle: { platform.paneTitle(for: $0, in: $1) }
        ) {
            platform.postAgentNotification(notification, worktreePath: callerPath)
        }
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
        case .needsAttention(let reason):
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
                paneSessionName: event.paneSessionName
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
        do {
            let send = try await OffMainIO.run {
                try TeamReplyResolver(inbox: inbox).resolve(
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

    private static func teamHook(callerPath: String, callerAgentID: String?, runtime: TeamHookRuntime,
                                 event: TeamHookEvent, sessionID: String?, paneSessionName: String?,
                                 attentionReason: AgentHookAttentionReason?, stopHookActive: Bool, turnID: String?,
                                 fallbackReport: AttentionFileRecapEvent?, subagentsRunning: Bool, contextRequired: Bool,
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
        recordHookLiveness(callerPath: callerPath, runtime: runtime, event: event, sessionID: sessionID ?? callerAgentID,
                           paneSessionName: paneSessionName, attentionReason: attentionReason,
                           subagentsRunning: subagentsRunning, platform: platform)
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
            if let notification = platform.state.recordAgentAttention(
                callerPath: callerPath, callerAgentID: callerAgentID, runtime: runtime, reason: reason,
                sessionID: sessionID, paneSessionName: paneSessionName
            ) {
                platform.postAgentNotification(notification, worktreePath: callerPath)
            }
        case .clear:
            if event == .sessionStart || event == .userPromptSubmit {
                platform.attentionRecaps.beginTurn(worktree: callerPath, agentID: callerAgentID)
            }
            // The hook carries no prompt text, so it cannot tell the user's prompt from a teammate's
            // delivered message: the staged progress event dismisses notices instead (CONTEXT-103).
            platform.state.clearAgentAttention(callerPath: callerPath, callerAgentID: callerAgentID,
                                                  runtime: runtime, sessionID: sessionID)
        case .none:
            break
        }
        if let index = platform.state.indices(forWorktreePath: callerPath), let session = paneSessionName,
           let slot = platform.state.repos[index.repo].worktrees[index.worktree].paneSlot(forSessionName: session),
           let ai = platform.state.repos[index.repo].worktrees[index.worktree].agents.firstIndex(where: {
               $0.paneSlotID == slot && $0.nativeAgentID == callerAgentID && callerAgentID != nil
           }) {
            let targetWaiting: Bool?
            switch action {
            case .record: targetWaiting = true
            case .clear: targetWaiting = false
            case .none, .recordStoppedTurn: targetWaiting = nil
            }
            if let waiting = targetWaiting {
                var agent = platform.state.repos[index.repo].worktrees[index.worktree].agents[ai]
                if agent.observeWaiting(waiting) {
                    platform.state.repos[index.repo].worktrees[index.worktree].agents[ai] = agent
                }
            }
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
}
