import Foundation
import GrafttyProtocol

/// One request of Antigravity that waits for an answer.
struct AntigravityConversationAsk {
    typealias JSON = [String: Any]

    struct Refusal: Error { let reason: String }

    private enum Content {
        case permission
        case questions(entries: [JSON], optionIDs: [[String: String]])
        case terminalOnly
    }

    let ask: ConversationAsk
    private let content: Content

    /// `arguments` are those of the tool that asks. `command` is what the step says that it runs.
    init(_ interaction: JSON, arguments: JSON, command: String?, folder: String?) {
        if let permission = interaction["permission"] as? JSON {
            let resource = permission["resource"] as? JSON ?? [:], action = resource["action"] as? String ?? ""
            let target = resource["target"] as? String ?? "", about = permission["actionDescription"] as? String
            content = .permission
            switch action {
            case _ where action == "command" || arguments["CommandLine"] != nil || command != nil:
                let runs = Self.command(arguments["CommandLine"], command), rule = action == "command" ? target : "\(action): \(target)"
                let facts = [about, Self.isTrue(arguments["BypassSandbox"]) ? "This runs outside the sandbox." : nil,
                             Self.isTrue(arguments["IsDaemon"]) ? "This keeps running in the background." : nil,
                             runs == nil ? (action == "command" ? "command: \(target)" : rule) : nil]
                ask = .init(kind: .approval, why: Self.joined(facts + Self.described(arguments.filter { !Self.isUnderstood($0.key, $0.value) })),
                            command: runs, folder: arguments["Cwd"] as? String ?? folder, sessionRule: target.isEmpty ? nil : rule,
                            answerableInChat: runs != nil && !target.isEmpty && !action.isEmpty)
            case "write_file":
                let diff = Self.diff(arguments, target: target, folder: folder)
                let replaces = arguments["Content"] != nil && Self.isTrue(arguments["Overwrite"])
                ask = .init(kind: .approval, why: Self.joined([about, replaces ? "This replaces the whole file." : nil]), folder: folder, diff: diff,
                            sessionRule: target.isEmpty ? nil : "Changes to \(Self.relative(target, to: folder))", answerableInChat: diff != nil)
            default:
                let rule = "\(action): \(target)", isClear = !action.isEmpty && !target.isEmpty
                ask = .init(kind: .approval, why: Self.joined([about, isClear ? rule : nil] + Self.described(arguments)), folder: folder,
                            sessionRule: isClear ? rule : nil, answerableInChat: isClear)
            }
        } else if let entries = (interaction["askQuestion"] as? JSON)?["questions"] as? [JSON], let read = Self.questions(entries) {
            content = .questions(entries: entries, optionIDs: read.optionIDs)
            ask = .init(kind: .question, questions: read.questions)
        } else {
            content = .terminalOnly
            ask = .init(kind: interaction["askQuestion"] == nil ? .approval : .question, answerableInChat: false)
        }
    }

    private init(ask: ConversationAsk, content: Content) { (self.ask, self.content) = (ask, content) }

    var onlyInTerminal: Self {
        var ask = ask
        ask.answerableInChat = false
        return .init(ask: ask, content: .terminalOnly)
    }

    // MARK: Answers

    /// What Antigravity gets, without the step that it is for.
    func answer(_ decision: AgentChatDecision, note: String?) throws -> JSON {
        switch (content, decision) {
        case (.terminalOnly, _): throw Refusal(reason: "This can only be answered in the agent's terminal.")
        case (.permission, .answers): throw Refusal(reason: "This needs a yes or a no.")
        case (.permission, .accept), (.permission, .acceptForSession):
            guard note == nil else { throw Refusal(reason: "A note can only go with a no.") }
            return ["permission": ["allow": true, "scope": "PERMISSION_SCOPE_" + (decision == .accept ? "ONCE" : "CONVERSATION")] as JSON]
        case (.permission, .decline), (.permission, .cancel):
            var answer: JSON = ["allow": false, "scope": "PERMISSION_SCOPE_ONCE"]
            answer["userDenyInstruction"] = note
            return ["permission": answer]
        case (.questions(let entries, let optionIDs), .answers(let answers)):
            return ["askQuestion": ["responses": try responses(answers, note: note, entries: entries, optionIDs: optionIDs)]]
        case (.questions(let entries, _), .decline), (.questions(let entries, _), .cancel):
            return ["askQuestion": ["responses": entries.map { $0.merging(["skipped": true]) { $1 } }]]
        case (.questions, _): throw Refusal(reason: "This question needs an answer.")
        }
    }

    private func responses(_ answers: [String: [String]], note: String?, entries: [JSON], optionIDs: [[String: String]]) throws -> [JSON] {
        let isOnlyNote = answers.isEmpty && note != nil
        guard isOnlyNote || AgentChatQuestion.accepts(answers, for: ask.questions) else { throw Refusal(reason: "Each question needs an answer.") }
        return entries.enumerated().map { index, entry in
            let values = answers[ask.questions[index].id] ?? [], ids = optionIDs[index]
            let words = [values.first { ids[$0] == nil }, index == 0 ? note : nil].compactMap { $0 }.joined(separator: "\n")
            var response = entry
            response["selectedOptionIds"] = values.compactMap { ids[$0] }
            response["writeInResponse"] = words.isEmpty ? nil : words
            response["skipped"] = values.isEmpty && words.isEmpty ? true : nil
            return response
        }
    }

