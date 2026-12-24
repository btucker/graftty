import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

/// Claude runs PermissionRequest inside subagents with the parent's session ID
/// plus `agent_id`, so the prompt needs an owner of its own.
@MainActor
@Suite("Subagent permission prompts reach Attention")
struct SubagentAttentionTests {
    private func hook(_ event: TeamHookEvent, reason: AgentHookAttentionReason? = nil, subagent: String? = nil,
                      call: String? = nil, subagentsRunning: Bool = false, session: String = "session",
                      stopHookActive: Bool = true, contextRequired: Bool? = nil, agentsInFlight: Bool? = nil,
                      runtime: TeamHookRuntime = .claude, worktree: String = "/repo",
                      on platform: ControlRequestCoreTests.RecordingPlatform) async {
        _ = await ControlRequestCore.handleRequest(.teamHook(
            callerWorktree: worktree, callerAgentID: "claude-parent", runtime: runtime, event: event,
            sessionID: session, paneSessionName: platform.paneSession, attentionReason: subagent == nil ? reason : nil,
            stopHookActive: stopHookActive, subagentsRunning: subagentsRunning, contextRequired: contextRequired,
            subagentID: subagent, subagentToolCall: call, subagentAttentionReason: subagent == nil ? nil : reason,
            agentsInFlight: agentsInFlight), platform: platform)
    }

    private func listed(_ platform: ControlRequestCoreTests.RecordingPlatform) async throws -> [AttentionListItem] {
        let response = await ControlRequestCore.handleRequest(
            .listAttention(worktree: "/repo", project: nil, remote: nil, localOnly: true), platform: platform)
        guard case .attentionList(let items)? = response else {
            Issue.record("expected attentionList")
            return []
        }
        return items
    }

    @Test("@spec AGENT-3.61: When a permission prompt surfaces inside a Claude subagent, the application shall raise needs-input attention on the parent session's pane and show that pane as waiting, keep the attention while the parent, another subagent, or another of that subagent's tool calls makes progress, and clear it when the prompted tool call or its subagent finishes, the parent stops with no subagent, teammate, or workflow running, or a different Claude session starts in that pane.")
    func subagentPromptOutlivesOtherProgress() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        await hook(.permissionRequest, reason: .permission, subagent: "sub-a", on: platform)
        #expect(try await listed(platform).map(\.paneID) == [platform.paneSession])
        #expect(platform.notifications.count == 1)
        #expect(platform.stateChanges == 1)

        await hook(.postToolUse, on: platform)
        await hook(.postToolUse, subagent: "sub-b", on: platform)
        await hook(.stop, subagentsRunning: true, on: platform)
        #expect(try await listed(platform).count == 1)

