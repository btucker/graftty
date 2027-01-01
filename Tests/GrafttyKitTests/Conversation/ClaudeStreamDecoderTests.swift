import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

@Suite("Claude's messages")
struct ClaudeStreamDecoderTests {
    // MARK: Every kind has an answer

    /// The names in the types of `@anthropic-ai/claude-agent-sdk` 0.3.358, which ships with Claude Code 2.1.358.
    private static let publishedMessages: Set<String> = [
        "assistant", "user", "result", "stream_event", "tool_progress", "auth_status", "tool_use_summary", "rate_limit_event",
        "prompt_suggestion", "conversation_reset", "active_goal", "control_response", "control_request", "control_cancel_request",
        "keep_alive", "system/init", "system/compact_boundary", "system/status", "system/api_retry",
        "system/control_request_progress", "system/model_refusal_fallback", "system/model_refusal_no_fallback",
        "system/local_command_output", "system/hook_started", "system/hook_progress", "system/hook_response",
        "system/plugin_install", "system/task_notification", "system/task_started", "system/task_updated",
        "system/task_progress", "system/background_tasks_changed", "system/thinking_tokens", "system/session_state_changed",
        "system/worker_shutting_down", "system/commands_changed", "system/notification", "system/files_persisted",
        "system/memory_recall", "system/elicitation_complete", "system/permission_denied", "system/mirror_error",
        "system/informational", "system/session_writes_lost",
    ]
    private static let publishedControlRequests: Set<String> = [
        "interrupt", "can_use_tool", "initialize", "set_permission_mode", "set_model", "set_max_thinking_tokens",
        "rename_session", "set_color", "mcp_status", "get_context_usage", "get_session_cost", "list_models", "get_usage",
        "get_binary_version", "mcp_call", "file_suggestions", "hook_callback", "mcp_message", "rewind_files",
        "cancel_async_message", "read_file", "seed_read_state", "mcp_set_servers", "register_repo_root", "reload_plugins",
        "reload_skills", "reload_output_styles", "mcp_reconnect", "mcp_toggle", "set_has_subscribers", "stop_task",
        "background_tasks", "get_task_output", "apply_flag_settings", "get_settings", "get_hooks_listing", "update_settings",
        "elicitation", "request_user_dialog", "list_permission_rules", "mcp_read_resource",
    ]
    /// Claude sends it, but the published types leave it out.
    private static let undocumented: Set<String> = ["command_lifecycle"]

    @Test func everyPublishedKindIsListed() {
        #expect(Set(ClaudeStream.messages.keys) == Self.publishedMessages.union(Self.undocumented))
        #expect(Set(ClaudeStream.controlRequests.keys) == Self.publishedControlRequests)
        for case .hidden(let reason) in Array(ClaudeStream.messages.values) + Array(ClaudeStream.controlRequests.values) {
            #expect(!reason.isEmpty)
        }
    }

    @Test(arguments: ["approval", "question", "plan", "subagent", "midtask", "stop", "suggestion"])
    func recordedSessionsHaveNothingUnknown(name: String) throws {
        let events = try live(name)
        #expect(!records(events).isEmpty)
        for event in events {
            if case .unknown(let kind) = event { Issue.record("\(kind)") }
            if case .record(let record) = event, case .unknown(let kind) = record.body { Issue.record("\(kind)") }
        }
    }

