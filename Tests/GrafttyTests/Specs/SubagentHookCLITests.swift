import Foundation
import GrafttyKit
import Testing
@testable import GrafttyCLI

@Suite("Subagent hooks send only their own prompt (AGENT-3.61)")
struct SubagentHookCLITests {
    private func message(_ event: TeamHookEvent, reason: AgentHookAttentionReason? = nil,
                         projectDirectory: String? = "/repo", currentDirectory: String = "/repo/.claude/worktrees/agent-1",
                         tracked: Set<String> = ["/repo", "/repo/.claude/worktrees/agent-1"],
                         payload: [String: Any] = ["agent_id": "sub-a", "tool_name": "Bash", "tool_input": ["command": "touch a"]])
        throws -> TeamHookRequest? {
        let sent = TeamHook.subagentAttentionMessage(
            runtime: .claude, event: event, attentionReason: reason,
            payload: payload,
            sessionID: "session", paneSessionName: "pane", projectDirectory: projectDirectory,
            currentDirectory: currentDirectory, resolveWorktree: { tracked.contains($0) ? $0 : nil })
        guard let sent else { return nil }
        guard case .teamHook(let request) = sent else {
            Issue.record("expected teamHook")
            return nil
        }
        return request
    }

    @Test func isolatedSubagentReportsToTheSessionsWorktree() throws {
        #expect(try message(.permissionRequest, reason: .permission)?.callerWorktree == "/repo")
        #expect(try message(.permissionRequest, reason: .permission, tracked: ["/repo"])?.callerWorktree == "/repo")
        #expect(try message(.permissionRequest, reason: .permission, projectDirectory: nil,
                            currentDirectory: "/repo")?.callerWorktree == "/repo")
        #expect(try message(.permissionRequest, reason: .permission, tracked: []) == nil)
    }

    /// A host that predates subagent prompts would answer the parent's PostToolUse with
    /// queued team messages and mark them read, and this hook never delivers them.
    @Test func finishedToolNeverAsksAnOlderHostForTeamMessages() throws {
        let prompt = try #require(try message(.permissionRequest, reason: .permission))
        let finished = try #require(try message(.postToolUse))
        #expect(prompt.event == .permissionRequest)
        #expect(ControlRequestCore.isAttentionOnlyTeamHook(runtime: .claude, event: prompt.event))
        #expect(ControlRequestCore.isAttentionOnlyTeamHook(runtime: .claude, event: finished.event))
        #expect(AgentHookAttentionTransition.action(event: finished.event, reason: finished.attentionReason) == .clear)
        #expect(prompt.subagentToolCall != nil)
        #expect(finished.subagentToolCall == prompt.subagentToolCall)
    }

    /// Never forwarded as a Stop, which would end the parent's turn.
    @Test func finishedSubagentClearsAllItsPrompts() throws {
        let sent = try #require(try message(.stop, payload: ["hook_event_name": "SubagentStop", "agent_id": "sub-a"]))
        #expect(sent.event == .postToolUseFailure)
        #expect(sent.subagentID == "sub-a")
        #expect(sent.subagentToolCall == nil)
        #expect(try message(.stop, payload: ["hook_event_name": "SubagentStop"]) == nil)
    }
}
