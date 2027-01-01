import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

@MainActor
@Suite("An agent's own prompt stays recorded until it is answered")
struct PromptRecordTests {
    private typealias Platform = ControlRequestCoreTests.RecordingPlatform

    private func hook(_ event: TeamHookEvent, reason: AgentHookAttentionReason? = nil, call: String? = nil,
                      endsPrompts: Bool? = nil, subagent: String? = nil, session: String = "session", agent: String? = "agent",
                      runtime: TeamHookRuntime = .claude, worktree: String = "/repo", action: String? = nil,
                      subagentsRunning: Bool = false, on platform: Platform) async {
        _ = await ControlRequestCore.handleRequest(.teamHook(
            callerWorktree: worktree, callerAgentID: agent, runtime: runtime, event: event,
            sessionID: session, paneSessionName: platform.paneSession, attentionReason: reason, stopHookActive: true,
            subagentsRunning: subagentsRunning, subagentID: subagent, agentsInFlight: subagentsRunning,
            attentionAction: action, toolCall: call, endsPrompts: endsPrompts), platform: platform)
    }

    private func slot(_ platform: Platform) throws -> PaneSlotID {
        try #require(platform.state.repos[0].worktrees[0].splitTree.allLeaves.first)
    }

    private func isWaiting(_ platform: Platform) throws -> Bool {
        try platform.state.repos[0].worktrees[0].promptOwnsInput(in: slot(platform))
    }

    private func isListed(_ platform: Platform) async -> Bool {
        guard case .attentionList(let items)? = await ControlRequestCore.handleRequest(
            .listAttention(worktree: "/repo", project: nil, remote: nil, localOnly: true), platform: platform) else {
            Issue.record("expected attentionList")
            return false
        }
        return !items.isEmpty
    }

    @Test("""
    @spec AGENT-3.68: While an agent's own prompt is open, the application shall keep the prompt in Needs Attention and treat its pane as waiting through progress from the agent's other tool calls, its subagents, and other agents, and shall end both when the prompted tool call finishes, the agent's batch of tool calls or turn ends, the agent starts a turn, or the pane's shell reports a finished command.
    """, arguments: TeamHookRuntime.allCases)
    func promptOutlivesOtherProgress(runtime: TeamHookRuntime) async throws {
        let platform = try Platform()
        await hook(.permissionRequest, reason: .question, call: "asked", runtime: runtime, on: platform)
        #expect(try isWaiting(platform))

        await hook(.postToolUse, call: "sibling", runtime: runtime, on: platform)
        await hook(.postToolUse, runtime: runtime, on: platform)
        await hook(.postToolUseFailure, call: "sibling", runtime: runtime, on: platform)
        await hook(.postToolUse, call: "asked", session: "other", agent: "other", runtime: runtime, on: platform)
        await hook(.postToolUse, subagent: "child", runtime: runtime, on: platform)
        #expect(try isWaiting(platform))
        #expect(await isListed(platform))

        await hook(.postToolUse, call: "asked", runtime: runtime, on: platform)
        #expect(try !isWaiting(platform))
        #expect(await !isListed(platform))
    }

    @Test(arguments: TeamHookRuntime.allCases, [TeamHookEvent.sessionStart, .userPromptSubmit, .stop])
    func turnBoundariesEndThePrompt(runtime: TeamHookRuntime, event: TeamHookEvent) async throws {
        let platform = try Platform()
        await hook(.permissionRequest, reason: .question, call: "asked", runtime: runtime, on: platform)
        await hook(event, session: "other", agent: "other", runtime: runtime, on: platform)
        #expect(try isWaiting(platform))
        await hook(event, runtime: runtime, on: platform)
        #expect(try !isWaiting(platform))
        #expect(platform.state.repos[0].worktrees[0].paneAttention.isEmpty)
    }

