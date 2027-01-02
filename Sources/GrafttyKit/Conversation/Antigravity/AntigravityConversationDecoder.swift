import Foundation
import GrafttyProtocol

/// Turns the state that Antigravity streams into a conversation. Antigravity sends a step again, as a whole,
/// each time it changes, and the first message has all steps so far.
struct AntigravityConversationDecoder {
    typealias JSON = [String: Any]

    enum Request {
        case step(index: Int, AntigravityConversationAsk)
        case plan(uri: String)
    }

    private struct Place {
        let id: String
        let turnID: String
        let at: Date?
        /// Another step can take the place of this one. What the user decides about this one must not reach it.
        let version: String

        func record(_ body: ConversationBody, suffix: String = "", actor: ConversationActor = .agent) -> ConversationRecord {
            .init(id: id + suffix, turnID: turnID, actor: actor, at: at, body: body)
        }
    }

    private struct Plan {
        let index: Int
        let uri: String
        var record: ConversationRecord
        let canBeAnswered: Bool
        var isOpen = false
    }

    private struct Subagent {
        let taskName: String
        let version: String
        let follower: AntigravitySubagent
        var runs = 1
        var taskID: String { taskName + (runs == 1 ? "" : "-\(runs)") + version }
    }

    private(set) var trajectoryID: String?
    private(set) var currentTurnID: String?
    /// The user went back in the terminal, or opened another conversation there. What Chat shows is no longer true.
    private(set) var hasMoved = false
    private(set) var queue: [AntigravityQueuedMessage] = []
    private(set) var folder: String?

    private let readPlan: @Sendable (URL) -> String?
    private var status: String?
    private var turnOfStep: [Int: String] = [:]
    private var endedTurns: [String: ConversationTurn.Reason] = [:]
    private var terminations: [String: JSON] = [:]
    private var failures: [String: JSON] = [:]
    private var stoppedTurns: Set<String> = []
    private var readMessages: [String: Int] = [:]
    private var shown: [String: ConversationRecord] = [:]
    /// The message that is the answer of the current turn when nothing follows it.
    private var answer: (index: Int, record: ConversationRecord)?
    private var failedMessage: Int?
    /// Antigravity wrote these again from the start, after an error.
    private var replacedMessages: Set<Int> = []
    private var plan: Plan?
    private var requests: [String: Request] = [:]
    private var commands: [String: Int] = [:]
    private var taskOfCommand: [String: String] = [:]
    private var subagents: [String: Subagent] = [:]
    private var subagentsToFollow: [AntigravitySubagent] = []
    private var messagesToSubagents: Set<Int> = []
    private var versions: [Int: String] = [:]
    private var waiting: [Int: AntigravityQueuedMessage] = [:]
    /// Graftty deleted these, and a report from before that can come later.
    private var deleted: Set<String> = []
    private var settings = ConversationSettings(modes: AntigravityConversationProtocol.modes, capabilities: ["stop", "stopTask"])
    private var reportedSettings: ConversationSettings?

    init(readPlan: @escaping @Sendable (URL) -> String? = { _ in nil }) { self.readPlan = readPlan }

    func hasRead(_ id: String) -> Bool { readMessages[id] != nil }
    func request(_ id: String) -> Request? { requests[id] }
    /// The step of a command that runs in the background.
    func work(_ id: String) -> Int? { commands[id] }
    var isIdle: Bool { status == "IDLE" }
    /// Nothing runs in the background either.
    private(set) var isFullyIdle = false

    /// The step that a record shows, when it has more to show than the record holds.
    func step(of recordID: String) -> Int? {
        guard let trajectoryID, recordID.hasPrefix(trajectoryID + ":") else { return nil }
        return Int(recordID.dropFirst(trajectoryID.count + 1).prefix { $0.isNumber })
    }

    // MARK: Decoding

    /// Antigravity can leave out the start of a long conversation.
    static func missesSteps(_ data: Data) -> Bool {
        let page = stepsUpdate((object(data)?["update"] as? JSON) ?? [:])
        return (page["totalLength"] as? Int ?? 0) > (page["indices"] as? [Int] ?? []).count
    }

