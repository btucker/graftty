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
                      subagentsRunning: Bool = false,
                      on platform: ControlRequestCoreTests.RecordingPlatform) async {
        _ = await ControlRequestCore.handleRequest(.teamHook(
            callerWorktree: "/repo", callerAgentID: "claude-parent", runtime: .claude, event: event,
            sessionID: "session", paneSessionName: platform.paneSession, attentionReason: reason,
            stopHookActive: true, subagentsRunning: subagentsRunning, subagentID: subagent), platform: platform)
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

    @Test("@spec AGENT-3.61: When a permission prompt surfaces inside a Claude subagent, the application shall raise needs-input attention on the parent session's pane, keep it while the parent or another subagent makes progress, and clear it when that subagent makes progress or the parent stops with no subagents running.")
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

    /// A denied call runs no PostToolUse, and the subagent may simply finish.
    @Test func parentStopClearsAFinishedSubagentsPrompt() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        await hook(.permissionRequest, reason: .permission, subagent: "sub-a", on: platform)
        await hook(.stop, on: platform)
        #expect(platform.state.repos[0].worktrees[0].paneAttention.isEmpty)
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
        for event: TeamHookEvent in [.stop, .sessionStart, .userPromptSubmit, .preToolUse] {
            #expect(forwarded(event, payload: payload) == nil)
        }
        #expect(forwarded(.permissionRequest, .permission, payload: ["session_id": "session"]) == nil)
        #expect(forwarded(.postToolUse, runtime: .codex, payload: payload) == nil)
    }

    @Test func subagentIDSurvivesTheWire() throws {
        let request = TeamHookRequest(callerWorktree: "/repo", runtime: .claude, event: .permissionRequest,
                                      sessionID: "session", paneSessionName: nil, subagentID: "sub-a")
        let data = try JSONEncoder().encode(request)
        #expect(try JSONDecoder().decode(TeamHookRequest.self, from: data) == request)
    }
}
