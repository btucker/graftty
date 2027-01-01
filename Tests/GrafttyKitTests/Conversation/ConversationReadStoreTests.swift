import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

@Suite(.timeLimit(.minutes(1)))
struct ConversationReadStoreTests {
    private func session(_ reads: ConversationReadStore, _ history: [ConversationEvent]) async throws -> ConversationSession {
        let session = ConversationSession(binding: Sample.binding, connection: ScriptedConnection(history: history), reads: reads)
        try await session.start()
        return session
    }

    private func readRow(_ session: ConversationSession) async throws -> String? {
        guard case .attached(let page, _) = await session.subscribe(nil) else { throw CancellationError() }
        return page.readRowID
    }

    private func dated(_ id: String, _ second: Double) -> ConversationEvent {
        .record(.init(id: id, actor: .user, at: Date(timeIntervalSince1970: second), body: .message(.init(text: id))))
    }

    @Test("@spec CHAT-3.12: When a device reports how far the user has read, the application shall keep the furthest position on the Mac that runs the agent and show it on every device.")
    func thePositionOnlyMovesForward() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent("conversation-reads-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("reads.json")
        let history = Sample.finishedRequests(1...3)
        let first = try await session(.init(file: file), history)
        var phone = try #require(Device(await first.subscribe(nil)))
        #expect(await first.perform(.read(rowID: "a2")) == .accepted)
        #expect(await phone.follow())
        #expect(phone.received.last?.change.readRowID == "a2")
        #expect(await first.perform(.read(rowID: "u1")) == .accepted)
        #expect(try await readRow(first) == "a2")

        let restarted = try await session(.init(file: file), history)
        #expect(try await readRow(restarted) == "a2")
        #expect(await restarted.perform(.read(rowID: "u3")) == .accepted)
        #expect(try await readRow(restarted) == "u3")
    }

    @Test func aDeviceThatReturnsLearnsThePosition() async throws {
        let session = try await session(.init(), Sample.finishedRequests(1...2))
        var device = try #require(Device(await session.subscribe(nil)))
        #expect(await session.perform(.read(rowID: "a1")) == .accepted)
        #expect(device.resume(await session.subscribe(device.cursor)))
        #expect(await device.follow())
        #expect(device.received.last?.change.readRowID == "a1")
    }

    @Test func aPositionWhoseRowIsGoneStillDoesNotMoveBack() async throws {
        let reads = ConversationReadStore()
        let first = try await session(reads, [dated("u1", 1), dated("u2", 2), dated("u3", 3)])
        #expect(await first.perform(.read(rowID: "u2")) == .accepted)
        let later = try await session(reads, [dated("u1", 1), dated("u3", 3)])
        #expect(await later.perform(.read(rowID: "u1")) == .accepted)
        #expect(try await readRow(later) == nil)
        #expect(await later.perform(.read(rowID: "u3")) == .accepted)
        #expect(try await readRow(later) == "u3")
    }

    @Test("@spec CHAT-3.22: When the user has read down to the results of a request, the application shall not count what the agent writes in that request afterwards as read.")
    func textAfterTheResultsWereReadIsNew() async throws {
        let connection = ScriptedConnection(history: [
            Sample.you("u1"), Sample.start("t1"), Sample.says("a1", "I opened it.", turn: "t1"),
            Sample.record("pr", .result(.init(kind: .pullRequest, title: "PR", target: "https://example.com/1")), turn: "t1"),
        ])
        let session = ConversationSession(binding: Sample.binding, connection: connection)
        try await session.start()
        #expect(await session.view.requests.first?.rows.last?.id == "u1-results")
        #expect(await session.perform(.read(rowID: "u1-results")) == .accepted)
        connection.emit(Sample.says("a2", "It is ready.", turn: "t1"))
        while !Task.isCancelled, await session.view.place(ofRow: "a2") == nil { await Task.yield() }
        #expect(try await readRow(session) == "a1")
    }

    @Test func textBeforeAMessageThatMovesDownStaysNew() async throws {
        func message(_ delivery: ConversationMessage.Delivery) -> ConversationEvent {
            Sample.record("m", .message(.init(text: "Then the docs", submissionID: "m", delivery: delivery)), actor: .user)
        }
        let connection = ScriptedConnection(history: [
            Sample.you("u1"), Sample.start("t1"), Sample.says("a1", "I opened it.", turn: "t1"), message(.queued),
        ])
        let session = ConversationSession(binding: Sample.binding, connection: connection)
        try await session.start()
        #expect(await session.perform(.read(rowID: "m")) == .accepted)
        connection.emit(Sample.says("a2", "It is ready.", turn: "t1"), Sample.end("t1"), message(.held(blocked: nil)))
        while !Task.isCancelled, await session.view.requests.count < 2 { await Task.yield() }
        #expect(await session.view.requests.last?.rows.map(\.id) == ["m"])
        #expect(try await readRow(session) == "a1")
        #expect(await session.perform(.read(rowID: "a2")) == .accepted)
        #expect(try await readRow(session) == "a2")
    }

    @Test func anUnknownRowIsRefused() async throws {
        let session = try await session(.init(), [Sample.you("u1")])
        guard case .refused = await session.perform(.read(rowID: "nothing")) else { Issue.record("The position moved"); return }
        #expect(try await readRow(session) == nil)
    }
}
