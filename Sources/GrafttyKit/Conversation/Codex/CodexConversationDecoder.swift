import Foundation
import GrafttyProtocol

/// Turns the messages of one Codex conversation, and of the agents it starts, into conversation events.
/// It remembers what is still open, so it needs every message in order.
struct CodexConversationDecoder {
    typealias JSON = [String: Any]
    private typealias Wire = CodexConversationProtocol

    private enum TurnState {
        case idle
        /// Codex announces a turn before the message that it answers. The turn shows with its first item, so that the message comes first.
        case announced(String, at: Date?)
        case running(String)

        var id: String? {
            switch self {
            case .idle: nil
            case .announced(let id, _), .running(let id): id
            }
        }
    }

    /// Where an item belongs.
    private struct Place {
        let threadID: String
        let turnID: String
        let recordTurnID: String?
        let causeID: String?
        let actor: ConversationActor

        func record(_ id: String, _ body: ConversationBody, at: Date? = nil, actor: ConversationActor? = nil) -> ConversationRecord {
            .init(id: id, turnID: recordTurnID, causeID: causeID, actor: actor ?? self.actor, at: at, body: body)
        }
    }

    private struct OpenStep {
        let place: Place
        var record: ConversationRecord
        let isCommand: Bool
    }

    private struct OpenRequest {
        let request: CodexConversationAsk
        var record: ConversationRecord
        /// Codex ends it by itself after some time.
        let canExpire: Bool
        /// What Chat answered, while the answer goes out.
        var answer: String?
        var showsAsAnswered = false
    }

    fileprivate struct Subagent {
        let name: String?
        let causeID: String?
        let turnID: String?
        var record: ConversationRecord
        var turn: String?
        var runs = 1
    }

    enum BackgroundWork: Equatable {
        case command(itemID: String, threadID: String)
        case subagent(threadID: String, turnID: String?)
    }

    let threadID: String
    private(set) var folder: String?
    private(set) var settings = ConversationSettings(
        modes: CodexConversationProtocol.modes, commands: [Self.compact],
        capabilities: ["stop", "stopTask", "setModel", "setEffort", "setMode", "settingsApplyInTerminal"])
    private var turn = TurnState.idle
    private var lastEndedTurn: String?
    /// Codex can shorten the conversation before it reads the message of a turn.
    private var beforeStart: [ConversationEvent] = []
    /// The end of a turn at a usage limit whose reset is not known yet.
    private var endAtLimit: ConversationRecord?
    private var limits: [String: JSON] = [:]
    private var readMessages: Set<String> = []
    private var steps: [String: OpenStep] = [:]
    private var reviewers: [String: String] = [:]
    private var changes: [String: [CodexFileChange]] = [:]
    /// The steps that changed files, by turn, until Codex gives the diff of the whole turn.
    private var changesOfTurn: [CodexFileChange] = []
    private var hasDiffOfTurn = false
    private var background: [String: (place: Place, record: ConversationRecord)] = [:]
    private var requests: [String: OpenRequest] = [:]
    /// Requests that ended without an answer from Chat. What Codex does next tells why.
    private var endedElsewhere: [OpenRequest] = []
    private var openPlan: ConversationRecord?
    private var subagents: [String: Subagent] = [:]
    private var subagentsToFollow: [String] = []
    private var itemPlaces: [String: (threadID: String, turnID: String)] = [:]
    private var texts: [String: String] = [:]
    private var noticeCount = 0
    private var defaultEfforts: [String: String] = [:]
    private(set) var neverAsks = false

    private static let compact = AgentChatCommand(name: CodexConversationProtocol.compactCommand, description: "Shorten the conversation to make room.")

    init(threadID: String) { self.threadID = threadID }

    // MARK: What the connection asks

    var currentTurnID: String? { turn.id }
    var turnWaitsForMessage: Bool { if case .announced = turn { true } else { false } }
    func hasRead(_ messageID: String) -> Bool { readMessages.contains(messageID) }
    func request(_ askID: String) -> CodexConversationAsk? { requests[askID]?.request }
    func place(ofItem id: String) -> (threadID: String, turnID: String)? { itemPlaces[id] }
    /// What Codex does not save, or saves in another form.
    func text(of recordID: String) -> String? { texts[recordID] }
    var isAtLimitWithoutReset: Bool { endAtLimit != nil }
    var backgroundCommands: Set<String> { Set(background.keys) }
    var runningSubagents: Set<String> { Set(subagents.filter { $0.value.isRunning }.keys) }

    func work(_ recordID: String) -> BackgroundWork? {
        if let command = background.first(where: { $0.value.record.id == recordID }) { return .command(itemID: command.key, threadID: command.value.place.threadID) }
        guard let subagent = subagents.first(where: { $0.value.record.id == recordID && $0.value.isRunning }) else { return nil }
        return .subagent(threadID: subagent.key, turnID: subagent.value.turn)
    }

