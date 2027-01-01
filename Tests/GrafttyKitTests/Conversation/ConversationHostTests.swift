import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

@Suite(.timeLimit(.minutes(1)))
struct ConversationHostTests {
    private func endpoint(_ conversation: String = "c1", socket: String = "/tmp/a.sock") -> AgentChatEndpoint {
        .init(binding: .init(agentID: "agent", assignmentID: "A", conversationID: conversation), socketPath: socket)
    }

    final class Connections: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [ScriptedConnection] = []
        var all: [ScriptedConnection] { lock.withLock { made } }
        func add(_ connection: ScriptedConnection) -> ScriptedConnection {
            lock.withLock { made.append(connection) }
            return connection
        }
    }

    @Test("@spec CHAT-3.8: When several devices open one agent's conversation, the application shall serve them all from one connection to that agent.")
    func devicesShareOneConnection() async throws {
        let connections = Connections()
        let host = ConversationHost(connect: { _ in connections.add(ScriptedConnection(history: [Sample.you("u1")])) })
        async let first = host.session(for: endpoint())
        async let second = host.session(for: endpoint())
        let sessions = try await [first, second].compactMap { $0 }
        #expect(sessions.count == 2)
        #expect(sessions[0] === sessions[1])
        #expect(connections.all.count == 1)
    }

    @Test func anotherConversationOrALostConnectionStartsAgain() async throws {
        let connections = Connections()
        let host = ConversationHost(connect: { _ in connections.add(ScriptedConnection(history: [Sample.you("u1")])) })
        let first = try #require(try await host.session(for: endpoint()))
        let moved = try #require(try await host.session(for: endpoint("c2")))
        #expect(first !== moved)
        #expect(await connections.all[0].isStopped)
        #expect(await first.perform(.stop) != .accepted)

        connections.all[1].disconnect()
        while !Task.isCancelled, await moved.canReuse { await Task.yield() }
        let again = try #require(try await host.session(for: endpoint("c2")))
        #expect(again !== moved)
        #expect(connections.all.count == 3)
    }

    @Test func anAgentWithoutANewConnectionKeepsTodaysChat() async throws {
        #expect(try await ConversationHost().session(for: endpoint()) == nil)
    }

    @Test func aConnectionThatFailsOrNeverStartsIsReportedAndCanBeTriedAgain() async throws {
        let attempts = Counter()
        let host = ConversationHost(connect: { _ in ScriptedConnection(failsToStart: attempts.next() == 1) })
        await #expect(throws: AgentChatHostError.missingCredential) { try await host.session(for: endpoint()) }
        #expect(try await host.session(for: endpoint()) != nil)

        let silent = SilentConnection()
        let waiting = ConversationHost(startTimeout: .milliseconds(20), connect: { _ in silent })
        await #expect(throws: (any Error).self) { try await waiting.session(for: endpoint()) }
    }
}

/// Takes the connection and never answers, until it is stopped.
private actor SilentConnection: ConversationConnection {
    private var waiting: CheckedContinuation<Void, Never>?

    func start() async throws -> AsyncStream<ConversationEvent> {
        await withCheckedContinuation { waiting = $0 }
        throw AgentChatHostError.sessionReplaced
    }
    func perform(_ command: ConversationCommand) -> ConversationOutcome { .accepted }
    func detail(_ recordID: String, offset: Int) -> Data? { nil }
    func stop() {
        waiting?.resume()
        waiting = nil
    }
}
