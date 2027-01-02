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

    @Test func whatClaudeWroteIsNeverTheUsers() throws {
        var decoder = ClaudeStreamDecoder()
        let synthetic = json(["type": "user", "isReplay": true, "isSynthetic": true, "uuid": "s1", "message": ["content": "Base directory for this skill: /x"]])
        #expect(decoder.decode(synthetic) == [])
        let unnamed = try #require(records(decoder.decode(prompt("p1", "Another Claude session sent a message:\nThe build is green."))).first)
        #expect(unnamed.actor == .peer(name: "Another session"))
        #expect(unnamed.body == .message(.init(text: "The build is green.", delivery: .seen)))
    }

    @Test func everyMessageOfADeliveryShows() throws {
        func peer(_ text: String) -> ConversationRecord? {
            var decoder = ClaudeStreamDecoder()
            let line = json(["type": "user", "isReplay": true, "uuid": "p1", "origin": ["kind": "peer", "name": "GitHub"], "message": ["content": text]])
            return records(decoder.decode(line)).first
        }
        let two = try #require(peer(["First.", "Second."].map { "<graftty-peer-message agent=\"/w/docs#claude-01\">\n\($0)\n</graftty-peer-message>" }.joined(separator: "\n\n")))
        #expect(two.actor == .peer(name: "docs"))
        #expect(two.body == .message(.init(text: "First.\n\nSecond.", delivery: .seen)))
        let forge = try #require(peer("<graftty-forge-message provider=\"github\">\nPR #1 merged\n</graftty-forge-message>"))
        #expect(forge.actor == .peer(name: "GitHub"))
        #expect(forge.body == .message(.init(text: "PR #1 merged", delivery: .seen)))
    }

    @Test func aMessageThatWasStoppedKeepsItsText() {
        var decoder = ClaudeStreamDecoder()
        _ = decoder.decode(prompt("p1", "Hello"))
        _ = decoder.decode(partial(["type": "message_start", "message": ["id": "m1"]]))
        _ = decoder.decode(partial(["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]]))
        for part in ["Half ", "an answer"] {
            _ = decoder.decode(partial(["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": part]]))
        }
        let end = records(decoder.decode(stopped))
        #expect(end.first { $0.id == "m1:0" }?.body == .message(.init(text: "Half an answer")))
        #expect(end.first { $0.id == "m1:0" }?.turnID == "p1")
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

    private func causes(_ events: [ConversationEvent]) -> [ConversationFailureCause?] {
        records(events).filter { if case .turn(.ended) = $0.body { true } else { false } }.map(\.failureCause)
    }

    private func limit(_ status: String, resetsAt: Int? = nil, _ more: [String: Any] = [:]) -> Data {
        var info = more.merging(["status": status]) { $1 }
        info["resetsAt"] = resetsAt
        return json(["type": "rate_limit_event", "uuid": "l", "rate_limit_info": info])
    }

    /// A turn that ends with an answer of Claude's that names an error.
    private func broken(_ id: String, _ error: String?, text: String = "Something went wrong.") -> [Data] {
        var answer: [String: Any] = ["type": "assistant", "uuid": "u-\(id)", "message": ["id": "m-\(id)", "model": "<synthetic>", "content": [["type": "text", "text": text]]]]
        answer["error"] = error
        return [prompt(id, "Hello"), json(answer),
                json(["type": "result", "subtype": "success", "is_error": true, "terminal_reason": "api_error", "result": text, "uuid": "r-\(id)"])]
    }

    @Test("@spec CHAT-3.33: When Claude reports that a usage limit or a missing sign-in ended a turn, the application shall take the reason and the reset time from that report, never from the words of an answer.")
    func aFailedTurnHasTheCauseThatClaudeReports() {
        let reset = 1_800_000_000, date = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(causes(decode([limit("rejected", resetsAt: reset)] + broken("p", "rate_limit"))) == [.usageLimit(resetsAt: date)])
        #expect(causes(decode(broken("p", "rate_limit"))) == [.usageLimit(resetsAt: nil)])
        #expect(causes(decode(broken("p", "authentication_failed"))) == [.signedOut])
        for words in ["You've reached your usage limit. It resets at 3 PM.", "Please run /login"] {
            let events = decode(broken("p", "server_error", text: words) + broken("q", nil, text: words))
            #expect(causes(events) == [nil, nil])
            #expect(turns(events).last == .ended(.failed(words)))
        }
    }

    @Test func aLimitArrivingBeforeTheResultCounts() {
        var lines = broken("p", "rate_limit")
        lines.insert(limit("rejected", resetsAt: 1_800_000_000), at: 2)
        #expect(causes(decode(lines)) == [.usageLimit(resetsAt: Date(timeIntervalSince1970: 1_800_000_000))])
    }

    @Test func aResetTimeLastsUntilTheLimitEnds() {
        let first = [limit("rejected", resetsAt: 1_800_000_000)] + broken("p", "rate_limit")
        let known = ConversationFailureCause.usageLimit(resetsAt: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(causes(decode(first + broken("q", "rate_limit"))) == [known, known])
        let succeeded = [prompt("s", "Hello"), said("m", "Hi"), finished]
        for end in [[limit("allowed")], [limit("allowed_warning", resetsAt: 1_900_000_000)], succeeded] {
            #expect(causes(decode(first + end + broken("q", "rate_limit"))).last == .some(.usageLimit(resetsAt: nil)))
        }
    }

    /// Some models have a limit of their own, and a subagent can use another model.
    @Test(arguments: ["five_hour", nil])
    func anotherLimitThatIsNotReachedKeepsTheResetTime(type: String?) {
        let own = ["rateLimitType": "seven_day_opus"], known = ConversationFailureCause.usageLimit(resetsAt: Date(timeIntervalSince1970: 1_800_000_000))
        let other = limit("allowed", resetsAt: 1_700_000_000, type.map { ["rateLimitType": $0] } ?? [:])
        let reached = [limit("rejected", resetsAt: 1_800_000_000, own), other] + broken("p", "rate_limit")
        #expect(causes(decode(reached)) == [known])
        #expect(causes(decode(reached + [limit("allowed", own)] + broken("q", "rate_limit"))) == [known, .usageLimit(resetsAt: nil)])
    }

    @Test func aLimitThatOnlyCreditsEndHasNoResetTime() {
        let lines = [limit("rejected", resetsAt: 1_800_000_000, ["errorCode": "credits_required"])] + broken("p", "rate_limit")
        #expect(causes(decode(lines)) == [.usageLimit(resetsAt: nil)])
    }

    @Test func anErrorThatClaudeRecoversFromIsNoCause() {
        let failed = broken("p", "authentication_failed")
        #expect(causes(decode([failed[0], failed[1], said("m", "Signed in again."), failed[2]])) == [nil])
        #expect(causes(decode([failed[0], failed[1], stopped])) == [nil])
        #expect(causes(decode([failed[0], failed[1], finished])) == [nil])
        #expect(causes(decode(Array(failed.prefix(2)) + [stopped] + broken("q", nil))) == [nil, nil])
    }

    @Test func anErrorOfASubagentIsNotTheTurnsCause() {
        let failed = broken("p", nil)
        let inner = json(["type": "assistant", "uuid": "i", "error": "rate_limit", "parent_tool_use_id": "t1", "agent_id": "a1",
                          "message": ["id": "mi", "content": [["type": "text", "text": "No."]]]])
        #expect(causes(decode([failed[0], uses("m1", "t1", "Agent", ["description": "Look"]), inner, failed[2]])) == [nil])
    }

    @Test func aTranscriptKeepsTheCause() throws {
        let row = json(["type": "assistant", "uuid": "a", "isApiErrorMessage": true, "error": "authentication_failed",
                        "message": ["id": "m", "model": "<synthetic>", "content": [["type": "text", "text": "Not signed in"]]]])
        let ask = json(["type": "user", "uuid": "p", "message": ["role": "user", "content": "Hello"]])
        #expect(causes(try imported([ask, row])) == [.signedOut])
    }

    @Test func modelsKeepClaudesDescription() throws {
        #expect(settings(try live("plan")).last?.models.first { $0.id == "opus" }?.about == "For complex work and everyday tasks")
        let models: [[String: Any]] = [["value": "a", "displayName": "A"], ["value": "b", "displayName": "B", "description": " "]]
        let answer = json(["type": "control_response", "response": ["subtype": "success", "request_id": "q", "response": ["models": models]]])
        #expect(settings(decode([answer])).last?.models == [.init(id: "a", label: "A"), .init(id: "b", label: "B")])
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

    /// Both tasks end while Claude still works, so it answers them one after the other.
    @Test func eachAutomaticTurnAnswersItsOwnTask() throws {
        func causes(_ events: [ConversationEvent]) -> [String?] {
            records(events).filter { $0.body == .turn(.started) && $0.actor == .graftty }.map(\.causeID)
        }
        let begin = [prompt("p1", "Hello"), uses("m1", "t1", "Bash", ["command": "a"]), returned("t1", "", isError: false),
                     uses("m2", "t2", "Bash", ["command": "b"]), returned("t2", "", isError: false)]
        func ended(_ task: String, _ call: String, _ status: String = "completed") -> Data {
            json(["type": "system", "subtype": "task_notification", "task_id": task, "tool_use_id": call, "status": status])
        }
        let answers = [finished, said("m4", "A is done."), finished, said("m5", "B is done."), finished]
        #expect(causes(decode(begin + [ended("a", "t1"), ended("b", "t2"), said("m3", "Started both.")] + answers)) == ["task-a", "task-b"])

        func notice(_ task: String, _ call: String) -> String {
            "<task-notification>\n<task-id>\(task)</task-id>\n<tool-use-id>\(call)</tool-use-id>\n<status>completed</status>\n</task-notification>"
        }
        func row(_ id: String, _ text: String) -> Data {
            json(["type": "user", "uuid": id, "origin": ["kind": "task-notification"], "message": ["content": text]])
        }
        #expect(try causes(imported(begin + [said("m3", "Started both."), row("n1", notice("a", "t1")), said("m4", "A is done."),
                                             row("n2", notice("b", "t2")), said("m5", "B is done.")])) == ["task-a", "task-b"])

        let taken = json(["type": "user", "isReplay": true, "uuid": "n1", "origin": ["kind": "task-notification"], "message": ["content": notice("a", "t1")]])
        #expect(causes(decode(begin + [ended("a", "t1"), taken, ended("b", "t2"), said("m3", "A is done."), finished, said("m4", "B is done.")])) == ["task-b"])
        let attachment = json(["type": "attachment", "uuid": "n1", "attachment": [
            "type": "queued_command", "commandMode": "task-notification", "prompt": notice("a", "t1"),
        ]])
        #expect(try causes(imported(begin + [attachment, said("m3", "A is done."), row("n2", notice("b", "t2")), said("m4", "B is done.")])) == ["task-b"])

        #expect(causes(decode(begin + [ended("a", "t1"), finished, idle, ended("b", "t2"), said("m4", "B is done.")])) == ["task-b"])
        #expect(causes(decode(begin + [finished, ended("a", "t1", "stopped"), ended("b", "t2"), said("m4", "B is done.")])) == ["task-b"])
    }

    @Test func aCommandMovedToTheBackgroundKeepsItsNameAndCause() {
        let begin = [prompt("p1", "Hello"), uses("m1", "t1", "Bash", ["command": "make", "description": "Build everything"])]
        let started = json(["type": "system", "subtype": "task_started", "task_id": "a", "tool_use_id": "t1", "description": "Build everything", "is_backgrounded": false])
        let moved = json(["type": "system", "subtype": "task_updated", "task_id": "a", "patch": ["is_backgrounded": true]])
        let task = records(decode(begin + [started, moved])).last
        #expect(task?.body == .task(.init(name: "Build everything", isRunning: true, canStop: true)))
        #expect(task?.causeID == "m1:0")
        let ended = json(["type": "system", "subtype": "task_notification", "task_id": "a", "tool_use_id": "t1", "status": "completed"])
        #expect(!records(decode(begin + [started, returned("t1", "", isError: false), ended])).contains { $0.id == "task-a" })
    }

    /// Claude may never report the rest of its work.
    @Test func aSubagentsWorkEndsWithTheSubagent() throws {
        let begin = [prompt("p1", "Hello"), uses("m1", "t1", "Agent", ["description": "Look around"]),
                     uses("m2", "t2", "Bash", ["command": "make"], parent: "t1", agent: "a"), asks("r1", "t2", "Bash", ["command": "make"])]
        func check(_ events: [ConversationEvent]) throws {
            let last = Dictionary(records(events).map { ($0.id, $0.body) }) { $1 }
            guard case .step(let step)? = last["m2:0"], case .ask(let ask)? = last["m2:0-approval"] else { Issue.record("missing"); return }
            #expect(step.state == .stopped)
            #expect(ask.state == .interrupted)
        }
        try check(decode(begin + [stopped]))
        try check(decode(begin + [returned("t1", "Stopped", isError: true)]))
        let started = json(["type": "system", "subtype": "task_started", "task_id": "a", "tool_use_id": "t1", "is_backgrounded": true])
        let launched = returned("t1", "Launched", isError: false)
        let running = records(decode(begin + [started, launched, finished]))
        #expect(running.last { $0.id == "m2:0" }?.body == .step(.init(tool: "Bash", command: "make", state: .running)))
        try check(decode(begin + [started, launched, finished,
                                  json(["type": "system", "subtype": "task_updated", "task_id": "a", "patch": ["status": "killed"]])]))
        try check(decode(begin + [started, launched, finished, json(["type": "system", "subtype": "background_tasks_changed", "tasks": []])]))
    }

    /// The request can come before the step that it is about.
    @Test func aSubagentsEarlyRequestEndsWithTheSubagent() throws {
        func early(_ id: String, agent: String) -> Data {
            json(["type": "control_request", "request_id": id, "request": [
                "subtype": "can_use_tool", "tool_name": "Bash", "tool_use_id": "tool-\(id)", "agent_id": agent, "input": ["command": "make"],
            ]])
        }
        func state(_ id: String, _ events: [ConversationEvent]) -> ConversationAsk.State? {
            ask(records(events).filter { $0.id == "tool-\(id)-approval" }.suffix(1).map { $0 })?.state
        }
        let begin = [prompt("p1", "Hello"), uses("m1", "t1", "Agent", ["description": "Look around"]), uses("m2", "t2", "Agent", ["description": "Build"]),
                     uses("m3", "t3", "Bash", ["command": "ls"], parent: "t1", agent: "a")]
        #expect(state("r1", decode(begin + [early("r1", agent: "a"), stopped])) == .interrupted)
        #expect(state("r1", decode([prompt("p1", "Hello"), early("r1", agent: "new"), stopped])) == .interrupted)
        let oneReturned = decode(begin + [early("r1", agent: "a"), early("r2", agent: "b"), returned("t1", "Done", isError: false)])
        #expect(state("r1", oneReturned) == .interrupted)
        #expect(state("r2", oneReturned) == .open)
        let inBackground = json(["type": "system", "subtype": "task_started", "task_id": "a", "tool_use_id": "t1", "is_backgrounded": true])
        #expect(state("r1", decode(begin + [inBackground, early("r1", agent: "a"), stopped])) == .open)
    }

    // MARK: What doesn't begin or stay as it seems

    /// Claude returns a message that it already had without working on it, and returns each message of a group before their one turn.
    @Test func aReturnedMessageCanBelongToNoTurnOrToALaterOne() throws {
        let begin = [announced, prompt("p1", "Hello"), said("m1", "Hi."), finished]
        #expect(decode(begin + [prompt("p1", "Hello"), idle]) == decode(begin + [idle]))
        let connected = json(["type": "control_response", "response": ["subtype": "success", "request_id": "i", "response": ["commands": [], "models": []]]])
        #expect(turns(decode([connected, prompt("p1", "Hello"), idle])) == [])
        #expect(turns(decode([connected, prompt("p1", "Hello"), idle, announced, prompt("p2", "More")])) == [.started])

        let group = [prompt("c", "First"), prompt("d", "Second"), announced, prompt("e", "First\nSecond\nThird"), said("m2", "All three."), finished]
        let live = records(decode(begin + group)).filter { $0.turnID != "p1" }
        #expect(messages(live.map { .record($0) }) == ["First", "Second", "Third", "All three."])
        #expect(Set(live.map(\.turnID)) == ["e"])
        #expect(live.filter { $0.body == .turn(.started) }.map(\.causeID) == ["e"])
        let saved = records(try imported([prompt("p1", "Hello"), said("m1", "Hi."), prompt("e", "First\nSecond\nThird"), said("m2", "All three.")]))
        #expect(Set(saved.map(\.turnID)) == ["p1", "e"])

        let unannounced = records(decode(begin + [prompt("p2", "More"), said("m2", "Yes.")])).suffix(3)
        #expect(unannounced.map(\.turnID) == ["p2", "p2", "p2"])
    }

    /// Claude sends the output first.
    @Test func aTypedCommandIsNotWorkOfClaude() {
        let output = json(["type": "assistant", "uuid": "o1", "message": ["id": "m9", "model": "<synthetic>", "content": [["type": "text", "text": "5% used"]]]])
        let command = prompt("c1", "<command-name>/context</command-name>\n<command-args></command-args>")
        let events = records(decode([announced, prompt("p1", "Hello"), said("m1", "Hi."), finished, announced, output, command, finished])).suffix(2)
        #expect(events.map(\.id) == ["c1", "o1"])
        #expect(events.map(\.turnID) == [nil, nil])
        #expect(events.map(\.body) == [.notice(.init(text: "/context")), .notice(.init(text: "5% used"))])
        #expect(records(decode([announced, output, finished])).map(\.id) == ["o1"])

        let modelChanged = prompt("s1", "<local-command-stdout>Set model to `sonnet`</local-command-stdout>")
        let later = records(decode([announced, prompt("p1", "Hello"), finished, modelChanged, said("m2", "The build is done."), finished]))
        #expect(later.filter { $0.body == .turn(.started) }.map(\.turnID) == ["p1", "m2"])
        let helper = json(["type": "assistant", "uuid": "h1", "parent_tool_use_id": "t1", "agent_id": "a", "message": [
            "id": "m8", "model": "<synthetic>", "content": [["type": "text", "text": "No answer."]],
        ]])
        #expect(records(decode([announced, prompt("p1", "Hello"), uses("m1", "t1", "Agent", [:]), finished, helper])).last?.id == "m8:0")
    }

    @Test func anAnswerThatClaudeReplacedGoes() throws {
        func replacing(_ ids: [String], _ key: String = "supersedes") -> Data {
            json(["type": "assistant", "uuid": "u-m3", key: ids, "message": ["id": "m3", "content": [["type": "text", "text": "Better."]]]])
        }
        let begin = [prompt("p1", "Hello"), said("m1", "Worse."), uses("m2", "t1", "Bash", ["command": "make"]), asks("r1", "t1", "Bash", ["command": "make"])]
        func check(_ events: [ConversationEvent]) {
            var deriver = ConversationDeriver()
            _ = deriver.apply(events)
            #expect(events.contains(.removed(id: "m1:0")))
            #expect(events.contains(.removed(id: "m2:0")))
            #expect(deriver.view.requests.map(\.state) == [.done])
            #expect(records(events).last { $0.id == "m2:0" }?.body == .step(.init(tool: "Bash", command: "make", state: .running)))
        }
        check(decode(begin + [replacing(["u-m1", "u-m2", "r-t0"]), finished]))
        let notice = json(["type": "system", "subtype": "model_refusal_fallback", "uuid": "n1", "content": "Another model answered.", "retracted_message_uuids": ["u-m1", "u-m2"]])
        check(decode(begin + [said("m3", "Better."), notice, finished]))
        let saved = try imported([prompt("p1", "Hello"), said("m1", "Worse."), replacing(["u-m1"], "supersedesUuids")])
        #expect(saved.contains(.removed(id: "m1:0")))
    }

    @Test func aTaskThatRunsAgainShowsAgain() throws {
        func task(_ kind: String, _ run: String, _ more: [String: Any] = [:]) -> Data {
            json(["type": "system", "subtype": kind, "task_id": "a", "tool_use_id": "t1", "run_id": run].merging(more) { $1 })
        }
        let started: [String: Any] = ["description": "Look around", "is_backgrounded": true]
        let begin = [prompt("p1", "Hello"), uses("m1", "t1", "Agent", ["description": "Look around"]), returned("t1", "Launched", isError: false)]
        let first = [task("task_started", "01", started), task("task_notification", "01", ["status": "completed"])]
        let again = [task("task_started", "02", started), task("task_notification", "01", ["status": "completed"])]
        var deriver = ConversationDeriver()
        _ = deriver.apply(decode(begin + first + [finished] + again))
        #expect(deriver.view.requests.first?.tasks.map(\.id) == ["task-a-2"])
        #expect(deriver.view.requests.first?.tasks.map(\.causeID) == ["m1:0"])

        let ended = task("task_notification", "02", ["status": "completed"])
        let live = records(decode(begin + first + [finished, said("m2", "Done."), finished] + again + [ended, said("m3", "Again."), finished]))
        #expect(live.filter { $0.body == .turn(.started) }.map(\.causeID) == ["p1", "task-a", "task-a-2"])
        func notice(_ id: String, _ run: String) -> Data {
            json(["type": "user", "uuid": id, "origin": ["kind": "task-notification", "runId": run], "message": [
                "content": "<task-notification>\n<task-id>a</task-id>\n<tool-use-id>t1</tool-use-id>\n<status>completed</status>\n</task-notification>",
            ]])
        }
        let saved = records(try imported(begin + [notice("n1", "01"), said("m2", "Done."), notice("n2", "02"), said("m3", "Again.")]))
        #expect(saved.filter { $0.body == .turn(.started) }.map(\.causeID) == ["p1", "task-a", "task-a-2"])
    }

    /// Only commands and subagents say themselves that they run in the background.
    @Test func everyKindOfBackgroundTaskShowsWhileItRuns() {
        let begin = [prompt("p1", "Hello"), uses("m1", "t1", "Workflow", ["script": "x"])]
        let started = json(["type": "system", "subtype": "task_started", "task_id": "w", "tool_use_id": "t1", "task_type": "local_workflow", "description": "Review"])
        let running = json(["type": "system", "subtype": "background_tasks_changed", "tasks": [["task_id": "w", "task_type": "local_workflow", "description": "Review"]]])
        for order in [[started, running], [running, started]] {
            let events = records(decode(begin + order + [returned("t1", "Started", isError: false)]))
            #expect(events.filter { $0.id == "task-w" }.map(\.body) == [.task(.init(name: "Review", isRunning: true, canStop: true))])
            #expect(events.last { $0.id == "task-w" }?.causeID == "m1:0")
        }
    }

    /// The process is gone, or can't be reached, so Claude never begins the turn.
    @Test func aStartThatFailedSaysWhy() {
        let failed = json(["type": "result", "subtype": "error_during_execution", "is_error": true, "uuid": "r1", "errors": ["No conversation found with session ID: x"]])
        let record = records(decode([failed])).first
        #expect(record?.id == "r1")
        #expect(record?.body == .notice(.init(text: "No conversation found with session ID: x")))
        #expect(decode([finished]) == [])
    }

    @Test func claudesAnswersFillTheSettings() throws {
        func answer(_ body: [String: Any]) -> Data {
            json(["type": "control_response", "response": ["subtype": "success", "request_id": "q", "response": body]])
        }
        func model(_ value: String, _ name: String) -> [String: Any] { ["value": value, "resolvedModel": name, "displayName": value] }
        let models = [model("default", "claude-opus-5-6"), model("opus", "claude-opus-5-6"), model("sonnet", "claude-sonnet-5-6")]
        let start = [answer(["commands": [["name": "compact"]], "models": models]),
                     json(["type": "system", "subtype": "init", "cwd": "/w", "model": "claude-opus-5-6"])]
        #expect(settings(decode(start)).last?.model == "opus")
        #expect(settings(decode(start.reversed())).last?.model == "opus")
        let known = start + [answer(["applied": ["model": "claude-sonnet-5-6", "effort": "low"]]),
                             answer(["totalTokens": 20_000, "maxTokens": 80_000, "rawMaxTokens": 100_000, "percentage": 20, "model": "claude-sonnet-5-6"]),
                             answer(["models": models])]
        let last = try #require(settings(decode(known)).last)
        #expect(last.model == "sonnet")
        #expect(last.effort == "low")
        #expect(last.contextUsed == 0.2)
        #expect(last.commands.map(\.name) == ["compact"])
        let compacted = json(["type": "system", "subtype": "compact_boundary", "uuid": "c"])
        let cleared = json(["type": "conversation_reset", "uuid": "c"])
        for end in [compacted, cleared] { #expect(settings(decode(known + [end])).last?.contextUsed == nil) }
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
        #expect(approval.diff == "--- a/Users/me/project/notes.txt\n+++ b/Users/me/project/notes.txt\n@@ Whole file @@\n+hello\n+")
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

    /// A command or a diff alone would leave out what these do.
    @Test(arguments: [
        ("mcp__ssh__exec", ["host": "production", "command": "rm -rf build"], #"mcp__ssh__exec {"command":"rm -rf build","host":"production"}"#),
        ("Bash", ["command": "make", "dangerouslyDisableSandbox": true], #"Bash {"command":"make","dangerouslyDisableSandbox":true}"#),
        ("Bash", ["command": "make", "checkFirst": false], #"Bash {"checkFirst":false,"command":"make"}"#),
        ("Edit", ["file_path": "/w/a", "old_string": "a", "new_string": "b", "replace_all": true],
         #"Edit {"file_path":"/w/a","new_string":"b","old_string":"a","replace_all":true}"#),
        ("NotebookEdit", ["notebook_path": "/w/a.ipynb", "cell_id": "c1", "new_source": "b"],
         #"NotebookEdit {"cell_id":"c1","new_source":"b","notebook_path":"/w/a.ipynb"}"#),
    ] as [(String, [String: any Sendable], String)])
    func anApprovalLeavesNothingOut(tool: String, input: [String: any Sendable], shown: String) throws {
        var decoder = ClaudeStreamDecoder()
        _ = decoder.decode(json(["type": "system", "subtype": "init", "cwd": "/w"]))
        let approval = try #require(ask(records(decoder.decode(asks("r1", "t1", tool, input)))))
        #expect(approval.command == shown)
        #expect(approval.diff == nil)
        #expect(approval.folder == (tool == "Bash" ? "/w" : nil))
    }

    @Test func anOrdinaryCommandIsShownAsItIs() throws {
        var decoder = ClaudeStreamDecoder()
        let input: [String: Any] = ["command": "make", "description": "Build", "timeout": 60_000, "dangerouslyDisableSandbox": false]
        #expect(ask(records(decoder.decode(asks("r1", "t1", "Bash", input))))?.command == "make")
    }

    @Test func aLongChangeIsShownWhole() throws {
        var decoder = ClaudeStreamDecoder()
        let lines = (1...9_000).map { "line \($0)" }
        let approval = try #require(ask(records(decoder.decode(asks("r1", "t1", "Write", ["file_path": "/w/a", "content": lines.joined(separator: "\n")])))))
        #expect(approval.diff?.split(separator: "\n").suffix(lines.count).map(String.init) == lines.map { "+" + $0 })
    }

    @Test func anApprovalKeepsClaudesOwnWarning() throws {
        var decoder = ClaudeStreamDecoder()
        let request = json(["type": "control_request", "request_id": "r1", "request": [
            "subtype": "can_use_tool", "tool_name": "Bash", "tool_use_id": "t1", "input": ["command": "make", "description": "Build"],
            "decision_reason": "\u{1B}[33mThis may remove the home folder.\u{1B}[0m",
        ]])
        #expect(ask(records(decoder.decode(request)))?.why == "Build\nThis may remove the home folder.")
    }

    @Test func aPlanSaysWhatElseItAllows() throws {
        func plan(_ input: [String: Any]) -> ConversationAsk? {
            var decoder = ClaudeStreamDecoder()
            return ask(records(decoder.decode(asks("r1", "t1", "ExitPlanMode", input))))
        }
        let allows = try #require(plan(["plan": "1. Test", "allowedPrompts": [["tool": "Bash", "prompt": "run tests"]]]))
        #expect(allows.plan == "1. Test\n\nApproving this plan also allows:\n- Bash: run tests")
        #expect(allows.answerableInChat)
        #expect(plan([:])?.answerableInChat == false)
    }

    /// Graftty doesn't know where Claude put the subagent's own copy.
    @Test func aSubagentInItsOwnCopyNamesNoFolder() throws {
        func folder(_ input: [String: Any]) -> String? {
            let events = records(decode([
                json(["type": "system", "subtype": "init", "cwd": "/w"]), prompt("p1", "Hello"), uses("m1", "t1", "Agent", input),
                uses("m2", "t2", "Bash", ["command": "make"], parent: "t1", agent: "a"), asks("r1", "t2", "Bash", ["command": "make"]),
            ]))
            return events.last.flatMap { ask([$0]) }?.folder
        }
        #expect(folder(["description": "Look"]) == "/w")
        #expect(folder(["description": "Look", "isolation": "worktree"]) == nil)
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
                      "--permission-prompt-tool", "stdio", "--prompt-suggestions", "true", "--replay-user-messages",
                      "--settings", #"{"permissions":{"disableBypassPermissionsMode":"disable"}}"#]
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

    @Test func aMessageNamesItsFilesAndImages() throws {
        let image: [String: Any] = ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": ""]]
        let files: [[String: Any]] = [["type": "text", "text": "Look"], image, ["type": "document", "title": "plan.pdf"], ["type": "document"]]
        func sent(_ id: String, _ content: Any) -> Data { json(["type": "user", "isReplay": true, "uuid": id, "message": ["content": content]]) }
        func attachments(_ events: [ConversationEvent]) -> [String: [String]] {
            Dictionary(records(events).compactMap { record in
                if case .message(let message) = record.body, record.actor == .user { (record.id, message.attachments) } else { nil }
            }) { $1 }
        }
        let names = ["p1": ["Image", "plan.pdf", "File"], "p2": ["Image"]]
        #expect(attachments(decode([sent("p1", files), sent("p2", [image])])) == names)
        let queued = json(["type": "attachment", "uuid": "a1", "attachment": [
            "type": "queued_command", "commandMode": "prompt", "source_uuid": "p2", "prompt": [image],
        ]])
        #expect(attachments(try imported([sent("p1", files), queued])) == names)

        // The last message of a group repeats the earlier ones.
        let text = { (words: String) -> [String: Any] in ["type": "text", "text": words] }
        let group = decode([announced, prompt("p0", "Hello"), finished, sent("c", [text("First"), image]), announced,
                            sent("d", [text("First\nSecond"), image, ["type": "document", "title": "b.pdf"]])])
        #expect(attachments(group) == ["p0": [], "c": ["Image"], "d": ["b.pdf"]])
    }

    @Test func importNamesSendersAsTheStreamDoes() throws {
        let peer = json(["type": "user", "uuid": "p1", "isMeta": true, "origin": ["kind": "peer", "name": "builder"], "message": [
            "content": "<cross-session-message from=\"x\" from-name=\"builder\">\nThe build is green.\n</cross-session-message>",
        ]])
        let first = try #require(records(imported([peer, said("m1", "Good.")])).first)
        #expect(first.id == "p1")
        #expect(first.actor == .peer(name: "builder"))
        let queued: [String: Any] = ["type": "queued_command", "commandMode": "prompt", "prompt": "Keep going.", "isMeta": true]
        let events = try imported([prompt("p1", "Hello"), json(["type": "attachment", "uuid": "q1", "attachment": queued]), said("m1", "Yes.")])
        #expect(messages(events) == ["Hello", "Yes."])
    }

    @Test func aNoticeBetweenTurnsBelongsToNoTurn() throws {
        let done = json(["type": "assistant", "uuid": "a", "message": ["id": "m1", "stop_reason": "end_turn", "content": [["type": "text", "text": "Hi."]]]])
        let command = json(["type": "user", "uuid": "c1", "message": ["content": "<command-name>/compact</command-name>"]])
        let compacted = json(["type": "system", "subtype": "compact_boundary", "uuid": "c2"])
        let after = records(try imported([prompt("p1", "Hello"), done, command, compacted]))
        #expect(after.filter { ["c1", "c2"].contains($0.id) }.map(\.turnID) == [nil, nil])
        #expect(turns(after.map { .record($0) }) == [.started, .ended(.completed)])
        let during = records(try imported([prompt("p1", "Hello"), uses("m1", "t1", "Bash", ["command": "make"]), compacted]))
        #expect(during.first { $0.id == "c2" }?.turnID == "p1")
    }

    /// Claude leaves them in the file, and goes on from an earlier row.
    @Test func messagesThatTheUserTookBackAreNotImported() throws {
        func row(_ line: Data, after parent: String?) throws -> Data {
            var row = try #require(JSONSerialization.jsonObject(with: line) as? [String: Any])
            row["parentUuid"] = parent
            return json(row)
        }
        let first = [try row(prompt("p1", "One"), after: nil), try row(said("m1", "First."), after: "p1")]
        let second = [try row(prompt("p2", "Two"), after: "u-m1"), try row(said("m2", "Second."), after: "p2")]
        let third = [try row(prompt("p3", "Three"), after: "u-m1"), try row(said("m3", "Third."), after: "p3")]
        #expect(messages(try imported(first + second + third)) == ["One", "First.", "Three", "Third."])
        #expect(messages(try imported(first + second + third + [row(prompt("p4", "Four"), after: "u-m2")])) == ["One", "First.", "Two", "Second.", "Four"])
        #expect(messages(try imported(first + second)) == ["One", "First.", "Two", "Second."])
        let start = json(["type": "attachment", "uuid": "s0", "attachment": ["type": "hook_success"]])
        #expect(messages(try imported([start, row(prompt("p1", "One"), after: "s0"), first[1], row(prompt("p2", "Two"), after: "s0")])) == ["Two"])

        let both = [try row(uses("m2", "t1", "Read", ["file_path": "/a"]), after: "p1"), try row(uses("m3", "t2", "Read", ["file_path": "/b"]), after: "u-m2"),
                    try row(returned("t1", "a", isError: false), after: "u-m2"), try row(returned("t2", "b", isError: false), after: "u-m3")]
        let steps = records(try imported([first[0]] + both + [row(prompt("p2", "Two"), after: "r-t2")])).filter { $0.id == "m2:0" }
        #expect(steps.count == 2)
        let note = try row(json(["type": "user", "uuid": "n", "isMeta": true, "message": ["content": "[Image: 10x10]"]]), after: "r-t1")
        let noted = try [first[0]] + both[...2] + [note, row(said("m4", "Seen."), after: "n"), both[3], row(prompt("p2", "Two"), after: "r-t2")]
        #expect(messages(try imported(noted)) == ["One", "Seen.", "Two"])

        let interrupted = try row(prompt("i", "[Request interrupted by user for tool use]"), after: "u-m2")
        #expect(turns(try imported([first[0], both[0], interrupted, both[2]])) == [.started, .ended(.stopped)])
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

    private func uses(_ id: String, _ toolID: String, _ name: String, _ input: [String: Any], parent: String? = nil, agent: String? = nil) -> Data {
        var message: [String: Any] = ["type": "assistant", "uuid": "u-\(id)", "message": [
            "id": id, "content": [["type": "tool_use", "id": toolID, "name": name, "input": input]],
        ]]
        message["parent_tool_use_id"] = parent
        message["agent_id"] = agent
        return json(message)
    }

    private func returned(_ toolID: String, _ text: String, isError: Bool) -> Data {
        json(["type": "user", "uuid": "r-\(toolID)", "message": ["role": "user", "content": [
            ["type": "tool_result", "tool_use_id": toolID, "content": text, "is_error": isError],
        ]]])
    }

    private func imported(_ rows: [Data]) throws -> [ConversationEvent] {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(rows.joined(separator: Data("\n".utf8))).write(to: file)
        return try ClaudeTranscriptImport.events(at: file)
    }

    private func partial(_ event: [String: Any]) -> Data { json(["type": "stream_event", "event": event]) }

    private var finished: Data { json(["type": "result", "subtype": "success", "terminal_reason": "completed"]) }

    private var stopped: Data { json(["type": "result", "subtype": "error_during_execution", "terminal_reason": "aborted_tools"]) }

    private var announced: Data { json(["type": "system", "subtype": "init", "cwd": "/w"]) }

    private var idle: Data { json(["type": "system", "subtype": "session_state_changed", "state": "idle"]) }

    private func asks(_ requestID: String, _ toolID: String, _ name: String, _ input: [String: Any]) -> Data {
        json(["type": "control_request", "request_id": requestID,
              "request": ["subtype": "can_use_tool", "tool_name": name, "tool_use_id": toolID, "input": input]])
    }
}