    mutating func takeSubagentsToFollow() -> [String] {
        defer { subagentsToFollow = [] }
        return subagentsToFollow
    }

    // MARK: Messages

    mutating func decode(_ notification: Data) -> [ConversationEvent] {
        guard let message = (try? JSONSerialization.jsonObject(with: notification)) as? JSON else { return [.unknown(kind: "unreadable")] }
        return decode(message)
    }

    mutating func decode(_ message: JSON) -> [ConversationEvent] {
        guard let method = message["method"] as? String else { return [.unknown(kind: "unreadable")] }
        let params = message["params"] as? JSON ?? [:], thread = params["threadId"] as? String
        if let thread, thread != threadID, subagents[thread] == nil { return [] }
        let isRequest = message["id"] != nil
        switch (isRequest ? Wire.requests : Wire.notifications)[method] {
        case .hidden: return []
        case .notSupported, nil: return unknown(method)
        case .shown: break
        }
        if let id = message["id"] { return open(method, id: id, params) }
        switch method {
        case "account/rateLimits/updated": return learn(limit: params["rateLimits"] as? JSON)
        case "thread/settings/updated": return thread == threadID ? learn(settings: params["threadSettings"] as? JSON ?? [:]) : []
        case "thread/status/changed": return status(params["status"] as? JSON ?? [:], of: thread)
        case "serverRequest/resolved": return resolved(params["requestId"])
        case "turn/started": return announce(params, thread)
        case "turn/completed": return end(params["turn"] as? JSON ?? [:], of: thread)
        case "item/started", "item/completed":
            guard let item = params["item"] as? JSON, let turnID = params["turnId"] as? String else { return [] }
            // While another request waits, the status does not say that Codex goes on.
            let answered = showAnsweredElsewhere(in: thread ?? threadID)
            if method == "item/started" { endedElsewhere.removeAll { $0.showsAsAnswered && $0.request.threadID == thread } }
            return answered + self.item(item, turnID: turnID, threadID: thread ?? threadID, isComplete: method == "item/completed")
        case "item/agentMessage/delta":
            guard let id = params["itemId"] as? String, let delta = params["delta"] as? String else { return [] }
            return [.textDelta(id: id, delta: delta)]
        case "item/fileChange/patchUpdated":
            if let id = params["itemId"] as? String { changes[id] = CodexFileChange.list(params["changes"], folder: folder) }
            return []
        case "item/autoApprovalReview/completed": return review(params)
        default: break
        }
        // Only the conversation itself has the rest.
        guard thread == threadID else { return [] }
        let turnID = params["turnId"] as? String
        switch method {
        case "turn/diff/updated": return diff(params["diff"] as? String ?? "", turnID: turnID ?? threadID)
        case "turn/plan/updated": return checklist(params, turnID: turnID ?? threadID)
        case "thread/tokenUsage/updated":
            let usage = params["tokenUsage"] as? JSON
            guard let used = (usage?["last"] as? JSON)?["totalTokens"] as? Double, let size = usage?["modelContextWindow"] as? Double, size > 0 else { return [] }
            return change { $0.contextUsed = min(1, used / size) }
        case "error":
            // The end of the turn has the error that stopped it.
            guard params["willRetry"] as? Bool == true, let error = params["error"] as? JSON else { return [] }
            return notice(error["message"] as? String, id: "\(turnID ?? threadID)-retry", turnID: turnID, detail: error["additionalDetails"] as? String)
        case "model/rerouted":
            guard let old = params["fromModel"] as? String, let new = params["toModel"] as? String else { return [] }
            return notice("Codex switched from \(old) to \(new).", id: "\(turnID ?? threadID)-rerouted", turnID: turnID)
        case "warning", "guardianWarning":
            noticeCount += 1
            return notice(params["message"] as? String, id: "\(turn.id ?? threadID)-warning-\(noticeCount)", turnID: turn.id)
        case "thread/closed": return [.ended(reason: "The agent closed this conversation.")]
        default: return []
        }
    }

    /// One row for each kind, because a kind of a newer Codex can come many times.
    private func unknown(_ kind: String) -> [ConversationEvent] {
        [.record(.init(id: "\(turn.id ?? threadID)-unknown-\(kind)", turnID: turn.id, actor: .agent, body: .unknown(kind: kind)))]
    }

    private func notice(_ text: String?, id: String, turnID: String?, detail: String? = nil) -> [ConversationEvent] {
        guard let text, !text.isEmpty else { return [] }
        return [.record(.init(id: id, turnID: turnID, actor: .agent, body: .notice(.init(text: text, technicalDetail: detail))))]
    }

    // MARK: History