    private static let fieldsOfEachResponse: Set<String> = ["trajectoryId", "stepIndex", "timedOut", "remoteControlDetails"]

    static func state(of response: JSON) -> ConversationAsk.State {
        if let permission = response["permission"] as? JSON {
            guard permission["allow"] as? Bool == true else { return .answered(summary: "Denied") }
            return switch permission["scope"] as? String {
            case "PERMISSION_SCOPE_ONCE", "PERMISSION_SCOPE_UNSPECIFIED", nil: .answered(summary: "Allowed")
            case "PERMISSION_SCOPE_CONVERSATION": .answered(summary: "Allowed for this session")
            default: .answered(summary: "Always allowed")
            }
        }
        guard let question = response["askQuestion"] as? JSON else {
            return .answered(summary: Set(response.keys).isSubset(of: fieldsOfEachResponse) ? "Not answered" : "Answered")
        }
        let entries = question["responses"] as? [JSON] ?? []
        let words = entries.flatMap { entry -> [String] in
            let picked = entry["selectedOptionIds"] as? [String] ?? []
            return (entry["options"] as? [JSON] ?? []).filter { picked.contains($0["id"] as? String ?? "") }.compactMap { $0["text"] as? String }
                + [entry["writeInResponse"] as? String].compactMap { $0 }
        }
        return .answered(summary: words.isEmpty ? "Not answered" : words.joined(separator: ", "))
    }

    // MARK: Reading

    private static func questions(_ entries: [JSON]) -> (questions: [AgentChatQuestion], optionIDs: [[String: String]])? {
        var questions: [AgentChatQuestion] = [], optionIDs: [[String: String]] = []
        for (index, entry) in entries.enumerated() {
            guard let text = entry["question"] as? String, !text.isEmpty else { return nil }
            var ids: [String: String] = [:], options: [AgentChatQuestion.Option] = []
            for option in entry["options"] as? [JSON] ?? [] {
                guard let id = option["id"] as? String, let label = option["text"] as? String, !label.isEmpty, ids[label] == nil else { return nil }
                ids[label] = id
                options.append(.init(label: label))
            }
            questions.append(.init(id: String(index), text: text, options: options, multiSelect: entry["isMultiSelect"] as? Bool == true))
            optionIDs.append(ids)
        }
        return questions.isEmpty ? nil : (questions, optionIDs)
    }

    /// The request shows these in words, or they make no difference to the user.
    private static func isUnderstood(_ name: String, _ value: Any) -> Bool {
        switch name {
        case "CommandLine", "WaitMsBeforeAsync", "NotificationTimeoutSeconds": true
        case "Cwd": value is String
        case "BypassSandbox", "IsDaemon": isTrue(value) || value as? Bool == false || (value as? String)?.lowercased() == "false"
        default: false
        }
    }

    /// Nil when it is not certain what runs.
    private static func command(_ argument: Any?, _ ofStep: String?) -> String? {
        guard argument == nil || argument is String else { return nil }
        let lines = Set([argument as? String, ofStep].compactMap { $0 })
        guard lines.count == 1, let line = lines.first, line.contains(where: { !$0.isWhitespace }) else { return nil }
        return line
    }

    /// What the agent says about its own call.
    private static let descriptions: Set<String> = ["toolSummary", "toolAction"]
    private static let understoodArguments = descriptions.union(["Path", "Target", "Replacement", "Content", "Overwrite"])

    private static func described(_ arguments: JSON) -> [String] {
        arguments.filter { !descriptions.contains($0.key) }.sorted { $0.key < $1.key }.map { name, value in
            let json = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes])
            return "\(name): \(value as? String ?? json.map { String(decoding: $0, as: UTF8.self) } ?? "?")"
        }
    }

    /// Nil when it would not show the whole change.
    private static func diff(_ arguments: JSON, target: String, folder: String?) -> String? {
        guard Set(arguments.keys).isSubset(of: understoodArguments), arguments["Path"] as? String == target, !target.isEmpty else { return nil }
        let isNew = arguments["Content"] is String, name = relative(target, to: folder), path = name.hasPrefix("/") ? name : "/" + name
        let old = isNew ? "" : arguments["Target"] as? String, new = (arguments["Content"] ?? arguments["Replacement"]) as? String
        guard let old, let new, isNew || arguments["Content"] == nil else { return nil }
        return AgentChatDiff.synthesize(old: old, new: new, limit: .max).map { "--- \(isNew ? "/dev/null" : "a" + path)\n+++ b\(path)\n\($0)" }
    }

    private static func isTrue(_ value: Any?) -> Bool { value as? Bool == true || (value as? String)?.lowercased() == "true" }

    private static func joined(_ lines: [String?]) -> String? {
        let lines = lines.compactMap { $0 }.filter { !$0.isEmpty }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    static func relative(_ path: String, to folder: String?) -> String {
        guard let folder, path.hasPrefix(folder + "/") else { return path }
        return String(path.dropFirst(folder.count + 1))
    }
}
