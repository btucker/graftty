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
        let sent = TeamHook.promptOnlyMessage(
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

    /// A host that predates subagent prompts takes these hooks for the parent's. There, any tool
    /// event clears the parent's own question and marks it busy, and PostToolUse also marks
    /// queued team messages read. The app can be older than the CLI until it restarts.
    @MainActor
    @Test func olderHostIgnoresSubagentHooks() throws {
        for sent in [try message(.permissionRequest, reason: .permission), try message(.postToolUse),
                     try message(.postToolUseFailure), try message(.stop)] {
            let sent = try #require(sent)
            #expect(ControlRequestCore.isAttentionOnlyTeamHook(runtime: .claude, event: sent.event))
            #expect(AgentHookAttentionTransition.action(event: sent.event, reason: sent.attentionReason) == AgentHookAttentionAction.none)
            let liveness = ClaudeSessionRegistry()
            liveness.recordHook(runtime: .claude, event: sent.event, sessionID: "session", paneSessionName: "pane",
                                attentionReason: sent.attentionReason)
            #expect(liveness.livenessBySession.isEmpty)
        }
    }

    @Test func promptNamesItsAction() throws {
        #expect(try message(.permissionRequest, reason: .permission)?.attentionAction == "run touch a")
        #expect(try message(.permissionRequest, reason: .question)?.attentionAction == nil)
        #expect(try message(.postToolUse)?.attentionAction == nil)
    }

    @Test func finishedToolCarriesItsPromptsKey() throws {
        let prompt = try #require(try message(.permissionRequest, reason: .permission))
        let finished = try #require(try message(.postToolUse))
        #expect(prompt.subagentAttentionReason == .permission)
        #expect(finished.subagentAttentionReason == nil)
        #expect(prompt.subagentToolCall != nil)
        #expect(finished.subagentToolCall == prompt.subagentToolCall)
    }

    /// Claude ends a batch once every call in it has finished or been denied, and
    /// a denied call sends no PostToolUse, so the batch settles all of its prompts.
    @Test func finishedBatchClearsItsDeniedPrompt() throws {
        let sent = try #require(try message(.postToolUse, payload: [
            "hook_event_name": "PostToolBatch", "agent_id": "sub-a",
            "tool_calls": [["tool_name": "Bash", "tool_input": ["command": "touch a"]]]]))
        #expect(sent.subagentAttentionReason == nil)
        #expect(sent.subagentID == "sub-a")
        #expect(sent.subagentToolCall == nil)
    }

    /// The full hook would deliver team messages twice.
    @Test func parentBatchOnlyEndsTheParentsPrompts() throws {
        let payload: [String: Any] = ["hook_event_name": "PostToolBatch", "session_id": "session"]
        #expect(AgentStopHookFilter.isSubagentStop(stdinJSON: payload))
        let sent = try #require(try message(.postToolUse, payload: payload))
        #expect(sent.endsPrompts == true)
        #expect(sent.subagentID == nil)
        #expect(sent.event == .permissionRequest)
        #expect(sent.attentionReason == nil)
    }

    /// Never forwarded as a Stop, which would end the parent's turn.
    @Test func finishedSubagentClearsAllItsPrompts() throws {
        let sent = try #require(try message(.stop, payload: ["hook_event_name": "SubagentStop", "agent_id": "sub-a"]))
        #expect(sent.subagentAttentionReason == nil)
        #expect(sent.subagentID == "sub-a")
        #expect(sent.subagentToolCall == nil)
        #expect(try message(.stop, payload: ["hook_event_name": "SubagentStop"]) == nil)
    }
}