    /// Reads the reply to `thread/resume`. Nil when it has no conversation.
    mutating func history(_ reply: JSON) -> [ConversationEvent]? {
        guard let thread = reply["thread"] as? JSON, let id = thread["id"] as? String, id == threadID || subagents[id] != nil else { return nil }
        let isMain = id == threadID
        var events: [ConversationEvent] = []
        if isMain {
            folder = reply["cwd"] as? String ?? thread["cwd"] as? String
            events += learn(settings: reply.merging(["effort": reply["reasoningEffort"] ?? NSNull(), "sandboxPolicy": reply["sandbox"] ?? NSNull()]) { $1 })
        }
        let isActive = (thread["status"] as? JSON)?["type"] as? String == "active"
        for turn in thread["turns"] as? [JSON] ?? [] {
            guard let turnID = turn["id"] as? String else { continue }
            let isRunning = turn["status"] as? String == "inProgress"
            events += announce(["turn": turn], id)
            let items = turn["items"] as? [JSON] ?? []
            for (index, item) in items.enumerated() {
                // Only the last item of a running turn can still change without a status that says so.
                let isComplete = !isRunning || index < items.count - 1 || Self.date(milliseconds: item["completedAtMs"]) != nil
                events += self.item(item, turnID: turnID, threadID: id, isComplete: isComplete)
            }
            if !isRunning { events += end(turn, of: id) } else if !isActive { events += end(turn.merging(["status": "cutOff"]) { $1 }, of: id) }
        }
        if isMain, case .announced = turn { events += begin() }
        if !isMain { events += status(thread["status"] as? JSON ?? [:], of: id) }
        return events
    }

    /// Commands that an ended turn left open and that no longer run.
    mutating func endLostCommands(except running: Set<String>) -> [ConversationEvent] {
        background.keys.filter { !running.contains($0) }.sorted().flatMap { endTask($0, exitStatus: nil, at: nil) }
    }

    /// Codex saves a command only when it ends, so the history lacks those that still run.
    mutating func addCommands(_ running: [String: String]) -> [ConversationEvent] {
        running.filter { itemPlaces[$0.key] == nil }.sorted { $0.key < $1.key }.map { id, command in
            let place = Place(threadID: threadID, turnID: "", recordTurnID: nil, causeID: nil, actor: .agent)
            let task = place.record(id + "-task", .task(.init(name: CodexConversationAsk.withoutShell(command), isRunning: true, canStop: true)))
            background[id] = (place, task)
            return .record(task)
        }
    }

    mutating func endSubagents(except running: Set<String>) -> [ConversationEvent] {
        runningSubagents.subtracting(running).sorted().flatMap { setSubagent($0, isRunning: false) }
    }

    // MARK: Turns

    private mutating func announce(_ params: JSON, _ thread: String?) -> [ConversationEvent] {
        let raw = params["turn"] as? JSON ?? [:]
        guard let id = raw["id"] as? String else { return [] }
        if let thread, thread != threadID {
            subagents[thread]?.turn = id
            return setSubagent(thread, isRunning: true)
        }
        guard id != turn.id, id != lastEndedTurn else { return [] }
        var events = turn.id == nil ? [] : begin()
        if var plan = openPlan, case .ask(var ask) = plan.body {
            ask.state = .withdrawn
            plan.body = .ask(ask)
            openPlan = nil
            events.append(.record(plan))
        }
        turn = .announced(id, at: Self.date(seconds: raw["startedAt"]))
        endAtLimit = nil
        changesOfTurn = []
        hasDiffOfTurn = false
        return events
    }

    private mutating func begin(causeID: String? = nil, actor: ConversationActor = .agent) -> [ConversationEvent] {
        guard case .announced(let id, let at) = turn else { return [] }
        turn = .running(id)
        defer { beforeStart = [] }
        return [.record(.init(id: id + "-started", turnID: id, causeID: causeID, actor: actor, at: at, body: .turn(.started)))] + beforeStart
    }

    private mutating func end(_ raw: JSON, of thread: String?) -> [ConversationEvent] {
        guard let id = raw["id"] as? String else { return [] }
        let reason = Self.reason(raw), at = Self.date(seconds: raw["completedAt"]), thread = thread ?? threadID
        var events = endElsewhere(in: thread, wasStopped: reason == .stopped)
        for (key, open) in requests.filter({ $0.value.request.threadID == thread }).sorted(by: { $0.key < $1.key }) {
            requests[key] = nil
            events.append(settled(open, as: .interrupted))
        }
        guard thread == threadID else { return events + leaveSteps(of: thread, at: at) + setSubagent(thread, isRunning: false) }
        guard id == turn.id || turn.id == nil && id != lastEndedTurn else { return events }
        if turn.id == nil { turn = .announced(id, at: Self.date(seconds: raw["startedAt"])) }
        events += begin() + leaveSteps(of: thread, at: at)
        if !hasDiffOfTurn, !changesOfTurn.isEmpty { events += files(CodexFileChange.diff(of: changesOfTurn), paths: changesOfTurn.map(\.path), turnID: id) }
        turn = .idle
        lastEndedTurn = id
        var record = ConversationRecord(id: id + "-ended", turnID: id, actor: .agent, at: at, body: .turn(.ended(reason)))
        record.failureCause = failureCause(raw["error"] as? JSON, at: at)
        if case .usageLimit(nil) = record.failureCause { endAtLimit = record }
        return events + [.record(record)]
    }

