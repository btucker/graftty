import Foundation
import GrafttyProtocol

/// A `notify` auto-clear the caller must schedule. The clear only removes
/// attention still carrying `timestamp`, so a newer ping or an explicit
/// clear that lands first survives the timer.
public struct AttentionAutoClear: Sendable, Equatable {
    public let worktreePath: String
    public let pane: PaneSlotID?
    public let timestamp: Date
    public let delay: TimeInterval
}

/// Attention mutations behind the control socket and the provider file
/// handoff, shared by the Mac app and the headless host.
public extension AppState {
    func publishContextSnapshots(handoff: AttentionFileHandoff = AttentionFileHandoff(), initializing: Bool = false) {
        var published = Set<String>()
        for repo in repos {
            for worktree in repo.worktrees where published.insert(worktree.path).inserted {
                try? handoff.publishContext(worktree.brief, worktree: worktree.path, emoji: worktree.emoji,
                                            iconDescription: worktree.drawing?.description, initializing: initializing)
            }
        }
    }

    func publishContextSnapshot(worktree path: String, handoff: AttentionFileHandoff = AttentionFileHandoff()) throws {
        guard let worktree = worktree(forPath: path) else { return }
        try handoff.publishContext(worktree.brief, worktree: path, emoji: worktree.emoji, iconDescription: worktree.drawing?.description)
    }

    func enqueueContextSnapshot(worktree path: String, handoff: AttentionFileHandoff = AttentionFileHandoff()) {
        guard let worktree = worktree(forPath: path) else { return }
        handoff.enqueueContext(worktree.brief, worktree: path, emoji: worktree.emoji, iconDescription: worktree.drawing?.description)
    }

    /// `graftty notify`. Invalid text and untracked paths are ignored
    /// (ATTN-1.7 defense in depth). A pane session that resolves within the
    /// worktree scopes the attention to that pane (AGENT-4.1/4.2);
    /// otherwise it falls back to the worktree.
    mutating func applyUserNotify(path: String, text: String, clearAfter: TimeInterval?,
                                  paneSessionName: String?, now: Date = Date()) -> AttentionAutoClear? {
        guard Attention.isValidText(text), let index = indices(forWorktreePath: path) else { return nil }
        // STATE-2.8/2.9: the server is the single source of truth for what schedules.
        let delay = Attention.effectiveClearAfter(clearAfter)
        let attention = Attention(text: text, timestamp: now, clearAfter: delay, source: .userNotify)
        if let paneSessionName,
           let slot = repos[index.repo].worktrees[index.worktree].paneSlot(forSessionName: paneSessionName) {
            if let delay {
                // An auto-clearing pane badge belongs to the worktree whose
                // layout holds the pane; a session mapping left without a
                // live leaf writes nothing.
                guard let owner = indices(forPaneSlot: slot) else { return nil }
                repos[owner.repo].worktrees[owner.worktree].setAttention(attention, pane: slot)
                return AttentionAutoClear(worktreePath: repos[owner.repo].worktrees[owner.worktree].path,
                                          pane: slot, timestamp: now, delay: delay)
            }
            repos[index.repo].worktrees[index.worktree].setAttention(attention, pane: slot)
            return nil
        }
        repos[index.repo].worktrees[index.worktree].setAttention(attention, pane: nil)
        return delay.map { AttentionAutoClear(worktreePath: path, pane: nil, timestamp: now, delay: $0) }
    }

    mutating func applyAutoClear(_ clear: AttentionAutoClear) {
        updateWorktree(atPath: clear.worktreePath) { worktree in
            if let pane = clear.pane {
                return worktree.clearPaneAttentionIfTimestamp(clear.timestamp, for: pane)
            }
            return worktree.clearAttentionIfTimestamp(clear.timestamp)
        }
    }

    /// `graftty clear`: a resolvable pane session clears only that pane;
    /// otherwise the worktree-scoped attention clears.
    mutating func applyUserClear(path: String, paneSessionName: String?) {
        updateWorktree(atPath: path) { worktree in
            if let paneSessionName,
               let slot = worktree.paneSlot(forSessionName: paneSessionName) {
                return worktree.dismissShownAttention(pane: slot)
            }
            return worktree.dismissShownAttention(pane: nil)
        }
    }

