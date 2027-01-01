import Foundation
import GrafttyProtocol

/// Turns the messages of one directly connected Claude into conversation
/// events. It remembers what is still open, so it needs every line in order.
struct ClaudeStreamDecoder {
    typealias JSON = [String: Any]

    /// A tool call, which its result, request or subagent refers to later.
    private struct Call {
        let recordID: String
        let turnID: String?
        let causeID: String?
        let actor: ConversationActor
        let name: String
        let input: JSON
        var step: ConversationStep
        var isOpen = true
        var isDenied = false

        func record(_ body: ConversationBody, at: Date?) -> ConversationRecord {
            .init(id: recordID, turnID: turnID, causeID: causeID, actor: actor, at: at, body: body)
        }
    }

    private struct OpenRequest {
        var record: ConversationRecord
        let callID: String
    }

    private static let subagentTools: Set<String> = ["Agent", "Task"]
    private static let silentBlocks: Set<String> = ["thinking", "redacted_thinking"]
    private static let maximumDiffLength = 60_000

    private var settings = ConversationSettings(
        modes: [.init(id: "default", label: "Ask first"), .init(id: "acceptEdits", label: "Accept edits"),
                .init(id: "plan", label: "Plan first"), .init(id: "auto", label: "Auto")],
        capabilities: ["stop", "stopTask", "setModel", "setEffort", "setMode"])
    private var folder: String?
    private var turnID: String?
    private var lastTurnID: String?
    /// The finished task that the next automatic turn answers.
    private var finishedTaskID: String?
    /// The position of the next whole block, by message.
    private var nextBlock: [String: Int] = [:]
    private var streamingMessageID: String?
    private var calls: [String: Call] = [:]
    private var requests: [String: OpenRequest] = [:]
    private var tasks: [String: ConversationRecord] = [:]

    mutating func decode(_ line: Data) -> [ConversationEvent] {
        guard line.contains(where: { $0 > UInt8(ascii: " ") }) else { return [] }
        guard let message = (try? JSONSerialization.jsonObject(with: line)) as? JSON else { return [.unknown(kind: "unreadable")] }
        return decode(message)
    }

    mutating func decode(_ message: JSON) -> [ConversationEvent] {
        guard let type = message["type"] as? String else { return [.unknown(kind: "unreadable")] }
        let kind = type == "system" ? "system/\(message["subtype"] as? String ?? "")" : type
        switch ClaudeStream.messages[kind] {
        case .hidden: return []
        case .notSupported, nil: return unknown(kind, id: message["uuid"] as? String)
        case .shown: break
        }
        let at = Self.date(message["timestamp"])
        switch kind {
        case "user": return user(message, at: at)
        case "assistant": return assistant(message, at: at)
        case "stream_event": return partial(message)
        case "result": return result(message, at: at)
        case "control_request": return request(message)
        case "control_response": return response(message)
        case "control_cancel_request": return withdraw(message["request_id"] as? String)
        case "prompt_suggestion": return suggestion(message)
        case "system/init": return start(message)
        case "system/status": return change { if let mode = message["permissionMode"] as? String { $0.mode = mode } }
        case "system/commands_changed": return change { $0.commands = Self.commands(message["commands"]) }
        case "system/task_started", "system/task_updated", "system/task_notification": return task(message, at: at)
        case "system/background_tasks_changed": return runningTasks(message)
        default: return notice(kind, message, at: at)
        }
    }

    private func unknown(_ kind: String, id: String?) -> [ConversationEvent] {
        guard let id else { return [.unknown(kind: kind)] }
        return [.record(.init(id: id, turnID: turnID, actor: .agent, body: .unknown(kind: kind)))]
    }

    // MARK: Turns

    private mutating func begin(_ id: String, causeID: String?, actor: ConversationActor, at: Date?) -> [ConversationEvent] {
        turnID = id
        finishedTaskID = nil
        return change { $0.suggestion = nil }
            + [.record(.init(id: id + "-started", turnID: id, causeID: causeID, actor: actor, at: at, body: .turn(.started)))]
    }

    /// Claude began to work without a message from anyone.
    private mutating func beginAutomaticTurn(_ messageID: String, at: Date?) -> [ConversationEvent] {
        guard turnID == nil else { return [] }
        return begin(messageID, causeID: finishedTaskID.flatMap { tasks[$0]?.id }, actor: .graftty, at: at)
    }

