import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

@Suite(.timeLimit(.minutes(1)))
struct LegacyConversationItemsTests {
    private func backend(_ connection: ScriptedConnection) async throws -> LegacyConversationBackend {
        let session = ConversationSession(binding: Sample.binding, connection: connection)
        try await session.start()
        let backend = LegacyConversationBackend(session: session)
        try await backend.start()
        return backend
    }

    private func until(_ backend: LegacyConversationBackend, _ condition: (AgentChatSnapshot) -> Bool) async -> AgentChatSnapshot {
        while !Task.isCancelled {
            let snapshot = await backend.snapshot
            if condition(snapshot) { return snapshot }
            await Task.yield()
        }
        return await backend.snapshot
    }

    private func submission(_ id: String, _ text: String, mode: AgentChatSubmissionMode? = nil) -> AgentChatSubmission {
        .init(binding: Sample.binding, submissionID: id, text: text, mode: mode)
    }

    @Test("@spec CHAT-3.13: While an agent is connected through the new Chat, the application shall show viewers of today's Chat the same messages, steps and requests in their own numbering.")
    func todaysViewersGetTheSameRecords() async throws {
        let connection = ScriptedConnection(history: [
            Sample.you("u1", "Run the tests"), Sample.start("t1"),
            Sample.record("s1", .step(.init(tool: "Bash", command: "make test", exitStatus: 1, outputTail: "1 failed", state: .failed)), turn: "t1"),
            Sample.record("s2", .step(.init(tool: "Edit", paths: ["a.swift"], added: 2, removed: 1, state: .finished)), turn: "t1"),
            Sample.record("s3", .step(.init(tool: "Read", paths: ["b.swift"], state: .running)), turn: "t1"),
            Sample.says("a1", "Fixed.", turn: "t1"),
        ])
        let backend = try await backend(connection)
        let loaded = await backend.snapshot
        #expect(loaded.items.map(\.kind) == [.user, .command, .fileChange, .tool, .agent])
        #expect(loaded.items.map(\.text) == ["Run the tests", "make test", "a.swift", "Read: b.swift", "Fixed."])
        #expect(loaded.items[1].outcome == .failed)
        #expect(loaded.items[1].detail == "1 failed")
        #expect(loaded.turnState == .active)

        connection.emit(.textDelta(id: "a2", delta: "More"), .textDelta(id: "a2", delta: " text"))
        let streamed = await until(backend) { $0.items.last?.text == "More text" }
        #expect(streamed.sequence > loaded.sequence)
    }

    @Test("@spec CHAT-3.14: While a request has its reply and only background work is left, the application shall let viewers of today's Chat send the next message as if the agent were idle.")
    func aRepliedRequestIsIdleForThem() async throws {
        let connection = ScriptedConnection(history: [
            Sample.you("u1"), Sample.start("t1"),
            Sample.record("w1", .task(.init(name: "Watch CI", isRunning: true)), turn: "t1"),
            Sample.record("a1", .message(.init(text: "Pushed.", finalAnswer: .reported)), turn: "t1"),
            Sample.end("t1"),
        ])
        let session = ConversationSession(binding: Sample.binding, connection: connection)
        try await session.start()
        #expect(await session.view.requests.map(\.state) == [.replied(running: ["Watch CI"])])
        let backend = LegacyConversationBackend(session: session)
        try await backend.start()
        #expect(await backend.snapshot.canStartTurn)
        #expect(await backend.submit(submission("m1", "Next"), features: []) == .accepted)
        #expect(await connection.performed == [.send(id: "m1", text: "Next", files: [], images: [], afterThisTurn: false)])
    }

    @Test func aRequestOpensAndClosesForThem() async throws {
        let connection = ScriptedConnection(history: [Sample.you("u1"), Sample.start("t1"), Sample.question("q1", turn: "t1")])
        let backend = try await backend(connection)
        #expect(await backend.snapshot.requests.map(\.id) == ["q1"])
        #expect(await backend.snapshot.turnState == .waitingOnRequest)
        #expect(await backend.submit(submission("m1", "Hello"), features: []) == .rejected(.busy))
        #expect(await backend.answer(requestID: "q1", decision: .answers(["q": ["Merge"]])))
        connection.emit(Sample.question("q1", turn: "t1", state: .answered(summary: "Merge")))
        _ = await until(backend) { $0.requests.isEmpty && $0.turnState == .active }
        #expect(await backend.answer(requestID: "q1", decision: .answers(["q": ["Merge"]])) == false)
    }