        await hook(.postToolUse, subagent: "sub-a", on: platform)
        #expect(try await listed(platform).isEmpty)
    }

    /// A denied or cancelled call runs no PostToolUse. SubagentStop is the next hook that proves
    /// nobody waits, because the parent's Stop clears nothing while another agent runs.
    @Test func finishedSubagentClearsItsDeniedPrompt() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        await hook(.permissionRequest, reason: .permission, subagent: "sub-a", call: "denied", on: platform)
        await hook(.stop, subagentsRunning: true, on: platform)
        await hook(.postToolUseFailure, subagent: "sub-b", on: platform)
        #expect(try await listed(platform).count == 1)
        await hook(.postToolUseFailure, subagent: "sub-a", on: platform)
        #expect(try await listed(platform).isEmpty)
    }

    /// Claude may exempt a subagent from SubagentStop, as it does for web-fetch.
    @Test func parentStopClearsAFinishedSubagentsPrompt() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        await hook(.permissionRequest, reason: .permission, subagent: "sub-a", on: platform)
        await hook(.stop, agentsInFlight: true, on: platform)
        #expect(try await listed(platform).count == 1, "A teammate or workflow agent can still own the prompt")
        await hook(.stop, on: platform)
        #expect(platform.state.repos[0].worktrees[0].paneAttention.isEmpty)
    }

    /// Claude runs reads in parallel, so a sibling can finish while the prompt is still open.
    @Test func parallelToolCallKeepsTheOpenPrompt() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        await hook(.permissionRequest, reason: .permission, subagent: "sub-a", call: "read-outside", on: platform)
        await hook(.postToolUse, subagent: "sub-a", call: "read-inside", on: platform)
        #expect(try await listed(platform).count == 1)
        await hook(.postToolUse, subagent: "sub-a", call: "read-outside", on: platform)
        #expect(try await listed(platform).isEmpty)
    }

    /// Claude shows queued dialogs in order, so the last prompt raised is the last one answered.
    @Test func secondParallelPromptOutlivesTheFirst() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        await hook(.permissionRequest, reason: .permission, subagent: "sub-a", call: "first", on: platform)
        await hook(.permissionRequest, reason: .permission, subagent: "sub-a", call: "second", on: platform)
        await hook(.postToolUse, subagent: "sub-a", call: "first", on: platform)
        #expect(try await listed(platform).count == 1)
        await hook(.postToolUseFailure, subagent: "sub-a", call: "second", on: platform)
        #expect(try await listed(platform).isEmpty)
    }

    /// The parent's own hooks report busy while its subagent waits, and Needs you skips busy panes.
    @Test func openPromptShowsThePaneAsWaiting() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        func pane() throws -> SidebarActivityItem {
            let repo = platform.state.repos[0]
            let row = WorktreePanes(entry: repo.worktrees[0], repo: repo, inputs: .init(
                origin: nil, projectID: "p", displayName: "repo", liveness: [platform.paneSession: .busy]))
            return try #require(SidebarProjection.activity([row]).first { $0.paneID == platform.paneSession })
        }
        await hook(.permissionRequest, reason: .permission, subagent: "sub-a", call: "one", on: platform)
        #expect(try pane().needsAttention)
        #expect(try pane().isBusy == false)
        await hook(.postToolUse, subagent: "sub-a", call: "one", on: platform)
        #expect(try pane().isBusy)
        await hook(.permissionRequest, reason: .permission, on: platform)
        #expect(try pane().isBusy, "The parent's own prompt already updates liveness")
    }

    /// `/clear` ends the session whose Stop would have cleared the prompt.
    @Test func newSessionInThePaneClearsTheOldSessionsPrompt() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        await hook(.permissionRequest, reason: .permission, subagent: "sub-a", call: "one", on: platform)
        await hook(.sessionStart, on: platform)
        #expect(try await listed(platform).count == 1, "Compaction keeps the session and its subagents")
        await hook(.sessionStart, session: "new", runtime: .codex, on: platform)
        #expect(try await listed(platform).count == 1, "Another provider does not replace the Claude session")
        await hook(.sessionStart, session: "new", on: platform)
        #expect(try await listed(platform).isEmpty)
    }

    /// `cd` and EnterWorktree move the parent's hooks to another worktree. Its subagents'
    /// prompts stay in the worktree where the session started, which owns the pane.
    @Test(arguments: [TeamHookEvent.stop, .sessionStart])
    func parentInAnotherWorktreeClearsThePrompt(event: TeamHookEvent) async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        platform.state.repos[0].worktrees.append(WorktreeEntry(path: "/repo/entered", branch: "entered", state: .running))
        await hook(.permissionRequest, reason: .permission, subagent: "sub-a", call: "one", on: platform)
        #expect(platform.state.repos[0].worktrees[0].paneAttention.count == 1)
        await hook(event, session: event == .stop ? "session" : "new", worktree: "/repo/entered", on: platform)
        #expect(platform.state.repos[0].worktrees[0].paneAttention.isEmpty)
    }

    /// No later hook from a terminated session can clear a prompt that no pane owns.
    @Test func terminatedAgentTakesItsSubagentsWorktreePromptAlong() throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let slot = try #require(platform.state.repos[0].worktrees[0].splitTree.allLeaves.first)
        var agent = ManagedAgent(name: "Claude", provider: .claude, parent: nil)
        agent.paneSlotID = slot
        agent.paneSessionID = platform.state.repos[0].worktrees[0].paneSessions[slot]
        let session = UUID().uuidString.lowercased()
        agent.providerSessionID = session
        _ = agent.observeWaiting(false)
        platform.state.repos[0].worktrees[0].agents = [agent]
        for (owner, isCleared) in [("other", false), (session, true)] {
            platform.state.repos[0].worktrees[0].attention = nil
            _ = platform.state.recordAgentAttention(callerPath: "/repo", callerAgentID: nil, runtime: .claude,
                reason: .permission, sessionID: owner, paneSessionName: nil, subagentID: "sub-a", toolCall: "one")
            var worktree = platform.state.repos[0].worktrees[0]
            #expect(worktree.attention != nil)
            try worktree.recordTermination(agent)
            #expect((worktree.attention == nil) == isCleared)
        }
    }

    @Test func stopThatRequestsARecapStillSavesTheClearedPrompt() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        await hook(.permissionRequest, reason: .permission, subagent: "sub-a", call: "one", on: platform)
        let saves = platform.stateChanges
        await hook(.stop, stopHookActive: false, contextRequired: true, on: platform)
        #expect(platform.state.repos[0].worktrees[0].lastAgentStop == nil, "The Stop asked for a recap")
        #expect(platform.state.repos[0].worktrees[0].paneAttention.isEmpty)
        #expect(platform.stateChanges == saves + 1)
    }

    @Test func subagentHooksDoNotReportParentActivity() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        await hook(.permissionRequest, reason: .permission, subagent: "sub-a", on: platform)
        await hook(.postToolUse, subagent: "sub-a", on: platform)
        #expect(platform.liveness.isEmpty)
        #expect(platform.state.repos[0].worktrees[0].agents.isEmpty)
        #expect(platform.state.repos[0].worktrees[0].agentProgressTimes.isEmpty)
    }

    @Test func onlyAttentionHooksAreForwardedForSubagents() {
        let payload: [String: Any] = ["session_id": "session", "agent_id": "sub-a"]
        func forwarded(_ event: TeamHookEvent, _ reason: AgentHookAttentionReason? = nil,
                       runtime: TeamHookRuntime = .claude, payload: [String: Any]) -> String? {
            AgentStopHookFilter.attentionSubagentID(runtime: runtime, event: event, reason: reason, stdinJSON: payload)
        }
        #expect(forwarded(.permissionRequest, .permission, payload: payload) == "sub-a")
        #expect(forwarded(.postToolUse, payload: payload) == "sub-a")
        #expect(forwarded(.postToolUseFailure, payload: payload) == "sub-a")
        #expect(forwarded(.stop, payload: payload) == "sub-a")
        for event: TeamHookEvent in [.sessionStart, .userPromptSubmit, .preToolUse] {
            #expect(forwarded(event, payload: payload) == nil)
        }
        // A teammate's plan goes to the lead agent, so its ExitPlanMode call asks the user nothing.
        // Claude runs PermissionRequest as well when a plan or a question does reach the user.
        #expect(forwarded(.preToolUse, .planReview, payload: payload) == nil)
        #expect(forwarded(.permissionRequest, .planReview, payload: payload) == "sub-a")
        #expect(forwarded(.permissionRequest, .permission, payload: ["session_id": "session"]) == nil)
        #expect(forwarded(.postToolUse, runtime: .codex, payload: payload) == nil)
    }

    @Test func subagentIDSurvivesTheWire() throws {
        let request = TeamHookRequest(callerWorktree: "/repo", runtime: .claude, event: .permissionRequest,
                                      sessionID: "session", paneSessionName: nil, subagentID: "sub-a",
                                      subagentToolCall: "call", subagentAttentionReason: .question, agentsInFlight: true)
        let data = try JSONEncoder().encode(request)
        #expect(try JSONDecoder().decode(TeamHookRequest.self, from: data) == request)
    }
}