    /// The main thread's own prompt is over at its Stop, even while its subagents go on.
    @Test func stopEndsThePromptWhileSubagentsRun() async throws {
        let platform = try Platform()
        await hook(.permissionRequest, reason: .permission, call: "asked", on: platform)
        await hook(.stop, subagentsRunning: true, on: platform)
        #expect(try !isWaiting(platform))
    }

    @Test("@spec AGENT-3.69: When Claude reports that an agent's batch of tool calls is over, the application shall end that agent's own open prompts, including one the user declined, and keep its subagents' prompts and its stopped-turn card.")
    func finishedBatchEndsADeclinedPrompt() async throws {
        let platform = try Platform()
        await hook(.stop, on: platform)
        let card = platform.state.repos[0].worktrees[0].unseenAgentStop
        #expect(card != nil)
        await hook(.permissionRequest, reason: .permission, call: "asked", on: platform)
        _ = platform.state.recordAgentAttention(callerPath: "/repo", callerAgentID: "agent", runtime: .claude,
            reason: .permission, sessionID: "session", paneSessionName: platform.paneSession, subagentID: "child", toolCall: "one")

        await hook(.permissionRequest, endsPrompts: true, on: platform)
        let prompts = try platform.state.repos[0].worktrees[0].paneAttention[slot(platform)]?.openItems
        #expect(prompts?.count == 1)
        #expect(prompts?.first?.isSubagentPrompt == true)
        #expect(platform.state.repos[0].worktrees[0].unseenAgentStop == card)
    }

    @Test func parallelPromptsEndOneByOneInAnyOrder() async throws {
        for order in [["one", "two"], ["two", "one"]] {
            let platform = try Platform()
            await hook(.permissionRequest, reason: .permission, call: "one", action: "run one", on: platform)
            await hook(.permissionRequest, reason: .permission, call: "two", action: "run two", on: platform)
            #expect(platform.notifications.count == 1)
            await hook(.postToolUse, call: order[0], on: platform)
            #expect(try isWaiting(platform))
            #expect(try platform.state.repos[0].worktrees[0].paneAttention[slot(platform)]?.text.contains("run \(order[1])") == true)
            await hook(.postToolUse, call: order[1], on: platform)
            #expect(try !isWaiting(platform))
        }
    }

    /// Claude sends no ID with a request, so only the end of the batch tells identical calls apart.
    @Test func identicalPromptsWaitForTheBatch() async throws {
        let platform = try Platform()
        await hook(.permissionRequest, reason: .permission, call: "same", on: platform)
        await hook(.permissionRequest, reason: .permission, call: "same", on: platform)
        await hook(.postToolUse, call: "same", on: platform)
        #expect(try isWaiting(platform))
        await hook(.permissionRequest, endsPrompts: true, on: platform)
        #expect(try !isWaiting(platform))
    }

    /// Claude reports one question through both PreToolUse and PermissionRequest.
    @Test func oneQuestionReportedTwiceEndsWithItsAnswer() async throws {
        let platform = try Platform()
        await hook(.preToolUse, reason: .question, call: "question", on: platform)
        await hook(.permissionRequest, reason: .question, call: "question", on: platform)
        await hook(.postToolUse, call: "question", on: platform)
        #expect(try !isWaiting(platform))
    }

    @Test func dismissedPromptsAreEachTracked() async throws {
        let platform = try Platform()
        for call in ["one", "two"] {
            await hook(.permissionRequest, reason: .permission, call: call, on: platform)
            platform.state.applyUserClear(path: "/repo", paneSessionName: platform.paneSession)
        }
        #expect(await !isListed(platform))
        await hook(.postToolUse, call: "two", on: platform)
        #expect(try isWaiting(platform))
        await hook(.postToolUse, call: "one", on: platform)
        #expect(try !isWaiting(platform))
    }

    @Test func openPromptsSurviveARelaunch() async throws {
        let platform = try Platform()
        await hook(.permissionRequest, reason: .permission, call: "asked", on: platform)
        platform.state = try JSONDecoder().decode(AppState.self, from: JSONEncoder().encode(platform.state))
        await hook(.postToolUse, call: "sibling", on: platform)
        #expect(try isWaiting(platform))
        await hook(.postToolUse, call: "asked", on: platform)
        #expect(try !isWaiting(platform))
    }