    private mutating func result(_ message: JSON, at: Date?) -> [ConversationEvent] {
        streamingMessageID = nil
        guard let turnID else { return [] }
        var events: [ConversationEvent] = []
        for (id, open) in requests.sorted(by: { $0.value.record.id < $1.value.record.id }) where !open.record.actor.isSubagent {
            events += settle(id, as: .interrupted)
        }
        let unfinished = calls.filter { $0.value.isOpen && !$0.value.actor.isSubagent }.sorted { $0.value.recordID < $1.value.recordID }
        for (id, call) in unfinished where calls[id]?.isOpen == true {
            calls[id]?.isOpen = false
            if Self.askKind(call.name) != nil {
                events.append(.record(call.record(.ask(ask(call, state: .interrupted)), at: at)))
            } else {
                var step = call.step
                step.state = .stopped
                events.append(.record(call.record(.step(step), at: at)))
            }
        }
        self.turnID = nil
        lastTurnID = turnID
        events.append(.record(.init(id: turnID + "-ended", turnID: turnID, actor: .agent, at: at, body: .turn(.ended(Self.reason(message))))))
        return events
    }

    private static func reason(_ message: JSON) -> ConversationTurn.Reason {
        let terminal = message["terminal_reason"] as? String
        if terminal?.hasPrefix("aborted") == true { return .stopped }
        if terminal == ClaudeTranscriptImport.cutOff { return .cutOff }
        let subtype = message["subtype"] as? String
        if subtype == "success", message["is_error"] as? Bool != true { return .completed }
        switch subtype {
        case "error_max_turns": return .failed("Claude reached its limit of steps for one turn.")
        case "error_max_budget_usd": return .failed("Claude reached its spending limit.")
        default:
            let words = [message["result"] as? String].compactMap { $0 } + (message["errors"] as? [String] ?? [])
            return .failed(words.first { !$0.isEmpty && !$0.hasPrefix("[ede_diagnostic]") } ?? "Claude stopped because of an error.")
        }
    }

    // MARK: Messages

    private mutating func user(_ message: JSON, at: Date?) -> [ConversationEvent] {
        let content = (message["message"] as? JSON)?["content"]
        let blocks = content as? [JSON] ?? []
        let results = blocks.filter { $0["type"] as? String == "tool_result" }
        if !results.isEmpty { return results.flatMap { finish($0, details: message["tool_use_result"], at: at) } }
        guard message["isReplay"] as? Bool == true, !Self.isFromSubagent(message), let id = message["uuid"] as? String else { return [] }
        let text = content as? String ?? blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
        return taken(id, text, origin: message["origin"] as? JSON, at: at)
    }

    /// A message that a turn took in.
    private mutating func taken(_ id: String, _ text: String, origin: JSON?, at: Date?) -> [ConversationEvent] {
        var actor = ConversationActor.user, body = ConversationMessage(text: ClaudePaste.unwrapped(text), submissionID: id, delivery: .seen)
        switch origin?["kind"] as? String {
        case "human", nil:
            if let command = ClaudeTranscriptDecoder.terminalCommand(text) {
                return command.isEmpty ? [] : [.record(.init(id: id, turnID: turnID, actor: .user, at: at, body: .notice(.init(text: command))))]
            }
        case "peer":
            let (name, words) = Self.peerMessage(text, origin: origin)
            actor = .peer(name: name)
            body = .init(text: words, delivery: .seen)
        case "task-notification": return []
        case let kind?:
            actor = .unknown(kind)
            body = .init(text: text, delivery: .seen)
        }
        let isFirst = turnID == nil
        let record = ConversationEvent.record(.init(id: id, turnID: turnID ?? id, actor: actor, at: at, body: .message(body)))
        return [record] + (isFirst ? begin(id, causeID: id, actor: actor, at: at) : [])
    }

    private static func peerMessage(_ text: String, origin: JSON?) -> (name: String, text: String) {
        let envelope = ClaudeTranscriptDecoder.crossSessionMessage(text, origin: origin)
        for part in WorktreePromptContent.chatParts(in: envelope) {
            if case .agent(let sender) = part.source { return (WorktreePromptContent.senderName(sender) ?? "Another agent", part.text) }
        }
        return (origin?["name"] as? String ?? "Another agent", text)
    }

