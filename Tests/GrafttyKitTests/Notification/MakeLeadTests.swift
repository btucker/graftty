import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

@MainActor
struct MakeLeadTests {
    private typealias Platform = ControlRequestCoreTests.RecordingPlatform

    private func cards(_ platform: Platform) -> [AgentSessionInfo] {
        let repo = platform.state.repos[0]
        return WorktreePanes(entry: repo.worktrees[0], repo: repo,
            inputs: .init(origin: nil, projectID: "p", displayName: "main")).agents ?? []
    }

    @Test("@spec AGENT-6.358: When the user makes a starting, running or waiting agent lead, the host shall persist that agent as the sole lead, including in legacy worktrees, without changing other worktrees’ reservations.",
          arguments: [ManagedAgent.Status.starting, .running, .waiting])
    func persistChoice(status: ManagedAgent.Status) async throws {
        let platform = try Platform()
        var reservation = ManagedAgent(name: "Other", provider: .codex, parent: nil, isPrimary: true)
        reservation.launchTargetWorktree = "/other"
        let old = ManagedAgent(name: "Old", provider: .antigravity, parent: nil)
        let next = ManagedAgent(name: "Next", provider: .claude, parent: nil, status: status)
        platform.state.repos[0].worktrees[0].agents = [reservation, old, next]
        let action = try #require(cards(platform).last?.makeLeadAction)
        guard case .agentConversation = await AgentControl.conversation(path: "/repo", agentID: next.id,
            action: action, platform: platform) else { Issue.record("Lead change failed"); return }
        #expect(platform.saveStateNowCalls == 1)
        try platform.state.save(to: platform.root)
        let restored = try AppState.load(from: platform.root).repos[0].worktrees[0]
        #expect(restored.agents.first == reservation)
        #expect(restored.agents.dropFirst().map(\.isPrimary) == [false, true])
        #expect(restored.agents.filter(restored.isLeadAgent).map(\.id) == [next.id])
        #expect(cards(platform).compactMap(\.makeLeadAction) == [.makeLead(assignmentID: old.assignmentID)])
    }