    /// Like the brief, only a recap newer than the brief may change the
    /// drawing, so a late or dropped report cannot revert it (AGENT-3.34).
    private mutating func adoptDrawing(from recap: AttentionRecap, callerPath: String, reportedAt: Date, ownsContext: Bool) {
        guard recap.icon != nil, let index = indices(forWorktreePath: callerPath) else { return }
        let worktree = repos[index.repo].worktrees[index.worktree]
        if recap.contextUpdate != nil {
            guard reportedAt > (worktree.drawing?.adoptedAt ?? .distantPast) else { return }
        } else {
            guard worktree.isNewerThanBrief(reportedAt) else { return }
        }
        SidebarHostNavigation.adoptReportedDrawing(recap, worktreePath: callerPath,
            projectHue: ProjectHueRegistry.shared.hue(for: repos[index.repo].id), in: &repos)
        if repos[index.repo].worktrees[index.worktree].drawing != worktree.drawing {
            repos[index.repo].worktrees[index.worktree].drawing?.adoptedAt = reportedAt
            guard worktree.awaitingAgentName == true else { return }
            repos[index.repo].worktrees[index.worktree].awaitingAgentName = nil
            // A helper can supply the artwork, but only the context owner can set a label.
            guard ownsContext, worktree.drawing == nil, worktree.customName == nil,
                  let name = recap.contextUpdate?.worktreeName,
                  name.range(of: #"^[a-z0-9]+(-[a-z0-9]+){1,3}\z"#, options: .regularExpression) != nil,
                  WorktreeNameLookup.resolve(name: name, in: repos) == .notFound else { return }
            try? renameWorktree(target: callerPath, name: name, expectedID: worktree.id)
        }
    }

    /// Publishes retained context without marking the agent stopped.
    mutating func recordAgentRecap(_ recap: AttentionRecap, callerPath: String, reportedAt: Date,
                                   callerAgentID: String? = nil, codeChurn: WorktreeBrief.CodeChurn? = nil) {
        guard let index = indices(forWorktreePath: callerPath) else { return }
        // Role, per-agent now, revisions, and per-agent milestones describe the reporting agent, so any agent may record its own.
        var attributedAgentID = callerAgentID
        if let callerAgentID,
           let agentIndex = repos[index.repo].worktrees[index.worktree].agents.firstIndex(where: { $0.id == callerAgentID || $0.nativeAgentID == callerAgentID }) {
            attributedAgentID = repos[index.repo].worktrees[index.worktree].agents[agentIndex].id
            if let role = recap.contextUpdate?.role {
                repos[index.repo].worktrees[index.worktree].agents[agentIndex].recordRole(role, at: reportedAt)
            }
            if let summary = recap.contextUpdate?.now?.summary ?? (recap.contextUpdate == nil ? recap.completed : nil) {
                repos[index.repo].worktrees[index.worktree].agents[agentIndex].recordNow(summary, at: reportedAt)
            }
            if let revisions = recap.contextUpdate?.revisions {
                repos[index.repo].worktrees[index.worktree].agents[agentIndex].recordRevisions(
                    revisions, receiptID: recap.contextUpdate?.receiptID, at: reportedAt)
            }
        }
        let owns = ownsContext(callerAgentID: callerAgentID, path: callerPath)
        defer { recordMilestone(from: recap, at: reportedAt, index: index, agentID: attributedAgentID, creditsDiff: owns) }
        if owns { SidebarHostNavigation.adoptReportedEmoji(recap, worktreePath: callerPath, in: &repos) }
        if mayAdoptDrawing(owns: owns, path: callerPath) { adoptDrawing(from: recap, callerPath: callerPath, reportedAt: reportedAt, ownsContext: owns) }
        guard owns else { return }
        repos[index.repo].worktrees[index.worktree].recordAgentRecap(
            recap.withoutDrawing, at: reportedAt, agentID: attributedAgentID, codeChurn: codeChurn)
    }

    /// Only the agent that owns the context edits the checkout, so only its milestone
    /// carries the line counts the worktree's history recorded for the same entry.
    private mutating func recordMilestone(from recap: AttentionRecap, at reportedAt: Date, index: (repo: Int, worktree: Int),
                                          agentID: String?, creditsDiff: Bool) {
        guard let entry = recap.contextUpdate?.historyEntry ?? recap.historyEntry,
              let agent = repos[index.repo].worktrees[index.worktree].agents.firstIndex(where: { $0.id == agentID }) else { return }
        let receiptID = recap.contextUpdate?.receiptID
        let recorded = creditsDiff ? repos[index.repo].worktrees[index.worktree].brief?.history.last { checkpoint in
            receiptID.map { checkpoint.id == $0 } ?? (checkpoint.title == entry.headline)
        } : nil
        repos[index.repo].worktrees[index.worktree].agents[agent].recordMilestone(
            entry, receiptID: receiptID, at: reportedAt,
            diff: recorded.flatMap { checkpoint in checkpoint.insertions.map {
                .init(insertions: $0, deletions: checkpoint.deletions ?? 0, filesChanged: checkpoint.filesChanged) } })
    }

    /// @spec AGENT-3.52
    /// While a linked worktree has no drawing, the application shall adopt the first valid drawing any agent in that worktree reports, while only the context owner may replace an existing drawing or change the rest of the retained context.
    private func mayAdoptDrawing(owns: Bool, path: String) -> Bool {
        owns || worktree(forPath: path)?.drawing == nil
    }

    private func ownsContext(callerAgentID: String?, path: String) -> Bool {
        guard let worktree = worktree(forPath: path) else { return false }
        guard let callerAgentID, let agent = worktree.agents.first(where: { $0.id == callerAgentID || $0.nativeAgentID == callerAgentID }) else {
            return !worktree.agents.contains { worktree.isPrimaryAgent($0) }
        }
        return worktree.isPrimaryAgent(agent)
    }

    func hasConsumedAgentReport(callerPath: String, runtime: TeamHookRuntime, callerAgentID: String?,
                                sessionID: String?, reportedAt: Date, receiptID: UUID? = nil) -> Bool {
        guard let key = AgentHookAttentionIdentity.key(runtime: runtime, sessionID: sessionID, callerAgentID: callerAgentID),
              let consumed = worktree(forPath: callerPath)?.consumedAgentReports[key] else { return false }
        return consumed.contains(receiptID: receiptID, reportedAt: reportedAt)
    }

    /// Records a provider's stopped turn on the sidebar. Stops older than
    /// the same session's last progress, older than the recorded stop, or
    /// identical to it are dropped. Returns a notification if the turn requests input.
    mutating func recordStoppedTurn(callerPath: String, runtime: TeamHookRuntime, callerAgentID: String?,
                                    sessionID: String?, paneSessionName: String?, recap: AttentionRecap?,
                                    stoppedAt: Date, recapReportedAt: Date? = nil, turnID: String? = nil, paneTitle: (PaneSlotID, WorktreeEntry) -> String?) -> AgentStopNotificationContent? {
        let worktree = worktree(forPath: callerPath)
        let owner = AgentHookAttentionIdentity.key(runtime: runtime, sessionID: sessionID, callerAgentID: callerAgentID)
        let consumed = owner.flatMap { worktree?.consumedAgentReports[$0] }
        let isConsumed = recapReportedAt.map { date in
            consumed?.contains(receiptID: recap?.contextUpdate?.receiptID, reportedAt: date) ?? false
        } ?? false
        // A recovered duplicate is a no-op. A distinct provider turn still
        // completes, but cannot reuse the old recap or its pending question.
        if isConsumed, turnID == nil || consumed?.turnID == turnID { return nil }
        let effectiveRecap = isConsumed ? nil : recap?.withoutDrawing
        let paneSlot = paneSessionName.flatMap { worktree?.paneSlot(forSessionName: $0) }
        let stop = SidebarAgentStop(
            agentName: runtime.displayName,
            stoppedAt: stoppedAt,
            recap: effectiveRecap,
            paneTitle: paneSlot.flatMap { slot in worktree.flatMap { paneTitle(slot, $0) } },
            paneSlotID: paneSlot?.id.uuidString,
            providerSessionKey: AgentHookAttentionIdentity.key(
                runtime: runtime, sessionID: sessionID, callerAgentID: callerAgentID
            )
        )
        if stop.notice == nil, let key = stop.providerSessionKey, let progressedAt = worktree?.agentProgressTimes[key],
           progressedAt > stop.timestamp { return nil }
        if let previous = worktree?.lastAgentStop {
            if stop.notice == nil, previous.timestamp > stop.timestamp { return nil }
            if previous.timestamp == stop.timestamp, previous.providerSessionKey == stop.providerSessionKey { return nil }
        }
        if worktree?.unreadAgentNotices.contains(where: { $0.occurrence == stop.occurrence }) == true { return nil }
        let owns = ownsContext(callerAgentID: callerAgentID, path: callerPath)
        if owns { SidebarHostNavigation.adoptReportedEmoji(effectiveRecap, worktreePath: callerPath, in: &repos) }
        if !isConsumed, let recap, mayAdoptDrawing(owns: owns, path: callerPath) {
            adoptDrawing(from: recap, callerPath: callerPath, reportedAt: recapReportedAt ?? stoppedAt, ownsContext: owns)
        }
        guard let index = indices(forWorktreePath: callerPath) else { return nil }
        if let effectiveRecap {
            recordAgentRecap(effectiveRecap, callerPath: callerPath, reportedAt: recapReportedAt ?? stoppedAt, callerAgentID: callerAgentID)
        }
        repos[index.repo].worktrees[index.worktree].recordAgentStop(stop, recapReportedAt: recapReportedAt, updatesContext: false)
        if let recapReportedAt, let key = stop.providerSessionKey {
            let latestReport = max(consumed?.reportedAt ?? -.infinity, recapReportedAt.timeIntervalSinceReferenceDate)
            var receipt = WorktreeEntry.ConsumedAgentReport(reportedAt: latestReport,
                turnID: recapReportedAt.timeIntervalSinceReferenceDate >= (consumed?.reportedAt ?? -.infinity) ? turnID : consumed?.turnID)
            receipt.receiptIDs = consumed?.receiptIDs
            if let id = recap?.contextUpdate?.receiptID, !(receipt.receiptIDs ?? []).contains(id) {
                receipt.receiptIDs = Array(((receipt.receiptIDs ?? []) + [id]).suffix(128))
            }
            repos[index.repo].worktrees[index.worktree].consumedAgentReports[key] = receipt
            if repos[index.repo].worktrees[index.worktree].consumedAgentReports.count > 20,
               let oldest = repos[index.repo].worktrees[index.worktree].consumedAgentReports.min(by: { $0.value.reportedAt < $1.value.reportedAt })?.key {
                repos[index.repo].worktrees[index.worktree].consumedAgentReports.removeValue(forKey: oldest)
            }
        }
        let recorded = repos[index.repo].worktrees[index.worktree]
        return AgentStopNotification.stoppedTurnContent(
            runtime: runtime, worktreeName: WorktreeNameSanitizer.sanitize(recorded.branch),
            worktreePath: callerPath, sessionID: sessionID ?? callerAgentID ?? "",
            paneSessionName: paneSessionName, stop: stop,
            emoji: recorded.effectiveEmoji(in: repos[index.repo]),
            purposeTitle: recorded.brief?.title
        )
    }

    /// Records blocking agent attention (permission, question, failure)
    /// owned by one provider session. Returns the notification to post, or
    /// nil when the session is unidentified or already has attention.
    mutating func recordAgentAttention(callerPath: String, callerAgentID: String?, runtime: TeamHookRuntime,
                                       reason: AgentHookAttentionReason, sessionID: String?,
                                       paneSessionName: String?, subagentID: String? = nil, toolCall: String? = nil,
                                       promptID: UUID? = nil, action: String? = nil, now: Date = Date()) -> AgentStopNotificationContent? {
        guard let sessionKey = AgentHookAttentionIdentity.key(
            runtime: runtime, sessionID: sessionID, callerAgentID: callerAgentID
        ), let index = indices(forWorktreePath: callerPath) else { return nil }
        let providerSessionKey = subagentID.map {
            AgentHookAttentionIdentity.subagentKey(parent: sessionKey, subagentID: $0, toolCall: toolCall)
        } ?? sessionKey
        let worktree = repos[index.repo].worktrees[index.worktree]
        let worktreeName = WorktreeNameSanitizer.sanitize(worktree.branch)
        let attention = Attention(
            text: AgentStopNotification.attentionText(runtime: runtime, reason: reason, action: action),
            timestamp: now, source: .agentStop, providerSessionKey: providerSessionKey,
            toolCall: subagentID == nil || Attention.isChatCall(toolCall) ? toolCall : nil, promptID: promptID, reason: reason
        )
        let pane: PaneSlotID?
        switch AgentStopAttentionTarget.resolve(worktree: worktree, paneSessionName: paneSessionName) {
        case .pane(let slot): pane = slot
        case .worktree: pane = nil
        }
        if let subagentID, !Attention.isChatCall(toolCall), let pane {
            let reported = AgentHookAttentionIdentity.subagentKey(
                parent: sessionKey, subagentID: subagentID, toolCall: Attention.chatCall(""))
            guard worktree.openPrompts(in: pane, where: { $0.hasPrefix(reported) }).isEmpty else { return nil }
        }
        var updated = worktree
        let isNew = updated.setAgentStopAttentionIfAbsent(attention, pane: pane)
        if isNew || updated.paneAttention != worktree.paneAttention || updated.attention != worktree.attention {
            repos[index.repo].worktrees[index.worktree] = updated
        }
        guard isNew else { return nil }
        var notification = AgentStopNotification.content(
            runtime: runtime, worktreeName: worktreeName, worktreePath: callerPath,
            sessionID: sessionID ?? "\(runtime.rawValue):\(worktreeName):\(callerPath)",
            paneSessionName: paneSessionName, reason: reason, timestamp: now
        )
        notification.prompt = attention
        return notification
    }

    /// Provider progress clears `.agentStop` attention owned by the same session (AGENT-3.4).
    /// A prompt from the user also dismisses that agent's unread notices (CONTEXT-103).
    mutating func clearAgentAttention(callerPath: String, callerAgentID: String?, runtime: TeamHookRuntime,
                                      sessionID: String?, userPrompted: Bool = false, ended: AgentPromptEnd = .all,
                                      progressedAt: Date = Date()) {
        let key = AgentHookAttentionIdentity.key(runtime: runtime, sessionID: sessionID, callerAgentID: callerAgentID)
        clearAgentStopAttention(worktreePath: callerPath, providerSessionKey: key, ended: ended, progressedAt: progressedAt)
        endPrompts(ended, callerAgentID: callerAgentID, runtime: runtime, sessionID: sessionID, at: progressedAt)
        if userPrompted {
            updateWorktree(atPath: callerPath) { $0.dismissNotices(promptedSessionKey: key, at: progressedAt) }
        }
    }

    /// Ends the agent's own prompts wherever its pane is (AGENT-3.70).
    @discardableResult
    mutating func endPrompts(_ end: AgentPromptEnd, callerAgentID: String?, runtime: TeamHookRuntime,
                             sessionID: String?, at date: Date = Date()) -> Bool {
        guard let key = AgentHookAttentionIdentity.key(
            runtime: runtime, sessionID: sessionID, callerAgentID: callerAgentID) else { return false }
        return updateEveryWorktree { $0.endPrompts(end, ownedBy: key, at: date) }
    }

    var openPromptSessionKeys: Set<String> {
        Set(repos.flatMap(\.worktrees).flatMap(\.openPromptSessionKeys))
    }

    @discardableResult
    mutating func endPrompts(observed: [String: AgentPromptObservation]) -> Bool {
        var changed = false
        for (key, observation) in observed {
            changed = updateEveryWorktree { $0.endPrompts(observed: observation, ownedBy: key) } || changed
        }
        return changed
    }

    /// Ends the prompts that cannot outlive this Stop.
    @discardableResult
    mutating func endStoppedTurnPrompts(callerAgentID: String?, runtime: TeamHookRuntime, sessionID: String?,
                                        paneSessionName: String?, subagentsRunning: Bool, agentsInFlight: Bool?,
                                        at date: Date = Date()) -> Bool {
        let ownEnded = AgentHookAttentionTransition.stopEndsOwnPrompts(runtime: runtime, subagentsRunning: subagentsRunning)
            && endPrompts(.all, callerAgentID: callerAgentID, runtime: runtime, sessionID: sessionID, at: date)
        if ownEnded {
            observePromptWaiting(callerAgentID: callerAgentID, runtime: runtime, sessionID: sessionID, paneSessionName: paneSessionName)
        }
        let subagentsEnded = !subagentsRunning && agentsInFlight == false
            && clearSubagentAttention(callerAgentID: callerAgentID, runtime: runtime, sessionID: sessionID, progressedAt: date)
        return ownEnded || subagentsEnded
    }

    /// Matches the pane's managed agent to its own prompt, which a sibling tool call leaves open.
    mutating func observePromptWaiting(callerAgentID: String?, runtime: TeamHookRuntime, sessionID: String?,
                                       paneSessionName: String?) {
        guard let paneSessionName,
              let key = AgentHookAttentionIdentity.key(runtime: runtime, sessionID: sessionID, callerAgentID: callerAgentID),
              let path = OpenResourceRouting.worktree(path: "", paneSessionName: paneSessionName, state: self)?.path else { return }
        updateWorktree(atPath: path) { worktree in
            guard let slot = worktree.paneSlot(forSessionName: paneSessionName),
                  let index = worktree.agents.firstIndex(where: {
                      $0.paneSlotID == slot && ((callerAgentID != nil && $0.nativeAgentID == callerAgentID)
                          || (sessionID != nil && $0.providerSessionID == sessionID))
                  }) else { return false }
            var agent = worktree.agents[index]
            guard agent.observeWaiting(worktree.hasOpenPrompt(in: slot, ownedBy: key)) else { return false }
            worktree.agents[index] = agent
            return true
        }
    }

    /// Whether the agent's own prompt is still open once `event` is applied. Its
    /// pane must not turn busy then, because a busy pane hides its open request.
    func staysWaiting(after event: TeamHookEvent, toolCall: String?, subagentsRunning: Bool, callerAgentID: String?,
                      runtime: TeamHookRuntime, sessionID: String?, paneSessionName: String, at date: Date = Date()) -> Bool {
        guard let key = AgentHookAttentionIdentity.key(runtime: runtime, sessionID: sessionID, callerAgentID: callerAgentID),
              var worktree = OpenResourceRouting.worktree(path: "", paneSessionName: paneSessionName, state: self),
              let slot = worktree.paneSlot(forSessionName: paneSessionName),
              worktree.hasOpenPrompt(in: slot, ownedBy: key) else { return false }
        if event == .stop,
           !AgentHookAttentionTransition.stopEndsOwnPrompts(runtime: runtime, subagentsRunning: subagentsRunning) { return true }
        worktree.endPrompts(AgentHookAttentionTransition.endedPrompts(event: event, toolCall: toolCall), ownedBy: key, at: date)
        // A busy pane still shows a request in Chat, which only the helper can end.
        return worktree.openPrompts(in: slot, ownedBy: key).contains(where: \.waitsOutsideChat)
    }

    /// Applies a hook that only raises or ends prompts.
    @discardableResult
    mutating func applyPromptHook(_ request: TeamHookRequest, at date: Date = Date())
        -> (AgentStopNotificationContent, String)? {
        guard request.subagentID == nil else { return applySubagentHook(request, at: date) }
        var notification: (AgentStopNotificationContent, String)?
        if let reason = request.attentionReason {
            notification = recordOwnPrompt(request, reason: reason, at: date)
        } else if request.endsPrompts == true {
            endPrompts(.all, callerAgentID: request.callerAgentID, runtime: request.runtime, sessionID: request.sessionID, at: date)
        }
        observePromptWaiting(callerAgentID: request.callerAgentID, runtime: request.runtime,
                             sessionID: request.sessionID, paneSessionName: request.paneSessionName)
        return notification
    }

    /// The pane keeps the prompt when the agent works in another directory (AGENT-3.70).
    internal mutating func recordOwnPrompt(_ request: TeamHookRequest, reason: AgentHookAttentionReason, at date: Date = Date())
        -> (AgentStopNotificationContent, String)? {
        let path = OpenResourceRouting.worktree(path: request.callerWorktree,
            paneSessionName: request.paneSessionName, state: self)?.path ?? request.callerWorktree
        return recordAgentAttention(callerPath: path, callerAgentID: request.callerAgentID, runtime: request.runtime,
            reason: reason, sessionID: request.sessionID, paneSessionName: request.paneSessionName,
            toolCall: request.toolCall, promptID: request.promptID, action: request.attentionAction, now: date)
            .map { ($0, path) }
    }

    /// Directory changes do not transfer the pane. Route both the overlay and
    /// the notification to its live owner, even when the project path differs.
    private mutating func applySubagentHook(_ request: TeamHookRequest, at date: Date)
        -> (AgentStopNotificationContent, String)? {
        guard request.runtime == .claude, let child = request.subagentID, !child.isEmpty else { return nil }
        guard let reason = request.subagentAttentionReason else {
            guard request.clearsSubagentAttention else { return nil }
            clearSubagentAttention(callerAgentID: request.callerAgentID, runtime: request.runtime,
                sessionID: request.sessionID, subagentID: child, toolCall: request.subagentToolCall, progressedAt: date)
            return nil
        }
        let path = OpenResourceRouting.worktree(path: request.callerWorktree,
            paneSessionName: request.paneSessionName, state: self)?.path ?? request.callerWorktree
        guard let notification = recordAgentAttention(callerPath: path, callerAgentID: request.callerAgentID,
            runtime: request.runtime, reason: reason, sessionID: request.sessionID, paneSessionName: request.paneSessionName,
            subagentID: child, toolCall: request.subagentToolCall, action: request.attentionAction, now: date) else { return nil }
        return (notification, path)
    }

    /// Clears the prompt for one subagent's tool call, all of its prompts when
    /// `toolCall` is nil, or every subagent prompt of the session when
    /// `subagentID` is nil (AGENT-3.61).
    @discardableResult
    mutating func clearSubagentAttention(callerAgentID: String?, runtime: TeamHookRuntime,
                                         sessionID: String?, subagentID: String? = nil, toolCall: String? = nil,
                                         progressedAt: Date = Date()) -> Bool {
        let key = AgentHookAttentionIdentity.key(runtime: runtime, sessionID: sessionID, callerAgentID: callerAgentID)
        return updateEveryWorktree {
            $0.clearSubagentAttention(parentSessionKey: key, subagentID: subagentID, toolCall: toolCall, progressedAt: progressedAt)
        }
    }

    /// Drops a subagent prompt left in the pane by a session that this one replaced (AGENT-3.61).
    mutating func clearSupersededSubagentAttention(callerAgentID: String?, runtime: TeamHookRuntime,
                                                   sessionID: String?, paneSessionName: String?,
                                                   progressedAt: Date = Date()) {
        guard let paneSessionName, let key = AgentHookAttentionIdentity.key(
            runtime: runtime, sessionID: sessionID, callerAgentID: callerAgentID) else { return }
        updateEveryWorktree { worktree in
            guard let slot = worktree.paneSlot(forSessionName: paneSessionName) else { return false }
            return worktree.clearSupersededSubagentAttention(pane: slot, currentSessionKey: key, progressedAt: progressedAt)
        }
    }

    /// The parent's hooks report the directory Claude works in, which `cd` and
    /// EnterWorktree change. Its subagents' prompts stay in the worktree where
    /// the session started, so only the session or pane finds them.
    @discardableResult
    mutating func updateEveryWorktree(_ body: (inout WorktreeEntry) -> Bool) -> Bool {
        var changed = false
        for repo in repos.indices {
            for index in repos[repo].worktrees.indices {
                var worktree = repos[repo].worktrees[index]
                guard body(&worktree) else { continue }
                repos[repo].worktrees[index] = worktree
                changed = true
            }
        }
        return changed
    }

    private func indices(forPaneSlot slot: PaneSlotID) -> (repo: Int, worktree: Int)? {
        for (ri, repo) in repos.enumerated() {
            if let wi = repo.worktrees.firstIndex(where: { $0.splitTree.containsLeaf(slot) }) { return (ri, wi) }
        }
        return nil
    }
}

private extension AttentionRecap {
    /// @spec AGENT-3.35
    /// When the application records a recap that carried a worktree icon, it shall store and broadcast that recap without the icon SVG.
    var withoutDrawing: AttentionRecap {
        var stripped = contextUpdate.map(AttentionRecap.init(update:)) ?? self
        stripped.icon = nil
        stripped.iconDescription = nil
        stripped.contextUpdate?.icon = nil
        stripped.contextUpdate?.iconDescription = nil
        stripped.contextUpdate?.worktreeName = nil
        return stripped
    }
}