    /// `history` has all steps, when the message misses some.
    mutating func decode(_ data: Data, history: [JSON] = []) -> [ConversationEvent] {
        guard let message = Self.object(data) else { return [.unknown(kind: "unreadable")] }
        guard let update = message["update"] as? JSON, !hasMoved else { return [] }
        if let id = update["trajectoryId"] as? String {
            guard trajectoryID == nil || trajectoryID == id else { return moved() }
            trajectoryID = id
        }
        let page = Self.stepsUpdate(update)
        // The history is newer than the message. What was added since comes again in the messages after this one.
        let old = history.prefix(page["totalLength"] as? Int ?? history.count)
        var steps = Dictionary(uniqueKeysWithValues: old.enumerated().map { ($0.offset, $0.element) })
        for (index, step) in zip(page["indices"] as? [Int] ?? [], page["steps"] as? [JSON] ?? []) { steps[index] = step }
        if let total = page["totalLength"] as? Int, turnOfStep.keys.contains(where: { $0 >= total }) { return moved() }
        var events = learn(executorsOf: update)
        for (index, step) in steps.sorted(by: { $0.key < $1.key }) {
            events += apply(step, at: index)
            if hasMoved { return events }
        }
        if let status = update["status"] as? String { self.status = Self.name(status, without: "CASCADE_RUN_STATUS_") }
        if isIdle { events += endTurn() + openPlan() }
        if update["status"] != nil { isFullyIdle = update["fullyIdle"] as? Bool == true }
        if isFullyIdle { events += endSubagents() }
        if let pending = update["pendingAgentMessagesUpdate"] as? JSON { events += readQueue(pending) }
        if let window = update["contextWindowUsage"] as? JSON, let size = window["maxContextTokens"] as? Double, size > 0 {
            settings.contextUsed = min(1, (window["estimatedTokensUsed"] as? Double ?? 0) / size)
        }
        return events + reportSettings()
    }

    mutating func learn(models: [JSON]) -> [ConversationEvent] {
        settings.models = models.compactMap { model in
            guard let label = model["label"] as? String, let id = (model["modelOrAlias"] as? JSON)?["model"] as? String else { return nil }
            return .init(id: id, label: label, about: model["description"] as? String)
        }
        return reportSettings()
    }

    private mutating func moved() -> [ConversationEvent] {
        hasMoved = true
        return []
    }

    private mutating func reportSettings() -> [ConversationEvent] {
        guard trajectoryID != nil || !settings.models.isEmpty, reportedSettings != settings else { return [] }
        reportedSettings = settings
        return [.settings(settings)]
    }

    private mutating func learn(executorsOf update: JSON) -> [ConversationEvent] {
        let main = update["mainTrajectoryUpdate"] as? JSON, known = (main?["executorMetadatasUpdate"] as? JSON)?["executorMetadatas"] as? [JSON] ?? []
        // The first turn reports its own settings only when it ends.
        if folder == nil { folder = Self.onlyFolder((main?["metadata"] as? JSON)?["workspaceUris"]) }
        var corrected: Set<String> = []
        for executor in known + [update["executorMetadata"] as? JSON].compactMap({ $0 }) {
            if let turn = executor["executionId"] as? String, executor["terminationReason"] is String || executor["executionError"] is String {
                terminations[turn, default: [:]].merge(executor.filter { ["terminationReason", "executionError"].contains($0.key) }) { $1 }
                corrected.insert(turn)
            }
            guard let config = executor["cascadeConfig"] as? JSON else { continue }
            let planner = config["plannerConfig"] as? JSON, tools = planner?["toolConfig"] as? JSON
            if let model = planner?["planModel"] as? String { settings.model = model }
            if let preset = (tools?["permissionConfig"] as? JSON)?["effectivePermissionPreset"] as? String {
                settings.mode = AntigravityConversationProtocol.mode(ofPreset: preset)
            }
            if let only = Self.onlyFolder(config["dynamicWorkspaceUris"]) { folder = only }
        }
        return corrected.sorted().flatMap { turn -> [ConversationEvent] in
            guard let before = endedTurns[turn], before != reason(of: turn).reason else { return [] }
            return [reportEnd(of: turn)]
        }
    }

    // MARK: Turns

    private func reason(of turn: String) -> (reason: ConversationTurn.Reason, cause: ConversationFailureCause?) {
        let end = terminations[turn] ?? [:], code = (end["terminationReason"] as? String).map { Self.name($0, without: "EXECUTOR_TERMINATION_REASON_") }
        switch code {
        case "NO_TOOL_CALL", "TERMINAL_STEP_TYPE", "TERMINAL_CUSTOM_HOOK", "INJECTED_RESPONSE", "CHAINED", "EARLY_CONTINUE": return (.completed, nil)
        case "USER_CANCELED": return (.stopped, nil)
        case "MAX_INVOCATIONS", "MAX_FORCED_INVOCATIONS", "MAX_TOKEN_BUDGET_EXCEEDED":
            return (.failed("Antigravity reached its limit for one turn. Send a message to continue."), nil)
        case "ERROR":
            let error = failures[turn] ?? [:]
            let words = [error["userErrorMessage"], end["executionError"], error["shortError"]].lazy.compactMap { $0 as? String }.first { !$0.isEmpty }
            return (.failed(words ?? "Antigravity reported an error."), Self.cause(of: error))
        case "UNSPECIFIED", nil: return (stoppedTurns.contains(turn) ? .stopped : .completed, nil)
        case let other?: return (.unknown(other), nil)
        }
    }

