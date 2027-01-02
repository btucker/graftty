import Foundation
import GrafttyProtocol
import Observation

/// One answer, ready to send.
struct AskSubmission: Equatable {
    let decision: AgentChatDecision
    var mode: String?
    var note: String?
}

/// The user's answer to one ask, from the first pick until the agent has it.
@MainActor @Observable
public final class AskAnswer {
    struct Problem: Equatable {
        let title: String
        let text: String
    }

    let askID: String
    private(set) var phase = AskPhase.choosing
    private(set) var picks: [String: [String]]
    var note = ""
    /// Answers to questions that have no choices, by question ID.
    var texts: [String: String] = [:]
    private(set) var problem: Problem?
    /// What another device had already answered.
    private(set) var answeredElsewhere: String?
    private(set) var isRestarting = false
    /// The question has not been on this device's screen yet.
    @ObservationIgnored var isNew = true
    @ObservationIgnored var hasOpenedPlan = false
    /// The button pressed last on an approval.
    private(set) var lastDecision: AgentChatDecision?

    @ObservationIgnored fileprivate private(set) var restartMessage: String?
    /// The agent stopped asking, so the same question later is a new one.
    @ObservationIgnored var hasClosed = false
    @ObservationIgnored private var attempts = 0
    @ObservationIgnored private var uncertain: (submission: AskSubmission, answerID: String)?

    init(askID: String, content: AskContent) {
        self.askID = askID
        picks = content.preselection
        phase.handle(.pick(pickedName(content)))
    }

    var canEdit: Bool {
        switch phase.open {
        case .choosing, .picked, .failed: true
        case .sending, .sent, .folded: false
        }
    }

    private var hasFailedTwice: Bool {
        if case .failed(let attempts, _) = phase.open { attempts > 1 } else { false }
    }

    private var trimmedNote: String? { note.trimmed }

    // MARK: Picking

    func isPicked(_ choice: AskContent.Choice, in question: AskContent.Question) -> Bool {
        picks[question.id]?.contains(choice.label) == true
    }

    func picked(in question: AskContent.Question) -> [AskContent.Choice] {
        question.choices.filter { isPicked($0, in: question) }
    }

    func toggle(_ choice: AskContent.Choice, in question: AskContent.Question, of content: AskContent) {
        guard canEdit else { return }
        var labels = picks[question.id] ?? []
        if let index = labels.firstIndex(of: choice.label) {
            labels.remove(at: index)
        } else {
            labels = question.multiSelect ? labels + [choice.label] : [choice.label]
        }
        picks[question.id] = labels.isEmpty ? nil : labels
        phase.handle(.pick(pickedName(content)))
    }

    func fold(_ folds: Bool) { phase.handle(folds ? .fold : .unfold) }

    func reopen(_ content: AskContent) {
        guard case .sent = phase, hasClosed || restartMessage != nil else { return }
        phase.handle(.reopen(pickedName(content)))
        hasClosed = false
        restartMessage = nil
        attempts = 0
        uncertain = nil
        problem = nil
        answeredElsewhere = nil
    }

    private func pickedName(_ content: AskContent) -> String? {
        let names = content.questions.flatMap { picked(in: $0).map(\.name) }
        return names.isEmpty ? nil : names.joined(separator: ", ")
    }

    // MARK: What is sent

    func notePrompt(_ content: AskContent) -> String? {
        content.questions.lazy.flatMap { self.picked(in: $0) }.compactMap(\.notePrompt).first
    }

    /// Nil while something is missing.
    func submission(_ content: AskContent) -> AskSubmission? {
        guard content.answer == .choices else { return nil }
        if content.isPlan { return planSubmission(content) }
        let answers = answers(content)
        if answers.isEmpty { return trimmedNote.map { .init(decision: .answers([:]), note: $0) } }
        guard content.questions.allSatisfy({ $0.isOptional || answers[$0.id] != nil }) else { return nil }
        return .init(decision: .answers(answers), note: trimmedNote)
    }

    func leavesOptionalQuestions(_ content: AskContent) -> Bool {
        let answers = answers(content)
        return content.questions.contains { $0.isOptional && answers[$0.id] == nil }
    }

    func submission(approving decision: AgentChatDecision) -> AskSubmission { .init(decision: decision, note: trimmedNote) }

    private func planSubmission(_ content: AskContent) -> AskSubmission? {
        guard let choice = content.questions.first.flatMap({ picked(in: $0).first }), choice.notePrompt == nil else {
            return trimmedNote.map { .init(decision: .decline, note: $0) }
        }
        return .init(decision: .accept, mode: choice.mode, note: trimmedNote)
    }

    /// In the order of the choices, whatever the order of the picks.
    private func answers(_ content: AskContent) -> [String: [String]] {
        var answers: [String: [String]] = [:]
        for question in content.questions {
            let values = question.choices.isEmpty ? [texts[question.id]?.trimmed].compactMap(\.self) : picked(in: question).map(\.label)
            if !values.isEmpty { answers[question.id] = values }
        }
        return answers
    }

