import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyCommandUI

@MainActor @Suite(.timeLimit(.minutes(1)))
struct AskAnswerTests {
    /// Answers each command with the next outcome, and keeps the commands.
    private final class Agent: @unchecked Sendable {
        private let lock = NSLock()
        private var outcomes: [ConversationOutcome]
        private var _commands: [ConversationCommand] = []
        var commands: [ConversationCommand] { lock.withLock { _commands } }
        init(_ outcomes: ConversationOutcome...) { self.outcomes = outcomes }

        @MainActor var model: ConversationModel {
            .init(client: .init(open: { _ in .unavailable("") }, perform: { command in
                self.lock.withLock {
                    self._commands.append(command)
                    return self.outcomes.isEmpty ? .accepted : self.outcomes.removeFirst()
                }
            }))
        }
        var answerIDs: [String] {
            commands.compactMap { if case .answer(_, let id, _, _, _) = $0 { id } else { nil } }
        }
    }

    private static func content(_ ask: ConversationAsk) -> AskContent { .init(ask, actor: .agent, settings: .init(), agentName: "Claude") }
    private static let merge = content(.init(kind: .question, questions: [
        .init(id: "merge", text: "Merge?", options: [.init(label: "Merge (Recommended)"), .init(label: "Not yet")])]))
    private static let plan = content(.init(kind: .plan, plan: "# Plan", modes: ["default", "acceptEdits"]))
    private static let approval = content(.init(kind: .approval, command: "make", sessionRule: "Bash(make:*)"))
    private static let two = content(.init(kind: .question, questions: [
        .init(id: "a", text: "Color?", options: [.init(label: "Red"), .init(label: "Blue")], multiSelect: true),
        .init(id: "b", text: "Name?")]))

    private func answer(_ content: AskContent) -> AskAnswer { AskAnswer(askID: "ask", content: content) }

    private func pick(_ name: String, _ answer: AskAnswer, _ content: AskContent) throws {
        for question in content.questions {
            if let choice = question.choices.first(where: { $0.name == name }) { return answer.toggle(choice, in: question, of: content) }
        }
        Issue.record("No choice named \(name)")
    }

    @Test("""
    @spec CHAT-6.1: When the user picks a choice, the application shall name it on the button that sends it, and shall not send it yet.
    """)
    func pickingNamesTheButton() throws {
        let answer = answer(Self.merge)
        #expect(answer.sendTitle(Self.merge) == "Send")
        #expect(answer.submission(Self.merge) == nil)
        try pick("Merge", answer, Self.merge)
        #expect(answer.phase == .picked("Merge"))
        #expect(answer.sendTitle(Self.merge) == "Send “Merge”")
        answer.note = "After lunch"
        #expect(answer.sendTitle(Self.merge) == "Send “Merge” with note")
        #expect(answer.submission(Self.merge) == .init(decision: .answers(["merge": ["Merge (Recommended)"]]), note: "After lunch"))
    }

    @Test("@spec CHAT-6.2: When the user picks the picked choice again, the application shall clear the pick.")
    func pickingAgainClears() throws {
        let answer = answer(Self.merge)
        try pick("Merge", answer, Self.merge)
        try pick("Not yet", answer, Self.merge)
        #expect(answer.picks == ["merge": ["Not yet"]])
        try pick("Not yet", answer, Self.merge)
        #expect(answer.phase == .choosing)
        #expect(answer.submission(Self.merge) == nil)
    }

    @Test("@spec CHAT-6.4: The application shall let the user send a note as the answer without picking a choice.")
    func aNoteAloneIsAnAnswer() {
        let answer = answer(Self.merge)
        answer.note = " \n"
        #expect(answer.submission(Self.merge) == nil)
        answer.note = "Ask me tomorrow "
        #expect(answer.sendTitle(Self.merge) == "Send note")
        #expect(answer.submission(Self.merge) == .init(decision: .answers([:]), note: "Ask me tomorrow"))
    }

    @Test func everyQuestionNeedsAnAnswer() throws {
        let answer = answer(Self.two)
        try pick("Red", answer, Self.two)
        try pick("Blue", answer, Self.two)
        answer.note = "Soon"
        #expect(answer.submission(Self.two) == nil)
        answer.texts["b"] = "Sky"
        #expect(answer.sendTitle(Self.two) == "Send answers with note")
        #expect(answer.submission(Self.two) == .init(decision: .answers(["a": ["Red", "Blue"], "b": ["Sky"]]), note: "Soon"))
    }

