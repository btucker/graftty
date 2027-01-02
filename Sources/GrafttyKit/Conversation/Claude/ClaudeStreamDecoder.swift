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
        /// Nil when Graftty doesn't know where it runs.
        let folder: String?
        var step: ConversationStep
        var isOpen = true
        var isDenied = false
        var subagent: ConversationActor?

        func record(_ body: ConversationBody, at: Date?) -> ConversationRecord {
            .init(id: recordID, turnID: turnID, causeID: causeID, actor: actor, at: at, body: body)
        }
    }

    private struct OpenRequest {
        var record: ConversationRecord
        let callID: String
    }

    private struct ReturnedMessage {
        let id: String
        let text: String
        let attachments: [String]
        let origin: JSON?
        let at: Date?
    }

    private struct EndedTask {
        let id: String
        let recordID: String
        let wasStopped: Bool
    }

    struct Limit {
        let type: String?
        /// Nil when waiting doesn't end it.
        let resetsAt: Date?
    }

    private static let subagentTools: Set<String> = ["Agent", "Task"]
    private static let offByDefault: Set<String> = ["dangerouslyDisableSandbox", "replace_all", "run_in_background"]
    private static let silentBlocks: Set<String> = ["thinking", "redacted_thinking"]

    private var settings = ConversationSettings(
        modes: [.init(id: "default", label: "Ask first"), .init(id: "acceptEdits", label: "Accept edits"),
                .init(id: "plan", label: "Plan first"), .init(id: "auto", label: "Auto")],
        capabilities: ["stop", "stopTask", "setModel", "setEffort", "setMode"])
    /// The step whose whole output or diff to keep. Its record has only the end of it.
    var detailedRecordID: String?
    private(set) var detail: String?
    private var folder: String?
    private var turnID: String?
    private var lastTurnID: String?
    /// The `error` of Claude's newest message in this turn.
    private var error: String?
    /// The usage limit that Claude is at. Claude reports it only when it changes.
    private(set) var limit: Limit?
    /// Whether `init` announced the turn that comes next. Nil while nothing tells.
    private var isTurnAnnounced: Bool?
    /// What came back before its turn was announced. Claude answers a group in one turn, which has the last one's ID.
    /// It also returns a message that it already had, and then no turn follows.
    private var earlyMessages: [ReturnedMessage] = []
    /// Claude sends the output of a command before the command.
    private var commandOutput: [ConversationEvent] = []
    /// Claude answers the oldest first, each in a turn of its own. It may not answer a task that was stopped.
    private var unansweredTasks: [EndedTask] = []
    /// The position of the next whole block, by message.
    private var nextBlock: [String: Int] = [:]
    private var streamingMessageID: String?
    /// The text that Claude is writing. It stays without a whole message when Claude is stopped.
    private var unfinishedText: (record: ConversationRecord, text: String)?
    /// The records of each whole message, by the ID that Claude uses to take it back.
    private var writtenRecords: [String: [String]] = [:]
    private var calls: [String: Call] = [:]
    private var requests: [String: OpenRequest] = [:]
    private var tasks: [String: ConversationRecord] = [:]
    private var taskRuns: [String: (number: Int, id: String?)] = [:]
    private var backgroundTasks: Set<String> = []
    /// The `task_started` of each task that its call waits for. Later messages don't repeat its name and call.
    private var foregroundTasks: [String: JSON] = [:]
    /// What the list of models calls each model that Claude names in full.
    private var listedModels: [String: String] = [:]

    mutating func decode(_ line: Data) -> [ConversationEvent] {
        guard line.contains(where: { $0 > UInt8(ascii: " ") }) else { return [] }
        guard let message = (try? JSONSerialization.jsonObject(with: line)) as? JSON else { return [.unknown(kind: "unreadable")] }
        return decode(message)
    }

    mutating func decode(_ message: JSON) -> [ConversationEvent] {
        guard let type = message["type"] as? String else { return [.unknown(kind: "unreadable")] }
        let kind = type == "system" ? "system/\(message["subtype"] as? String ?? "")" : type
        switch ClaudeStream.messages[kind] {
        case .hidden:
            if kind == "system/session_state_changed", message["state"] as? String == "idle" {
                unansweredTasks = []
                earlyMessages = []
            }
            if kind == "rate_limit_event", let info = message["rate_limit_info"] as? JSON { readLimit(info) }
            return []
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
        error = nil
        return change { $0.suggestion = nil }
            + [.record(.init(id: id + "-started", turnID: id, causeID: causeID, actor: actor, at: at, body: .turn(.started)))]
    }

    /// Claude began to work without a message from anyone.
    private mutating func beginAutomaticTurn(_ messageID: String, at: Date?) -> [ConversationEvent] {
        guard turnID == nil else { return [] }
        if let message = earlyMessages.popLast() { return takeGroup(message) }
        let next = unansweredTasks.firstIndex { !$0.wasStopped } ?? unansweredTasks.indices.last
        return begin(messageID, causeID: next.map { unansweredTasks.remove(at: $0).recordID }, actor: .graftty, at: at)
    }

    private mutating func result(_ message: JSON, at: Date?) -> [ConversationEvent] {
        streamingMessageID = nil
        if isTurnAnnounced != nil { isTurnAnnounced = false }
        guard let turnID else { return takeCommandOutput() + failure(message, at: at) }
        var events = finishText() + settleRequests(as: .interrupted) { !$0.record.actor.isSubagent }
        events += stopCalls(at: at) { !$0.actor.isSubagent }
        let background = Set(tasks.filter(\.value.isRunningTask).keys)
        events += settleRequests(as: .interrupted) { [calls] in
            guard case .subagent(let id, _) = $0.record.actor else { return false }
            return calls[$0.callID] == nil && !background.contains(id)
        }
        self.turnID = nil
        lastTurnID = turnID
        let reason = Self.reason(message)
        if reason == .completed { limit = nil }
        events.append(.record(.init(id: turnID + "-ended", turnID: turnID, actor: .agent, at: at, failureCause: failureCause(of: reason),
                                    body: .turn(.ended(reason)))))
        return events
    }

    private func failureCause(of reason: ConversationTurn.Reason) -> ConversationFailureCause? {
        guard case .failed = reason else { return nil }
        return switch error {
        case "rate_limit": .usageLimit(resetsAt: limit?.resetsAt)
        case "authentication_failed": .signedOut
        default: nil
        }
    }

    /// Some models have a limit of their own, so a subagent can report that another limit isn't reached.
    private mutating func readLimit(_ info: JSON) {
        let type = info["rateLimitType"] as? String
        switch info["status"] as? String {
        case "rejected":
            let resetsAt = info["errorCode"] as? String == "credits_required" ? nil : info["resetsAt"] as? Double
            limit = .init(type: type, resetsAt: resetsAt.map(Date.init(timeIntervalSince1970:)))
        case "allowed", "allowed_warning": if type == limit?.type { limit = nil }
        default: break
        }
    }

    /// Claude couldn't begin a turn at all.
    private func failure(_ message: JSON, at: Date?) -> [ConversationEvent] {
        guard case .failed(let reason) = Self.reason(message), let id = message["uuid"] as? String else { return [] }
        return [.record(.init(id: id, actor: .agent, at: at, body: .notice(.init(text: reason))))]
    }

    /// Stops what these calls still do, with the work of every subagent that only they wait for.
    private mutating func stopCalls(at: Date?, where isIncluded: (Call) -> Bool) -> [ConversationEvent] {
        var events: [ConversationEvent] = []
        for (id, call) in calls.filter({ $0.value.isOpen && isIncluded($0.value) }).sorted(by: { $0.value.recordID < $1.value.recordID }) {
            events += settleRequests(as: .interrupted) { $0.callID == id }
            guard calls[id]?.isOpen == true else { continue }
            calls[id]?.isOpen = false
            if Self.askKind(call.name) != nil {
                events.append(.record(call.record(.ask(ask(call, state: .interrupted)), at: at)))
            } else {
                var step = call.step
                step.state = .stopped
                events.append(.record(call.record(.step(step), at: at)))
            }
            events += stopSubagent(of: call, at: at)
        }
        return events
    }

    private mutating func stopSubagent(of call: Call, at: Date?) -> [ConversationEvent] {
        let runsInBackground = tasks.values.contains { $0.causeID == call.recordID && $0.isRunningTask }
        guard case .subagent(let id, _) = call.subagent, !runsInBackground else { return [] }
        return settleRequests(as: .interrupted) { if case .subagent(id, _) = $0.record.actor { true } else { false } }
            + stopCalls(at: at) { $0.causeID == call.recordID }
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
        let origin = Self.origin(of: text, message["origin"])
        guard message["isSynthetic"] as? Bool != true || Self.bringsNews(origin) else { return [] }
        let returned = ReturnedMessage(id: id, text: text, attachments: blocks.compactMap(Self.attachment), origin: origin, at: at)
        let canBeginTurn = ClaudeTranscriptDecoder.terminalCommand(text) == nil && origin?["kind"] as? String != "task-notification"
        guard canBeginTurn else { return taken(returned, in: turnID) }
        if turnID == nil, isTurnAnnounced == false {
            earlyMessages.append(returned)
            return []
        }
        return takeGroup(returned)
    }

    private static func attachment(_ block: JSON) -> String? {
        switch block["type"] as? String {
        case "image": "Image"
        case "document": block["title"] as? String ?? "File"
        default: nil
        }
    }

    /// Claude puts the content of the whole group into its last message.
    private mutating func takeGroup(_ last: ReturnedMessage) -> [ConversationEvent] {
        let earlier = earlyMessages, words = earlier.map { $0.text + "\n" }.joined()
        earlyMessages = []
        let own = last.text.hasPrefix(words) ? String(last.text.dropFirst(words.count)) : last.text
        let names = earlier.flatMap(\.attachments)
        let ownNames = last.attachments.starts(with: names) ? Array(last.attachments.dropFirst(names.count)) : last.attachments
        return earlier.flatMap { taken($0, in: turnID ?? last.id) }
            + taken(.init(id: last.id, text: own, attachments: ownNames, origin: last.origin, at: last.at), in: turnID)
    }

    /// Claude names another session in the text when it doesn't name it as the origin.
    static func origin(of text: String, _ origin: Any?) -> JSON? {
        let origin = origin as? JSON
        guard text.hasPrefix(ClaudeTranscriptDecoder.crossSessionHeader) else { return origin }
        return (origin ?? [:]).merging(["kind": "peer"]) { _, kind in kind }
    }

    /// Claude also writes messages to itself. Only those that bring news from someone else show.
    static func bringsNews(_ origin: JSON?) -> Bool { ["peer", "task-notification"].contains(origin?["kind"] as? String) }

    /// A message that a turn took in. Without a turn it begins one.
    private mutating func taken(_ message: ReturnedMessage, in turn: String?) -> [ConversationEvent] {
        let id = message.id, text = message.text, origin = message.origin, at = message.at
        var actor = ConversationActor.user, body = ConversationMessage(text: ClaudePaste.unwrapped(text), submissionID: id, delivery: .seen)
        switch origin?["kind"] as? String {
        case "human", nil:
            if let command = ClaudeTranscriptDecoder.terminalCommand(text) {
                let notice = ConversationEvent.record(.init(id: id, turnID: turnID, actor: .user, at: at, body: .notice(.init(text: command))))
                return (command.isEmpty ? [] : [notice]) + takeCommandOutput()
            }
        case "peer":
            let (name, words) = Self.peerMessage(text, origin: origin)
            actor = .peer(name: name)
            body = .init(text: words, delivery: .seen)
        case "task-notification":
            if turnID != nil { unansweredTasks.removeAll { text.contains("<task-id>\($0.id)</task-id>") } }
            return []
        case let kind?:
            actor = .unknown(kind)
            body = .init(text: text, delivery: .seen)
        }
        body.attachments = message.attachments
        let record = ConversationEvent.record(.init(id: id, turnID: turn ?? id, actor: actor, at: at, body: .message(body)))
        return [record] + (turn == nil ? begin(id, causeID: id, actor: actor, at: at) : [])
    }

    private mutating func takeCommandOutput() -> [ConversationEvent] {
        defer { commandOutput = [] }
        return commandOutput
    }

    private static func peerMessage(_ text: String, origin: JSON?) -> (name: String, text: String) {
        let parts = WorktreePromptContent.chatParts(in: ClaudeTranscriptDecoder.crossSessionMessage(text, origin: origin))
        let sender = parts.lazy.compactMap { if case .agent(let address) = $0.source { WorktreePromptContent.senderName(address) } else { nil } }.first
        let words = parts.flatMap { [$0.text, $0.notice?.detail].compactMap { $0 } }.joined(separator: "\n\n")
        return (sender ?? origin?["name"] as? String ?? "Another agent", words.isEmpty ? text : words)
    }

    private mutating func partial(_ message: JSON) -> [ConversationEvent] {
        guard !Self.isFromSubagent(message), let event = message["event"] as? JSON else { return [] }
        switch event["type"] as? String {
        case "message_start":
            guard let id = (event["message"] as? JSON)?["id"] as? String else { return [] }
            streamingMessageID = id
            return finishText() + beginAutomaticTurn(id, at: nil)
        case "content_block_start":
            guard let id = streamingMessageID, let index = event["index"] as? Int else { return [] }
            nextBlock[id] = index
            guard (event["content_block"] as? JSON)?["type"] as? String == "text" else { return [] }
            let earlier = finishText()
            let record = ConversationRecord(id: "\(id):\(index)", turnID: turnID, actor: .agent, body: .message(.init(text: "", isComplete: false)))
            unfinishedText = (record, "")
            return earlier + [.record(record)]
        case "content_block_delta":
            guard let id = streamingMessageID, let index = event["index"] as? Int,
                  let delta = event["delta"] as? JSON, delta["type"] as? String == "text_delta",
                  let text = delta["text"] as? String, !text.isEmpty else { return [] }
            unfinishedText?.text += text
            return [.textDelta(id: "\(id):\(index)", delta: text)]
        default: return []
        }
    }

    private mutating func finishText() -> [ConversationEvent] {
        guard var unfinished = unfinishedText else { return [] }
        unfinishedText = nil
        unfinished.record.body = .message(.init(text: unfinished.text))
        return [.record(unfinished.record)]
    }

    private mutating func assistant(_ message: JSON, at: Date?) -> [ConversationEvent] {
        guard let body = message["message"] as? JSON, let id = body["id"] as? String else { return [] }
        let parentID = message["parent_tool_use_id"] as? String, parent = parentID.flatMap { calls[$0] }
        let place = parent.map { $0.input["isolation"] is String ? nil : $0.folder } ?? folder
        let actor = Self.isFromSubagent(message) ? subagent(message["agent_id"] as? String, parent: parent) : .agent
        if let parentID { calls[parentID]?.subagent = actor }
        let isCommandOutput = !actor.isSubagent && turnID == nil && earlyMessages.isEmpty
            && body["model"] as? String == "<synthetic>" && message["error"] == nil
        var events = takeBack(message["supersedes"])
        if !actor.isSubagent, !isCommandOutput {
            events += beginAutomaticTurn(id, at: at)
            error = message["error"] as? String
        }
        if let usage = message["context_usage"] as? JSON, !actor.isSubagent,
           let used = Self.share(usage["total_tokens"], of: usage["raw_max_tokens"]) {
            events += change { $0.contextUsed = used }
        }
        if isCommandOutput, let output = message["uuid"] as? String {
            let text = Self.text(body["content"])
            if !text.isEmpty { commandOutput.append(.record(.init(id: output, actor: .agent, at: at, body: .notice(.init(text: text))))) }
            return events
        }
        if let index = message["apiBlockIndex"] as? Int { nextBlock[id] = index }
        for block in body["content"] as? [JSON] ?? [] {
            let index = nextBlock[id, default: 0]
            nextBlock[id] = index + 1
            let recordID = "\(id):\(index)"
            if let message = message["uuid"] as? String { writtenRecords[message, default: []].append(recordID) }
            let turn = actor.isSubagent ? parent?.turnID : turnID
            func record(_ body: ConversationBody) -> ConversationEvent {
                .record(.init(id: recordID, turnID: turn, causeID: parent?.recordID, actor: actor, at: at, body: body))
            }
            switch block["type"] as? String {
            case "text":
                if unfinishedText?.record.id == recordID { unfinishedText = nil }
                guard let text = block["text"] as? String, !text.isEmpty else { continue }
                events.append(record(.message(.init(text: text))))
            case "tool_use":
                guard let callID = block["id"] as? String else { continue }
                let name = block["name"] as? String ?? "tool", input = block["input"] as? JSON ?? [:]
                let call = Call(recordID: recordID, turnID: turn, causeID: parent?.recordID, actor: actor, name: name, input: input,
                                folder: place, step: step(name, input, in: place))
                calls[callID] = call
                // A question or plan shows once Claude asks for its answer.
                if Self.askKind(name) == nil { events.append(.record(call.record(.step(call.step), at: at))) }
            case let type? where Self.silentBlocks.contains(type): continue
            case let type: events.append(record(.unknown(kind: type ?? "block")))
            }
        }
        return events
    }

    /// Claude answers again after a refusal or a broken answer.
    private mutating func takeBack(_ messages: Any?) -> [ConversationEvent] {
        let gone = Set((messages as? [String] ?? []).flatMap { writtenRecords.removeValue(forKey: $0) ?? [] })
        let goneCalls = Set(calls.filter { gone.contains($0.value.recordID) }.keys)
        let withdrawn = settleRequests(as: .withdrawn) { goneCalls.contains($0.callID) }
        calls = calls.filter { !goneCalls.contains($0.key) }
        return withdrawn + gone.sorted().map { .removed(id: $0) }
    }

    private static func isFromSubagent(_ message: JSON) -> Bool { message["parent_tool_use_id"] is String }

    private func subagent(_ id: String?, parent: Call?) -> ConversationActor {
        .subagent(id: id ?? parent?.recordID ?? "subagent", name: parent?.step.summary)
    }

    // MARK: Steps

    private func step(_ name: String, _ input: JSON, in folder: String?) -> ConversationStep {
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
        if call.recordID == detailedRecordID { detail = isError ? text : Self.diff(call.name, call.input) ?? text }
        var step = call.step
        step.state = call.isDenied || details?["interrupted"] as? Bool == true || result["wasDenied"] as? Bool == true ? .stopped : isError ? .failed : .finished
        if isError, let code = text.firstMatch(of: #/^Exit code (\d+)/#) { step.exitStatus = Int(code.1) }
        step = ConversationStep(
            tool: step.tool, summary: step.summary, command: step.command, folder: step.folder, paths: step.paths,
            added: step.added, removed: step.removed, exitStatus: step.exitStatus, outputBytes: text.utf8.count, outputTail: text, state: step.state)
        let goesOn = details?["isAsync"] as? Bool == true
        return [.record(call.record(.step(step), at: at))] + (goesOn ? [] : stopSubagent(of: call, at: at))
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

    /// Nil when a diff would leave out something that the call does.
    private static func diff(_ name: String, _ input: JSON) -> String? {
        let list = input["edits"] as? [JSON]
        let shown: Set<String> = name == "Write" ? ["file_path", "content"] : ["file_path", "old_string", "new_string"]
        guard let path = input["file_path"] as? String, !saysMore(input, than: list == nil ? shown : ["file_path", "edits"]),
              list?.contains(where: { saysMore($0, than: shown) }) != true else { return nil }
        let hunks = edits(name, input).compactMap { AgentChatDiff.synthesize(old: $0.old, new: $0.new, limit: .max) }
        guard !hunks.isEmpty, hunks.count == list?.count ?? 1 else { return nil }
        let file = path.hasPrefix("/") ? path : "/" + path
        // Claude doesn't say what the file held before.
        let heading = name == "Write" ? "@@ Whole file @@" : "@@"
        return (["--- a\(file)", "+++ b\(file)"] + hunks.flatMap { [heading, $0] }).joined(separator: "\n")
    }

    private static func saysMore(_ input: JSON, than shown: Set<String>) -> Bool {
        input.contains { !shown.contains($0.key) && !(offByDefault.contains($0.key) && $0.value as? Bool == false) && !($0.value is NSNull) }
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
            let plan = call.input["plan"] as? String
            let allows = (call.input["allowedPrompts"] as? [JSON] ?? []).map { "- \($0["tool"] as? String ?? "Any tool"): \($0["prompt"] as? String ?? "anything")" }
            return .init(kind: .plan, state: state,
                         plan: allows.isEmpty ? plan : ([plan ?? "", "", "Approving this plan also allows:"] + allows).joined(separator: "\n"),
                         modes: (request["auto_mode_offered"] as? Bool == true ? ["auto"] : []) + ["acceptEdits", "default"],
                         answerableInChat: plan?.isEmpty == false)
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
        let known = calls[callID], place = known.map(\.folder) ?? folder
        let actor = known?.actor ?? (request["agent_id"] as? String).map { .subagent(id: $0, name: nil) } ?? .agent
        let call = Call(recordID: known?.recordID ?? callID, turnID: known?.turnID ?? turnID, causeID: known?.causeID, actor: actor,
                        name: name, input: input, folder: place, step: step(name, input, in: place))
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
        let runsHere = call.input["command"] is String && !call.name.hasPrefix("mcp__")
        let warning = (request["decision_reason"] as? String)?.replacing(#/\x1B\[[0-9;?]*[ -\/]*[@-~]/#, with: "")
        let why = [call.input["description"] as? String, warning].compactMap { $0 }.filter { !$0.isEmpty }
        return .init(
            kind: .approval, why: why.isEmpty ? nil : why.joined(separator: "\n"),
            command: diff == nil ? Self.command(call) : nil, folder: runsHere ? call.folder : nil, diff: diff,
            sessionRule: request["suppress_always_allow_rule"] as? Bool == true ? nil : Self.rule(request["permission_suggestions"]))
    }

    /// Nobody can judge a request from a part of it.
    private static func command(_ call: Call) -> String {
        if call.name == "Bash", let command = call.input["command"] as? String, !saysMore(call.input, than: ["command", "description", "timeout"]) { return command }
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

    private mutating func settleRequests(as state: ConversationAsk.State, where isIncluded: (OpenRequest) -> Bool) -> [ConversationEvent] {
        requests.filter { isIncluded($0.value) }.sorted { $0.value.record.id < $1.value.record.id }.flatMap { settle($0.key, as: state) }
    }

    private mutating func withdraw(_ requestID: String?) -> [ConversationEvent] {
        requestID.map { settle($0, as: .withdrawn) } ?? []
    }

    /// Claude returns Graftty's answers, and its own answers to Graftty.
    private mutating func response(_ message: JSON) -> [ConversationEvent] {
        guard let response = message["response"] as? JSON, response["subtype"] as? String == "success",
              let body = response["response"] as? JSON else { return [] }
        guard let id = response["request_id"] as? String, let open = requests[id], case .ask(let ask) = open.record.body else {
            return learn(body)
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

    /// What one of Claude's answers says about the settings. Each answer has only a part of them.
    private mutating func learn(_ answer: JSON) -> [ConversationEvent] {
        let models = answer["models"] as? [JSON], applied = answer["applied"] as? JSON
        for model in models ?? [] {
            guard let id = model["value"] as? String, let name = model["resolvedModel"] as? String else { continue }
            if listedModels[name] == nil || listedModels[name] == "default" { listedModels[name] = id }
        }
        if models != nil, isTurnAnnounced == nil { isTurnAnnounced = false }
        let listed = listedModels
        return change {
            if let commands = answer["commands"] { $0.commands = Self.commands(commands) }
            if let models {
                $0.models = models.compactMap { model in
                    guard let id = model["value"] as? String else { return nil }
                    let about = (model["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    return .init(id: id, label: model["displayName"] as? String ?? id, about: about?.isEmpty == false ? about : nil,
                                 efforts: model["supportedEffortLevels"] as? [String] ?? [])
                }
            }
            if let applied { $0.effort = applied["effort"] as? String }
            if let used = Self.share(answer["totalTokens"], of: answer["rawMaxTokens"]) { $0.contextUsed = used }
            $0.model = ((applied ?? answer)["model"] as? String ?? $0.model).map { listed[$0] ?? $0 }
        }
    }

    private static func share(_ used: Any?, of size: Any?) -> Double? {
        guard let used = used as? Double, let size = size as? Double, size > 0 else { return nil }
        return min(1, used / size)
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
        isTurnAnnounced = true
        let listed = listedModels
        return change {
            $0.model = (message["model"] as? String).map { listed[$0] ?? $0 } ?? $0.model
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
        let news = message["patch"] as? JSON ?? message, run = message["run_id"] as? String
        let shown = taskRuns[id]
        // The IDs of a task's runs sort in their order.
        if let run, let shownRun = shown?.id, run < shownRun { return [] }
        let isNewRun = message["subtype"] as? String == "task_started" || run != nil && shown?.id != nil && run != shown?.id
        if isNewRun, let ended = tasks[id], !ended.isRunningTask {
            taskRuns[id] = ((shown?.number ?? 1) + 1, run)
            tasks[id] = nil
        } else {
            taskRuns[id] = (shown?.number ?? 1, run ?? shown?.id)
        }
        let call = (message["tool_use_id"] as? String).flatMap { calls[$0] }
        let foreground = foregroundTasks[id]
        // While its call waits for it, the step shows it.
        let isInBackground = news["is_backgrounded"] as? Bool == true || backgroundTasks.contains(id)
        guard tasks[id] != nil || isInBackground || foreground == nil && call?.isOpen == false else {
            if message["subtype"] as? String == "task_started" { foregroundTasks[id] = message }
            return []
        }
        foregroundTasks[id] = nil
        let status = news["status"] as? String ?? "running", wasStopped = ["killed", "stopped"].contains(status)
        let isRunning = !wasStopped && !["completed", "failed"].contains(status)
        let starter = call ?? (foreground?["tool_use_id"] as? String).flatMap { calls[$0] }
        let name = message["description"] as? String ?? foreground?["description"] as? String ?? starter?.step.summary
        let events = update(id, name: name, call: starter, isRunning: isRunning, at: at)
        guard !isRunning, let record = tasks[id] else { return events }
        if !unansweredTasks.contains(where: { $0.recordID == record.id }) { unansweredTasks.append(.init(id: id, recordID: record.id, wasStopped: wasStopped)) }
        return events + stopWork(ofTask: id, at: at)
    }

    private mutating func stopWork(ofTask id: String, at: Date?) -> [ConversationEvent] {
        func isIts(_ actor: ConversationActor) -> Bool { if case .subagent(id, _) = actor { true } else { false } }
        let starter = tasks[id]?.causeID
        return settleRequests(as: .interrupted) { isIts($0.record.actor) }
            + stopCalls(at: at) { isIts($0.actor) || starter != nil && $0.causeID == starter }
    }

    private mutating func update(_ id: String, name: String?, call: Call?, isRunning: Bool, at: Date? = nil) -> [ConversationEvent] {
        var known = name ?? "Background task"
        if case .task(let task) = tasks[id]?.body {
            known = task.name
            if task.isRunning == isRunning || !task.isRunning { return [] }
        }
        let run = taskRuns[id]?.number ?? 1
        let record = ConversationRecord(
            id: "task-\(id)" + (run > 1 ? "-\(run)" : ""), turnID: tasks[id].map(\.turnID) ?? call?.turnID ?? turnID, causeID: tasks[id]?.causeID ?? call?.recordID,
            actor: .agent, at: at, body: .task(.init(name: known, isRunning: isRunning, canStop: isRunning)))
        tasks[id] = record
        return [.record(record)]
    }

    private mutating func runningTasks(_ message: JSON) -> [ConversationEvent] {
        let running = (message["tasks"] as? [JSON] ?? []).filter { $0["ambient"] as? Bool != true }
        let ids = Set(running.compactMap { $0["task_id"] as? String })
        backgroundTasks = ids
        // `task_started` names the call that began a task. It can come before this or after it.
        let moved = foregroundTasks.filter { ids.contains($0.key) }.sorted { $0.key < $1.key }.flatMap { task($0.value, at: nil) }
        return moved + tasks.filter { $0.value.isRunningTask && !ids.contains($0.key) }.keys.sorted().flatMap {
            update($0, name: nil, call: nil, isRunning: false) + stopWork(ofTask: $0, at: nil)
        }
    }

    // MARK: Notices

    private mutating func notice(_ kind: String, _ message: JSON, at: Date?) -> [ConversationEvent] {
        var events = takeBack(message["retracted_message_uuids"])
        if ["conversation_reset", "system/compact_boundary"].contains(kind) { events += change { $0.contextUsed = nil } }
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
        guard let id, !text.isEmpty else { return events }
        return events + [.record(.init(id: id, turnID: turnID, actor: .agent, at: at, body: .notice(.init(text: text, technicalDetail: detail))))]
    }

    private static func date(_ text: Any?) -> Date? {
        (text as? String).flatMap { try? Date($0, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) }
    }
}

private extension ConversationRecord {
    var isRunningTask: Bool { if case .task(let task) = body { task.isRunning } else { false } }
}

private extension ConversationActor {
    var isSubagent: Bool { if case .subagent = self { true } else { false } }
}