    @Test("@spec CHAT-2.10: When Claude sends a message of a kind this version does not know, the application shall show it as unknown and continue.")
    func unknownKindsShow() throws {
        var decoder = ClaudeStreamDecoder()
        _ = decoder.decode(prompt("p1", "Hello"))
        let odd = [
            #"{"type":"hologram","uuid":"h1"}"#, #"{"type":"system","subtype":"hologram","uuid":"h2"}"#,
            #"{"type":"control_request","request_id":"h3","request":{"subtype":"hologram"}}"#,
            #"{"type":"assistant","uuid":"x","message":{"id":"m0","content":[{"type":"hologram"}]}}"#,
        ].map { decoder.decode(Data($0.utf8)) }
        #expect(records(odd[0]).map(\.id) == ["h1"])
        #expect(records(odd[1]).map(\.id) == ["h2"])
        #expect(records(odd[2]).map(\.id) == ["h3"])
        #expect(records(odd[3]).map(\.id) == ["m0:0"])
        #expect(records(odd.flatMap { $0 }).map(\.body) == [
            .unknown(kind: "hologram"), .unknown(kind: "system/hologram"), .unknown(kind: "control_request/hologram"), .unknown(kind: "hologram"),
        ])
        #expect(decoder.decode(Data("not json".utf8)) == [.unknown(kind: "unreadable")])
        #expect(decoder.decode(Data()) == [])
        #expect(messages(decoder.decode(said("m1", "Still here"))) == ["Still here"])
    }

    /// Nothing in it may depend on a type that isn't published.
    @Test(arguments: ["approval", "midtask", "stop"])
    func undocumentedMessagesChangeNothing(name: String) throws {
        let lines = try sample(name)
        let published = lines.filter { !String(decoding: $0, as: UTF8.self).contains("command_lifecycle") }
        #expect(published.count < lines.count)
        #expect(!decode(lines).isEmpty)
        #expect(decode(published) == decode(lines))
    }

    // MARK: Messages

    @Test func aStreamedMessageIsOneRecord() throws {
        let events = try live("approval")
        let answer = "The command printed \"apples\" and \"pears\" on separate lines, which it wrote to fruit.txt."
        let id = "msg_sample0032:0"
        #expect(records(events).filter { $0.id == id }.map(\.body) == [
            .message(.init(text: "", isComplete: false)), .message(.init(text: answer)),
        ])
        let deltas = events.compactMap { if case .textDelta(id, let delta) = $0 { delta } else { nil } }
        #expect(deltas.count == 3)
        #expect(deltas.joined() == answer)
    }

    @Test(arguments: ["approval", "midtask", "subagent"])
    func theTranscriptGivesTheSameIDs(name: String) throws {
        let live = records(try live(name)).filter { record in
            if case .subagent = record.actor { return false }
            if case .ask = record.body { return false }
            return true
        }
        let imported = records(try ClaudeTranscriptImport.events(at: url(name + ".transcript")))
        #expect(!imported.isEmpty)
        #expect(Set(imported.map(\.id)) == Set(live.map(\.id)))
        for record in imported {
            let same = live.last { $0.id == record.id }
            #expect(same?.turnID == record.turnID)
            #expect(same?.causeID == record.causeID)
            #expect(same?.actor == record.actor)
            #expect(same?.body == imported.last { $0.id == record.id }?.body)
        }
    }

    @Test func importAndStreamDeriveTheSameConversation() throws {
        func view(_ events: [ConversationEvent]) -> [ConversationRequest] {
            var deriver = ConversationDeriver()
            _ = deriver.apply(events)
            return deriver.view.requests
        }
        let live = view(try live("midtask"))
        #expect(live.count == 1)
        let imported = view(try ClaudeTranscriptImport.events(at: url("midtask.transcript")))
        #expect(imported.map(\.id) == live.map(\.id))
        #expect(imported.map(\.state) == live.map(\.state))
    }

    @Test func aMessageIsSeenWhenATurnTakesIt() throws {
        let seen = records(try live("midtask")).compactMap { record -> (String, String?, ConversationMessage)? in
            guard case .message(let message) = record.body, record.actor == .user else { return nil }
            return (record.id, record.turnID, message)
        }
        let turn = "b150f210-cf5b-4ce4-87f4-6b2d9cbc75cd", second = "49f41183-a076-476d-8f1d-ee12b897effe"
        #expect(seen.map(\.0) == [turn, second])
        #expect(seen.map(\.1) == [turn, turn])
        #expect(seen.allSatisfy { $0.2.delivery == .seen && $0.2.submissionID == $0.0 })
    }

    @Test func anotherAgentsMessageIsNeverTheUsers() throws {
        var decoder = ClaudeStreamDecoder()
        let peer = #"{"type":"user","isReplay":true,"uuid":"p1","parent_tool_use_id":null,"origin":{"kind":"peer","from":"x","name":"builder","body":"The build is green."},"message":{"role":"user","content":"Another Claude session sent a message:\nThe build is green."}}"#
        let record = try #require(records(decoder.decode(Data(peer.utf8))).first)
        #expect(record.actor == .peer(name: "builder"))
        #expect(record.body == .message(.init(text: "The build is green.", delivery: .seen)))
        let graftty = #"{"type":"user","isReplay":true,"uuid":"p2","parent_tool_use_id":null,"origin":{"kind":"peer","from":"y"},"message":{"role":"user","content":"<graftty-peer-message agent=\"/w/docs#claude-0123456789ab\">\nDone with the docs.\n</graftty-peer-message>"}}"#
        let second = try #require(records(decoder.decode(Data(graftty.utf8))).first)
        #expect(second.actor == .peer(name: "docs"))
        #expect(second.turnID == "p1")
        #expect(second.body == .message(.init(text: "Done with the docs.", delivery: .seen)))
    }

    // MARK: Turns

    @Test func aStoppedTurnEndsAsStopped() throws {
        #expect(turns(try live("stop")) == [.started, .ended(.stopped)])
    }

    @Test func aFailedTurnSaysWhy() {
        var decoder = ClaudeStreamDecoder()
        _ = decoder.decode(prompt("p1", "Hello"))
        let failed = #"{"type":"result","subtype":"success","is_error":true,"terminal_reason":"api_error","result":"You've reached your usage limit.","uuid":"r1"}"#
        #expect(turns(decoder.decode(Data(failed.utf8))) == [.ended(.failed("You've reached your usage limit."))])
        _ = decoder.decode(prompt("p2", "Hello"))
        let internalError = #"{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["[ede_diagnostic] result_type=user"],"uuid":"r2"}"#
        #expect(turns(decoder.decode(Data(internalError.utf8))) == [.ended(.failed("Claude stopped because of an error."))])
    }

    @Test func whatRanWhenTheTurnEndedIsStopped() throws {
        var decoder = ClaudeStreamDecoder()
        _ = decoder.decode(prompt("p1", "Hello"))
        _ = decoder.decode(uses("m1", "t1", "Bash", ["command": "sleep 60"]))
        _ = decoder.decode(asks("r1", "t1", "Bash", ["command": "sleep 60"]))
        let end = records(decoder.decode(Data(#"{"type":"result","subtype":"error_during_execution","terminal_reason":"aborted_tools","uuid":"r"}"#.utf8)))
        #expect(step(end)?.state == .stopped)
        #expect(ask(end)?.state == .interrupted)
    }

    @Test func aFinishedTaskStartsAnAutomaticTurn() throws {
        let events = records(try live("subagent"))
        let task = "task-a87951034fec93cf6"
        #expect(events.filter { $0.id == task }.map(\.body) == [
            .task(.init(name: "Run touch command", isRunning: true, canStop: true)), .task(.init(name: "Run touch command", isRunning: false)),
        ])
        let starts = events.filter { $0.body == .turn(.started) }
        #expect(starts.map(\.turnID) == ["b7ee9b48-3002-409d-86a2-30e00019571e", "msg_sample0419"])
        #expect(starts.last?.causeID == task)
        #expect(starts.last?.actor == .graftty)
    }

    // MARK: Steps

    @Test func aStepKeepsItsCommandAndOutput() throws {
        let steps = records(try live("approval")).filter { $0.id == "msg_sample0007:0" }
        let command = "printf 'apples\\npears\\n' > fruit.txt && cat fruit.txt"
        let summary = "Write two fruit names to fruit.txt and print it"
        #expect(steps.map(\.body) == [
            .step(.init(tool: "Bash", summary: summary, command: command, folder: "/Users/me/project", state: .running)),
            .step(.init(tool: "Bash", summary: summary, command: command, folder: "/Users/me/project",
                        outputBytes: 12, outputTail: "apples\npears", state: .finished)),
        ])
    }

    @Test func aFailedCommandKeepsItsExitStatus() throws {
        var decoder = ClaudeStreamDecoder()
        _ = decoder.decode(prompt("p1", "Hello"))
        _ = decoder.decode(uses("m1", "t1", "Bash", ["command": "make"]))
        let failed = try #require(step(records(decoder.decode(returned("t1", "Exit code 2\nNo rule", isError: true)))))
        #expect(failed.state == .failed)
        #expect(failed.exitStatus == 2)
    }

    @Test func aFileEditCountsItsLines() throws {
        var decoder = ClaudeStreamDecoder()
        _ = decoder.decode(prompt("p1", "Hello"))
        let edit = try #require(step(records(decoder.decode(
            uses("m1", "t1", "Edit", ["file_path": "/w/a.txt", "old_string": "one\ntwo", "new_string": "one\n2\n3"])))))
        #expect(edit.paths == ["/w/a.txt"])
        #expect(edit.added == 2)
        #expect(edit.removed == 1)
    }

    @Test func aContextUpdateCarriesItsHeadline() throws {
        var decoder = ClaudeStreamDecoder()
        _ = decoder.decode(prompt("p1", "Hello"))
        let update = try #require(step(records(decoder.decode(uses("m1", "t1", "mcp__plugin_graftty_graftty__context_update", [
            "now": ["summary": "Halfway"], "historyEntry": ["headline": "Chose the smaller cache", "detail": "It is enough."],
        ])))))
        #expect(update.summary == "Chose the smaller cache")
    }

    // MARK: Asks

    @Test func aQuestionBecomesAnAsk() throws {
        let asks = records(try live("question")).filter { $0.id == "msg_sample0268:1" }
        let question = AgentChatQuestion(
            id: "Which fruit would you like to buy?", text: "Which fruit would you like to buy?", header: "Fruit",
            options: [.init(label: "Apples", description: "Buy apples."), .init(label: "Pears", description: "Buy pears.")])
        #expect(asks.map(\.body) == [
            .ask(.init(kind: .question, questions: [question])),
            .ask(.init(kind: .question, state: .answered(summary: "Apples"), questions: [question])),
        ])
    }

    @Test func aPlanCarriesItsText() throws {
        let asks = records(try live("plan")).filter { $0.id == "msg_sample0179:0" }.compactMap { ask([$0]) }
        #expect(asks.map(\.kind) == [.plan, .plan])
        #expect(asks.map(\.state) == [.open, .answered(summary: "Approved")])
        #expect(asks.first?.plan?.hasPrefix("1. Create `notes.txt`") == true)
        #expect(asks.first?.modes == ["auto", "acceptEdits", "default"])
    }

    @Test func aCommandNeedsApproval() throws {
        let approval = records(try live("approval")).filter { $0.id == "msg_sample0007:0-approval" }
        let first = try #require(ask(Array(approval.prefix(1))))
        #expect(first.kind == .approval)
        #expect(first.why == "Write two fruit names to fruit.txt and print it")
        #expect(first.command == "printf 'apples\\npears\\n' > fruit.txt && cat fruit.txt")
        #expect(first.folder == "/Users/me/project")
        #expect(first.sessionRule == "Bash(printf 'apples\\npears\\n' > fruit.txt && cat fruit.txt)")
        #expect(approval.map { ask([$0])?.state } == [.open, .answered(summary: "Allowed")])
    }

    @Test func anEditsApprovalShowsWhatChanges() throws {
        let approval = try #require(records(try live("plan")).first { $0.id.hasSuffix("-approval") }.flatMap { ask([$0]) })
        #expect(approval.diff == "--- a/Users/me/project/notes.txt\n+++ b/Users/me/project/notes.txt\n@@\n+hello\n+")
        #expect(approval.command == nil)
        #expect(approval.sessionRule == nil)
    }

    @Test func anApprovalOfAnotherToolShowsItsWholeInput() throws {
        var decoder = ClaudeStreamDecoder()
        _ = decoder.decode(prompt("p1", "Hello"))
        _ = decoder.decode(uses("m1", "t1", "mcp__mail__send", ["to": "a@example.com", "body": "Hi"]))
        let approval = try #require(ask(records(decoder.decode(asks("r1", "t1", "mcp__mail__send", ["to": "a@example.com", "body": "Hi"])))))
        #expect(approval.command == #"mcp__mail__send {"body":"Hi","to":"a@example.com"}"#)
    }

    @Test(arguments: [
        #"[{"type":"addRules","behavior":"allow","destination":"localSettings","rules":[{"toolName":"Bash","ruleContent":"make:*"}]}]"#: "Bash(make:*)",
        #"[{"type":"addRules","behavior":"allow","destination":"session","rules":[{"toolName":"WebSearch"}]}]"#: "WebSearch",
        #"[{"type":"addRules","behavior":"deny","destination":"session","rules":[{"toolName":"Bash"}]}]"#: nil,
        #"[{"type":"setMode","mode":"bypassPermissions","destination":"session"}]"#: nil,
        "[]": nil,
    ] as [String: String?])
    func onlyAnExactRuleIsOffered(suggestions: String, rule: String?) throws {
        var decoder = ClaudeStreamDecoder()
        _ = decoder.decode(prompt("p1", "Hello"))
        let request = #"{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"Bash","tool_use_id":"t1","input":{"command":"make"},"permission_suggestions":\#(suggestions)}}"#
        #expect(ask(records(decoder.decode(Data(request.utf8))))?.sessionRule == rule)
    }

    @Test func aCancelledRequestIsWithdrawn() throws {
        var decoder = ClaudeStreamDecoder()
        _ = decoder.decode(prompt("p1", "Hello"))
        _ = decoder.decode(uses("m1", "t1", "Bash", ["command": "make"]))
        _ = decoder.decode(asks("r1", "t1", "Bash", ["command": "make"]))
        let cancel = Data(#"{"type":"control_cancel_request","request_id":"r1"}"#.utf8)
        #expect(ask(records(decoder.decode(cancel)))?.state == .withdrawn)
        #expect(decoder.decode(cancel) == [])
    }

    @Test func aDeniedStepIsNotAFailure() throws {
        var decoder = ClaudeStreamDecoder()
        _ = decoder.decode(prompt("p1", "Hello"))
        _ = decoder.decode(uses("m1", "t1", "Bash", ["command": "make"]))
        _ = decoder.decode(asks("r1", "t1", "Bash", ["command": "make"]))
        let deny = #"{"type":"control_response","response":{"subtype":"success","request_id":"r1","response":{"behavior":"deny","message":"No"}}}"#
        #expect(ask(records(decoder.decode(Data(deny.utf8))))?.state == .answered(summary: "Denied"))
        #expect(step(records(decoder.decode(returned("t1", "No", isError: true))))?.state == .stopped)
    }

    @Test func aHookMessageLeavesARequestOpen() {
        var decoder = ClaudeStreamDecoder()
        _ = decoder.decode(prompt("p1", "Hello"))
        _ = decoder.decode(asks("r1", "t1", "Bash", ["command": "make"]))
        for subtype in ["hook_started", "hook_progress", "hook_response"] {
            #expect(decoder.decode(Data(#"{"type":"system","subtype":"\#(subtype)","uuid":"h"}"#.utf8)) == [])
        }
        #expect(ask(records(decoder.decode(Data(#"{"type":"control_cancel_request","request_id":"r1"}"#.utf8))))?.state == .withdrawn)
    }

    @Test func aSubagentsRequestNamesTheSubagent() throws {
        let all = records(try live("subagent"))
        let approval = try #require(all.first { $0.id == "msg_sample0401:0-approval" })
        #expect(approval.actor == .subagent(id: "a87951034fec93cf6", name: "Run touch command"))
        #expect(approval.turnID == "b7ee9b48-3002-409d-86a2-30e00019571e")
        #expect(all.first { $0.id == "msg_sample0401:0" }?.causeID == "msg_sample0347:0")
    }

    // MARK: Settings

    @Test func settingsComeFromClaude() throws {
        let settings = settings(try live("plan"))
        let last = try #require(settings.last)
        #expect(last.model == "claude-haiku-5-5")
        #expect(settings.compactMap(\.mode).first == "plan")
        #expect(last.mode == "default")
        #expect(last.models.map(\.id) == ["default", "opus", "fable"])
        #expect(last.models.first?.efforts == ["low", "medium", "high", "xhigh", "max"])
        #expect(last.commands.map(\.name) == ["compact"])
        #expect(last.terminalOnlyCommands.map(\.name) == ["doctor", "color", "focus", "reload-plugins"])
        #expect(!last.modes.contains { $0.id == "bypassPermissions" })
    }

    @Test func aSuggestionLastsUntilTheNextTurn() throws {
        let suggestions = settings(try live("suggestion")).map(\.suggestion)
        #expect(suggestions == [.init(text: "yes, run it", turnID: "6a0c5f0e-0000-4000-8000-000000000010"), nil])
    }

    // MARK: Starting Claude

    @Test func launchArguments() {
        let common = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--include-partial-messages", "--verbose",
                      "--permission-prompt-tool", "stdio", "--prompt-suggestions", "true", "--replay-user-messages"]
        #expect(ClaudeStream.launchArguments(sessionID: "s", resume: false, model: nil, effort: nil, mode: nil) == common + ["--session-id", "s"])
        #expect(ClaudeStream.launchArguments(sessionID: "s", resume: true, model: "opus", effort: "high", mode: "plan")
            == common + ["--resume", "s", "--model", "opus", "--effort", "high", "--permission-mode", "plan"])
        #expect(ClaudeStream.launchArguments(sessionID: "s", resume: false, model: nil, effort: nil, mode: "bypassPermissions")
            == common + ["--session-id", "s"])
        #expect(ClaudeStream.environment == [
            "CLAUDE_CODE_EMIT_SESSION_STATE_EVENTS": "1", "CLAUDE_CODE_ENABLE_SDK_FILE_CHECKPOINTING": "true", "GRAFTTY_CHAT_DIRECT": "1",
        ])
    }

    // MARK: Import

    @Test func anInterruptedTranscriptSaysHowItEnded() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let ask = #"{"type":"user","uuid":"p1","message":{"role":"user","content":"Hello"}}"#
        let interrupted = #"{"type":"user","uuid":"i","interruptedByCancel":true,"message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user]"}]}}"#
        func reasons(_ rows: [String]) throws -> [ConversationTurn] {
            try Data(rows.joined(separator: "\n").utf8).write(to: file)
            return turns(try ClaudeTranscriptImport.events(at: file))
        }
        #expect(try reasons([ask]) == [.started, .ended(.cutOff)])
        #expect(try reasons([ask, interrupted]) == [.started, .ended(.stopped)])
        #expect(try reasons([ask, interrupted, ask.replacingOccurrences(of: "p1", with: "p2")])
            == [.started, .ended(.stopped), .started, .ended(.cutOff)])
    }

    // MARK: Helpers

    private func url(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Samples/claude-2.1.358/\(name).jsonl")
    }

    private func sample(_ name: String) throws -> [Data] {
        try Data(contentsOf: url(name)).split(separator: UInt8(ascii: "\n")).map { Data($0) }
    }

    private func decode(_ lines: [Data]) -> [ConversationEvent] {
        var decoder = ClaudeStreamDecoder()
        return lines.flatMap { decoder.decode($0) }
    }

    private func live(_ name: String) throws -> [ConversationEvent] { decode(try sample(name)) }

    private func records(_ events: [ConversationEvent]) -> [ConversationRecord] {
        events.compactMap { if case .record(let record) = $0 { record } else { nil } }
    }

    private func settings(_ events: [ConversationEvent]) -> [ConversationSettings] {
        events.compactMap { if case .settings(let settings) = $0 { settings } else { nil } }
    }

    private func turns(_ events: [ConversationEvent]) -> [ConversationTurn] {
        records(events).compactMap { if case .turn(let turn) = $0.body { turn } else { nil } }
    }

    private func messages(_ events: [ConversationEvent]) -> [String] {
        records(events).compactMap { if case .message(let message) = $0.body { message.text } else { nil } }
    }

    private func step(_ records: [ConversationRecord]) -> ConversationStep? {
        records.lazy.compactMap { if case .step(let step) = $0.body { step } else { nil } }.first
    }

    private func ask(_ records: [ConversationRecord]) -> ConversationAsk? {
        records.lazy.compactMap { if case .ask(let ask) = $0.body { ask } else { nil } }.first
    }

    private func json(_ object: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: object) }

    private func prompt(_ id: String, _ text: String) -> Data {
        json(["type": "user", "isReplay": true, "uuid": id, "message": ["role": "user", "content": text]])
    }

    private func said(_ id: String, _ text: String) -> Data {
        json(["type": "assistant", "uuid": "u-\(id)", "message": ["id": id, "content": [["type": "text", "text": text]]]])
    }

    private func uses(_ id: String, _ toolID: String, _ name: String, _ input: [String: Any]) -> Data {
        json(["type": "assistant", "uuid": "u-\(id)", "message": ["id": id, "content": [["type": "tool_use", "id": toolID, "name": name, "input": input]]]])
    }

    private func returned(_ toolID: String, _ text: String, isError: Bool) -> Data {
        json(["type": "user", "uuid": "r-\(toolID)", "message": ["role": "user", "content": [
            ["type": "tool_result", "tool_use_id": toolID, "content": text, "is_error": isError],
        ]]])
    }

    private func asks(_ requestID: String, _ toolID: String, _ name: String, _ input: [String: Any]) -> Data {
        json(["type": "control_request", "request_id": requestID,
              "request": ["subtype": "can_use_tool", "tool_name": name, "tool_use_id": toolID, "input": input]])
    }
}