    private static func reason(_ turn: JSON) -> ConversationTurn.Reason {
        switch turn["status"] as? String {
        case "completed": .completed
        case "interrupted": .stopped
        case "cutOff": .cutOff
        case "failed": .failed((turn["error"] as? JSON)?["message"] as? String ?? "Codex stopped because of an error.")
        case let status: .unknown(status ?? "unknown")
        }
    }

    private func failureCause(_ error: JSON?, at: Date?) -> ConversationFailureCause? {
        let info = error?["codexErrorInfo"]
        switch info as? String {
        case "usageLimitExceeded": return .usageLimit(resetsAt: resetTime(after: at))
        case "unauthorized": return .signedOut
        default: return (info as? JSON)?.values.contains { ($0 as? JSON)?["httpStatusCode"] as? Int == 401 } == true ? .signedOut : nil
        }
    }

    /// What still runs when its turn ends. Only a command can go on.
    private mutating func leaveSteps(of thread: String, at: Date?) -> [ConversationEvent] {
        var events: [ConversationEvent] = []
        for (id, open) in steps.filter({ $0.value.place.threadID == thread }).sorted(by: { $0.key < $1.key }) {
            guard case .step(var step) = open.record.body else { continue }
            steps[id] = nil
            step.state = open.isCommand ? .finished : .stopped
            var record = open.record
            record.body = .step(step)
            events.append(.record(record))
            guard open.isCommand else { continue }
            let task = ConversationRecord(id: id + "-task", turnID: record.turnID, causeID: id, actor: open.place.actor, at: record.at,
                                          body: .task(.init(name: step.command ?? step.tool, isRunning: true, canStop: true)))
            background[id] = (open.place, task)
            events.append(.record(task))
        }
        return events
    }

    private mutating func endTask(_ itemID: String, exitStatus: Int?, at: Date?) -> [ConversationEvent] {
        guard let open = background.removeValue(forKey: itemID), case .task(let task) = open.record.body else { return [] }
        return [.record(.init(id: open.record.id, turnID: open.record.turnID, causeID: itemID, actor: open.record.actor, at: at ?? open.record.at,
                              body: .task(.init(name: task.name, isRunning: false, exitStatus: exitStatus))))]
    }

    // MARK: Items

    private mutating func item(_ raw: JSON, turnID: String, threadID thread: String, isComplete: Bool) -> [ConversationEvent] {
        guard let id = raw["id"] as? String, let type = raw["type"] as? String else { return [] }
        let isMain = thread == threadID, subagent = subagents[thread]
        let place = Place(threadID: thread, turnID: turnID, recordTurnID: isMain ? turnID : subagent?.turnID, causeID: isMain ? nil : subagent?.causeID,
                          actor: isMain ? .agent : .subagent(id: thread, name: subagent?.name))
        let at = Self.date(milliseconds: isComplete ? raw["completedAtMs"] ?? raw["startedAtMs"] : raw["startedAtMs"])
        if type == "userMessage" || type == "functionCallOutput" { return isMain ? userMessage(raw, type: type, id: id, turnID: turnID, at: at) : [] }
        if isMain, type == "contextCompaction", case .announced(turnID, _) = turn {
            beforeStart += shown(raw, type: type, id: id, place: place, isComplete: isComplete, at: at)
            return []
        }
        let start = isMain && turn.id == turnID ? begin() : []
        switch Wire.items[type] {
        case .hidden: return start
        case .notSupported, nil: return start + [.record(place.record("\(turnID)-unknown-\(type)", .unknown(kind: type), at: at))]
        case .shown: return start + shown(raw, type: type, id: id, place: place, isComplete: isComplete, at: at)
        }
    }

    private mutating func userMessage(_ raw: JSON, type: String, id: String, turnID: String, at: Date?) -> [ConversationEvent] {
        let message: CodexConversationMessage
        if type == "userMessage" {
            message = .init(id: raw["clientId"] as? String ?? id, input: raw["content"] as? [JSON] ?? [])
        } else {
            guard let text = CodexTeamMessage.text(in: raw) else { return turn.id == turnID ? begin() : [] }
            message = .init(id: id, text: text)
        }
        guard readMessages.insert(message.id).inserted else { return [] }
        return [.record(message.record(.seen, turnID: turnID, at: at))] + (turn.id == turnID ? begin(causeID: message.id, actor: .user) : [])
    }

