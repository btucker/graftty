import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

@Suite(.timeLimit(.minutes(1)))
struct ConversationAnswerTests {
    private func session(_ connection: ScriptedConnection) async throws -> ConversationSession {
        let session = ConversationSession(binding: Sample.binding, connection: connection)
        try await session.start()
        return session
    }

    private static let asking = [Sample.you("u1"), Sample.start("t1"), Sample.question("q1", turn: "t1")]

    private func answer(_ id: String, _ option: String = "Merge", ask: String = "q1") -> ConversationCommand {
        .answer(askID: ask, answerID: id, decision: .answers(["q": [option]]), mode: nil, note: nil)
    }

    @Test("@spec CHAT-3.10: When two devices answer one request, the application shall send the first answer to the agent and show the other device which answer was used.")
    func theFirstAnswerCounts() async throws {
        let gate = Gate()
        let connection = ScriptedConnection(history: Self.asking) { _ in
            await gate.wait()
            return .accepted
        }
        let session = try await session(connection)
        async let first = session.perform(answer("mac", "Merge"))
        while !Task.isCancelled, await connection.performed.isEmpty { await Task.yield() }
        async let second = session.perform(answer("phone", "Not yet"))
        for _ in 0..<50 { await Task.yield() }
        await gate.open()
        #expect(await first == .accepted)
        #expect(await second == .alreadyAnswered(summary: "Merge"))
        #expect(await session.perform(answer("mac", "Merge")) == .accepted)
        #expect(await connection.performed == [answer("mac", "Merge")])
    }

    @Test func anAnswerTheAgentRefusedLeavesTheRequestToTheNextDevice() async throws {
        let calls = Counter()
        let connection = ScriptedConnection(history: Self.asking) { _ in calls.next() == 1 ? .refused("Busy") : .accepted }
        let session = try await session(connection)
        async let outcomes = [session.perform(answer("mac")), session.perform(answer("phone")), session.perform(answer("watch"))]
        let all = await outcomes
        #expect(all.filter { $0 == .refused("Busy") }.count == 1)
        #expect(all.filter { $0 == .accepted }.count == 1)
        #expect(all.filter { $0 == .alreadyAnswered(summary: "Merge") }.count == 1)
        #expect(await connection.performed.count == 2)
    }

    @Test func anAnswerGivenElsewhereIsTheOneThatEveryDeviceShows() async throws {
        let gate = Gate()
        let connection = ScriptedConnection(history: Self.asking) { _ in
            await gate.wait()
            return .alreadyAnswered(summary: "Not yet")
        }
        let session = try await session(connection)
        async let first = session.perform(answer("mac", "Merge"))
        while !Task.isCancelled, await connection.performed.isEmpty { await Task.yield() }
        async let second = session.perform(answer("phone", "Merge"))
        for _ in 0..<50 { await Task.yield() }
        await gate.open()
        #expect(await first == .alreadyAnswered(summary: "Not yet"))
        #expect(await second == .alreadyAnswered(summary: "Not yet"))
    }

    @Test func aRequestThatIsOverIsNotAnswered() async throws {
        let connection = ScriptedConnection(history: [
            Sample.you("u1"), Sample.start("t1"),
            Sample.question("done", turn: "t1", state: .answered(summary: "Merge")),
            Sample.question("gone", turn: "t1", state: .withdrawn),
        ])
        let session = try await session(connection)
        #expect(await session.perform(answer("a", ask: "done")) == .alreadyAnswered(summary: "Merge"))
        for ask in ["gone", "never"] {
            guard case .refused = await session.perform(answer("a", ask: ask)) else { Issue.record("\(ask) was answered"); continue }
        }
        #expect(await connection.performed.isEmpty)
    }

    @Test("@spec CHAT-3.11: If an answer allows more than the agent's request offers, then the application shall refuse it and not send it to the agent.")
    func anAnswerCannotAllowMoreThanWasOffered() async throws {
        let connection = ScriptedConnection(history: [
            Sample.you("u1"), Sample.start("t1"),
            Sample.record("plain", .ask(.init(kind: .approval, command: "make")), turn: "t1"),
            Sample.record("terminal", .ask(.init(kind: .approval, command: "make", sessionRule: "make", answerableInChat: false)), turn: "t1"),
            Sample.record("plan", .ask(.init(kind: .plan, plan: "Do it", modes: ["acceptEdits", "bypassPermissions"])), turn: "t1"),
        ])
        let session = try await session(connection)
        let refused: [ConversationCommand] = [
            .answer(askID: "plain", answerID: "1", decision: .acceptForSession, mode: nil, note: nil),
            .answer(askID: "terminal", answerID: "2", decision: .accept, mode: nil, note: nil),
            .answer(askID: "plain", answerID: "6", decision: .accept, mode: "default", note: nil),
            .answer(askID: "plan", answerID: "3", decision: .accept, mode: "dontAsk", note: nil),
            .answer(askID: "plan", answerID: "4", decision: .accept, mode: "bypassPermissions", note: nil),
            .setMode("bypassPermissions"),
        ]
        for command in refused {
            guard case .refused = await session.perform(command) else { Issue.record("\(command) was not refused"); continue }
        }
        #expect(await connection.performed.isEmpty)
        #expect(await session.perform(.answer(askID: "plan", answerID: "5", decision: .accept, mode: "acceptEdits", note: nil)) == .accepted)
    }

    @Test func aSubagentsQuestionCanBeAnsweredAfterTheTurnStopped() async throws {
        let connection = ScriptedConnection(history: [
            Sample.you("u1"), Sample.start("t1"), Sample.record("t1-end", .turn(.ended(.stopped)), turn: "t1"),
            Sample.record("q", .ask(.init(kind: .approval, command: "make")), turn: "t1", actor: .subagent(id: "s", name: "Helper")),
        ])
        let session = try await session(connection)
        #expect(await session.perform(.answer(askID: "q", answerID: "1", decision: .accept, mode: nil, note: nil)) == .accepted)
    }

    @Test("@spec CHAT-3.24: When the user approves a plan, the application shall accept the mode that asks before each action, also when the plan does not offer it.")
    func aPlanCanAlwaysContinueInTheStrictestMode() async throws {
        let connection = ScriptedConnection(history: [
            Sample.you("u1"), Sample.start("t1"),
            Sample.record("plan", .ask(.init(kind: .plan, plan: "Do it", modes: ["bypassPermissions"])), turn: "t1"),
        ])
        let session = try await session(connection)
        #expect(await session.perform(.answer(askID: "plan", answerID: "1", decision: .accept, mode: "default", note: nil)) == .accepted)
        #expect(await connection.performed.count == 1)
    }
}

/// Holds callers until the test opens it.
actor Gate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}
