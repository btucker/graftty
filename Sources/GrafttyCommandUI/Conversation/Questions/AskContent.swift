import Foundation
import GrafttyProtocol

/// What one ask shows, and what each choice sends.
struct AskContent: Equatable {
    enum Answer: Equatable {
        case choices, buttons
        /// Chat can't send this answer.
        case terminal
    }

    struct Question: Equatable {
        let id: String
        let text: String
        let header: String?
        let choices: [Choice]
        let multiSelect: Bool
        let isOptional: Bool
        var hint: String? {
            let hints = [isOptional ? "Optional" : nil, multiSelect ? "Pick any that apply" : nil].compactMap(\.self)
            return hints.isEmpty ? nil : hints.joined(separator: ". ")
        }
    }

    struct Choice: Equatable {
        /// The exact label the agent expects.
        let label: String
        let name: String
        let about: String?
        let facts: [Facts]
        var mode: String?
        /// The choice needs words, and this asks for them.
        var notePrompt: String?
    }

    struct Facts: Equatable {
        let title: String?
        let lines: [String]
    }

    private enum Mode {
        static let standard = "default"
        static let forbidden = "bypassPermissions"
        static let order = [standard, "acceptEdits", "auto"]
    }

    static let changesLabel = "Ask for changes"

    let isPlan: Bool
    let title: String
    let why: String?
    /// The subagent that asks. Nil for the agent itself.
    let asker: String?
    let questions: [Question]
    let command: String?
    let folder: String?
    let diff: String?
    var hasDetail: Bool { why?.isEmpty == false || command != nil || diff != nil || folder != nil }
    let plan: String?
    let hasPicture: Bool
    let sessionRule: String?
    let answer: Answer
    let preselection: [String: [String]]

    init(_ ask: ConversationAsk, actor: ConversationActor, settings: ConversationSettings, agentName: String) {
        isPlan = ask.kind == .plan
        why = ask.why
        command = ask.command
        folder = ask.folder
        diff = ask.diff
        plan = ask.plan
        hasPicture = ask.picture != nil
        sessionRule = ask.sessionRule
        asker = if case .subagent(_, let name) = actor { name ?? "A subagent" } else { nil }
        var preselection: [String: [String]] = [:]
        switch ask.kind {
        case .plan:
            title = "Approve this plan?"
            questions = [.init(id: "plan", text: title, header: nil,
                               choices: Self.planChoices(ask.modes, settings: settings, agentName: agentName), multiSelect: false, isOptional: false)]
            answer = ask.answerableInChat ? .choices : .terminal
        case .approval:
            title = ask.command != nil ? "Run this command?" : ask.diff != nil ? "Make this change?" : "Allow this?"
            questions = []
            answer = ask.answerableInChat ? .buttons : .terminal
        case .question, .unknown:
            title = ask.questions.first?.text ?? "\(agentName) needs an answer"
            questions = ask.questions.map { question in
                let choices = question.options.map { option in
                    let effect = ask.effects[option.label]
                    let name = Self.suggestedName(option.label)
                    if name != nil, let effect, effect.isHarmless, preselection[question.id] == nil {
                        preselection[question.id] = [option.label]
                    }
                    let about = [name == nil ? nil : "Suggested.", option.description].compactMap(\.self).joined(separator: " ")
                    return Choice(label: option.label, name: name ?? option.label, about: about.isEmpty ? nil : about,
                                  facts: effect?.facts(agentName: agentName) ?? [])
                }
                return Question(id: question.id, text: question.text, header: question.header, choices: choices, multiSelect: question.multiSelect,
                                isOptional: question.isOptional)
            }
            answer = ask.answerableInChat && !questions.isEmpty ? .choices : .terminal
        }
        self.preselection = preselection
    }

    private static func suggestedName(_ label: String) -> String? {
        let ending = " (Recommended)"
        guard label.hasSuffix(ending), label.count > ending.count else { return nil }
        return String(label.dropLast(ending.count))
    }

    private static func planChoices(_ offered: [String], settings: ConversationSettings, agentName: String) -> [Choice] {
        let allowed = offered.filter { $0 != Mode.forbidden }
        let modes = Mode.order.filter(allowed.contains) + allowed.filter { !Mode.order.contains($0) }
        func approve(_ name: String, _ about: String?, mode: String?) -> Choice {
            Choice(label: name, name: name, about: about, facts: [], mode: mode)
        }
        var choices = modes.map { mode in
            switch mode {
            case Mode.standard: approve("Approve", "\(agentName) asks before each edit.", mode: mode)
            case "acceptEdits": approve("Approve and accept edits", "\(agentName) edits files here without asking.", mode: mode)
            case "auto": approve("Approve in auto mode", "\(agentName)’s reviewer approves safe steps.", mode: mode)
            default: approve("Approve in \(settings.modes.first { $0.id == mode }?.label ?? mode) mode", nil, mode: mode)
            }
        }
        if choices.isEmpty { choices = [approve("Approve", nil, mode: offered.isEmpty ? nil : Mode.standard)] }
        return choices + [Choice(label: changesLabel, name: changesLabel, about: "\(agentName) rewrites the plan. Nothing is built.",
                                 facts: [], notePrompt: "What should change?")]
    }
}

private extension ConversationEffect {
    var isHarmless: Bool { isReversible == true && removes.isEmpty && limits.isEmpty }

    func facts(agentName: String) -> [AskContent.Facts] {
        var facts = [("Deletes", removes), ("Keeps", keeps), ("Not checked", unchecked), ("Limits", limits)]
            .filter { !$0.1.isEmpty }.map { AskContent.Facts(title: $0.0, lines: $0.1) }
        var rest: [String] = []
        if !removes.isEmpty, keeps.isEmpty { rest.append("\(agentName) didn’t say what stays.") }
        if !removes.isEmpty, unchecked.isEmpty { rest.append("\(agentName) didn’t say what it hasn’t checked.") }
        if isReversible == false { rest.append("This can’t be undone.") }
        if !rest.isEmpty { facts.append(.init(title: nil, lines: rest)) }
        return facts
    }
}
