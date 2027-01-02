import Foundation
import GrafttyProtocol

/// One request of Codex that waits for an answer.
struct CodexConversationAsk {
    typealias JSON = [String: Any]

    struct Refusal: Error { let reason: String }

    private enum Content {
        case command(offered: [Any]?)
        case files
        case permissions(JSON)
        case questions
        case toolApproval
        case form(fields: [String: JSON])
        case terminalOnly
    }

    /// The ID that Codex gave it, which the answer repeats.
    let requestID: Any
    let threadID: String
    let ask: ConversationAsk
    private let content: Content

    /// Nil when Chat has no way to show it. `changes` are those of the step that the request is about.
    init?(_ method: String, id: Any, params: JSON, folder: String?, changes: [CodexFileChange]) {
        guard let threadID = params["threadId"] as? String else { return nil }
        self.threadID = threadID
        requestID = id
        let reason = params["reason"] as? String
        switch method {
        case "item/commandExecution/requestApproval":
            let offered = params["availableDecisions"] as? [Any]
            let command = (params["command"] as? String).map(Self.withoutShell)
            let host = (params["networkApprovalContext"] as? JSON)?["host"] as? String
            let extra = Self.describe(params["additionalPermissions"])
            let subject = host.map { "Network access to \($0)" }
            let isTyping = params["kind"] as? String == "writeStdin"
            let why = [reason, isTyping ? "Codex wants to type into a command that runs." : nil, subject.map { "\($0)." }] + extra.lines + [Self.environment(params)]
            let canJudge = command != nil || subject != nil
            content = .command(offered: offered)
            ask = .init(kind: .approval, why: Self.joined(why), command: command, folder: params["cwd"] as? String ?? folder,
                        sessionRule: Self.offers("acceptForSession", in: offered ?? []) ? subject ?? command : nil,
                        answerableInChat: canJudge && extra.isWhole && (offered.map { Self.offers("accept", in: $0) } ?? true))
        case "item/fileChange/requestApproval":
            let root = params["grantRoot"] as? String
            let paths = changes.map(\.path)
            content = .files
            ask = .init(kind: .approval, why: Self.joined([reason, root.map { "This also allows changes in \($0) for the rest of the session." }]),
                        folder: folder, diff: changes.isEmpty ? nil : CodexFileChange.diff(of: changes),
                        sessionRule: root == nil && !paths.isEmpty ? "Changes to \(paths.joined(separator: ", "))" : nil,
                        answerableInChat: !changes.isEmpty)
        case "item/permissions/requestApproval":
            let permissions = params["permissions"] as? JSON ?? [:], wanted = Self.describe(permissions)
            content = .permissions(permissions)
            ask = .init(kind: .approval, why: Self.joined([reason] + wanted.lines + [Self.environment(params)]), folder: params["cwd"] as? String ?? folder,
                        sessionRule: wanted.lines.isEmpty ? nil : wanted.lines.joined(separator: " "),
                        answerableInChat: wanted.isWhole && !wanted.lines.isEmpty)
        case "item/tool/requestUserInput":
            let questions = AgentChatQuestions.decode(params["questions"], from: .codex)
            content = questions == nil ? .terminalOnly : .questions
            ask = .init(kind: .question, questions: questions ?? [], answerableInChat: questions != nil)
        case "mcpServer/elicitation/request":
            let meta = params["_meta"] as? JSON ?? [:], server = params["serverName"] as? String ?? "tool"
            let message = (params["message"] ?? params["title"]) as? String
            let form = params["requestedSchema"] as? JSON ?? [:], fields = form["properties"] as? [String: JSON] ?? [:]
            let fieldsHaveWords = fields.count > 1 || fields.values.contains { $0["title"] is String || $0["description"] is String }
            if params["mode"] as? String == "form", meta["codex_approval_kind"] as? String == "mcp_tool_call" {
                let tool = "\(server).\(meta["tool_name"] as? String ?? "tool")"
                content = .toolApproval
                ask = .init(kind: .approval, why: message, command: "\(tool) \(Self.text(of: meta["tool_params"] ?? JSON()))",
                            sessionRule: (meta["persist"] as? [String])?.contains("session") == true ? tool : nil)
            } else if params["mode"] as? String == "form", !fields.isEmpty, let questions = Self.questions(fields, needed: form["required"] as? [String] ?? [], message: fieldsHaveWords ? nil : message) {
                content = .form(fields: fields)
                ask = .init(kind: .question, why: Self.joined(["\(server) asks this.", fieldsHaveWords ? message : nil]), questions: questions)
            } else {
                content = .terminalOnly
                ask = .init(kind: .question, why: Self.joined([message, params["url"] as? String]), answerableInChat: false)
            }
        default: return nil
        }
    }