    private static func cause(of error: JSON) -> ConversationFailureCause? {
        if (error["reason"] as? String)?.hasSuffix("QUOTA_EXHAUSTED") == true { return .usageLimit(resetsAt: nil) }
        return switch error["canonicalCode"] as? String {
        case "UNAUTHENTICATED": .signedOut
        case "UNAVAILABLE", "DEADLINE_EXCEEDED": .notResponding
        default: nil
        }
    }

    private mutating func reportEnd(of turn: String) -> ConversationEvent {
        let (reason, cause) = reason(of: turn)
        endedTurns[turn] = reason
        return .record(.init(id: turn + "-ended", turnID: turn, actor: .agent, failureCause: cause, body: .turn(.ended(reason))))
    }

    private mutating func endTurn() -> [ConversationEvent] {
        guard let turn = currentTurnID else { return [] }
        currentTurnID = nil
        defer { answer = nil }
        var events: [ConversationEvent] = []
        if var record = answer?.record, reason(of: turn).reason == .completed, case .message(var message) = record.body {
            message.finalAnswer = .position
            record.body = .message(message)
            events = show(record)
        }
        return events + [reportEnd(of: turn)]
    }

    private mutating func turn(of step: JSON, at index: Int, isMessage: Bool) -> String {
        if let turn = (step["metadata"] as? JSON)?["executionId"] as? String { return turn }
        let previous = turnOfStep[index - 1] ?? currentTurnID
        return isMessage ? id(index) : previous ?? id(index)
    }

    /// The turn starts after its message. Otherwise it would count for one that waits for a later turn.
    private mutating func begin(_ turn: String, with step: JSON, type: String, after message: [ConversationEvent]) -> [ConversationEvent] {
        guard currentTurnID != turn, endedTurns[turn] == nil else { return message }
        let ended = endTurn()
        currentTurnID = turn
        var cause: String?
        if type == "SYSTEM_MESSAGE" {
            let sender = Self.letter(step).sender
            cause = taskOfCommand[sender] ?? subagents[sender]?.taskID
        }
        return ended + message + [.record(.init(id: turn + "-started", turnID: turn, causeID: cause, actor: type == "SYSTEM_MESSAGE" ? .graftty : .agent,
                                      at: Self.date(step), body: .turn(.started)))]
    }

    // MARK: Steps

    private func id(_ index: Int) -> String { "\(trajectoryID ?? ""):\(index)" }

    private mutating func show(_ record: ConversationRecord) -> [ConversationEvent] {
        let old = shown[record.id]
        guard old != record else { return [] }
        shown[record.id] = record
        if case .message(let before)? = old?.body, case .message(let now) = record.body, !before.isComplete, !now.isComplete,
           now.text.hasPrefix(before.text) {
            return [.textDelta(id: record.id, delta: String(now.text.dropFirst(before.text.count)))]
        }
        return [.record(record)]
    }

    private mutating func apply(_ step: JSON, at index: Int) -> [ConversationEvent] {
        let version = ((step["metadata"] as? JSON)?["createdAt"] as? String).map { "@" + $0 } ?? ""
        if !version.isEmpty, versions.updateValue(version, forKey: index) ?? version != version { return moved() }
        let type = Self.name(step["type"] as? String ?? "UNSPECIFIED", without: AntigravityConversationProtocol.stepPrefix)
        let stepStatus = Self.name(step["status"] as? String ?? "", without: "CORTEX_STEP_STATUS_")
        let isNew = turnOfStep[index] == nil, turn = turnOfStep[index] ?? turn(of: step, at: index, isMessage: type == "USER_INPUT")
        turnOfStep[index] = turn
        if stepStatus == "CANCELED" { stoppedTurns.insert(turn) }
        var events = type == "USER_INPUT" ? message(step, at: index, turn: turn) : []
        if isNew { events = begin(turn, with: step, type: type, after: events) }
        let place = Place(id: id(index), turnID: turn, at: Self.date(step), version: version)
        switch type {
        case "USER_INPUT": return events
        case "PLANNER_RESPONSE": return events + response(step, status: stepStatus, at: index, place: place)
        case "SYSTEM_MESSAGE": return events + letter(step, place: place)
        case "ERROR_MESSAGE":
            let message = step["errorMessage"] as? JSON ?? [:], error = message["error"] as? JSON ?? [:]
            failures[turn] = error
            guard message["shouldShowUser"] as? Bool == true, let words = (error["userErrorMessage"] ?? error["shortError"]) as? String else { return events }
            return events + show(place.record(.notice(.init(text: words, technicalDetail: error["fullError"] as? String))))
        case "ASK_QUESTION": break
        case "GENERIC" where Self.toolName(step) == "ask_question": break
        case "GENERIC" where Self.toolName(step) == "update_steps": return events + checklist(step, turn: turn)
        default:
            switch AntigravityConversationProtocol.steps[type] {
            case .hidden: return events
            case .notSupported, nil: return events + show(place.record(.unknown(kind: type))) + asks(step, status: stepStatus, at: index, place: place)
            case .shown: break
            }
            guard stepStatus != "GENERATING" else { return events }
            if let last = answer, index > last.index { answer = nil }
            events += show(place.record(.step(tool(step, type: type, status: stepStatus))))
            events += tasks(step, status: stepStatus, place: place)
            if stepStatus == "DONE" { events += notePlan(step, at: index, place: place) }
        }
        return events + asks(step, status: stepStatus, at: index, place: place)
    }

