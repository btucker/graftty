import Foundation
import Testing
@testable import GrafttyKit

@Suite("""
@spec TEAM-9.1: When a Stop-event hook command (`graftty team hook \
<runtime> stop`) is invoked and the JSON the runtime wrote to the \
hook's stdin contains an `agent_id` string — Claude Code's marker that \
this Stop fired inside a Task subagent context rather than for a \
top-level agent turn — the CLI shall short-circuit before doing any \
per-Stop work: the only `teamHook` socket message it may send is one \
that clears that subagent's own permission prompts. Without this \
filter, every Task subagent end can start redundant lifecycle work \
while the top-level agent is still working.
""")
struct AgentStopHookFilterTests {
    @Test func subagentStopIsDetectedWhenAgentIdIsPresent() {
        let payload: [String: Any] = [
            "hook_event_name": "Stop",
            "session_id": "abc",
            "agent_id": "subagent-uuid",
            "agent_type": "Explore",
        ]
        #expect(AgentStopHookFilter.isSubagentStop(stdinJSON: payload))
    }

    @Test func mainAgentStopIsNotDetectedAsSubagentWhenAgentIdIsAbsent() {
        let payload: [String: Any] = [
            "hook_event_name": "Stop",
            "session_id": "abc",
        ]
        #expect(!AgentStopHookFilter.isSubagentStop(stdinJSON: payload))
    }

    /// Graftty registers SubagentStop with the Stop command, so it must never pass for the parent's Stop.
    @Test func subagentStopEventIsDetectedWithoutAnAgentID() {
        #expect(AgentStopHookFilter.isSubagentStop(stdinJSON: ["hook_event_name": "SubagentStop", "session_id": "abc"]))
    }

    @Test func nonStringAgentIdDoesNotCountAsSubagent() {
        let payload: [String: Any] = [
            "agent_id": NSNull(),
            "session_id": "abc",
        ]
        #expect(!AgentStopHookFilter.isSubagentStop(stdinJSON: payload))
    }
}

@Suite("Claude Stop payloads report background subagents still in flight")
struct ClaudeRunningSubagentDetectionTests {
    @Test func runningSubagentIsDetected() {
        let payload: [String: Any] = ["background_tasks": [
            ["id": "t1", "type": "shell", "status": "running", "command": "npm run dev"],
            ["id": "t2", "type": "subagent", "status": "running", "agent_type": "Explore"],
        ]]
        #expect(AgentStopHookFilter.hasRunningSubagent(stdinJSON: payload))
    }

    @Test func malformedSiblingEntryDoesNotHideASubagent() {
        let payload: [String: Any] = ["background_tasks": [NSNull(), ["type": "subagent", "status": "running"]]]
        #expect(AgentStopHookFilter.hasRunningSubagent(stdinJSON: payload))
    }

    @Test func otherBackgroundWorkIsNotASubagent() {
        let payloads: [[String: Any]] = [
            [:],
            ["background_tasks": []],
            ["background_tasks": NSNull()],
            ["background_tasks": "invalid"],
            ["background_tasks": [["type": "shell", "status": "running"], ["type": "monitor", "status": "running"]]],
            ["background_tasks": [], "session_crons": [["id": "c1", "recurring": true]]],
        ]
        for payload in payloads {
            #expect(!AgentStopHookFilter.hasRunningSubagent(stdinJSON: payload))
            #expect(AgentStopHookFilter.hasAgentInFlight(stdinJSON: payload) != true)
        }
    }

    @Test func missingRegistryIsNotAnEmptyRegistry() {
        #expect(AgentStopHookFilter.hasAgentInFlight(stdinJSON: [:]) == nil)
        #expect(AgentStopHookFilter.hasAgentInFlight(stdinJSON: ["background_tasks": [NSNull()]]) == nil)
        #expect(AgentStopHookFilter.hasAgentInFlight(stdinJSON: ["background_tasks": []]) == false)
    }

    @Test func teammatesAndWorkflowsCanStillOwnAPrompt() {
        for (type, isSubagent) in [("subagent", true), ("teammate", false), ("workflow", false)] {
            let payload: [String: Any] = ["background_tasks": [["type": type, "status": "running"]]]
            #expect(AgentStopHookFilter.hasAgentInFlight(stdinJSON: payload) == true)
            #expect(AgentStopHookFilter.hasRunningSubagent(stdinJSON: payload) == isSubagent)
        }
    }
}

@Suite("A PermissionRequest pairs with the PostToolUse of the same call")
struct ClaudeToolCallKeyTests {
    private func key(_ json: String) throws -> String? {
        AgentStopHookFilter.toolCallKey(stdinJSON: try #require(
            JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]))
    }

    /// Payload shapes captured from Claude Code 2.1.357.
    @Test func sameCallMatchesWithoutAToolUseID() throws {
        let request = try key(#"{"hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"touch a","description":"Make a"},"permission_suggestions":[]}"#)
        #expect(request != nil)
        #expect(try key(#"{"hook_event_name":"PostToolUse","tool_use_id":"toolu_1","tool_name":"Bash","tool_input":{"description":"Make a","command":"touch a"},"tool_response":{},"duration_ms":4}"#) == request)
        #expect(try key(#"{"tool_name":"Bash","tool_input":{"command":"touch b","description":"Make a"}}"#) != request)
        #expect(try key(#"{"tool_name":"Monitor","tool_input":{"command":"touch a","description":"Make a"}}"#) != request)
        #expect(try key(#"{"hook_event_name":"Stop"}"#) == nil)
    }

    /// Approval can change the input, for example when the user edits the proposed diff.
    @Test func approvalThatChangesTheInputStillMatches() throws {
        #expect(try key(#"{"tool_name":"Edit","tool_input":{"file_path":"/a","old_string":"x","new_string":"y"}}"#)
            == key(#"{"tool_name":"Edit","tool_input":{"file_path":"/a","old_string":"x","new_string":"z","replace_all":false}}"#))
        #expect(try key(#"{"tool_name":"Edit","tool_input":{"file_path":"/a"}}"#)
            != key(#"{"tool_name":"Edit","tool_input":{"file_path":"/b"}}"#))
        #expect(try key(#"{"tool_name":"mcp__files__run","tool_input":{"command":"create","path":"/a"}}"#)
            != key(#"{"tool_name":"mcp__files__run","tool_input":{"command":"create","path":"/b"}}"#))
    }

    @Test func answeredQuestionMatchesItsPrompt() throws {
        #expect(try key(#"{"tool_name":"AskUserQuestion","tool_input":{"questions":[]}}"#)
            == key(#"{"tool_name":"AskUserQuestion","tool_input":{"questions":[],"answers":{"Ship?":"Yes"}}}"#))
    }

    @Test("A question and its answer name the same tool call for every provider", arguments: [
        ("tool_name", "AskUserQuestion"), ("tool_name", "request_user_input"), ("toolCall", "ask_question"),
    ])
    func questionKeepsItsToolCall(field: String, tool: String) {
        func key(_ tool: String, answered: Bool) -> String? {
            let input: [String: Any] = answered ? ["questions": [], "answers": ["a": "b"]] : ["questions": []]
            let payload: [String: Any] = field == "toolCall"
                ? ["toolCall": ["name": tool, "args": input]] : ["tool_name": tool, "tool_input": input]
            return AgentStopHookFilter.toolCallKey(stdinJSON: payload)
        }
        #expect(key(tool, answered: false) != nil)
        #expect(key(tool, answered: false) == key(tool, answered: true))
        #expect(key(tool, answered: false) != key("Read", answered: false))
    }
}
