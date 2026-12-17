import Foundation
import GrafttyKit
import Testing
@testable import GrafttyCLI

struct AntigravityHookTests {
    @Test("@spec AGENT-6.257: When Antigravity invokes ask_question, the application shall raise Needs Attention for the conversation and clear it when the tool finishes.")
    func questionHooks() throws {
        let sessionID = UUID().uuidString
        var payload: [String: Any] = ["conversationId": sessionID, "toolCall": ["name": "ask_question"]]
        for event in [TeamHookEvent.preToolUse, .postToolUse] {
            let hook = try #require(AntigravityHook(event: event, payload: payload))
            #expect(hook.sessionID == sessionID)
            let reason = AgentHookAttentionClassifier.reason(runtime: .antigravity, event: event, stdinJSON: payload)
            let action = AgentHookAttentionTransition.action(event: event, reason: reason)
            #expect(action == (event == .preToolUse ? .record(.question) : .clear))
        }
        payload["toolCall"] = ["name": "run_command"]
        #expect(AntigravityHook(event: .postToolUse, payload: payload) == nil)
    }

    @Test("@spec AGENT-6.167: When Antigravity sends a lifecycle hook, the application shall use its conversation ID, treat the first model invocation (or the first hook observed for an unregistered process) as a turn start, keep later invocations reporting busy activity without re-injecting turn-start context, survive binary replacement by matching process name, and keep the worktree busy until Antigravity reports that its background work has finished.")
    func readsNativeLifecycle() throws {
        let sessionID = UUID().uuidString
        let start = try #require(AntigravityHook(event: .sessionStart, payload: [
            "conversationId": sessionID, "cwd": "/repo/wt", "workspacePaths": ["/repo"]
        ]))
        #expect(start.sessionID == sessionID)
        #expect(start.workingDirectory == "/repo/wt")
        #expect(start.effectiveEvent(registration: .newlyRegistered) == .sessionStart)
        let fallback = try #require(AntigravityHook(event: .sessionStart, payload: [
            "conversationId": sessionID, "cwd": "", "workspacePaths": ["/repo/fallback"]
        ]))
        #expect(fallback.workingDirectory == "/repo/fallback")
        let payload: [String: Any] = ["conversationId": sessionID, "lastUserInput": "Continue", "invocationNum": 0]
        let firstTurn = try #require(AntigravityHook(event: .userPromptSubmit, payload: payload))
        #expect(firstTurn.prompt == "Continue")
        #expect(firstTurn.effectiveEvent(registration: .alreadyRegistered) == .userPromptSubmit)
        #expect(firstTurn.effectiveEvent(registration: .unavailable) == .userPromptSubmit)
        // Protojson omits zero-valued proto3 integers, so invocation 0 arrives without `invocationNum`.
        let omittedInvocation: [String: Any] = ["conversationId": sessionID, "lastUserInput": "Start"]
        let omittedTurn = try #require(AntigravityHook(event: .userPromptSubmit, payload: omittedInvocation))
        #expect(omittedTurn.prompt == "Start")
        #expect(omittedTurn.effectiveEvent(registration: .alreadyRegistered) == .userPromptSubmit)
        // Later invocations in an active turn keep the worktree busy (.preToolUse) without re-recording the prompt,
        // while a newly registered process whose startup missed invocation 0 promotes its first observed hook to turn start.
        var later = payload
        later["invocationNum"] = 1
        let midTurn = try #require(AntigravityHook(event: .userPromptSubmit, payload: later))
        #expect(midTurn.prompt == nil)
        #expect(midTurn.effectiveEvent(registration: .alreadyRegistered) == .preToolUse)
        #expect(midTurn.effectiveEvent(registration: .unavailable) == .preToolUse)
        #expect(midTurn.effectiveEvent(registration: .newlyRegistered) == .userPromptSubmit)
        // Presence registration promotes the first hook for a live AGY process once and does not let
        // subagent conversation IDs in the same process thrash presence or re-trigger turn start.
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-agy-presence-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let storage = TeamPresenceStorage(rootDirectory: tempRoot)
        let firstReg = midTurn.register(
            worktree: "/repo/wt", pane: "pane-1", pid: 4242, teamID: "team-1",
            startTimeMicroseconds: 1000, storage: storage, bindTransport: { nil }
        )
        #expect(firstReg == .newlyRegistered)
        let secondReg = midTurn.register(
            worktree: "/repo/wt", pane: "pane-1", pid: 4242, teamID: "team-1",
            startTimeMicroseconds: 1000, storage: storage, bindTransport: { nil }
        )
        #expect(secondReg == .alreadyRegistered)
        let subagentID = UUID().uuidString
        let subagentMidTurn = try #require(AntigravityHook(event: .userPromptSubmit, payload: [
            "conversationId": subagentID, "invocationNum": 1
        ]))
        let subagentReg = subagentMidTurn.register(
            worktree: "/repo/wt", pane: "pane-1", pid: 4242, teamID: "team-1",
            startTimeMicroseconds: 1000, storage: storage, bindTransport: { nil }
        )
        #expect(subagentReg == .alreadyRegistered)
        let stored = try storage.read(teamID: "team-1", worktree: "/repo/wt", runtime: .antigravity, paneSessionName: "pane-1")
        #expect(stored?.runtimeSessionID == sessionID)
        // Binary replacement during auto-update can unlink or rename the executable on disk; process name still matches.
        #expect(AntigravityHook.matchesProviderProcess(executablePath: "/Users/me/.local/bin/agy", processName: nil))
        #expect(AntigravityHook.matchesProviderProcess(executablePath: "/Users/me/.local/bin/agy.old", processName: nil))
        #expect(AntigravityHook.matchesProviderProcess(executablePath: nil, processName: "agy"))
        #expect(!AntigravityHook.matchesProviderProcess(executablePath: "/bin/zsh", processName: "zsh"))
        let stop: [String: Any] = ["conversationId": sessionID, "executionNum": 3, "fullyIdle": false]
        let background = try #require(AntigravityHook(event: .stop, payload: stop))
        #expect(background.turnID == "execution:3")
        #expect(!background.fullyIdle)
        // Protojson also omits `fullyIdle: false`; Stop fields like `executionNum` still identify the hook.
        let omittedIdle: [String: Any] = ["conversationId": sessionID, "executionNum": 4, "terminationReason": "NO_TOOL_CALL"]
        let backgroundOmitted = try #require(AntigravityHook(event: .stop, payload: omittedIdle))
        #expect(backgroundOmitted.turnID == "execution:4")
        #expect(!backgroundOmitted.fullyIdle)
        var finished = stop
        finished["fullyIdle"] = true
        #expect(AntigravityHook(event: .stop, payload: finished)?.fullyIdle == true)
        #expect(AntigravityHook(event: .stop, payload: ["conversationId": sessionID]) == nil)
    }

    @Suite("@spec AGENT-6.179: When Antigravity starts a turn that no new user input began, such as a turn woken by a delivered team message, the application shall treat it as a turn start without recording the previous user prompt again.")
    struct TurnOrigin {
        private let sessionID = UUID().uuidString

        @Test func recordsThePromptOfATurnTheUserStarted() throws {
            let hook = try turnStart(steps: ["USER_INPUT", "PLANNER_RESPONSE", "USER_INPUT"], initialNumSteps: 3)
            #expect(hook.prompt == "Continue")
        }

        @Test func recordsNoPromptForATurnADeliveredMessageStarted() throws {
            let hook = try turnStart(steps: ["USER_INPUT", "SYSTEM_MESSAGE", "PLANNER_RESPONSE"], initialNumSteps: 3)
            #expect(hook.prompt == nil)
        }

        /// AGY adds steps injected by hooks after the count it reports.
        @Test func ignoresStepsAddedAfterTheTurnStarted() throws {
            let hook = try turnStart(steps: ["USER_INPUT", "SYSTEM_MESSAGE"], initialNumSteps: 1)
            #expect(hook.prompt == "Continue")
        }

        @Test func recordsThePromptWhenTheTranscriptCannotSettleTheOrigin() throws {
            #expect(try turnStart(steps: ["USER_INPUT"], initialNumSteps: 3).prompt == "Continue")
            #expect(try turnStart(steps: nil, initialNumSteps: 3).prompt == "Continue")
            #expect(try turnStart(steps: ["PLANNER_RESPONSE"], initialNumSteps: nil).prompt == "Continue")
        }

        private func turnStart(steps: [String]?, initialNumSteps: Int?) throws -> AntigravityHook {
            let transcript = FileManager.default.temporaryDirectory
                .appendingPathComponent("graftty-antigravity-transcript-\(UUID().uuidString).jsonl")
            if let steps {
                let lines = steps.enumerated().map { #"{"step_index":\#($0.offset),"type":"\#($0.element)"}"# }
                try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: transcript)
            }
            var payload: [String: Any] = ["conversationId": sessionID, "lastUserInput": "Continue",
                                          "invocationNum": 0, "transcriptPath": transcript.path]
            payload["initialNumSteps"] = initialNumSteps
            return try #require(AntigravityHook(event: .userPromptSubmit, payload: payload))
        }
    }

    @Test("@spec AGENT-6.168: When Graftty returns context to Antigravity, the application shall use Antigravity's native hook output and allow Stop to complete without asking Antigravity to start another turn.")
    func emitsNativeContext() throws {
        let output = try TeamHookRenderer.sessionStart(runtime: .antigravity, instructions: "Worktree instructions.")
        let native = AntigravityHook.output(output, event: .sessionStart)
        let data = try #require(JSONSerialization.jsonObject(with: Data(native.utf8)) as? [String: Any])
        let steps = try #require(data["injectSteps"] as? [[String: Any]])
        let systemMessage = try #require(steps.first?["systemMessage"] as? [String: Any])
        #expect((systemMessage["systemMessage"] as? String)?.contains("Worktree instructions.") == true)
        #expect(data["hookSpecificOutput"] == nil)
        #expect(AntigravityHook.output(TeamHookRenderer.requestRecap(), event: .stop) == #"{"decision":"allow"}"#)
    }
}