    private mutating func message(_ step: JSON, at index: Int, turn: String) -> [ConversationEvent] {
        let input = step["userInput"] as? JSON ?? [:], clientID = input["clientMessageId"] as? String
        if let known = shownMessage(at: index), known != clientID { return moved() }
        let items = (input["items"] as? [JSON] ?? []).compactMap { $0["text"] as? String }
        let comments = input["artifactComments"] as? [JSON] ?? []
        var text = (input["userResponse"] as? String ?? items.joined(separator: "\n")).trimmingCharacters(in: .whitespacesAndNewlines)
        let isForPlan = plan.map { plan in comments.contains { $0["artifactUri"] as? String == plan.uri } } ?? false
        let settled = closePlan(comments)
        if !isForPlan { text = ([text] + comments.compactMap { $0["comment"] as? String }).filter { !$0.isEmpty }.joined(separator: "\n\n") }
        // Antigravity takes the same ID twice.
        let isFirst = clientID.map { readMessages[$0] == nil || readMessages[$0] == index } ?? false
        if let clientID, isFirst { readMessages[clientID] = index }
        let media = input["media"] as? [JSON] ?? []
        guard !text.isEmpty || !media.isEmpty else { return settled }
        let parts = text.isEmpty ? [] : [["type": "text", "text": text]]
        var message = ConversationUserMessage(id: clientID.flatMap { isFirst ? $0 : nil } ?? id(index), input: parts)
        message.images = media.map { $0["uri"] as? String ?? "" }
        return settled + show(message.record(.seen, turnID: turn, at: Self.date(step)))
    }

    private func shownMessage(at index: Int) -> String? { readMessages.first { $0.value == index }?.key }

    private mutating func response(_ step: JSON, status: String, at index: Int, place: Place) -> [ConversationEvent] {
        let text = (step["plannerResponse"] as? JSON)?["response"] as? String ?? "", id = id(index)
        guard !replacedMessages.contains(index) else { return [] }
        let replaced = replaceFailedMessage(at: index)
        if status == "ERROR" { failedMessage = index }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !["INVALID", "CLEARED"].contains(status) else { return replaced + hideMessage(at: index) }
        let isComplete = Self.isOver(status), message = place.record(.message(.init(text: text, isComplete: isComplete)))
        guard turnOfStep[index] == currentTurnID else { return replaced + (shown[id] == nil ? show(message) : []) }
        if isComplete { answer = (index, message) }
        return replaced + show(message)
    }

    private mutating func replaceFailedMessage(at index: Int) -> [ConversationEvent] {
        guard let failed = failedMessage, failed < index else { return [] }
        failedMessage = nil
        guard turnOfStep[failed] == turnOfStep[index] else { return [] }
        replacedMessages.insert(failed)
        return hideMessage(at: failed)
    }

    private mutating func hideMessage(at index: Int) -> [ConversationEvent] {
        if answer?.index == index { answer = nil }
        return shown.removeValue(forKey: id(index)) == nil ? [] : [.removed(id: id(index))]
    }