    @Test("@spec AGENT-3.70: When an agent's hooks report a worktree other than the one that owns its pane, the application shall record the agent's prompt on its pane and end it there.")
    func promptFollowsThePaneAcrossDirectories() async throws {
        let platform = try Platform()
        platform.state.repos[0].worktrees.append(WorktreeEntry(path: "/repo/entered", branch: "entered", state: .running))
        await hook(.permissionRequest, reason: .permission, call: "one", on: platform)
        await hook(.postToolUse, call: "one", worktree: "/repo/entered", on: platform)
        #expect(try !isWaiting(platform))

        await hook(.permissionRequest, reason: .permission, call: "two", worktree: "/repo/entered", on: platform)
        #expect(try isWaiting(platform))
        #expect(platform.state.repos[0].worktrees[1].attention == nil)
        await hook(.userPromptSubmit, worktree: "/repo/entered", on: platform)
        #expect(try !isWaiting(platform))
    }

    private func permission(_ platform: Platform, askedAt: Date? = nil) -> TeamHookRequest {
        TeamHookRequest(callerWorktree: "/repo", callerAgentID: "agent", runtime: .claude, event: .permissionRequest,
                        sessionID: "session", paneSessionName: platform.paneSession, attentionReason: .permission,
                        toolCall: "asked", promptID: UUID(), askedAt: askedAt)
    }

    /// A busy pane hides its open request from Needs Attention.
    @Test func siblingProgressDoesNotReportTheWaitingPaneBusy() async throws {
        let platform = try Platform()
        await hook(.permissionRequest, reason: .permission, call: "asked", on: platform)
        await hook(.postToolUse, call: "sibling", on: platform)
        #expect(platform.liveness.map(\.0) == [.permissionRequest])
        await hook(.postToolUse, call: "asked", on: platform)
        #expect(platform.liveness.map(\.0) == [.permissionRequest, .postToolUse])
    }

    /// Antigravity reports this Stop while its own question can still wait.
    @Test func stopThatKeepsThePromptDoesNotReportItsPaneBusy() async throws {
        let platform = try Platform()
        await hook(.permissionRequest, reason: .question, call: "asked", runtime: .antigravity, on: platform)
        await hook(.stop, runtime: .antigravity, subagentsRunning: true, on: platform)
        #expect(try isWaiting(platform))
        #expect(platform.liveness.map(\.0) == [.permissionRequest])
        await hook(.stop, runtime: .antigravity, on: platform)
        #expect(try !isWaiting(platform))
        #expect(platform.liveness.map(\.0) == [.permissionRequest, .stop])
    }

    /// A busy host can handle a request after a notification that came later.
    @Test func delayedPromptReplacesOnlyAnOlderOneBehindANotification() async throws {
        let platform = try Platform()
        let start = Date().addingTimeInterval(-60)
        func ask(_ session: String, at date: Date) async {
            _ = await ControlRequestCore.handleRequest(.teamHook(TeamHookRequest(
                callerWorktree: "/repo", callerAgentID: session, runtime: .claude, event: .permissionRequest,
                sessionID: session, paneSessionName: platform.paneSession, attentionReason: .permission,
                toolCall: "asked", promptID: UUID(), askedAt: date)), platform: platform)
        }
        func open() throws -> [String?] {
            try #require(platform.state.repos[0].worktrees[0].paneAttention[slot(platform)]).openItems.map(\.providerSessionKey)
        }
        await ask("first", at: start.addingTimeInterval(10))
        platform.state.repos[0].worktrees[0].setAttention(
            Attention(text: "Look", timestamp: start.addingTimeInterval(30), source: .userNotify), pane: try slot(platform))
        #expect(try open() == [nil, "claude:session:first"])
        await ask("second", at: start.addingTimeInterval(20))
        #expect(try open() == [nil, "claude:session:second"])
        await ask("third", at: start)
        #expect(try open() == [nil, "claude:session:second"])
    }