    // MARK: Answers

    func answer(_ decision: AgentChatDecision, note: String?) throws -> (result: JSON, summary: String) {
        let isNo = decision == .decline || decision == .cancel
        switch (content, decision) {
        case (.terminalOnly, _): throw Refusal(reason: "This can only be answered in the agent's terminal.")
        case (.questions, .answers(let answers)):
            let isOnlyNote = answers.isEmpty && note != nil
            guard isOnlyNote || AgentChatQuestion.accepts(answers, for: ask.questions) else { throw Refusal(reason: "Each question needs an answer.") }
            var given = isOnlyNote ? Dictionary(ask.questions.map { ($0.id, []) }, uniquingKeysWith: { old, _ in old }) : answers
            if let note, let first = ask.questions.first { given[first.id, default: []].append("user_note: \(note)") }
            return (["answers": given.mapValues { ["answers": $0] }], isOnlyNote ? note ?? "" : summary(of: answers))
        case (.questions, _) where isNo: return (["answers": JSON()], "Not answered")
        case (.form(let fields), .answers(let answers)):
            guard AgentChatQuestion.accepts(answers, for: ask.questions) else { throw Refusal(reason: "Each question needs an answer.") }
            guard note == nil else { throw Refusal(reason: "A note can't go with this answer.") }
            let values = try answers.map { ($0, try Self.value($1.first ?? "", for: fields[$0] ?? [:])) }
            return (["action": "accept", "content": Dictionary(uniqueKeysWithValues: values), "_meta": NSNull()], answers.isEmpty ? "Left empty" : summary(of: answers))
        case (.form, _) where isNo, (.toolApproval, _) where isNo:
            return (["action": decision == .cancel ? "cancel" : "decline", "content": NSNull(), "_meta": NSNull()], ask.kind == .question ? "Not answered" : "Denied")
        case (_, .answers), (.questions, _), (.form, _): throw Refusal(reason: ask.kind == .question ? "This question needs an answer." : "This needs a yes or a no.")
        default: break
        }
        guard isNo || note == nil else { throw Refusal(reason: "A note can only go with a no.") }
        guard decision != .acceptForSession || ask.sessionRule != nil else { throw Refusal(reason: "Codex didn't offer to allow this for the session.") }
        let isForSession = decision == .acceptForSession
        let summary = isNo ? "Denied" : isForSession ? "Allowed for this session" : "Allowed"
        switch content {
        case .permissions(let wanted): return (["permissions": isNo ? JSON() : wanted, "scope": isForSession ? "session" : "turn"], summary)
        case .toolApproval: return (["action": "accept", "content": JSON(), "_meta": isForSession ? ["persist": "session"] as Any : NSNull()], summary)
        default: return (["decision": decision.approval ?? "decline"], summary)
        }
    }

    private func summary(of answers: [String: [String]]) -> String {
        let leavesSomeEmpty = answers.count < ask.questions.count
        return ask.questions.compactMap { question in
            answers[question.id].map { (leavesSomeEmpty ? "\(question.text): " : "") + $0.joined(separator: ", ") }
        }.joined(separator: leavesSomeEmpty ? "\n" : ", ")
    }

    private static func value(_ answer: String, for field: JSON) throws -> Any {
        switch field["type"] as? String {
        case "boolean": return answer == "Yes"
        case "integer":
            guard let number = Int(answer.trimmingCharacters(in: .whitespaces)) else { throw Refusal(reason: "This needs a whole number.") }
            return number
        case "number":
            guard let number = Double(answer.trimmingCharacters(in: .whitespaces)), number.isFinite else { throw Refusal(reason: "This needs a number.") }
            return number
        default: return (field["oneOf"] as? [JSON])?.first { $0["title"] as? String == answer }?["const"] ?? answer
        }
    }

    /// What the tool takes when the user leaves the field empty.
    private static func standardAnswer(_ field: JSON) -> String? {
        switch field["type"] as? String {
        case "boolean": return (field["default"] as? Bool).map { $0 ? "Yes" : "No" }
        case "integer", "number": return (field["default"] as? NSNumber)?.stringValue
        default:
            guard let value = field["default"] as? String, !value.isEmpty else { return nil }
            return (field["oneOf"] as? [JSON])?.first { $0["const"] as? String == value }?["title"] as? String ?? value
        }
    }

