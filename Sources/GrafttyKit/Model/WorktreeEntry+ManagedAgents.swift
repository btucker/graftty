import Foundation
import GrafttyProtocol

public extension WorktreeEntry {
    /// Reservations for another worktree do not elect or replace this worktree's primary.
    var hasCurrentAgent: Bool {
        agents.contains { $0.status != .closed && ($0.launchTargetWorktree == nil || $0.launchTargetWorktree == path) }
    }

    func isPrimaryAgent(_ agent: ManagedAgent) -> Bool {
        if isRecordedPrimaryAgent(agent) { return true }
        return successorToEndedPrimary?.id == agent.id
    }

    func leadStatus(for agent: ManagedAgent) -> (isLead: Bool, action: AgentConversationAction?) {
        if isLeadAgent(agent) { return (true, nil) }
        guard agent.launchTargetWorktree == nil || agent.launchTargetWorktree == path,
              [.starting, .running, .waiting].contains(agent.status), agent.completion == nil,
              agent.processObservation != .exited, agent.processObservation != .disconnected else { return (false, nil) }
        return (false, .makeLead(assignmentID: agent.assignmentID))
    }

    mutating func makeLead(agentID: String, assignmentID: UUID) throws {
        guard let target = agents.first(where: { $0.id == agentID }),
              leadStatus(for: target).action == .makeLead(assignmentID: assignmentID) else {
            throw ManagedAgent.LifecycleError.staleAssignment
        }
        // Resolve legacy roles against the original ordering and publish the array once.
        var updated = agents
        for index in updated.indices {
            let agent = updated[index]
            guard agent.launchTargetWorktree == nil || agent.launchTargetWorktree == path else { continue }
            if isRecordedPrimaryAgent(agent) { updated[index].wasPrimary = true }
            updated[index].isPrimary = agent.id == agentID
        }
        agents = updated
    }

    func exitRecovery(for agent: ManagedAgent) -> AgentSessionInfo.ExitRecovery? {
        guard let recovery = agent.exitRecovery else { return nil }
        if recovery == .retryTask, let target = agent.launchTargetWorktree, target != path { return .closeOnly }
        return hasReplacement(for: agent) ? .closeOnly : recovery
    }

    /// Only offer a stop when the host can relaunch this exact conversation.
    func sidebarAction(for agent: ManagedAgent) -> AgentConversationAction? {
        guard let conversation = agent.providerSessionID, WorktreeAgentLaunchCommand.validConversationID(conversation),
              conversationDestinations?[agent.provider.rawValue + ":" + conversation.lowercased()] == nil else { return nil }
        if let completion = agent.completion {
            guard exitRecovery(for: agent) == .resumeConversation || agent.isClosedInterruption else { return nil }
            return .recover(completionID: completion.id, operation: .restart)
        }
        guard state == .running, agent.status == .running || agent.status == .waiting,
              agent.processObservation != .disconnected, agent.processObservation != .exited,
              let slot = agent.paneSlotID, let session = agent.paneSessionID,
              paneSessions[slot] == session, splitTree.containsLeaf(slot) else { return nil }
        // A provider can switch conversations without changing the managed assignment.
        let identity = TeamAgentIdentity(runtime: agent.provider, nativeSessionID: conversation)
        return .terminate(assignmentID: agent.assignmentID, conversation: identity.rawValue)
    }

    /// History capture and teardown both suspend. A replacement must never inherit the old request.
    func validateTermination(_ target: ManagedAgent, afterKill: Bool = false) throws {
        guard let current = agents.first(where: { $0.id == target.id }),
              current.paneSlotID == target.paneSlotID, current.paneSessionID == target.paneSessionID,
              current.providerSessionID == target.providerSessionID,
              current.assignmentID == target.assignmentID, let slot = target.paneSlotID, paneSessions[slot] == target.paneSessionID,
              afterKill || (current.completion == nil && sidebarAction(for: current) != nil),
              !agents.contains(where: { $0.id != current.id && $0.paneSlotID == current.paneSlotID && $0.status != .closed })
        else { throw ManagedAgent.LifecycleError.staleAssignment }
    }

    /// Retire only this provider's unanswered question. Unread results remain reviewable.
    mutating func recordTermination(_ agent: ManagedAgent) throws {
        try validateTermination(agent, afterKill: true)
        guard let slot = agent.paneSlotID else { throw ManagedAgent.LifecycleError.staleAssignment }
        // A paired viewer can terminate a session before this Mac has opened its workspace.
        ensureWorkspaceLayout()
        recordManagedSessionEnd(slot: slot, reason: "Terminated by user.")
        paneAttention[slot] = nil
        let keys = [AgentHookAttentionIdentity.key(runtime: agent.provider, sessionID: agent.providerSessionID, callerAgentID: nil),
                    AgentHookAttentionIdentity.key(runtime: agent.provider, sessionID: nil, callerAgentID: agent.nativeAgentID)].compactMap { $0 }
        if let stop = unseenAgentStop, stop.question != nil,
           stop.providerSessionKey.map(keys.contains) ?? (stop.paneSlotID == agent.paneSlotID?.id.uuidString) {
            unseenAgentStop = nil
        }
        attention = attention?.removing { item in
            item.source == .agentStop && item.providerSessionKey.map { owner in
                keys.contains { AgentHookAttentionIdentity.isOwned(owner, bySession: $0) }
            } == true
        }
    }