    @Test("@spec AGENT-6.359: When a CLI-launched lead is replaced, the host shall keep it ongoing even after reload and reject bounded completion.")
    func formerLeadStaysOngoing() throws {
        var tree = WorktreeEntry(path: "/repo", branch: "main")
        let old = ManagedAgent(name: "Old", provider: .codex, parent: nil, launchOrigin: .cliAgentAdd, isPrimary: true)
        let next = ManagedAgent(name: "Next", provider: .claude, parent: nil, launchOrigin: .userInterface, isPrimary: false)
        tree.agents = [old, next]
        try tree.makeLead(agentID: next.id, assignmentID: next.assignmentID)
        var restored = try JSONDecoder().decode(ManagedAgent.self, from: JSONEncoder().encode(tree.agents[0]))
        #expect(restored.launchOrigin == old.launchOrigin)
        #expect(!restored.isBoundedAssignment)
        #expect(throws: ManagedAgent.LifecycleError.ongoingSession) {
            try restored.finish(assignment: old.assignmentID, result: "Done")
        }
    }

    @Test("@spec AGENT-6.360: When a CLI-added helper becomes lead, the host shall release its parent from cleanup and keep the helper ongoing through subsequent lead changes.")
    func promoteHelper() async throws {
        let platform = try Platform()
        var old = ManagedAgent(name: "Old", provider: .codex, parent: nil, isPrimary: true)
        old.nativeAgentID = "codex-123456789abc"
        let child = ManagedAgent(name: "Helper", provider: .claude,
            parent: .init(member: "main", worktree: "/repo", runtime: "codex", agentID: old.nativeAgentID),
            launchOrigin: .cliAgentAdd, isPrimary: false)
        platform.state.repos[0].worktrees[0].agents = [old, child]
        #expect(AgentControl.hasOpenChildren(of: old, in: platform.state.repos[0]))
        for agent in [child, old] {
            let response = await AgentControl.handle(.init(action: .lead, callerWorktree: "/repo", agentID: agent.id), platform: platform)
            guard case .agents(let records) = response else { Issue.record("CLI refused lead change"); return }
            #expect(records.first?.agent.isPrimary == true)
            #expect(!AgentControl.hasOpenChildren(of: old, in: platform.state.repos[0]))
            #expect(!platform.state.repos[0].worktrees[0].agents[1].isBoundedAssignment)
        }
    }

    @Test("@spec AGENT-6.361: If a Make lead request targets an ended, replaced, foreign or already leading agent, then the host shall reject it and ask the viewer to refresh.")
    func refuseStaleAction() async throws {
        let platform = try Platform()
        let old = ManagedAgent(name: "Old", provider: .codex, parent: nil, isPrimary: true)
        var foreign = ManagedAgent(name: "Reservation", provider: .codex, parent: nil, isPrimary: true)
        foreign.launchTargetWorktree = "/elsewhere"
        let ended = [ManagedAgent.Status.closing, .closed, .failed, .interrupted, .awaitingCleanup].map {
            ManagedAgent(name: "Ended", provider: .codex, parent: nil, status: $0)
        }
        let live = ManagedAgent(name: "Live", provider: .claude, parent: nil, isPrimary: false)
        var disconnected = ManagedAgent(name: "Disconnected", provider: .claude, parent: nil, isPrimary: false)
        disconnected.processObservation = .disconnected
        let agents = [old, foreign, disconnected] + ended + [live]
        platform.state.repos[0].worktrees[0].agents = agents
        #expect(cards(platform).compactMap(\.makeLeadAction) == [.makeLead(assignmentID: live.assignmentID)])
        for agent in agents {
            let action = AgentConversationAction.makeLead(assignmentID: agent.id == live.id ? UUID() : agent.assignmentID)
            guard case .error(_, let message, _, _) = await AgentControl.conversation(path: "/repo",
                agentID: agent.id, action: action, platform: platform) else { Issue.record("Accepted stale action"); continue }
            #expect(message.contains("Refresh"))
        }
        #expect(platform.state.repos[0].worktrees[0].agents == agents)
        #expect(platform.saveStateNowCalls == 0)
    }

    @Test("@spec AGENT-6.362: If saving a new lead fails, then the host shall restore all previous agent roles and cleanup obligations.")
    func rollback() async throws {
        let platform = try Platform()
        let old = ManagedAgent(name: "Old", provider: .codex, parent: nil, launchOrigin: .cliAgentAdd, isPrimary: true)
        let next = ManagedAgent(name: "Next", provider: .claude, parent: nil, launchOrigin: .cliAgentAdd, isPrimary: false)
        platform.state.repos[0].worktrees[0].agents = [old, next]
        platform.saveStateNowError = CocoaError(.fileWriteNoPermission)
        guard case .error = await AgentControl.conversation(path: "/repo", agentID: next.id,
            action: .makeLead(assignmentID: next.assignmentID), platform: platform)
        else { Issue.record("Reported success after save failure"); return }
        #expect(platform.saveStateNowCalls == 1)
        #expect(platform.state.repos[0].worktrees[0].agents == [old, next])
    }

    @Test("@spec AGENT-6.363: When the user replaces a failed lead, the host shall continue to refuse retries of that lead’s failed launch.")
    func failedLead() async throws {
        let platform = try Platform()
        platform.controlCapabilities.insert(.paneAgent)
        var old = ManagedAgent(name: "Old", provider: .codex, parent: nil, status: .starting, isPrimary: true)
        old.launchFailed(reason: "Failed")
        let next = ManagedAgent(name: "Next", provider: .claude, parent: nil, launchOrigin: .cliAgentAdd, isPrimary: false)
        platform.state.repos[0].worktrees[0].agents = [old, next]
        try platform.state.repos[0].worktrees[0].makeLead(agentID: next.id, assignmentID: next.assignmentID)
        #expect(cards(platform).first?.exitRecovery == .closeOnly)
        guard case .error = await AgentControl.handle(.init(action: .resume, callerWorktree: "/repo",
            agentID: old.id), platform: platform) else { Issue.record("Retried the failed task"); return }
        #expect(platform.platformRequests.isEmpty)
    }

    @Test("@spec AGENT-6.364: When the lead changes, the host shall transfer context ownership, next-turn guidance and new unassigned blocker checks while retaining existing context and check ownership.")
    func transferOwnership() throws {
        let platform = try Platform()
        var tree = platform.state.repos[0].worktrees[0]
        let first = try #require(tree.splitTree.allLeaves.first)
        let second = PaneSlotID()
        tree.splitTree = tree.splitTree.inserting(second, at: first, direction: .horizontal)
        tree.ensurePaneSession(for: second)
        var old = ManagedAgent(name: "Old", provider: .codex, parent: nil, isPrimary: true)
        old.paneSlotID = first
        var next = ManagedAgent(name: "New", provider: .claude, parent: nil, isPrimary: false)
        next.paneSlotID = second
        tree.agents = [old, next]
        tree.queueDelivery = WorktreeCheckOwner(agent: old, nativeID: nil)
        tree.recordAgentRecap(.init(title: "Original", completed: "Saved", next: "Review"), at: .distantPast)
        let brief = tree.brief
        try tree.makeLead(agentID: next.id, assignmentID: next.assignmentID)
        #expect(brief?.completed == "Saved")
        #expect(tree.brief == brief)
        #expect(tree.queueDelivery?.managedID == old.id)
        #expect(tree.queueLead?.id == next.id)
        platform.state.repos[0].worktrees[0] = tree
        for (slot, agent) in [(first, old), (second, next)] {
            let session = ZmxLauncher.sessionName(for: try #require(tree.paneSessions[slot]))
            let guidance = AgentControl.currentSessionInstructions(path: "/repo", agentID: nil,
                paneSessionName: session, provider: agent.provider, platform: platform)
            #expect(guidance.contains(agent.id == next.id ? "primary agent" : "ongoing agent"))
            platform.state.recordAgentRecap(.init(title: "Original", completed: agent.name, next: "Review"),
                callerPath: "/repo", reportedAt: Date(), callerAgentID: agent.id)
            #expect(platform.state.repos[0].worktrees[0].brief?.completed == (agent.id == next.id ? next.name : "Saved"))
        }
    }

    @Test("@spec AGENT-6.369: If the chosen lead fails, then the host shall give the lead to the earliest active user-launched agent and keep CLI-added helpers out of automatic succession.")
    func takeoverAfterChoice() throws {
        var tree = WorktreeEntry(path: "/repo", branch: "main")
        let previous = ManagedAgent(name: "Old", provider: .codex, parent: nil, launchOrigin: .cliAgentAdd, isPrimary: true)
        let helper = ManagedAgent(name: "Helper", provider: .codex, parent: nil, launchOrigin: .cliAgentAdd, isPrimary: false)
        let successor = ManagedAgent(name: "User", provider: .claude, parent: nil, launchOrigin: .userInterface, isPrimary: false)
        let chosen = ManagedAgent(name: "Chosen", provider: .claude, parent: nil, status: .starting, isPrimary: false)
        tree.agents = [previous, helper, successor, chosen]
        try tree.makeLead(agentID: chosen.id, assignmentID: chosen.assignmentID)
        tree.agents[3].launchFailed(reason: "Could not start")
        #expect(tree.queueLead?.id == successor.id)
        #expect(tree.agents[1].isBoundedAssignment)
        #expect(tree.exitRecovery(for: tree.agents[3]) == .closeOnly)
    }

    @Test("@spec AGENT-6.368: If restarting the old lead fails while the user chooses another lead, then the host shall retain the new lead and restore only the previous conversation.")
    func leadChangeDuringFailedRestart() async throws {
        let platform = try Platform()
        platform.controlCapabilities.insert(.paneAgent)
        var old = ManagedAgent(name: "Old", provider: .codex, parent: nil, status: .closed,
                               launchOrigin: .cliAgentAdd, isPrimary: true)
        old.providerSessionID = "previous"
        let next = ManagedAgent(name: "New", provider: .claude, parent: nil, isPrimary: false)
        platform.state.repos[0].worktrees[0].agents = [old, next]
        platform.beforePlatformRequest = { [unowned platform] _ in
            let response = await AgentControl.conversation(path: "/repo", agentID: next.id,
                action: .makeLead(assignmentID: next.assignmentID), platform: platform)
            guard case .agentConversation = response else { Issue.record("Could not change lead"); return }
        }
        platform.platformResponse = .error("Launch refused")
        let response = await AgentControl.handle(.init(action: .resume, callerWorktree: "/repo", agentID: old.id), platform: platform)
        #expect(response == .error("Launch refused"))
        let agents = platform.state.repos[0].worktrees[0].agents
        #expect(agents.map(\.isPrimary) == [false, true])
        #expect(agents[0].assignmentID == old.assignmentID)
        #expect(!agents[0].isBoundedAssignment)
    }

    @Test("@spec AGENT-6.365: When a host offers Make lead, Mac and mobile viewers shall use the offered assignment ID and omit the action for older hosts.")
    func wireFormat() throws {
        let action = AgentConversationAction.makeLead(assignmentID: UUID())
        let encoded = try JSONEncoder().encode(action)
        #expect(try JSONDecoder().decode(AgentConversationAction.self, from: encoded) == action)
        let legacy = Data(#"{"id":"a","name":"Worker","provider":"codex","status":"running"}"#.utf8)
        #expect(try JSONDecoder().decode(AgentSessionInfo.self, from: legacy).makeLeadAction == nil)
    }
}