    @Test("""
    @spec CHAT-6.35: While a question does not need an answer, the application shall say that it is optional, and shall let the user send the other answers without it.
    """)
    func anOptionalQuestionCanStayEmpty() throws {
        let content = Self.content(.init(kind: .question, questions: [
            .init(id: "a", text: "Color?", options: [.init(label: "Red")], multiSelect: true, isOptional: true),
            .init(id: "b", text: "Name?"), .init(id: "c", text: "Team?", isOptional: true)]))
        #expect(content.questions.map(\.hint) == ["Optional. Pick any that apply", nil, "Optional"])
        let answer = answer(content)
        answer.texts["c"] = "Blue"
        #expect(answer.submission(content) == nil)
        answer.texts = ["b": "Sky", "c": " "]
        #expect(answer.submission(content) == .init(decision: .answers(["b": ["Sky"]])))
        try pick("Red", answer, content)
        #expect(answer.submission(content) == .init(decision: .answers(["a": ["Red"], "b": ["Sky"]])))
    }

    /// An empty answer has no words that could follow a restart as a message.
    @Test func anEmptyAnswerIsSentAgainWithoutARestart() async throws {
        let agent = Agent(.refused("No"), .refused("No")), model = agent.model
        let content = Self.content(.init(kind: .question, questions: [.init(id: "a", text: "Team?", isOptional: true)]))
        let answer = answer(content), submission = try #require(answer.submission(content))
        #expect(submission == .init(decision: .answers([:])))
        await answer.send(submission, to: model)
        await answer.send(submission, to: model)
        #expect(!answer.offersRestart(content))
        answer.texts["a"] = "Blue"
        #expect(answer.offersRestart(content))
    }

    @Test func aQuestionWithoutChoicesIsAnsweredWithText() {
        let content = Self.content(.init(kind: .question, questions: [.init(id: "name", text: "Name?")]))
        let answer = answer(content)
        answer.texts["name"] = "Sky"
        #expect(answer.sendTitle(content) == "Send answer")
        #expect(answer.submission(content) == .init(decision: .answers(["name": ["Sky"]])))
    }

    @Test func aPlanIsApprovedInTheModeThatWasPicked() throws {
        let answer = answer(Self.plan)
        try pick("Approve and accept edits", answer, Self.plan)
        #expect(answer.submission(Self.plan) == .init(decision: .accept, mode: "acceptEdits"))
        try pick("Approve", answer, Self.plan)
        #expect(answer.submission(Self.plan) == .init(decision: .accept, mode: "default"))
    }

    @Test func changesToAPlanNeedWords() throws {
        let answer = answer(Self.plan)
        try pick("Ask for changes", answer, Self.plan)
        #expect(answer.submission(Self.plan) == nil)
        #expect(answer.sendTitle(Self.plan) == "Send “Ask for changes”")
        answer.note = "Measure first"
        #expect(answer.submission(Self.plan) == .init(decision: .decline, note: "Measure first"))
        try pick("Ask for changes", answer, Self.plan)
        #expect(answer.submission(Self.plan) == .init(decision: .decline, note: "Measure first"))
    }

    @Test func anApprovalIsSentByItsOwnButton() {
        let answer = answer(Self.approval)
        answer.note = "Once"
        #expect(answer.submission(Self.approval) == nil)
        #expect(answer.submission(approving: .acceptForSession) == .init(decision: .acceptForSession, note: "Once"))
    }

    @Test("""
    @spec CHAT-6.7: If an answer cannot be sent, then the application shall keep the choice and the note, and shall say whether sending again is safe.
    """)
    func aFailureKeepsTheAnswer() async throws {
        let agent = Agent(.refused("Claude is restarting."), .uncertain), model = agent.model
        let answer = answer(Self.merge)
        try pick("Merge", answer, Self.merge)
        answer.note = "Soon"
        let submission = try #require(answer.submission(Self.merge))
        await answer.send(submission, to: model)
        #expect(answer.phase == .failed(attempts: 1, retrySafe: true))
        #expect(answer.picks == ["merge": ["Merge (Recommended)"]] && answer.note == "Soon")
        #expect(answer.sendTitle(Self.merge) == "Send “Merge” with note again")
        #expect(answer.problem == .init(title: "Not sent.", text: "Claude is restarting. It’s safe to send again."))
        await answer.send(submission, to: model)
        #expect(answer.phase == .failed(attempts: 2, retrySafe: false))
        #expect(answer.problem == .init(title: "It may not have been sent.", text: "Check the conversation before you send it again."))
    }