    func slotWasReused(for agent: ManagedAgent) -> Bool {
        guard let slot = agent.presentationSlotID, let session = agent.paneSessionID,
              let bound = paneSessions[slot] else { return false }
        return bound != session
    }

    /// Stop keeps every slot in the layout. Drop those of the other agents before
    /// `agent` starts there, so no shell opens in a slot that its owner can still resume.
    /// Stop ended their terminals too, even if an agent's exit is not recorded yet.
    package mutating func releaseStoppedAgentSlots(startingAgent agent: ManagedAgent) {
        guard state == .closed else { return }
        let stopped = splitTree.allLeaves.filter { slot in
            slot != agent.paneSlotID && paneSessions[slot] == nil && agents.contains { $0.presentationSlotID == slot }
        }
        guard !stopped.isEmpty else { return }
        // The workspace layout keeps showing the conversations.
        ensureWorkspaceLayout()
        for slot in stopped { splitTree = splitTree.removing(slot) }
        if primaryPane == nil, let slot = agent.paneSlotID, splitTree.containsLeaf(slot) { primaryPaneSlotID = slot }
    }

    /// A manual replacement may already be doing the failed primary's task.
    func hasReplacement(for agent: ManagedAgent) -> Bool {
        agent.canRetryLaunch && (agent.wasPrimary == true || isRecordedPrimaryAgent(agent)) && !isLeadAgent(agent)
    }

    /// The one agent a card marks as the worktree's lead: the successor once the recorded
    /// primary has ended, so a failed primary and its replacement are never both the lead.
    func isLeadAgent(_ agent: ManagedAgent) -> Bool {
        if let successor = successorToEndedPrimary { return successor.id == agent.id }
        return isRecordedPrimaryAgent(agent)
    }

    /// The role a durable record keeps. Succession after an ended primary is
    /// derived on demand and never saved, so a revived primary stays the only owner.
    func isRecordedPrimaryAgent(_ agent: ManagedAgent) -> Bool {
        guard agent.launchTargetWorktree == nil || agent.launchTargetWorktree == path else { return false }
        if let primary = agent.isPrimary { return primary }
        // Durable record order preserves the original role after a legacy
        // primary closes. Tab order and current liveness must not promote a child.
        return agents.first {
            $0.launchTargetWorktree == nil || $0.launchTargetWorktree == path
        }?.id == agent.id
    }

    /// @spec CONTEXT-86
    /// If a worktree's primary agent has failed or closed, then the application shall accept retained context from the earliest running agent the user launched there, never from a CLI-added additional agent.
    private var successorToEndedPrimary: ManagedAgent? {
        let recorded = agents.filter(isRecordedPrimaryAgent)
        guard !recorded.isEmpty, recorded.allSatisfy({ $0.status == .failed || $0.status == .closed }) else { return nil }
        return agents.first {
            // Legacy records without an origin may be CLI-added children.
            // An interrupted or closing agent cannot hold ownership from a later running one.
            [.starting, .running, .waiting].contains($0.status)
                && [.userInterface, .resumedSession, .observedSession].contains($0.launchOrigin)
                && ($0.launchTargetWorktree == nil || $0.launchTargetWorktree == path)
        }
    }

    /// @spec GIT-5.44
    /// When the user opens a terminal from a failed creation whose worktree exists, the application shall start a shell there even when a failed agent launch is recorded.
    func startsShellWhenSelected(openingTerminal: Bool) -> Bool {
        // Selecting a closed worktree that holds finished conversations shows them instead of a new shell.
        state == .closed && (openingTerminal || !agents.contains { $0.completion != nil })
    }

    /// Mutate the outcome and binding in the same transaction that removes a
    /// pane. Hosts persist this together with the new tree/session inventory.
    mutating func recordManagedSessionEnd(slot: PaneSlotID, reason: String, preserveView: Bool = false,
                                          ending: AgentSessionEnding = .stopped) {
        for index in agents.indices where agents[index].paneSlotID == slot && agents[index].status != .closed {
            let previous = agents[index]
            agents[index].retainedPaneSlotID = slot
            agents[index].sessionEnded(reason: reason, ending: agents[index].status == .starting ? .launchFailed : ending)
            if !preserveView { agents[index].paneSlotID = nil }
            updateEndNotice(previous: previous, current: agents[index])
        }
    }

    /// Raise a notice when a launch fails or an ongoing agent ends unexpectedly, so the worktree
    /// appears in Needs you, and withdraw it once no other agent has the same notice.
    mutating func updateEndNotice(previous: ManagedAgent, current: ManagedAgent) {
        func notice(_ agent: ManagedAgent) -> String? {
            let provider = agent.provider.displayName
            if agent.status == .failed { return WorktreeCreationProgress.launchFailureNotice(provider: provider) }
            return agent.endedUnexpectedly ? AgentSessionEnding.unexpectedEndNotice(provider: provider) : nil
        }
        /// A failed launch that another agent replaced has nothing left to retry.
        func needsUser(_ agent: ManagedAgent) -> Bool { agent.status != .failed || exitRecovery(for: agent) == .retryTask }
        let before = notice(previous), after = notice(current)
        guard before != after else { return }
        if let after, needsUser(current) {
            guard attention?.awaitsAnswer != true else { return }
            setAttention(Attention(text: after, timestamp: Date()), pane: nil)
        } else if let before, attention?.text == before,
                  !agents.contains(where: { $0.id != current.id && notice($0) == before && needsUser($0) }) {
            dismissShownAttention(pane: nil)
        }
    }
}