    private mutating func shown(_ raw: JSON, type: String, id: String, place: Place, isComplete: Bool, at: Date?) -> [ConversationEvent] {
        func words(_ text: String, detail: String? = nil) -> [ConversationEvent] {
            isComplete ? [.record(place.record(id, .notice(.init(text: text, technicalDetail: detail)), at: at))] : []
        }
        switch type {
        case "agentMessage":
            var text = raw["text"] as? String ?? ""
            for question in raw["questions"] as? [JSON] ?? [] {
                guard let title = question["title"] as? String, !text.contains(title) else { continue }
                text += (text.isEmpty ? "" : "\n\n") + title + (question["options"] as? [String] ?? []).map { "\n- \($0)" }.joined()
            }
            guard !text.isEmpty || !isComplete else { return [.removed(id: id)] }
            return [.record(place.record(id, .message(.init(text: text, isComplete: isComplete,
                                                            finalAnswer: raw["phase"] as? String == "final_answer" ? .reported : nil)), at: at))]
        case "plan":
            guard isComplete, let plan = raw["text"] as? String else { return [] }
            let record = place.record(id, .ask(.init(kind: .plan, plan: plan, answerableInChat: false)), at: at)
            if place.threadID == threadID { openPlan = record }
            return [.record(record)]
        case "contextCompaction": return words("Codex shortened the conversation to make room.")
        case "enteredReviewMode": return words("Codex started a review.")
        case "exitedReviewMode": return words("Codex finished the review.", detail: raw["review"] as? String)
        case "hookPrompt":
            let texts = (raw["fragments"] as? [JSON] ?? []).compactMap { $0["text"] as? String }
            return words((["A hook told Codex to go on:"] + texts).joined(separator: "\n"))
        case "subAgentActivity": return activity(raw, id: id, place: place, at: at)
        default: return step(raw, type: type, id: id, place: place, isComplete: isComplete, at: at)
        }
    }

    // MARK: Steps