    @Test func aRequestDuringAWhyCanBeAnswered() async throws {
        let why = Sample.record("w1", .message(.init(text: AgentChatWhy.invocation(UUID()))), actor: .graftty)
        let connection = ScriptedConnection(history: Sample.finishedRequests(1...1) + [why, Sample.start("t2")])
        let backend = try await backend(connection)
        #expect(await backend.snapshot.turnState == .active)
        connection.emit(Sample.question("q1", turn: "t2"))
        let asked = await until(backend) { $0.turnState == .waitingOnRequest }
        #expect(asked.requests.map(\.id) == ["q1"])
        #expect(await backend.answer(requestID: "q1", decision: .answers(["q": ["Merge"]])))
    }

    @Test func aSecondMessageIsRefusedWhileTheFirstIsSent() async throws {
        let gate = Gate()
        let connection = ScriptedConnection(history: Sample.finishedRequests(1...1)) { command in
            if case .send("m1", _, _, _, _) = command { await gate.wait() }
            return .accepted
        }
        let backend = try await backend(connection)
        async let first = backend.submit(submission("m1", "One"), features: [])
        while !Task.isCancelled, await connection.performed.isEmpty { await Task.yield() }
        #expect(await backend.submit(submission("m2", "Two"), features: []) == .rejected(.busy))
        await gate.open()
        #expect(await first == .accepted)
        #expect(await backend.submit(submission("m1", "One"), features: []) == .accepted)
    }

    @Test func aMessageThatStartedATurnDoesNotJoinItLater() async throws {
        func message(_ delivery: ConversationMessage.Delivery) -> ConversationEvent {
            Sample.record("u1", .message(.init(text: "Go", delivery: delivery)), actor: .user)
        }
        let connection = ScriptedConnection(history: [message(.sent), Sample.start("t1"), Sample.says("a1", "Working.", turn: "t1")])
        let backend = try await backend(connection)
        connection.emit(message(.seen), Sample.you("u2", "Also this"), Sample.says("a2", "Done.", turn: "t1"))
        let snapshot = await until(backend) { $0.items.last?.id == "a2" }
        #expect(snapshot.items.map(\.isSteer) == [nil, nil, true, nil])
    }

    @Test func aSubagentsTurnIsNotTheAgents() async throws {
        let subagent = ConversationActor.subagent(id: "s", name: nil)
        let backend = try await backend(ScriptedConnection(history: [
            Sample.you("u1"), Sample.start("t1"), Sample.says("a1", "Working.", turn: "t1"), Sample.start("s1", actor: subagent),
            Sample.record("s1-end", .turn(.ended(.cutOff)), turn: "s1", actor: subagent), Sample.you("u2"),
        ]))
        let items = await backend.snapshot.items
        #expect(items.map(\.id) == ["u1", "a1", "u2"])
        #expect(items.last?.isSteer == true)
    }

    @Test func aMessageFromAnotherAgentKeepsItsSender() async throws {
        let backend = try await backend(ScriptedConnection(history: [
            Sample.record("p1", .message(.init(text: "Please rebase")), actor: .peer(name: "lead")),
        ]))
        let item = try #require(await backend.snapshot.items.first)
        #expect(item.kind == .user)
        #expect(item.text == WorktreePromptContent.peerMessage(from: "lead", text: "Please rebase"))
    }

    @Test func aWaitingMessageIsInTheirQueueUntilItsTurn() async throws {
        func message(_ delivery: ConversationMessage.Delivery, turn: String? = nil) -> ConversationEvent {
            Sample.record("m1", .message(.init(text: "Then push", submissionID: "m1", delivery: delivery, startsNextTurn: true)),
                          turn: turn, actor: .user)
        }
        let connection = ScriptedConnection(history: [Sample.you("u1"), Sample.start("t1"), message(.queued)])
        let backend = try await backend(connection)
        #expect(await backend.snapshot.queuedMessages?.map(\.text) == ["Then push"])
        #expect(await backend.cancelQueued(submissionID: "m1"))
        #expect(await connection.performed == [.takeBack(id: "m1")])
        connection.emit(Sample.end("t1"), message(.seen, turn: "t2"), Sample.start("t2", cause: "m1"))
        let sent = await until(backend) { $0.queuedMessages?.isEmpty == true }
        #expect(sent.items.contains { $0.id == "m1" && $0.kind == .user })
    }

    @Test func theEndAndALostConnectionReachThem() async throws {
        let ended = ScriptedConnection(history: [Sample.you("u1")])
        let first = try await backend(ended)
        ended.emit(.ended(reason: "The agent exited."))
        #expect(await until(first) { $0.endedReason != nil }.endedReason == "The agent exited.")

        let lost = ScriptedConnection(history: [Sample.you("u1")])
        let second = try await backend(lost)
        let (_, updates) = await second.subscribe(features: [])
        lost.disconnect()
        for await _ in updates {}
        #expect(await second.snapshot.endedReason == nil)
    }
}