    /// Antigravity shows its agent what others sent as text with a heading.
    private static func letter(_ step: JSON) -> (sender: String, text: String) {
        let message = step["systemMessage"] as? JSON ?? [:], raw = message["message"] as? String ?? ""
        let sender = raw.firstMatch(of: #/\bsender=(\S+)/#).map { String($0.1) } ?? ""
        return (sender, raw.range(of: " content=").map { String(raw[$0.upperBound...]) } ?? raw)
    }

    private mutating func letter(_ step: JSON, place: Place) -> [ConversationEvent] {
        let (sender, text) = Self.letter(step)
        // A subagent also reports while it still works.
        guard subagents[sender] == nil else { return [] }
        guard (step["systemMessage"] as? JSON)?["eventType"] as? String == "agent_message", !text.isEmpty else { return [] }
        return show(place.record(.message(.init(text: text)), actor: text.contains("<graftty-") ? .user : .peer(name: sender)))
    }

    private static func toolName(_ step: JSON) -> String? { ((step["metadata"] as? JSON)?["toolCall"] as? JSON)?["name"] as? String }

    private static func arguments(_ step: JSON) -> JSON { (step["generic"] as? JSON)?["args"] as? JSON ?? [:] }

    private func tool(_ step: JSON, type: String, status: String) -> ConversationStep {
        let arguments = Self.arguments(step)
        var tool = AntigravityConversationProtocol.tools[type] ?? "Tool", summary: String?, command: String?, directory: String?, paths: [String] = []
        var exitStatus: Int?, added: Int?, removed: Int?
        func part(_ key: String) -> JSON { step[key] as? JSON ?? [:] }
        func place(_ uri: Any?) -> [String] { (uri as? String).map { [AntigravityConversationAsk.relative(Self.path($0), to: folder)] } ?? [] }
        switch type {
        case "GENERIC":
            let name = Self.toolName(step)
            tool = name.map { AntigravityConversationProtocol.genericTools[$0] ?? $0 } ?? "Tool"
            command = arguments["CommandLine"] as? String
            directory = arguments["Cwd"] as? String
            paths = place(arguments["Path"])
            summary = arguments["toolSummary"] as? String
        case "RUN_COMMAND":
            let run = part("runCommand")
            command = (run["commandLine"] ?? run["proposedCommandLine"]) as? String
            directory = run["cwd"] as? String
            exitStatus = run["exitCode"] as? Int
        case "CODE_ACTION":
            let action = part("codeAction"), wanted = action["actionSpec"] as? JSON, edit = (action["actionResult"] as? JSON)?["edit"] as? JSON
            let new = (wanted?["createFile"] as? JSON)?["path"] as? JSON, old = (wanted?["command"] as? JSON)?["file"] as? JSON
            if new != nil { tool = "Write" }
            paths = place(edit?["absoluteUri"] ?? new?["absoluteUri"] ?? old?["absoluteUri"])
            if action["isArtifactFile"] as? Bool == true { paths = paths.map { ($0 as NSString).lastPathComponent } }
            if let stats = action["diffStats"] as? JSON { (added, removed) = (stats["additions"] as? Int ?? 0, stats["deletions"] as? Int ?? 0) }
        case "VIEW_FILE": paths = place(part("viewFile")["absolutePathUri"])
        case "LIST_DIRECTORY": paths = place(part("listDirectory")["directoryPathUri"])
        case "FIND": summary = part("find")["pattern"] as? String
        case "GREP_SEARCH": summary = part("grepSearch")["query"] as? String
        case "SEARCH_WEB": summary = part("searchWeb")["query"] as? String
        case "READ_URL_CONTENT": summary = part("readUrlContent")["url"] as? String
        case "GENERATE_IMAGE": summary = part("generateImage")["prompt"] as? String
        case "INVOKE_SUBAGENT": summary = (part("invokeSubagent")["subagents"] as? [JSON])?.compactMap { $0["role"] as? String }.joined(separator: ", ")
        case "MCP_TOOL":
            let call = part("mcpTool")
            tool = [call["serverName"] as? String, (call["toolCall"] as? JSON)?["name"] as? String].compactMap { $0 }.joined(separator: ".")
        default: break
        }
        let isDenied = Self.wasDenied(step), output = Self.output(step)
        let isInBackground = (step["taskDetails"] as? JSON)?["movedToBackgroundAt"] != nil
        let state: ConversationStep.State = switch status {
        case _ where isDenied && Self.isOver(status): .stopped
        case "DONE": (exitStatus ?? 0) == 0 ? .finished : .failed
        case "ERROR", "INVALID": .failed
        case "CANCELED", "INTERRUPTED", "CLEARED": .stopped
        default: isInBackground ? .finished : .running
        }
        return .init(tool: tool.isEmpty ? "Tool" : tool, summary: summary, command: command, folder: command == nil ? nil : directory ?? folder, paths: paths,
                     added: added, removed: removed, exitStatus: exitStatus, outputBytes: output.utf8.count, outputTail: output, state: state)
    }

    private static func output(_ step: JSON) -> String {
        func part(_ keys: String...) -> Any? { keys.reduce(step as Any?) { ($0 as? JSON)?[$1] } }
        let found = [part("runCommand", "combinedOutput", "full"), part("generic", "result", "result"), part("searchWeb", "summary"), part("mcpTool", "resultString")]
        if let output = found.lazy.compactMap({ $0 as? String }).first(where: { !$0.isEmpty }) { return output }
        // What the user refused needs no explanation.
        guard !wasDenied(step), let error = step["error"] as? JSON else { return "" }
        return (error["fullError"] ?? error["shortError"]) as? String ?? ""
    }

    /// The step keeps the answer, whatever it ends with. Antigravity leaves out an `allow` that is false.
    private static func wasDenied(_ step: JSON) -> Bool {
        let last = (step["completedInteractions"] as? [JSON])?.last?["response"] as? JSON
        return (last?["permission"] as? JSON).map { $0["allow"] as? Bool != true } ?? false
    }

    private static let marks = ["x": "✓", ">": "→", "!": "!"]

    private mutating func checklist(_ step: JSON, turn: String) -> [ConversationEvent] {
        let result = ((step["generic"] as? JSON)?["result"] as? JSON)?["stepRenderInfo"] as? JSON
        let parts = (result?["markdown"] as? String ?? "").split(separator: "\n").compactMap { $0.wholeMatch(of: #/- \[(.)\] (.*)/#) }
        guard !parts.isEmpty else { return [] }
        let text = parts.map { "\(Self.marks[String($0.1)] ?? "·") \($0.2)" }.joined(separator: "\n"), done = parts.filter { $0.1 == "x" }.count
        return show(.init(id: turn + "-checklist", turnID: turn, actor: .agent, body: .step(.init(
            tool: "Checklist", summary: "Checklist: \(done) of \(parts.count) done", outputBytes: text.utf8.count, outputTail: text, state: .finished))))
    }

    // MARK: What runs in the background

    private mutating func tasks(_ step: JSON, status: String, place: Place) -> [ConversationEvent] {
        if let details = step["taskDetails"] as? JSON, details["movedToBackgroundAt"] != nil {
            let isRunning = !Self.isOver(status), name = (details["title"] ?? details["description"]) as? String ?? "Command"
            let task = place.record(.task(.init(name: name, isRunning: isRunning, exitStatus: (step["runCommand"] as? JSON)?["exitCode"] as? Int,
                                                canStop: isRunning)), suffix: "-task" + place.version)
            commands[task.id] = isRunning ? self.step(of: task.id) : nil
            if let id = details["id"] as? String { taskOfCommand[id] = task.id }
            return show(task)
        }
        if let id = Self.recipient(step), let subagent = subagents[id] {
            guard messagesToSubagents.insert(self.step(of: place.id) ?? -1).inserted else { return [] }
            subagentsToFollow.append(subagent.follower)
            return setSubagent(id, isRunning: true)
        }
        let started = step["invokeSubagent"] as? JSON ?? [:]
        return zip(started["subagents"] as? [JSON] ?? [], started["results"] as? [JSON] ?? []).enumerated().flatMap { position, pair -> [ConversationEvent] in
            guard let id = pair.1["conversationId"] as? String, subagents[id] == nil else { return [] }
            let name = (pair.0["role"] ?? pair.0["typeName"]) as? String ?? "Agent", task = place.record(.task(.init(name: name, isRunning: true)), suffix: "-agent-\(position)" + place.version)
            let follower = AntigravitySubagent(conversationID: id, name: name, causeID: place.id, turnID: place.turnID)
            subagents[id] = .init(taskName: place.id + "-agent-\(position)", version: place.version, follower: follower)
            subagentsToFollow.append(follower)
            return show(task)
        }
    }

    /// The one that a finished message went to.
    private static func recipient(_ step: JSON) -> String? {
        guard toolName(step) == "send_message" else { return nil }
        return (((step["generic"] as? JSON)?["result"] as? JSON)?["metadata"] as? JSON)?["recipient"] as? String
    }

    func started(_ conversationID: String) -> Bool { subagents[conversationID] != nil }

    func runsSubagent(_ conversationID: String) -> Bool {
        guard let taskID = subagents[conversationID]?.taskID, case .task(let task)? = shown[taskID]?.body else { return false }
        return task.isRunning
    }

    mutating func setSubagent(_ id: String, isRunning: Bool) -> [ConversationEvent] {
        guard var subagent = subagents[id], runsSubagent(id) != isRunning, let last = shown[subagent.taskID], case .task(var task) = last.body else { return [] }
        // A task that ended stays ended, so more work is a task of its own.
        if isRunning { subagent.runs += 1 }
        subagents[id] = subagent
        task.isRunning = isRunning
        return show(.init(id: subagent.taskID, turnID: last.turnID, causeID: last.causeID, actor: last.actor, at: last.at, body: .task(task)))
    }

    mutating func takeSubagentsToFollow() -> [AntigravitySubagent] {
        defer { subagentsToFollow = [] }
        return subagentsToFollow.filter { runsSubagent($0.conversationID) }
    }

    private mutating func endSubagents() -> [ConversationEvent] {
        subagents.keys.sorted().flatMap { setSubagent($0, isRunning: false) }
    }

    // MARK: Requests

    private mutating func asks(_ step: JSON, status: String, at index: Int, place: Place) -> [ConversationEvent] {
        func suffix(_ position: Int) -> String { (position == 0 ? "-ask" : "-ask-\(position + 1)") + place.version }
        let completed = step["completedInteractions"] as? [JSON] ?? [], arguments = Self.arguments(step)
        let command = (step["runCommand"] as? JSON)?["commandLine"] as? String
        var events: [ConversationEvent] = []
        func settle(_ position: Int, _ interaction: JSON, as state: ConversationAsk.State) {
            let id = self.id(index) + suffix(position)
            requests[id] = nil
            var ask = AntigravityConversationAsk(interaction, arguments: arguments, command: command, folder: folder).ask
            if case .ask(let before)? = shown[id]?.body { ask = before }
            ask.state = state
            events += show(place.record(.ask(ask), suffix: suffix(position)))
        }
        for (position, interaction) in completed.enumerated() {
            settle(position, interaction["request"] as? JSON ?? [:], as: AntigravityConversationAsk.state(of: interaction["response"] as? JSON ?? [:]))
        }
        let next = completed.count, id = self.id(index) + suffix(next)
        if status == "WAITING", let interaction = step["requestedInteraction"] as? JSON {
            let asked = AntigravityConversationAsk(interaction, arguments: arguments, command: command, folder: folder)
            let request = place.version.isEmpty ? asked.onlyInTerminal : asked
            requests[id] = .step(index: index, request)
            events += show(place.record(.ask(request.ask), suffix: suffix(next)))
        } else if Self.isOver(status) {
            let wasOpen = requests[id] != nil, isLostQuestion = completed.isEmpty && step["askQuestion"] != nil
            if wasOpen || isLostQuestion { settle(next, step, as: ["CANCELED", "INTERRUPTED"].contains(status) ? .interrupted : .withdrawn) }
        }
        return events
    }

    // MARK: When nothing more is heard

    mutating func interruptRequests() -> [ConversationEvent] {
        requests = [:]
        return changeShown { body in
            guard case .ask(var ask) = body, ask.state == .open else { return body }
            ask.state = .interrupted
            return .ask(ask)
        }
    }

    /// Keeps the subagents that still run, because they don't start over.
    mutating func startOver() -> [ConversationEvent] {
        let running = subagents.filter { runsSubagent($0.key) }, tasks = Set(running.values.map(\.taskID)), old = shown.keys.filter { !tasks.contains($0) }
        var fresh = Self()
        (fresh.subagents, fresh.shown, fresh.folder) = (running, shown.filter { tasks.contains($0.key) }, folder)
        self = fresh
        return old.sorted().map { .removed(id: $0) }
    }

    mutating func stopWork() -> [ConversationEvent] {
        commands = [:]
        return changeShown { body in
            switch body {
            case .step(var step) where step.state == .running:
                step.state = .stopped
                return .step(step)
            case .task(let task) where task.isRunning: return .task(.init(name: task.name, isRunning: false, exitStatus: task.exitStatus))
            default: return body
            }
        }
    }

    private mutating func changeShown(_ change: (ConversationBody) -> ConversationBody) -> [ConversationEvent] {
        shown.values.sorted { $0.id < $1.id }.flatMap { record in
            var record = record
            record.body = change(record.body)
            return show(record)
        }
    }

    // MARK: Plans

    private mutating func notePlan(_ step: JSON, at index: Int, place: Place) -> [ConversationEvent] {
        guard let action = step["codeAction"] as? JSON, action["isArtifactFile"] as? Bool == true, let about = action["artifactMetadata"] as? JSON,
              about["requestFeedback"] as? Bool == true, let uri = ((action["actionResult"] as? JSON)?["edit"] as? JSON)?["absoluteUri"] as? String,
              plan.map({ $0.index < index }) ?? true, !readMessages.values.contains(where: { $0 > index }) else { return [] }
        let isNextPlan = plan.map { $0.record.turnID != place.turnID } ?? false, withdrawn = isNextPlan ? closePlan([]) : []
        plan = .init(index: index, uri: uri, record: place.record(.ask(.init(kind: .plan, why: about["summary"] as? String, answerableInChat: false)), suffix: "-plan" + place.version), canBeAnswered: !place.version.isEmpty)
        return withdrawn
    }

    private mutating func openPlan() -> [ConversationEvent] {
        guard var open = plan, !open.isOpen, case .ask(var ask) = open.record.body else { return [] }
        ask.plan = URL(string: open.uri).flatMap(readPlan)
        ask.answerableInChat = ask.plan != nil && open.canBeAnswered
        open.record.body = .ask(ask)
        open.isOpen = true
        plan = open
        if open.canBeAnswered { requests[open.record.id] = .plan(uri: open.uri) }
        return show(open.record)
    }

    private mutating func closePlan(_ comments: [JSON]) -> [ConversationEvent] {
        guard var closed = plan, case .ask(var ask) = closed.record.body else { return [] }
        plan = nil
        requests[closed.record.id] = nil
        let words = comments.filter { $0["artifactUri"] as? String == closed.uri }
        if words.isEmpty {
            ask.state = .withdrawn
        } else if words.contains(where: { $0["approvalStatus"] as? String == "ARTIFACT_APPROVAL_STATUS_APPROVED" }) {
            ask.state = .answered(summary: "Approved")
        } else {
            let asked = words.compactMap { $0["comment"] as? String }.filter { !$0.isEmpty }.joined(separator: "\n")
            ask.state = .answered(summary: asked.isEmpty ? "Changes requested" : asked)
        }
        closed.record.body = .ask(ask)
        return show(closed.record)
    }

    // MARK: The queue

    private mutating func readQueue(_ update: JSON) -> [ConversationEvent] {
        let indices = update["indices"] as? [Int] ?? [], total = update["totalLength"] as? Int ?? indices.count
        waiting = waiting.filter { $0.key < total }
        for (index, entry) in zip(indices, update["pendingAgentMessages"] as? [JSON] ?? []) { waiting[index] = AntigravityQueuedMessage(entry) }
        queue = waiting.sorted { $0.key < $1.key }.map(\.value).filter { !deleted.contains($0.entryID) }
        // The answer to a plan waits here too, and it has no words.
        return queue.filter { !hasRead($0.id) && !$0.message.isEmpty }.flatMap { waiting in
            show(waiting.message.record(waiting.isForNextTurn ? .queued : .sent, startsNextTurn: waiting.isForNextTurn))
        }
    }

    /// The message is no longer where this last showed it, so the next report of it is news.
    mutating func forget(_ id: String) { shown[id] = nil }
    func shows(_ id: String) -> Bool { shown[id] != nil }
    mutating func dropQueued(_ entryID: String) {
        deleted.insert(entryID)
        queue.removeAll { $0.entryID == entryID }
    }

    // MARK: Details

    /// The whole text of a record that no step has.
    func text(of recordID: String) -> String? {
        guard recordID.hasSuffix("-checklist"), case .step(let step)? = shown[recordID]?.body else { return nil }
        return step.outputTail
    }

    /// The whole output or change of a step that Antigravity gave with all its fields.
    static func detail(_ step: JSON) -> String {
        let action = step["codeAction"] as? JSON, edit = (action?["actionResult"] as? JSON)?["edit"] as? JSON
        let lines = ((edit?["diff"] as? JSON)?["unifiedDiff"] as? JSON)?["lines"] as? [JSON] ?? []
        guard !lines.isEmpty else { return output(step) }
        let path = (edit?["absoluteUri"] as? String).map(path) ?? ""
        return (["--- a\(path)", "+++ b\(path)"] + lines.map { line in
            let mark = switch (line["type"] as? String).map({ name($0, without: "UNIFIED_DIFF_LINE_TYPE_") }) {
            case "INSERT": "+"
            case "DELETE": "-"
            default: " "
            }
            return mark + (line["text"] as? String ?? "")
        }).joined(separator: "\n") + "\n"
    }

    // MARK: Reading

    private static func object(_ data: Data) -> JSON? { (try? JSONSerialization.jsonObject(with: data)) as? JSON }

    private static func stepsUpdate(_ update: JSON) -> JSON { (update["mainTrajectoryUpdate"] as? JSON)?["stepsUpdate"] as? JSON ?? [:] }

    private static func name(_ value: String, without prefix: String) -> String { value.hasPrefix(prefix) ? String(value.dropFirst(prefix.count)) : value }

    private static func isOver(_ status: String) -> Bool { !["GENERATING", "QUEUED", "PENDING", "RUNNING", "WAITING"].contains(status) }

    private static func onlyFolder(_ uris: Any?) -> String? {
        guard let uris = uris as? [String], uris.count == 1 else { return nil }
        return path(uris[0])
    }

    static func path(_ uri: String) -> String { URL(string: uri).flatMap { $0.isFileURL ? $0.path : nil } ?? uri }

    private static func date(_ step: JSON) -> Date? {
        guard let text = (step["metadata"] as? JSON)?["createdAt"] as? String else { return nil }
        return (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))) ?? (try? Date(text, strategy: .iso8601))
    }
}
