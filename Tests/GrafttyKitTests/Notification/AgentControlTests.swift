import Foundation
import Testing
@testable import GrafttyKit

@MainActor
struct AgentControlTests {
    @Test("@spec AGENT-6.194: If a managed agent has an exact current terminal binding, then its summary shall expose the pane number used by pane show and omit it after that terminal is replaced.")
    func summaryUsesExactPaneBinding() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let first = try #require(platform.state.repos[0].worktrees[0].splitTree.allLeaves.first)
        let slot = PaneSlotID()
        let session = PaneSessionID()
        platform.state.repos[0].worktrees[0].splitTree = platform.state.repos[0].worktrees[0].splitTree
            .inserting(slot, at: first, direction: .horizontal)
        platform.state.repos[0].worktrees[0].paneSessions[slot] = session
        var agent = ManagedAgent(name: "Review", provider: .codex, parent: nil)
        agent.paneSlotID = slot
        agent.paneSessionID = session
        platform.state.repos[0].worktrees[0].agents = [agent]
        let request = AgentControlRequest(action: .list, callerWorktree: "/repo", agentID: agent.id)

        guard case .agents(let live) = await AgentControl.handle(request, platform: platform) else {
            Issue.record("Expected agent summaries")
            return
        }
        #expect(live.first?.paneNumber == 2)
        platform.state.repos[0].worktrees[0].paneSessions[slot] = PaneSessionID()
        guard case .agents(let stale) = await AgentControl.handle(request, platform: platform) else {
            Issue.record("Expected agent summaries")
            return
        }
        #expect(stale.first?.paneNumber == nil)
    }

    @Test("@spec AGENT-6.128: When adding an agent to an existing worktree, the application shall preserve the current pane selection unless the request explicitly selects the new tab.", arguments: [false, true])
    func agentLaunchSelectionIsExplicit(select: Bool) async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        platform.controlCapabilities.insert(.paneAgent)
        let data = try JSONSerialization.data(withJSONObject: ["action": "add", "callerWorktree": "/repo",
            "worktree": "/repo", "name": "Review", "provider": "codex", "selectTab": select])
        let request = try JSONDecoder().decode(AgentControlRequest.self, from: data)
        _ = await AgentControl.handle(request, platform: platform)
        let launch = try #require(platform.platformRequests.first)
        guard case .addPane(let payload) = launch else { Issue.record("Expected pane launch"); return }
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: Any]
        #expect(encoded?["select_tab"] as? Bool == select)
    }

    @Test("@spec AGENT-6.122: If recovering an existing agent identity fails to persist, then the application shall continue processing its activity hook and retry identity recovery on a later hook.")
    func failedIdentityRecoveryDoesNotBlockHooks() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        platform.saveStateNowError = NSError(domain: "test", code: 1)
        let hook = NotificationMessage.teamHook(callerWorktree: "/repo", callerAgentID: "codex-123456789abc",
            runtime: .codex, event: .preToolUse, sessionID: "native", paneSessionName: platform.paneSession)
        #expect(await ControlRequestCore.handleRequest(hook, platform: platform) == .teamHookOutput("{}"))
        #expect(platform.liveness.count == 1)
        #expect(platform.state.repos[0].worktrees[0].agents.isEmpty)
        platform.saveStateNowError = nil
        _ = await ControlRequestCore.handleRequest(hook, platform: platform)
        #expect(platform.state.repos[0].worktrees[0].agents.count == 1)
    }

    @Test("@spec AGENT-6.121: When an already-running top-level provider sends a hook without a recorded agent identity, or from a session that replaced the recorded one while Graftty was closed, the application shall recover its provider identity in the existing session without adopting native subagents.", arguments: [TeamHookRuntime.claude, .codex], [false, true])
    func ordinaryHookRecoversProviderIdentity(provider: TeamHookRuntime, subagent: Bool) async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let session = platform.paneSession
        let nativeID = TeamAgentIdentity(runtime: provider, nativeSessionID: "existing").rawValue
        if subagent {
            try platform.teamPresence.write(.init(teamID: "repo", worktree: "/repo", runtime: provider,
                paneSessionName: session, pid: 1, registeredAt: Date(), agentID: nativeID, isSubagent: true))
        }
        let before = platform.state.repos[0].worktrees[0].paneSessions
        let hook = NotificationMessage.teamHook(callerWorktree: "/repo", callerAgentID: nativeID,
            runtime: provider, event: .postToolUse, sessionID: "native", paneSessionName: session)
        _ = await ControlRequestCore.handleRequest(hook, platform: platform)
        _ = await ControlRequestCore.handleRequest(hook, platform: platform)
        let agents = platform.state.repos[0].worktrees[0].agents
        #expect(agents.count == (subagent ? 0 : 1))
        if !subagent {
            #expect(agents.first?.provider == provider)
            #expect(agents.first?.nativeAgentID == nativeID)
        }
        #expect(platform.state.repos[0].worktrees[0].paneSessions == before)
    }

    @Test("A session that started while Graftty was closed replaces the recorded one, but a nested agent does not.", arguments: [TeamHookRuntime.claude, .codex], [false, true])
    func laterHookRecoversMissedSessionStart(provider: TeamHookRuntime, nested: Bool) async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        func id(_ session: String) -> String { TeamAgentIdentity(runtime: provider, nativeSessionID: session).rawValue }
        func register(_ session: String, pid: Int32) throws {
            try platform.teamPresence.write(.init(teamID: "/repo", worktree: "/repo", runtime: provider,
                paneSessionName: platform.paneSession, pid: pid, registeredAt: Date(timeIntervalSince1970: 10),
                runtimeSessionID: session, agentID: id(session)))
        }
        var agent = ManagedAgent(name: "Codex", provider: provider, parent: nil, launchOrigin: .observedSession)
        agent.isPrimary = true
        agent.nativeAgentID = id("one")
        agent.providerSessionID = "one"
        agent.observedProviderSessionID = "one"
        agent.paneSlotID = platform.state.repos[0].worktrees[0].splitTree.allLeaves.first
        platform.state.repos[0].worktrees[0].agents = [agent]
        // A nested agent registers beside the one that started it.
        if nested { try register("one", pid: 101) }
        try register("two", pid: 102)

        _ = await ControlRequestCore.handleRequest(.teamHook(callerWorktree: "/repo", callerAgentID: id("two"),
            runtime: provider, event: .postToolUse, sessionID: "two", paneSessionName: platform.paneSession), platform: platform)

        let current = try #require(platform.state.repos[0].worktrees[0].agents.first)
        #expect(platform.state.repos[0].worktrees[0].agents.count == 1)
        #expect(current.id == agent.id)
        #expect(current.nativeAgentID == id(nested ? "one" : "two"))
        #expect(current.providerSessionID == (nested ? "one" : "two"))
    }

    @Test("@spec AGENT-6.74: When parent cleanup succeeds, the application shall close only the completed child's bound session, retain its result, and make repeated cleanup harmless.")
    func cleanupUsesStableSession() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let slot = try #require(platform.state.repos[0].worktrees[0].splitTree.allLeaves.first)
        let sibling = PaneSlotID()
        platform.state.repos[0].worktrees[0].splitTree = platform.state.repos[0].worktrees[0].splitTree.inserting(sibling, at: slot, direction: .horizontal)
        var child = ManagedAgent(name: "Review", provider: .codex, parent: nil, launchOrigin: .cliAgentAdd, isPrimary: false)
        child.paneSlotID = slot
        let completion = try child.finish(assignment: child.assignmentID, result: "Reviewed")
        platform.state.repos[0].worktrees[0].agents = [child]
        let request = NotificationMessage.agent(.init(action: .close, callerWorktree: "/repo", agentID: child.id, completionID: completion.id))
        _ = await ControlRequestCore.handleRequest(request, platform: platform)
        _ = await ControlRequestCore.handleRequest(request, platform: platform)
        #expect(platform.closedAgentSlots == [slot])
        #expect(platform.state.repos[0].worktrees[0].splitTree.allLeaves == [sibling])
        #expect(platform.state.repos[0].worktrees[0].agents[0].status == .closed)
        #expect(platform.state.repos[0].worktrees[0].agents[0].completion?.result == "Reviewed")
    }

    @Test("@spec AGENT-6.75: If agent teardown fails, then the application shall retain the live session and cleanup obligation for a later retry.")
    func failedCloseRemainsPending() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        var child = ManagedAgent(name: "Review", provider: .codex, parent: nil, launchOrigin: .cliAgentAdd, isPrimary: false)
        child.paneSlotID = platform.state.repos[0].worktrees[0].splitTree.allLeaves.first
        let completion = try child.finish(assignment: child.assignmentID, result: "Reviewed")
        platform.state.repos[0].worktrees[0].agents = [child]
        platform.agentCloseFailure = "Still running"
        _ = await ControlRequestCore.handleRequest(.agent(.init(action: .close, callerWorktree: "/repo", agentID: child.id,
            completionID: completion.id)), platform: platform)
        #expect(platform.state.repos[0].worktrees[0].agents[0].status == .awaitingCleanup)
        #expect(platform.closedAgentSlots.isEmpty)
        #expect(platform.state.repos[0].worktrees[0].splitTree.allLeaves.count == 1)
    }

    @Test("@spec AGENT-6.71: When adding an agent to an explicit worktree, the application shall record the parent and launch identity before creating its terminal and shall reject an unknown worktree without creating another.")
    func addRecordsParentBeforeLaunch() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        platform.controlCapabilities.insert(.paneAgent)
        let response = await ControlRequestCore.handleRequest(.agent(.init(action: .add, callerWorktree: "/repo",
            callerAgentID: "codex-123456789abc", name: "Reviewer", worktree: "/repo", provider: .claude)), platform: platform)
        guard case .agents(let records) = response else { Issue.record("Expected agent launch, got \(String(describing: response))"); return }
        #expect(records.count == 1)
        #expect(records[0].agent.parent?.agentID == "codex-123456789abc")
        #expect(records[0].agent.provider == .claude)
        #expect(platform.state.repos[0].worktrees[0].agents.count == 1)
        let invalid = await ControlRequestCore.handleRequest(.agent(.init(action: .add, callerWorktree: "/repo",
            name: "Other", worktree: "/missing", provider: .codex)), platform: platform)
        guard case .error = invalid else { Issue.record("Expected invalid-worktree error"); return }
        #expect(platform.state.repos[0].worktrees.count == 1)
        #expect(platform.state.repos[0].worktrees[0].agents.count == 1)
    }

    @Test("@spec AGENT-6.69: When a child finishes, the application shall durably notify its exact parent once and retain the cleanup obligation independently of inbox delivery.")
    func finishAndRecover() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let parent = TeamInboxEndpoint(member: "main", worktree: "/repo", runtime: "codex", agentID: "codex-123456789abc")
        var child = ManagedAgent(name: "Review", provider: .claude, parent: parent, launchOrigin: .cliAgentAdd, isPrimary: false)
        child.paneSlotID = platform.state.repos[0].worktrees[0].splitTree.allLeaves.first
        platform.state.repos[0].worktrees[0].agents = [child]
        let request = AgentControlRequest(action: .finish, callerWorktree: "/repo", paneSessionName: platform.paneSession,
            agentID: child.id, assignmentID: child.assignmentID, result: "Ready to merge")
        let response = await ControlRequestCore.handleRequest(.agent(request), platform: platform)
        guard case .agents(let records) = response else { Issue.record("Expected agents response: \(String(describing: response))"); return }
        #expect(records.first?.agent.status == .awaitingCleanup)
        let rows = try platform.teamInbox.messages(teamID: "/repo")
        #expect(rows.count == 1)
        #expect(rows.first?.to == parent)
        #expect(rows.first?.body.contains(child.id) == true)
        #expect(rows.first?.body.contains("graftty agent close") == true)
        // Simulate a crash after inbox append but before the outbox receipt save.
        platform.state.repos[0].worktrees[0].agents[0].deliveredCompletionID = nil
        platform.state = try JSONDecoder().decode(AppState.self, from: JSONEncoder().encode(platform.state))
        _ = await ControlRequestCore.handleRequest(.agent(request), platform: platform)
        #expect(try platform.teamInbox.messages(teamID: "/repo").count == 1)
        #expect(platform.state.repos[0].worktrees[0].agents[0].status == .awaitingCleanup)
    }

    @Test("@spec AGENT-6.70: When an agent requests completion for a different terminal session, the application shall reject it without changing the target assignment.")
    func finishRequiresOwningSession() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        var child = ManagedAgent(name: "Review", provider: .codex, parent: nil, launchOrigin: .cliAgentAdd, isPrimary: false)
        child.paneSlotID = platform.state.repos[0].worktrees[0].splitTree.allLeaves.first
        platform.state.repos[0].worktrees[0].agents = [child]
        let response = await ControlRequestCore.handleRequest(.agent(.init(action: .finish,
            callerWorktree: "/repo", paneSessionName: "different-session", agentID: child.id,
            assignmentID: child.assignmentID, result: "Wrong child")), platform: platform)
        guard case .error = response else { Issue.record("Expected error"); return }
        #expect(platform.state.repos[0].worktrees[0].agents[0].completion == nil)
    }
    @Test("@spec AGENT-6.76: When a native subagent starts inside a managed terminal, the application shall preserve the top-level agent identity and assignment.")
    func nativeSubagentCannotBindAssignment() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        var child = ManagedAgent(name: "Review", provider: .codex, parent: nil, launchOrigin: .cliAgentAdd, isPrimary: false)
        child.paneSlotID = platform.state.repos[0].worktrees[0].splitTree.allLeaves.first
        child.nativeAgentID = "codex-123456789abc"
        platform.state.repos[0].worktrees[0].agents = [child]
        let text = try await AgentControl.sessionContext(path: "/repo", agentID: "codex-abcdef123456",
            paneSessionName: platform.paneSession, provider: .codex, isSubagent: true, platform: platform)
        #expect(text.isEmpty)
        #expect(platform.state.repos[0].worktrees[0].agents[0] == child)
    }

    @Test("@spec AGENT-6.77: When a parent resumes in its bound terminal with a new native session identity, the application shall preserve its managed identity and restore its children's cleanup obligations to that session.")
    func parentRestartRestoresCleanup() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let slot = try #require(platform.state.repos[0].worktrees[0].splitTree.allLeaves.first)
        var parent = ManagedAgent(name: "Parent", provider: .codex, parent: nil, launchOrigin: .cliAgentAdd, isPrimary: false)
        parent.nativeAgentID = "codex-123456789abc"; parent.paneSlotID = slot
        var child = ManagedAgent(name: "Child", provider: .claude,
            parent: .init(member: "main", worktree: "/repo", runtime: "codex", agentID: parent.nativeAgentID), launchOrigin: .cliAgentAdd, isPrimary: false)
        child.parentManagedAgentID = parent.id
        let completion = try child.finish(assignment: child.assignmentID, result: "Done")
        child.deliveredCompletionID = completion.id
        platform.state.repos[0].worktrees[0].agents = [parent, child]
        let context = try await AgentControl.sessionContext(path: "/repo", agentID: "codex-abcdef123456",
            paneSessionName: platform.paneSession, provider: .codex, platform: platform)
        #expect(context.contains("Cleanup pending"))
        #expect(platform.state.repos[0].worktrees[0].agents[0].id == parent.id)
        #expect(platform.state.repos[0].worktrees[0].agents[1].parent?.agentID == "codex-abcdef123456")
        #expect(try platform.teamInbox.messages(teamID: "/repo").first?.to.agentID == "codex-abcdef123456")
    }

    @Test("@spec AGENT-6.79: While an agent cleanup is in flight, the application shall reject overlapping cleanup effects and preserve the first operation's final state.")
    func overlappingCleanupDoesNotRunTwice() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        var child = ManagedAgent(name: "Child", provider: .codex, parent: nil, launchOrigin: .cliAgentAdd, isPrimary: false)
        child.paneSlotID = platform.state.repos[0].worktrees[0].splitTree.allLeaves.first
        let completion = try child.finish(assignment: child.assignmentID, result: "Done")
        platform.state.repos[0].worktrees[0].agents = [child]
        let request = AgentControlRequest(action: .close, callerWorktree: "/repo", agentID: child.id, completionID: completion.id)
        var second: ResponseMessage?
        platform.beforeAgentClose = {
            platform.beforeAgentClose = nil
            second = await AgentControl.handle(request, platform: platform)
        }
        _ = await AgentControl.handle(request, platform: platform)
        if case .error = second {} else { Issue.record("Expected an in-progress retry response") }
        #expect(platform.closedAgentSlots.count == 1)
        #expect(platform.state.repos[0].worktrees[0].agents[0].status == .closed)
    }

    @Test("@spec AGENT-6.80: If worktree creation fails after accepting an agent launch, then the application shall retain the failed agent identity and launch diagnostics in the caller's project.")
    func gitFailureRetainsAgentRecord() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        platform.finishCreation = { plan in
            platform.state.removeWorktree(atPath: plan.worktreePath)
            return "Git failed"
        }
        let response = await AgentControl.handle(.init(action: .add, callerWorktree: "/repo", name: "review", provider: .codex), platform: platform)
        guard case .agents(let records) = response, let launched = records.first else { Issue.record("Expected accepted launch: \(response)"); return }
        for _ in 0..<1000 {
            if platform.worktreeCreations.status(operationID: launched.operationID!)?.state == .failed { break }
            await Task.yield()
        }
        let retained = platform.state.repos.flatMap(\.worktrees).flatMap(\.agents).first { $0.id == launched.agent.id }
        #expect(retained?.status == .failed)
        #expect(retained?.failure?.contains("Git failed") == true)
    }

    @Test("An existing-worktree launch replay returns the retained identity or startup error", arguments: [false, true])
    func existingWorktreeReplayAfterLostReply(failed: Bool) async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        platform.controlCapabilities.insert(.paneAgent)
        if failed { platform.platformResponse = .error("Terminal startup failed") }
        let id = UUID().uuidString
        var request = AgentControlRequest(action: .add, callerWorktree: "/repo", name: "Review",
            worktree: "/repo", provider: .codex, prompt: "Review the diff", operationID: id)
        let original = await AgentControl.handle(request, platform: platform)
        request.operationID = id.lowercased()
        let replay = await AgentControl.handle(request, platform: platform)
        if failed {
            #expect(replay == .error("Terminal startup failed"))
        } else {
            guard case .agents(let first) = original, case .agents(let second) = replay else {
                Issue.record("Expected retained agent records")
                return
            }
            #expect(first.first?.agent.id == second.first?.agent.id)
            #expect(second.first?.operationID == id)
        }
        request.prompt = "Implement a different change"
        #expect(await AgentControl.handle(request, platform: platform)
            == .error("This launch operation ID belongs to a different initial task."))
        #expect(platform.platformRequests.count == 1)
    }

    @Test("@spec AGENT-6.81: When concurrent agent-add requests reuse a launch operation ID, the application shall return the same persisted agent identity to every caller.")
    func concurrentAddReturnsPersistedIdentity() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        platform.worktreeCreations = CLIWorktreeCreationStore(baseResolver: { _, _ in
            for _ in 0..<10 { await Task.yield() }
            return String(repeating: "1", count: 40)
        })
        let request = AgentControlRequest(action: .add, callerWorktree: "/repo", name: "concurrent", provider: .codex,
            operationID: UUID().uuidString, base: "HEAD")
        async let first = AgentControl.handle(request, platform: platform)
        async let second = AgentControl.handle(request, platform: platform)
        let responses = await [first, second]
        let stored = try #require(platform.state.repos.flatMap(\.worktrees).flatMap(\.agents).first)
        for response in responses {
            guard case .agents(let records) = response else { Issue.record("Expected agents: \(response)"); continue }
            #expect(records.first?.agent.id == stored.id)
        }
        #expect(platform.state.repos.flatMap(\.worktrees).flatMap(\.agents).count == 1)
    }

}