    private mutating func step(_ raw: JSON, type: String, id: String, place: Place, isComplete: Bool, at: Date?) -> [ConversationEvent] {
        var tool = type, summary: String?, command: String?, paths: [String] = [], added: Int?, removed: Int?, actor = place.actor
        switch type {
        case "commandExecution":
            tool = "Command"
            command = (raw["command"] as? String).map(CodexConversationAsk.withoutShell)
            if raw["source"] as? String == "userShell" { actor = .user }
        case "fileChange":
            tool = "Edit"
            let list = CodexFileChange.list(raw["changes"], folder: folder), diff = AgentChatDiff.parse(CodexFileChange.diff(of: list))
            changes[id] = list
            paths = list.map(\.path)
            (added, removed) = (diff.additions, diff.deletions)
        case "mcpToolCall":
            tool = "\(raw["server"] as? String ?? "tool").\(raw["tool"] as? String ?? "tool")"
            summary = ((raw["arguments"] as? JSON)?["historyEntry"] as? JSON)?["headline"] as? String
        case "dynamicToolCall": tool = [raw["namespace"] as? String, raw["tool"] as? String].compactMap { $0 }.joined(separator: ".")
        case "webSearch":
            tool = "Web search"
            summary = (raw["query"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        case "imageView":
            tool = "View image"
            paths = [(raw["path"] as? String).map { CodexFileChange.relative($0, to: folder) }].compactMap { $0 }
        case "imageGeneration":
            tool = "Create image"
            summary = raw["revisedPrompt"] as? String
            paths = [raw["savedPath"] as? String].compactMap { $0 }
        case "sleep": tool = "Wait"
        case "collabAgentToolCall":
            let name = raw["tool"] as? String ?? ""
            tool = name == "spawnAgent" ? "Agent" : Self.agentTools[name] ?? name
            summary = (raw["prompt"] as? String)?.split(separator: "\n").first.map(String.init)
        default: break
        }
        let state = Self.state(raw, type: type, isComplete: isComplete), output = Self.output(raw, type: type)
        let step = ConversationStep(
            tool: tool, summary: summary, command: command, folder: command == nil ? nil : raw["cwd"] as? String ?? folder, paths: paths,
            added: added, removed: removed, exitStatus: raw["exitCode"] as? Int, outputBytes: output.utf8.count, outputTail: output,
            state: state, approvedBy: reviewers[id])
        let record = place.record(id, .step(step), at: at, actor: actor)
        itemPlaces[id] = (place.threadID, place.turnID)
        guard state != .running else {
            steps[id] = .init(place: place, record: record, isCommand: type == "commandExecution")
            return [.record(record)] + (type == "collabAgentToolCall" ? addSubagents(raw, step: id, place: place) : [])
        }
        steps[id] = nil
        reviewers[id] = nil
        if type == "fileChange" {
            if state == .finished, place.threadID == threadID { changesOfTurn += changes[id] ?? [] }
            changes[id] = nil
        }
        return [.record(record)] + endTask(id, exitStatus: step.exitStatus, at: at)
            + (type == "collabAgentToolCall" ? addSubagents(raw, step: id, place: place) : [])
    }

    private static let agentTools = [
        "sendInput": "Message to an agent", "sendMessage": "Message to an agent", "followupTask": "New task for an agent", "resumeAgent": "Continue an agent",
        "wait": "Wait for agents", "closeAgent": "Close an agent", "interruptAgent": "Stop an agent", "listAgents": "List agents",
    ]

    private static func state(_ raw: JSON, type: String, isComplete: Bool) -> ConversationStep.State {
        if raw["failure"] is JSON { return .failed }
        switch raw["status"] as? String {
        case "inProgress", "in_progress", "generating": return .running
        case "declined", "interrupted": return .stopped
        case "failed": return isRefusedTool(raw) ? .stopped : .failed
        case "completed": return raw["success"] as? Bool == false ? .failed : .finished
        default: return isComplete ? .finished : .running
        }
    }

    /// Codex reports a tool that the user refused as failed, with one of these messages.
    private static func isRefusedTool(_ raw: JSON) -> Bool {
        ["user rejected MCP tool call", "user cancelled MCP tool call"].contains((raw["error"] as? JSON)?["message"] as? String)
    }

    static func output(_ raw: JSON, type: String) -> String {
        switch type {
        case "commandExecution": return raw["aggregatedOutput"] as? String ?? ""
        case "mcpToolCall":
            if let error = (raw["error"] as? JSON)?["message"] as? String { return error }
            return ((raw["result"] as? JSON)?["content"] as? [JSON] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
        case "dynamicToolCall": return (raw["contentItems"] as? [JSON] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
        default: return ""
        }
    }

    /// The whole output or diff of a saved item.
    func detail(_ raw: JSON) -> String {
        let type = raw["type"] as? String ?? ""
        return type == "fileChange" ? CodexFileChange.diff(of: CodexFileChange.list(raw["changes"], folder: folder)) : Self.output(raw, type: type)
    }

    private mutating func review(_ params: JSON) -> [ConversationEvent] {
        guard (params["review"] as? JSON)?["status"] as? String == "approved", let id = params["targetItemId"] as? String else { return [] }
        reviewers[id] = "Codex’s reviewer"
        guard var open = steps[id], case .step(var step) = open.record.body else { return [] }
        step.approvedBy = reviewers[id]
        open.record.body = .step(step)
        steps[id] = open
        return [.record(open.record)]
    }

    private mutating func diff(_ diff: String, turnID: String) -> [ConversationEvent] {
        hasDiffOfTurn = true
        let before = texts[turnID + "-files"]
        guard before != diff, before != nil || !diff.isEmpty else { return [] }
        return files(diff, paths: CodexFileChange.paths(in: diff), turnID: turnID)
    }

    private mutating func files(_ diff: String, paths: [String], turnID: String) -> [ConversationEvent] {
        let id = turnID + "-files", counts = AgentChatDiff.parse(diff)
        var seen = Set<String>()
        let paths = paths.filter { seen.insert($0).inserted }
        texts[id] = diff
        return [.record(.init(id: id, turnID: turnID, actor: .agent, body: .result(.init(
            kind: .files, title: paths.count == 1 ? "1 file changed" : "\(paths.count) files changed", target: paths.joined(separator: "\n"),
            added: counts.additions, removed: counts.deletions))))]
    }

    private mutating func checklist(_ params: JSON, turnID: String) -> [ConversationEvent] {
        let parts = (params["plan"] as? [JSON] ?? []).compactMap { part in (part["step"] as? String).map { ($0, part["status"] as? String) } }
        let marks = ["completed": "✓", "inProgress": "→"], id = turnID + "-checklist"
        let lines = [params["explanation"] as? String].compactMap { $0 } + parts.map { "\($0.1.flatMap { marks[$0] } ?? "·") \($0.0)" }
        let text = lines.joined(separator: "\n"), done = parts.filter { $0.1 == "completed" }.count
        texts[id] = text
        return [.record(.init(id: id, turnID: turnID, actor: .agent, body: .step(.init(
            tool: "Checklist", summary: "Checklist: \(done) of \(parts.count) done", outputBytes: text.utf8.count, outputTail: text, state: .finished))))]
    }

    // MARK: Agents that Codex starts

    private mutating func addSubagents(_ raw: JSON, step: String, place: Place) -> [ConversationEvent] {
        guard ["spawnAgent", "resumeAgent"].contains(raw["tool"] as? String) else { return [] }
        let states = raw["agentsStates"] as? [String: JSON] ?? [:], name = (raw["prompt"] as? String)?.split(separator: "\n").first.map(String.init)
        return (raw["receiverThreadIds"] as? [String] ?? []).flatMap { id in
            addSubagent(id, name: name, step: step, place: place, isRunning: ["pendingInit", "running", nil].contains(states[id]?["status"] as? String))
        }
    }

    private mutating func activity(_ raw: JSON, id: String, place: Place, at: Date?) -> [ConversationEvent] {
        guard let thread = raw["agentThreadId"] as? String else { return [] }
        let name = raw["agentPath"] as? String
        switch raw["kind"] as? String {
        case "started":
            let step = ConversationStep(tool: "Agent", summary: name, state: .finished)
            return [.record(place.record(id, .step(step), at: at))] + addSubagent(thread, name: name, step: id, place: place, isRunning: true)
        case "interrupted", "completed": return setSubagent(thread, isRunning: false)
        default: return []
        }
    }

    private mutating func addSubagent(_ id: String, name: String?, step: String, place: Place, isRunning: Bool) -> [ConversationEvent] {
        guard subagents[id] == nil, id != threadID else { return [] }
        let record = place.record(id + "-task", .task(.init(name: name ?? "Agent", isRunning: isRunning, canStop: isRunning)), actor: place.actor)
        subagents[id] = .init(name: name, causeID: step, turnID: place.recordTurnID, record: .init(
            id: record.id, turnID: record.turnID, causeID: step, actor: record.actor, body: record.body))
        subagentsToFollow.append(id)
        return [.record(subagents[id]!.record)]
    }

    private mutating func setSubagent(_ id: String, isRunning: Bool) -> [ConversationEvent] {
        guard var subagent = subagents[id], subagent.isRunning != isRunning, case .task(let task) = subagent.record.body else { return [] }
        let last = subagent.record
        if isRunning { subagent.runs += 1 } else { subagent.turn = nil }
        // A task that ended stays ended, so more work is a task of its own.
        subagent.record = .init(id: isRunning ? "\(id)-task-\(subagent.runs)" : last.id, turnID: last.turnID, causeID: last.causeID, actor: last.actor, at: last.at,
                                body: .task(.init(name: task.name, isRunning: isRunning, canStop: isRunning)))
        subagents[id] = subagent
        return [.record(subagent.record)]
    }

    // MARK: Requests

    private mutating func open(_ method: String, id: Any, _ params: JSON) -> [ConversationEvent] {
        let thread = params["threadId"] as? String ?? threadID, subagent = subagents[thread]
        let itemID = params["itemId"] as? String
        guard let number = CodexChatDecoder.requestID(id),
              let request = CodexConversationAsk(method, id: id, params: params, folder: folder, changes: itemID.flatMap { changes[$0] } ?? []) else { return unknown(method) }
        let turnID = params["turnId"] as? String ?? turn.id
        let askID = "\(turnID ?? thread)-ask-\(number)"
        guard requests[askID] == nil else { return [] }
        let start = thread == threadID && turnID == turn.id ? begin() : []
        let record = ConversationRecord(
            id: askID, turnID: thread == threadID ? turnID : subagent?.turnID, causeID: thread == threadID ? itemID : subagent?.causeID,
            actor: thread == threadID ? .agent : .subagent(id: thread, name: subagent?.name), at: Self.date(milliseconds: params["startedAtMs"]), body: .ask(request.ask))
        requests[askID] = .init(request: request, record: record, canExpire: params["autoResolutionMs"] is NSNumber)
        return start + [.record(record)]
    }

    /// Codex can end the request before Chat knows that its answer went out.
    mutating func give(_ summary: String?, to askID: String) { requests[askID]?.answer = summary }

    /// Chat gave this answer.
    mutating func answered(_ askID: String, summary: String) -> [ConversationEvent] {
        requests.removeValue(forKey: askID).map { [settled($0, as: .answered(summary: summary))] } ?? []
    }

    private mutating func resolved(_ id: Any?) -> [ConversationEvent] {
        guard let number = CodexChatDecoder.requestID(id),
              let key = requests.first(where: { CodexChatDecoder.requestID($0.value.request.requestID) == number })?.key,
              let open = requests.removeValue(forKey: key) else { return [] }
        if let answer = open.answer { return [settled(open, as: .answered(summary: answer))] }
        if open.canExpire { return [settled(open, as: .withdrawn)] }
        endedElsewhere.append(open)
        return []
    }

    /// Codex is active for a moment after it drops the requests of a turn that the user stopped, so this can change when the turn ends.
    private mutating func showAnsweredElsewhere(in thread: String) -> [ConversationEvent] {
        endedElsewhere.indices.filter { endedElsewhere[$0].request.threadID == thread && !endedElsewhere[$0].showsAsAnswered }.map {
            endedElsewhere[$0].showsAsAnswered = true
            return settled(endedElsewhere[$0], as: Self.answeredElsewhere)
        }
    }

    private static let answeredElsewhere = ConversationAsk.State.answered(summary: "Answered outside Chat")

    private mutating func endElsewhere(in thread: String, wasStopped: Bool) -> [ConversationEvent] {
        let its = endedElsewhere.filter { $0.request.threadID == thread }
        endedElsewhere.removeAll { $0.request.threadID == thread }
        return its.filter { wasStopped || !$0.showsAsAnswered }.map { settled($0, as: wasStopped ? .interrupted : Self.answeredElsewhere) }
    }

    private func settled(_ open: OpenRequest, as state: ConversationAsk.State) -> ConversationEvent {
        var ask = open.request.ask, record = open.record
        ask.state = state
        record.body = .ask(ask)
        return .record(record)
    }

    private mutating func status(_ status: JSON, of thread: String?) -> [ConversationEvent] {
        guard let thread, let type = status["type"] as? String else { return [] }
        let isActive = type == "active"
        return (isActive ? showAnsweredElsewhere(in: thread) : []) + (thread == threadID ? [] : setSubagent(thread, isRunning: isActive))
    }

    // MARK: Settings

    private mutating func change(_ edit: (inout ConversationSettings) -> Void) -> [ConversationEvent] {
        let before = settings
        edit(&settings)
        return settings == before ? [] : [.settings(settings)]
    }

    private mutating func learn(settings new: JSON) -> [ConversationEvent] {
        folder = new["cwd"] as? String ?? folder
        if let policy = new["approvalPolicy"] { neverAsks = policy as? String == "never" }
        let sandbox = (new["sandboxPolicy"] as? JSON)?["type"] as? String
        let profile = (new["activePermissionProfile"] as? JSON)?["id"] as? String
            ?? ["readOnly": ":read-only", "workspaceWrite": ":workspace", "dangerFullAccess": Wire.fullAccess][sandbox ?? ""]
        let isPlanning = (new["collaborationMode"] as? JSON)?["mode"] as? String == Wire.planMode
        return change {
            $0.model = new["model"] as? String ?? $0.model
            $0.effort = new["effort"] as? String
            // It can be turned on in the terminal. Chat names it and does not offer it.
            $0.mode = isPlanning ? Wire.planMode : profile == Wire.fullAccess ? "Full access" : profile ?? $0.mode
        }
    }

    /// Codex keeps the effort when the model changes, also one that the new model doesn't have.
    func effortToReplace(for model: String) -> String? {
        guard let effort = settings.effort, let known = settings.models.first(where: { $0.id == model }), !known.efforts.contains(effort) else { return nil }
        return defaultEfforts[model]
    }

    mutating func learn(models: [JSON]) -> [ConversationEvent] {
        for model in models { if let id = model["model"] as? String { defaultEfforts[id] = model["defaultReasoningEffort"] as? String } }
        return change {
            $0.models = models.filter { $0["hidden"] as? Bool != true }.compactMap { model in
                guard let id = model["model"] as? String else { return nil }
                let about = (model["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                return .init(id: id, label: model["displayName"] as? String ?? id, about: about?.isEmpty == false ? about : nil,
                             efforts: (model["supportedReasoningEfforts"] as? [JSON] ?? []).compactMap { $0["reasoningEffort"] as? String })
            }
        }
    }

    mutating func learn(skills: [CodexChatDecoder.Skill]) -> [ConversationEvent] {
        change { $0.commands = [Self.compact] + skills.map(\.command).filter { $0.name != Self.compact.name } }
    }

    // MARK: Usage limits

    /// An update has only what changed.
    mutating func learn(limit new: JSON?) -> [ConversationEvent] {
        guard let new else { return [] }
        limits[new["limitId"] as? String ?? "codex", default: [:]].merge(new.filter { !($0.value is NSNull) }) { $1 }
        guard var record = endAtLimit, let reset = resetTime(after: record.at) else { return [] }
        endAtLimit = nil
        record.failureCause = .usageLimit(resetsAt: reset)
        return [.record(record)]
    }

    /// When all limits that are used up have reset. Nil when Codex did not report one that is.
    private func resetTime(after: Date?) -> Date? {
        let windows = limits.values.filter { [nil, "rate_limit_reached"].contains($0["rateLimitReachedType"] as? String) }
            .flatMap { [$0["primary"], $0["secondary"]] }.compactMap { $0 as? JSON }
        let resets = windows.filter { $0["usedPercent"] as? Double ?? 0 >= 100 }.compactMap { Self.date(seconds: $0["resetsAt"]) }
        return resets.filter { $0 > after ?? .distantPast }.max()
    }

    private static func date(seconds: Any?) -> Date? { (seconds as? Double).map(Date.init(timeIntervalSince1970:)) }
    private static func date(milliseconds: Any?) -> Date? { (milliseconds as? Double).map { Date(timeIntervalSince1970: $0 / 1000) } }
}

private extension CodexConversationDecoder.Subagent {
    var isRunning: Bool { if case .task(let task) = record.body { task.isRunning } else { false } }
}