    private mutating func partial(_ message: JSON) -> [ConversationEvent] {
        guard !Self.isFromSubagent(message), let event = message["event"] as? JSON else { return [] }
        switch event["type"] as? String {
        case "message_start":
            guard let id = (event["message"] as? JSON)?["id"] as? String else { return [] }
            streamingMessageID = id
            return beginAutomaticTurn(id, at: nil)
        case "content_block_start":
            guard let id = streamingMessageID, let index = event["index"] as? Int else { return [] }
            nextBlock[id] = index
            guard (event["content_block"] as? JSON)?["type"] as? String == "text" else { return [] }
            return [.record(.init(id: "\(id):\(index)", turnID: turnID, actor: .agent, body: .message(.init(text: "", isComplete: false))))]
        case "content_block_delta":
            guard let id = streamingMessageID, let index = event["index"] as? Int,
                  let delta = event["delta"] as? JSON, delta["type"] as? String == "text_delta",
                  let text = delta["text"] as? String, !text.isEmpty else { return [] }
            return [.textDelta(id: "\(id):\(index)", delta: text)]
        default: return []
        }
    }

    private mutating func assistant(_ message: JSON, at: Date?) -> [ConversationEvent] {
        guard let body = message["message"] as? JSON, let id = body["id"] as? String else { return [] }
        let parent = (message["parent_tool_use_id"] as? String).flatMap { calls[$0] }
        let actor = Self.isFromSubagent(message) ? subagent(message["agent_id"] as? String, parent: parent) : .agent
        var events = actor.isSubagent ? [] : beginAutomaticTurn(id, at: at)
        if let usage = message["context_usage"] as? JSON, !actor.isSubagent,
           let used = usage["total_tokens"] as? Double, let size = usage["raw_max_tokens"] as? Double, size > 0 {
            events += change { $0.contextUsed = min(1, used / size) }
        }
        if let index = message["apiBlockIndex"] as? Int { nextBlock[id] = index }
        for block in body["content"] as? [JSON] ?? [] {
            let index = nextBlock[id, default: 0]
            nextBlock[id] = index + 1
            let recordID = "\(id):\(index)"
            let turn = actor.isSubagent ? parent?.turnID : turnID
            func record(_ body: ConversationBody) -> ConversationEvent {
                .record(.init(id: recordID, turnID: turn, causeID: parent?.recordID, actor: actor, at: at, body: body))
            }
            switch block["type"] as? String {
            case "text":
                guard let text = block["text"] as? String, !text.isEmpty else { continue }
                events.append(record(.message(.init(text: text))))
            case "tool_use":
                guard let callID = block["id"] as? String else { continue }
                let name = block["name"] as? String ?? "tool", input = block["input"] as? JSON ?? [:]
                let call = Call(recordID: recordID, turnID: turn, causeID: parent?.recordID, actor: actor, name: name, input: input,
                                step: step(name, input))
                calls[callID] = call
                // A question or plan shows once Claude asks for its answer.
                if Self.askKind(name) == nil { events.append(.record(call.record(.step(call.step), at: at))) }
            case let type? where Self.silentBlocks.contains(type): continue
            case let type: events.append(record(.unknown(kind: type ?? "block")))
            }
        }
        return events
    }

    private static func isFromSubagent(_ message: JSON) -> Bool { message["parent_tool_use_id"] is String }

    private func subagent(_ id: String?, parent: Call?) -> ConversationActor {
        .subagent(id: id ?? parent?.recordID ?? "subagent", name: parent?.step.summary)
    }

    // MARK: Steps

    private func step(_ name: String, _ input: JSON) -> ConversationStep {
        let path = (input["file_path"] ?? input["notebook_path"] ?? input["path"]) as? String
        let changes = Self.edits(name, input).compactMap { AgentChatDiff.synthesize(old: $0.old, new: $0.new, limit: .max) }.map(AgentChatDiff.parse)
        var summary = input["description"] as? String
        if name.hasSuffix("context_update") { summary = (input["historyEntry"] as? JSON)?["headline"] as? String }
        let command = input["command"] as? String
        return ConversationStep(
            tool: name, summary: summary ?? ["pattern", "query", "url"].lazy.compactMap { input[$0] as? String }.first,
            command: command, folder: command == nil ? nil : folder, paths: path.map { [$0] } ?? [],
            added: changes.isEmpty ? nil : changes.reduce(0) { $0 + $1.additions },
            removed: changes.isEmpty ? nil : changes.reduce(0) { $0 + $1.deletions }, state: .running)
    }