    @Test func promptFromAnotherDirectoryReportsItsPaneWaiting() async throws {
        let platform = try Platform()
        platform.state.repos[0].worktrees.append(WorktreeEntry(path: "/repo/entered", branch: "entered", state: .running))
        await hook(.userPromptSubmit, on: platform)
        await hook(.postToolUse, call: "other", worktree: "/repo/entered", on: platform)
        await hook(.permissionRequest, reason: .permission, call: "asked", worktree: "/repo/entered", on: platform)
        #expect(platform.liveness.map(\.0) == [.userPromptSubmit, .permissionRequest])
    }

    @Test func dismissedPromptIsNotRaisedByItsSecondDelivery() async throws {
        let platform = try Platform()
        let request = permission(platform)
        _ = await ControlRequestCore.handleRequest(.teamHook(request), platform: platform)
        platform.state.applyUserClear(path: "/repo", paneSessionName: platform.paneSession)
        let raisedAgain = platform.state.applyPromptHook(request) != nil
        #expect(!raisedAgain)
        #expect(await !isListed(platform))
        #expect(try isWaiting(platform))
        await hook(.postToolUse, call: "asked", on: platform)
        #expect(try !isWaiting(platform))
    }

    /// The queue keeps the batch's own time, which is earlier than the busy host's.
    @Test func promptHandledAfterItsBatchStillEndsWithIt() async throws {
        let platform = try Platform()
        let asked = Date().addingTimeInterval(-10)
        _ = await ControlRequestCore.handleRequest(.teamHook(permission(platform, askedAt: asked)), platform: platform)
        #expect(try isWaiting(platform))
        let batch = TeamHookRequest(callerWorktree: "/repo", runtime: .claude, event: .permissionRequest,
                                    sessionID: "session", paneSessionName: platform.paneSession, endsPrompts: true)
        platform.state.applyPromptHook(batch, at: asked.addingTimeInterval(1))
        #expect(try !isWaiting(platform))
    }

    @Test(arguments: [true, false])
    func managedAgentStopsWaitingAfterADeclinedPrompt(stopped: Bool) async throws {
        let platform = try Platform()
        var agent = ManagedAgent(name: "Claude", provider: .claude, parent: nil)
        agent.paneSlotID = try slot(platform)
        agent.nativeAgentID = "agent"
        agent.providerSessionID = "session"
        _ = agent.observeWaiting(false)
        platform.state.repos[0].worktrees[0].agents = [agent]
        await hook(.permissionRequest, reason: .permission, call: "asked", on: platform)
        #expect(platform.state.repos[0].worktrees[0].agents.first?.status == .waiting)
        if stopped {
            await hook(.stop, on: platform)
        } else {
            // The CLI's PostToolBatch message carries no agent ID.
            await hook(.permissionRequest, endsPrompts: true, agent: nil, on: platform)
        }
        #expect(platform.state.repos[0].worktrees[0].agents.first?.status == .running)
    }

    @Test func managedAgentWaitsWithItsPrompt() async throws {
        let platform = try Platform()
        var agent = ManagedAgent(name: "Claude", provider: .claude, parent: nil)
        agent.paneSlotID = try slot(platform)
        agent.nativeAgentID = "agent"
        _ = agent.observeWaiting(false)
        platform.state.repos[0].worktrees[0].agents = [agent]
        func status() -> ManagedAgent.Status? { platform.state.repos[0].worktrees[0].agents.first?.status }
        await hook(.permissionRequest, reason: .permission, call: "asked", on: platform)
        #expect(status() == .waiting)
        await hook(.postToolUse, call: "sibling", on: platform)
        #expect(status() == .waiting)
        await hook(.permissionRequest, endsPrompts: true, on: platform)
        #expect(status() == .running)
    }
}