    /// Nil when one of the fields needs more than a choice or a text.
    private static func questions(_ fields: [String: JSON], needed: [String], message: String?) -> [AgentChatQuestion]? {
        let questions = fields.sorted { $0.key < $1.key }.compactMap { name, field -> AgentChatQuestion? in
            let text = message ?? [field["title"] as? String ?? name, field["description"] as? String].compactMap { $0 }.joined(separator: ": ")
            var options: [String] = []
            switch field["type"] as? String {
            case "boolean": options = ["Yes", "No"]
            case "string": options = field["enum"] as? [String] ?? (field["oneOf"] as? [JSON])?.compactMap { $0["title"] as? String } ?? []
            case "integer", "number": break
            default: return nil
            }
            let isOptional = !needed.contains(name), standard = isOptional ? Self.standardAnswer(field) : nil
            return .init(id: name, text: text + (standard.map { " (default: \($0))" } ?? ""), options: options.map { .init(label: $0) }, allowsText: options.isEmpty, isOptional: isOptional)
        }
        return questions.count == fields.count ? questions : nil
    }

    // MARK: Words

    private static func offers(_ decision: String, in offered: [Any]) -> Bool { offered.contains { $0 as? String == decision } }

    private static func joined(_ lines: [String?]) -> String? {
        let lines = lines.compactMap { $0 }.filter { !$0.isEmpty }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private static func text(of value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// Codex calls this computer "local", or names no environment.
    private static func environment(_ params: JSON) -> String? {
        guard let name = params["environmentId"] as? String, name != "local" else { return nil }
        return "In the environment \(name)."
    }

    /// Nobody can judge a request from a part of it, so `isWhole` tells whether each part has a line.
    private static func describe(_ permissions: Any?) -> (lines: [String], isWhole: Bool) {
        var lines: [String] = [], isWhole = true
        func read<T>(_ value: Any?, as type: T.Type) -> T? {
            guard let value, !(value is NSNull) else { return nil }
            if let value = value as? T { return value }
            isWhole = false
            return nil
        }
        func parts(_ value: Any?, _ known: Set<String>) -> JSON {
            let parts = (read(value, as: JSON.self) ?? [:]).filter { !($0.value is NSNull) }
            if !known.isSuperset(of: parts.keys) { isWhole = false }
            return parts
        }
        func add(_ access: String?, _ place: String?) {
            let verb = switch access {
            case "read": "Read"
            case "write": "Change"
            case "deny": "No access to"
            default: nil as String?
            }
            guard let verb, let place else { return isWhole = false }
            let line = "\(verb) \(place)."
            if !lines.contains(line) { lines.append(line) }
        }
        let all = parts(permissions, ["network", "fileSystem"])
        if read(parts(all["network"], ["enabled"])["enabled"], as: Bool.self) == true { lines.append("Access to the internet.") }
        let files = parts(all["fileSystem"], ["read", "write", "entries", "globScanMaxDepth"])
        for access in ["read", "write"] { for path in read(files[access], as: [String].self) ?? [] { add(access, path) } }
        for entry in read(files["entries"], as: [JSON].self) ?? [] {
            let entry = parts(entry, ["access", "path"])
            add(entry["access"] as? String, place(entry["path"] as? JSON ?? [:]))
        }
        if let depth = read(files["globScanMaxDepth"], as: Int.self) {
            lines.append("Patterns are searched at most \(depth) folder\(depth == 1 ? "" : "s") deep.")
        }
        return (lines, isWhole)
    }

    /// Nil when Chat has no words for a part of it.
    private static func place(_ path: JSON) -> String? {
        guard path.count == 2 else { return nil }
        return switch path["type"] as? String {
        case "path": path["path"] as? String
        case "glob_pattern": path["pattern"] as? String
        case "special": special((path["value"] as? JSON ?? [:]).filter { !($0.value is NSNull) })
        default: nil
        }
    }

    private static func special(_ value: JSON) -> String? {
        switch (value["kind"] as? String, value.count) {
        case ("root", 1): "every file on the computer"
        case ("project_roots", 1): "this project"
        case ("project_roots", 2): (value["subpath"] as? String).map { "this project/\($0)" }
        case ("tmpdir", 1), ("slash_tmp", 1): "the folder for temporary files"
        default: nil
        }
    }

    /// Codex runs each command in a shell.
    static func withoutShell(_ command: String) -> String {
        if let match = command.wholeMatch(of: #/(?:/\S*/)?(?:ba|z)?sh -l?c '([^']*)'/#) { return String(match.1) }
        guard let match = command.wholeMatch(of: #/(?:/\S*/)?(?:ba|z)?sh -l?c "((?:[^"\\$`]|\\["\\$`])*)"/#) else { return command }
        return String(match.1.replacing(#/\\(.)/#) { $0.1 })
    }
}