    private mutating func finish(_ result: JSON, details: Any?, at: Date?) -> [ConversationEvent] {
        guard let id = result["tool_use_id"] as? String, let call = calls[id], call.isOpen else { return [] }
        calls[id]?.isOpen = false
        let isError = result["is_error"] as? Bool == true, details = details as? JSON
        if let kind = Self.askKind(call.name) {
            requests = requests.filter { $0.value.callID != id }
            let answers = Self.answers(details?["answers"], to: call)
            let summary = isError ? Self.refusal(kind) : kind == .plan ? "Approved" : answers
            return [.record(call.record(.ask(ask(call, state: .answered(summary: summary))), at: at))]
        }
        let text = Self.text(result["content"])
        var step = call.step
        step.state = call.isDenied || details?["interrupted"] as? Bool == true || result["wasDenied"] as? Bool == true ? .stopped : isError ? .failed : .finished
        if isError, let code = text.firstMatch(of: #/^Exit code (\d+)/#) { step.exitStatus = Int(code.1) }
        step = ConversationStep(
            tool: step.tool, summary: step.summary, command: step.command, folder: step.folder, paths: step.paths,
            added: step.added, removed: step.removed, exitStatus: step.exitStatus, outputBytes: text.utf8.count, outputTail: text, state: step.state)
        return [.record(call.record(.step(step), at: at))]
    }

    private static func text(_ content: Any?) -> String {
        content as? String ?? (content as? [JSON] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
    }

    private static func edits(_ name: String, _ input: JSON) -> [(old: String, new: String)] {
        switch name {
        case "Edit", "MultiEdit":
            return (input["edits"] as? [JSON] ?? [input]).compactMap { edit in
                guard let old = edit["old_string"] as? String, let new = edit["new_string"] as? String else { return nil }
                return (old, new)
            }
        case "Write": return (input["content"] as? String).map { [("", $0)] } ?? []
        case "NotebookEdit" where input["edit_mode"] as? String != "delete": return (input["new_source"] as? String).map { [("", $0)] } ?? []
        default: return []
        }
    }

    private static func diff(_ name: String, _ input: JSON) -> String? {
        guard let path = (input["file_path"] ?? input["notebook_path"]) as? String else { return nil }
        let hunks = edits(name, input).compactMap { AgentChatDiff.synthesize(old: $0.old, new: $0.new, limit: maximumDiffLength) }
        guard !hunks.isEmpty else { return nil }
        let name = path.hasPrefix("/") ? path : "/" + path
        return (["--- a\(name)", "+++ b\(name)"] + hunks.flatMap { ["@@", $0] }).joined(separator: "\n")
    }

    // MARK: Asks

    private static func askKind(_ tool: String) -> ConversationAsk.Kind? {
        switch tool {
        case "AskUserQuestion": .question
        case "ExitPlanMode": .plan
        default: nil
        }
    }

    private func ask(_ call: Call, state: ConversationAsk.State = .open, request: JSON = [:]) -> ConversationAsk {
        if call.name == "ExitPlanMode" {
            return .init(kind: .plan, state: state, plan: call.input["plan"] as? String,
                         modes: (request["auto_mode_offered"] as? Bool == true ? ["auto"] : []) + ["acceptEdits", "default"])
        }
        let questions = AgentChatQuestions.decode(call.input["questions"], from: .claude)
        return .init(kind: .question, state: state, questions: questions ?? [], answerableInChat: questions != nil)
    }

    private mutating func request(_ message: JSON) -> [ConversationEvent] {
        let request = message["request"] as? JSON ?? [:], subtype = request["subtype"] as? String ?? ""
        guard let id = message["request_id"] as? String, ClaudeStream.controlRequests[subtype] == .shown else {
            if case .hidden = ClaudeStream.controlRequests[subtype] { return [] }
            return unknown("control_request/\(subtype)", id: message["request_id"] as? String)
        }
        let name = request["tool_name"] as? String ?? "tool", input = request["input"] as? JSON ?? [:]
        let callID = request["tool_use_id"] as? String ?? id
        let known = calls[callID]
        let actor = known?.actor ?? (request["agent_id"] as? String).map { .subagent(id: $0, name: nil) } ?? .agent
        let call = Call(recordID: known?.recordID ?? callID, turnID: known?.turnID ?? turnID, causeID: known?.causeID, actor: actor,
                        name: name, input: input, step: step(name, input))
        let record: ConversationRecord
        if Self.askKind(name) != nil {
            calls[callID] = call
            record = call.record(.ask(ask(call, request: request)), at: nil)
        } else {
            record = .init(id: call.recordID + "-approval", turnID: call.turnID, causeID: call.recordID, actor: actor,
                           body: .ask(approval(call, request)))
        }
        requests[id] = .init(record: record, callID: callID)
        return [.record(record)]
    }

    private func approval(_ call: Call, _ request: JSON) -> ConversationAsk {
        let diff = Self.diff(call.name, call.input)
        let command = call.input["command"] as? String
        return .init(
            kind: .approval, why: call.input["description"] as? String ?? request["decision_reason"] as? String,
            command: diff == nil ? command ?? Self.wholeInput(call) : nil, folder: command == nil ? nil : folder, diff: diff,
            sessionRule: request["suppress_always_allow_rule"] as? Bool == true ? nil : Self.rule(request["permission_suggestions"]))
    }

    /// Nobody can judge a request from a part of it.
    private static func wholeInput(_ call: Call) -> String {
        let input = (try? JSONSerialization.data(withJSONObject: call.input, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return "\(call.name) \(String(decoding: input, as: UTF8.self))"
    }

    /// The rule that Claude offers, in its own notation.
    private static func rule(_ suggestions: Any?) -> String? {
        let offers = (suggestions as? [JSON] ?? []).filter { $0["type"] as? String == "addRules" }
        guard let offer = offers.first, offers.count == 1, offer["behavior"] as? String == "allow",
              let rules = offer["rules"] as? [JSON], !rules.isEmpty else { return nil }
        let names = rules.compactMap { rule in
            (rule["toolName"] as? String).map { tool in (rule["ruleContent"] as? String).map { "\(tool)(\($0))" } ?? tool }
        }
        return names.count == rules.count ? names.joined(separator: ", ") : nil
    }

    private mutating func settle(_ requestID: String, as state: ConversationAsk.State) -> [ConversationEvent] {
        guard let open = requests.removeValue(forKey: requestID), case .ask(var ask) = open.record.body else { return [] }
        if Self.askKind(calls[open.callID]?.name ?? "") != nil { calls[open.callID]?.isOpen = false }
        ask.state = state
        var record = open.record
        record.body = .ask(ask)
        return [.record(record)]
    }

    private mutating func withdraw(_ requestID: String?) -> [ConversationEvent] {
        requestID.map { settle($0, as: .withdrawn) } ?? []
    }

    /// Claude returns Graftty's answers, and its own answers to Graftty.
    private mutating func response(_ message: JSON) -> [ConversationEvent] {
        guard let response = message["response"] as? JSON, response["subtype"] as? String == "success",
              let body = response["response"] as? JSON else { return [] }
        guard let id = response["request_id"] as? String, let open = requests[id], case .ask(let ask) = open.record.body else {
            return initialized(body)
        }
        if body["behavior"] as? String == "deny" {
            calls[open.callID]?.isDenied = true
            return settle(id, as: .answered(summary: Self.refusal(ask.kind)))
        }
        let summary: String = switch ask.kind {
        case .question: calls[open.callID].map { Self.answers((body["updatedInput"] as? JSON)?["answers"], to: $0) } ?? ""
        case .plan: "Approved"
        case .approval, .unknown: (body["updatedPermissions"] as? [Any])?.isEmpty == false ? "Allowed for this session" : "Allowed"
        }
        return settle(id, as: .answered(summary: summary))
    }

    private static func refusal(_ kind: ConversationAsk.Kind) -> String {
        switch kind {
        case .question: "Not answered"
        case .plan: "Changes requested"
        case .approval, .unknown: "Denied"
        }
    }

    private static func answers(_ answers: Any?, to call: Call) -> String {
        let answers = answers as? JSON ?? [:]
        return (call.input["questions"] as? [JSON] ?? []).compactMap { $0["question"] as? String }
            .compactMap { answers[$0] as? String }.joined(separator: ", ")
    }

    // MARK: Settings

    private mutating func change(_ edit: (inout ConversationSettings) -> Void) -> [ConversationEvent] {
        let before = settings
        edit(&settings)
        return settings == before ? [] : [.settings(settings)]
    }

    private mutating func initialized(_ body: JSON) -> [ConversationEvent] {
        guard let models = body["models"] as? [JSON] else { return [] }
        return change {
            $0.commands = Self.commands(body["commands"])
            $0.models = models.compactMap { model in
                guard let id = model["value"] as? String else { return nil }
                return .init(id: id, label: model["displayName"] as? String ?? id, efforts: model["supportedEffortLevels"] as? [String] ?? [])
            }
        }
    }

    private static func commands(_ list: Any?) -> [AgentChatCommand] {
        (list as? [JSON] ?? []).compactMap { command in
            guard let name = command["name"] as? String else { return nil }
            let hint = command["argumentHint"] as? String
            return .init(name: name, description: command["description"] as? String ?? "", argumentHint: hint?.isEmpty == true ? nil : hint)
        }
    }

    private mutating func start(_ message: JSON) -> [ConversationEvent] {
        folder = message["cwd"] as? String ?? folder
        return change {
            $0.model = message["model"] as? String ?? $0.model
            $0.mode = message["permissionMode"] as? String ?? $0.mode
            $0.effort = message["effort"] as? String ?? $0.effort
            if let names = message["terminal_slash_commands"] as? [String] {
                $0.terminalOnlyCommands = names.map { .init(name: $0, description: "") }
            }
        }
    }

    private mutating func suggestion(_ message: JSON) -> [ConversationEvent] {
        guard turnID == nil, let lastTurnID, let text = message["suggestion"] as? String, !text.isEmpty else { return [] }
        return change { $0.suggestion = .init(text: text, turnID: lastTurnID) }
    }

    // MARK: Tasks

    private mutating func task(_ message: JSON, at: Date?) -> [ConversationEvent] {
        guard let id = message["task_id"] as? String, message["ambient"] as? Bool != true, message["skip_transcript"] as? Bool != true else { return [] }
        let news = message["patch"] as? JSON ?? message
        let call = (message["tool_use_id"] as? String).flatMap { calls[$0] }
        // While its call is open, Claude waits for it, so the step shows it.
        guard tasks[id] != nil || news["is_backgrounded"] as? Bool == true || call?.isOpen == false else { return [] }
        let isRunning = !["completed", "failed", "killed", "stopped"].contains(news["status"] as? String ?? "running")
        if !isRunning { finishedTaskID = id }
        return update(id, name: message["description"] as? String ?? call?.step.summary, call: call, isRunning: isRunning, at: at)
    }

    private mutating func update(_ id: String, name: String?, call: Call?, isRunning: Bool, at: Date? = nil) -> [ConversationEvent] {
        var known = name ?? "Background task"
        if case .task(let task) = tasks[id]?.body {
            known = task.name
            if task.isRunning == isRunning || !task.isRunning { return [] }
        }
        let record = ConversationRecord(
            id: "task-" + id, turnID: tasks[id].map(\.turnID) ?? call?.turnID ?? turnID, causeID: tasks[id]?.causeID ?? call?.recordID,
            actor: .agent, at: at, body: .task(.init(name: known, isRunning: isRunning, canStop: isRunning)))
        tasks[id] = record
        return [.record(record)]
    }

    private mutating func runningTasks(_ message: JSON) -> [ConversationEvent] {
        let running = (message["tasks"] as? [JSON] ?? []).filter { $0["ambient"] as? Bool != true }
        let ids = Set(running.compactMap { $0["task_id"] as? String })
        // `task_started` follows and names the call that began it.
        return tasks.keys.filter { !ids.contains($0) }.sorted().flatMap { update($0, name: nil, call: nil, isRunning: false) }
    }

    // MARK: Notices

    private func notice(_ kind: String, _ message: JSON, at: Date?) -> [ConversationEvent] {
        var id = message["uuid"] as? String
        var text = message["content"] as? String ?? "", detail: String?
        switch kind {
        case "conversation_reset": text = "Claude started a new conversation"
        case "system/compact_boundary": text = "Conversation compacted"
        case "system/session_writes_lost": text = "Claude couldn't save part of this conversation"
        case "system/api_retry":
            // Every attempt replaces the one before.
            id = (turnID ?? "claude") + "-retry"
            text = "Claude's service didn't answer. Claude is trying again."
            detail = message["error"] as? String
        default: break
        }
        guard let id, !text.isEmpty else { return [] }
        return [.record(.init(id: id, turnID: turnID, actor: .agent, at: at, body: .notice(.init(text: text, technicalDetail: detail))))]
    }

    private static func date(_ text: Any?) -> Date? {
        (text as? String).flatMap { try? Date($0, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) }
    }
}

private extension ConversationActor {
    var isSubagent: Bool { if case .subagent = self { true } else { false } }
}