    /// The answer in words, for an agent that has to start again and has lost its question.
    func message(_ content: AskContent) -> String {
        let answers = content.questions.compactMap { question -> String? in
            let values = question.choices.isEmpty ? [texts[question.id]?.trimmed].compactMap(\.self) : picked(in: question).map(\.name)
            guard !values.isEmpty else { return nil }
            return (content.questions.count > 1 ? question.text + " " : "") + values.joined(separator: ", ")
        }
        return [answers.isEmpty ? nil : answers.joined(separator: "\n"), trimmedNote].compactMap(\.self).joined(separator: "\n\n")
    }

    // MARK: The button

    func sendTitle(_ content: AskContent) -> String {
        let withNote = trimmedNote != nil && notePrompt(content) == nil ? " with note" : ""
        let answers = answers(content)
        let what: String? = if let name = pickedName(content), content.questions.count == 1 {
            "“\(name)”" + withNote
        } else if !answers.isEmpty {
            (content.questions.count > 1 ? "answers" : "answer") + withNote
        } else {
            trimmedNote == nil ? nil : "note"
        }
        let again = if case .failed = phase.open { " again" } else { "" }
        return what.map { "Send \($0)\(again)" } ?? "Send"
    }

    /// A restart ends the question, so its answer can only follow as a message.
    /// An approval must never become plain text.
    func offersRestart(_ content: AskContent) -> Bool { hasFailedTwice && content.answer == .choices && !content.isPlan }

    func offersTerminal(_ content: AskContent) -> Bool {
        content.answer == .terminal || hasFailedTwice && (content.answer == .buttons || content.isPlan)
    }

    // MARK: Sending

    func send(_ submission: AskSubmission, to model: ConversationModel, next: String? = nil) async {
        let answerID = uncertain.flatMap { $0.submission == submission ? $0.answerID : nil } ?? UUID().uuidString
        lastDecision = submission.decision
        await deliver(next: next) {
            let outcome = await model.perform(.answer(askID: self.askID, answerID: answerID, decision: submission.decision,
                                                      mode: submission.mode, note: submission.note))
            if case .refused = outcome {
                if self.uncertain?.submission == submission { self.uncertain = nil }
            } else {
                self.uncertain = (submission, answerID)
            }
            return outcome
        }
    }

    func restartAndSend(_ content: AskContent, next: String? = nil, using restart: (String) async -> ConversationOutcome) async {
        let message = message(content)
        guard offersRestart(content), !message.isEmpty else { return }
        restartMessage = message
        isRestarting = true
        defer { isRestarting = false }
        await deliver(next: next) { await restart(message) }
    }

    private func deliver(next: String?, using perform: () async -> ConversationOutcome) async {
        guard canEdit else { return }
        phase.handle(.send)
        problem = nil
        attempts += 1
        switch await perform() {
        case .accepted:
            phase.handle(.accepted(next: next))
        case .alreadyAnswered(let summary):
            answeredElsewhere = summary
            problem = Problem(title: "Already answered.", text: summary)
            phase.handle(.accepted(next: next))
        case .refused(let reason):
            failed(reason: reason, retrySafe: true)
        case .uncertain, .unknown:
            failed(reason: nil, retrySafe: false)
        }
    }

    private func failed(reason: String?, retrySafe: Bool) {
        phase.handle(.failed(attempts: attempts, retrySafe: retrySafe))
        problem = if retrySafe {
            Problem(title: attempts > 1 ? "Still not sent." : "Not sent.",
                    text: [reason?.trimmed, "It’s safe to send again."].compactMap(\.self).joined(separator: " "))
        } else {
            Problem(title: "It may not have been sent.", text: "Check the conversation before you send it again.")
        }
    }
}

/// The user's answers in one conversation, by ask ID.
@MainActor @Observable
public final class AskAnswers {
    struct Offer: Equatable {
        let askID: String
        fileprivate let messageID: String?
        fileprivate let restartMessage: String?
    }

    @ObservationIgnored private var answers: [String: AskAnswer] = [:]
    private var lastOffer: Offer?
    @ObservationIgnored var panelOpenedByApp: ConversationPanelItem?

    /// The next agent can be offered until the user writes in this conversation.
    func offer(in model: ConversationModel) -> Offer? {
        guard let lastOffer else { return nil }
        let last = model.view.lastUserMessage
        return last?.id == lastOffer.messageID || lastOffer.restartMessage.map { $0 == last?.text } == true ? lastOffer : nil
    }

    func dismissOffer() { lastOffer = nil }

    func offerNext(after answer: AskAnswer, in model: ConversationModel) {
        guard case .sent = answer.phase else { return }
        lastOffer = Offer(askID: answer.askID, messageID: model.view.lastUserMessage?.id, restartMessage: answer.restartMessage)
    }

    func answer(to askID: String, _ content: AskContent) -> AskAnswer {
        if let answer = answers[askID] { return answer }
        let answer = AskAnswer(askID: askID, content: content)
        answers[askID] = answer
        return answer
    }
}

private extension ConversationView {
    var lastUserMessage: (id: String, text: String)? {
        for request in requests.reversed() {
            for row in request.rows.reversed() {
                if case .message(let record) = row.content, record.actor == .user, case .message(let message) = record.body {
                    return (record.id, message.text)
                }
            }
        }
        return nil
    }
}

private extension String {
    /// Nil when nothing but space is left.
    var trimmed: String? {
        let text = trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}