    @Test("""
    @spec CHAT-6.12: When the user sends the same answer again after its outcome was unknown, the application shall send it with the same ID, \
    and shall give a changed answer a new one.
    """)
    func anUncertainAnswerKeepsItsID() async throws {
        let agent = Agent(.uncertain, .uncertain, .refused("No"), .accepted), model = agent.model
        let answer = answer(Self.merge)
        try pick("Merge", answer, Self.merge)
        let merge = try #require(answer.submission(Self.merge))
        await answer.send(merge, to: model)
        await answer.send(merge, to: model)
        answer.note = "Soon"
        let noted = try #require(answer.submission(Self.merge))
        await answer.send(noted, to: model)
        await answer.send(noted, to: model)
        let ids = agent.answerIDs
        try #require(ids.count == 4)
        #expect(ids[0] == ids[1])
        #expect(Set(ids).count == 3, "Nothing of a refused answer arrived, so it may start afresh")
    }

    @Test func anotherAnswerThatIsRefusedLeavesTheUncertainOneItsID() async throws {
        let agent = Agent(.uncertain, .refused("No"), .accepted), model = agent.model
        let answer = answer(Self.merge)
        try pick("Merge", answer, Self.merge)
        let merge = try #require(answer.submission(Self.merge))
        await answer.send(merge, to: model)
        try pick("Not yet", answer, Self.merge)
        await answer.send(try #require(answer.submission(Self.merge)), to: model)
        await answer.send(merge, to: model)
        let ids = agent.answerIDs
        try #require(ids.count == 3)
        #expect(ids[0] == ids[2] && ids[0] != ids[1])
    }

    @Test("""
    @spec CHAT-6.8: If sending an answer to a question fails twice and the agent can be restarted, then the application shall offer to restart it and send the answer as a message.
    """)
    func theSecondFailureOffersARestart() async throws {
        let agent = Agent(.refused("No"), .refused("No")), model = agent.model
        let answer = answer(Self.merge)
        try pick("Merge", answer, Self.merge)
        answer.note = "Soon"
        let submission = try #require(answer.submission(Self.merge))
        await answer.send(submission, to: model)
        #expect(!answer.offersRestart(Self.merge))
        await answer.send(submission, to: model)
        #expect(answer.offersRestart(Self.merge))
        var sent: [String] = []
        await answer.restartAndSend(Self.merge) { sent.append($0); return .accepted }
        #expect(sent == ["Merge\n\nSoon"])
        #expect(answer.phase == .sent(next: nil))
        #expect(agent.commands.count == 2)
    }

    @Test func aRestartNamesEachQuestionItAnswers() async throws {
        let answer = answer(Self.two)
        try pick("Red", answer, Self.two)
        answer.texts["b"] = "Sky"
        #expect(answer.message(Self.two) == "Color? Red\nName? Sky")
    }

    @Test func plansAndApprovalsNeverBecomeMessages() async throws {
        for content in [Self.plan, Self.approval] {
            let model = Agent(.refused("No"), .refused("No")).model
            let answer = answer(content)
            await answer.send(.init(decision: .accept), to: model)
            await answer.send(.init(decision: .accept), to: model)
            #expect(answer.phase == .failed(attempts: 2, retrySafe: true))
            #expect(!answer.offersRestart(content))
            #expect(answer.offersTerminal(content))
        }
    }

    @Test func anotherDevicesAnswerCounts() async throws {
        let model = Agent(.alreadyAnswered(summary: "Not yet")).model
        let answer = answer(Self.merge)
        try pick("Merge", answer, Self.merge)
        await answer.send(try #require(answer.submission(Self.merge)), to: model, next: "main")
        #expect(answer.phase == .sent(next: "main"))
        #expect(answer.answeredElsewhere == "Not yet")
    }

    @Test func aSecondPressSendsNothing() async throws {
        let agent = Agent(.accepted), model = agent.model
        let answer = answer(Self.merge)
        try pick("Merge", answer, Self.merge)
        let submission = try #require(answer.submission(Self.merge))
        async let first: Void = answer.send(submission, to: model)
        async let second: Void = answer.send(submission, to: model)
        _ = await (first, second)
        #expect(agent.commands.count == 1)
    }

    @Test func eachConversationAndQuestionHasItsOwnAnswer() {
        let store = WorktreeDecisionStore(), first = Agent().model, second = Agent().model
        let answer = store.asks(in: first).answer(to: "ask", Self.merge)
        answer.note = "Mine"
        #expect(store.asks(in: first).answer(to: "ask", Self.merge) === answer)
        #expect(store.asks(in: first).answer(to: "other", Self.merge).note.isEmpty)
        #expect(store.asks(in: second).answer(to: "ask", Self.merge).note.isEmpty)
    }
}
