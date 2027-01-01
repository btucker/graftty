import CryptoKit
import Foundation
import GrafttyCommandUI
import GrafttyHostAgent
@testable import GrafttyKit
import GrafttyProtocol
@testable import GrafttyRemoteClient
import Testing

/// The new Chat between real SSH peers, with the pairing check that the app uses.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ConversationLoopbackTests {
    private actor Agent: ConversationConnection {
        private let events: AsyncStream<ConversationEvent>
        private nonisolated let continuation: AsyncStream<ConversationEvent>.Continuation
        private(set) var performed: [ConversationCommand] = []
        private(set) var detailsRead = 0

        init(_ history: [ConversationEvent]) {
            (events, continuation) = AsyncStream.makeStream()
            (history + [.historyLoaded]).forEach { continuation.yield($0) }
        }

        nonisolated func emit(_ event: ConversationEvent) { continuation.yield(event) }
        func start() -> AsyncStream<ConversationEvent> { events }
        func perform(_ command: ConversationCommand) -> ConversationOutcome {
            performed.append(command)
            return .accepted
        }
        func detail(_ recordID: String, offset: Int) -> Data? {
            detailsRead += 1
            return Data("output".utf8.dropFirst(offset))
        }
        func stop() { continuation.finish() }
    }

    enum Operation: Sendable { case open, earlier, detail }

    private final class Host {
        static let binding = AgentChatBinding(agentID: "agent", assignmentID: "A", conversationID: "c")
        private static let endpoint = AgentChatEndpoint(binding: binding, socketPath: "/tmp/unused.sock")
        let agent: Agent
        let store: TrustedPeerStore
        private let directory = URL.temporaryDirectory.appendingPathComponent("conversation-loopback-\(UUID())")
        private let hostKey = Curve25519.Signing.PrivateKey()
        private let server: DirectSSHHostServer
        private let conversations: ConversationHost
        private var links: [DirectSSHHostConnection] = []
        private var port = 0

        init(_ history: [ConversationEvent], servesNewChat: Bool = true,
             during: @escaping @Sendable (Operation, TrustedPeerStore) -> Void = { _, _ in }) async throws {
            let agent = Agent(history)
            self.agent = agent
            let store = TrustedPeerStore(directory: directory)
            self.store = store
            let conversations = ConversationHost(connect: { _ in agent })
            self.conversations = conversations
            server = DirectSSHHostServer(
                hostKey: hostKey, trustedPeerStore: store, streamFactory: { _, _ in throw CancellationError() },
                panesStateSubscribe: { _ in .init {} }, paneControlMutator: { _ in .ok },
                agentChatOpener: { _, _, _, features in
                    var connection = AgentChatConnection(
                        open: { .attached(AgentChatSnapshot(binding: Self.binding), AsyncStream { _ in }) },
                        submit: { _ in .accepted }, answer: { _, _, _ in true })
                    if servesNewChat, features.contains(.conversation) {
                        let chat = ConversationViewer(host: conversations, resolve: { .endpoint(Self.endpoint) }).client
                        connection.conversation = ConversationClient(
                            open: { during(.open, store); return await chat.open($0) }, perform: chat.perform,
                            earlier: { during(.earlier, store); return await chat.earlier($0) },
                            detail: { during(.detail, store); return await chat.detail($0, $1) })
                    }
                    return connection
                }, displayOwnershipStore: .init())
            port = try await server.start(host: "127.0.0.1", port: 0)
        }

        func device(_ id: String, kind: RemoteDeviceKind) async throws -> ConversationClient {
            let key = Curve25519.Signing.PrivateKey()
            try store.add(TrustedPeer(
                id: .init(value: id), kind: kind, publicKey: .init(rawRepresentation: key.publicKey.rawRepresentation), displayName: id,
                capabilities: .init(terminalControl: .allowed, portTunnel: .disabled, screenView: .disabled, screenControl: .disabled,
                                    worktreeManagement: .allowed), pairedAt: Date(), lastSeenAt: nil))
            let link = try DirectSSHHostConnection(
                clientKey: key, expectedHostFingerprint: .init(of: .init(rawRepresentation: hostKey.publicKey.rawRepresentation)))
            try await link.connect(host: "127.0.0.1", port: port)
            links.append(link)
            return .remote(worktreePath: "/repo/wt", agentID: "agent") { try await link.makeAgentChatClient() }
        }

        func session() async throws -> ConversationSession {
            try #require(try await conversations.session(for: Self.endpoint))
        }

        func close() async {
            for link in links { await link.close() }
            await server.close()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func withHost(_ history: [ConversationEvent], servesNewChat: Bool = true,
                          during: @escaping @Sendable (Operation, TrustedPeerStore) -> Void = { _, _ in },
                          _ body: (Host) async throws -> Void) async throws {
        let host = try await Host(history, servesNewChat: servesNewChat, during: during)
        do { try await body(host) } catch { await host.close(); throw error }
        await host.close()
    }

    private static func message(_ id: String, _ text: String, turn: String? = nil, actor: ConversationActor = .agent) -> ConversationEvent {
        .record(.init(id: id, turnID: turn, actor: actor, body: .message(.init(text: text))))
    }

    private static let asking: [ConversationEvent] = [
        message("u1", "Merge it", actor: .user),
        .record(.init(id: "t1-start", turnID: "t1", actor: .agent, body: .turn(.started))),
        .record(.init(id: "q1", turnID: "t1", actor: .agent, body: .ask(.init(kind: .question, questions: [
            .init(id: "q", text: "Merge?", options: [.init(label: "Merge"), .init(label: "Not yet")]),
        ])))),
    ]

    private func answer(_ id: String, _ option: String) -> ConversationCommand {
        .answer(askID: "q1", answerID: id, decision: .answers(["q": [option]]), mode: nil, note: nil)
    }

    @MainActor private func until(_ condition: () -> Bool) async throws {
        while !condition() { try await Task.sleep(for: .milliseconds(5)) }
    }

    @MainActor
    @Test("@spec CHAT-3.17: When a paired Mac and an iPhone open one agent's conversation, the application shall show both the same conversation and its changes, and send what either does to the agent.")
    func aMacAndAPhoneShareAConversation() async throws {
        try await withHost(Self.asking) { host in
            let mac = ConversationModel(client: try await host.device("mac", kind: .mac))
            let phone = ConversationModel(client: try await host.device("phone", kind: .iphone))
            await mac.open()
            await phone.open()
            #expect(mac.connection == .live && phone.connection == .live)
            #expect(mac.openAsk?.id == "q1" && phone.openAsk?.id == "q1")

            #expect(await mac.perform(answer("mac", "Merge")) == .accepted)
            #expect(await phone.perform(answer("phone", "Not yet")) == .alreadyAnswered(summary: "Merge"))
            #expect(await host.agent.performed == [answer("mac", "Merge")])

            host.agent.emit(Self.message("a1", "Merged.", turn: "t1"))
            try await until { [mac, phone].allSatisfy { $0.view.requests.first?.rows.contains { $0.id == "a1" } == true } }
            #expect(await phone.perform(.read(rowID: "a1")) == .accepted)
            try await until { mac.readRowID == "a1" }
        }
    }

    @MainActor
    @Test func aRequestInTwoPagesStaysWholeWhileItChanges() async throws {
        let big = String(repeating: "x", count: 300_000)
        let history = [Self.message("u1", "Write a lot", actor: .user),
                       .record(.init(id: "t1-start", turnID: "t1", actor: .agent, body: .turn(.started)))]
            + (1...5).map { Self.message("a\($0)", big, turn: "t1") }
        try await withHost(history) { host in
            let phone = ConversationModel(client: try await host.device("phone", kind: .iphone))
            await phone.open()
            #expect(phone.earlier != nil)
            async let loaded: Void = phone.loadEarlier()
            for part in 1...20 { host.agent.emit(.textDelta(id: "b", delta: "\(part) ")) }
            await loaded
            while phone.earlier != nil { await phone.loadEarlier() }
            let text = (1...20).map { "\($0) " }.joined()
            try await until {
                guard case .message(let record)? = phone.view.requests.last?.rows.last?.content, case .message(let message) = record.body else { return false }
                return message.text == text
            }
            #expect(phone.view.requests.map(\.id) == ["u1"])
            #expect(phone.view.requests.first?.rows.map(\.id) == ["u1", "a1", "a2", "a3", "a4", "a5", "b"])
            #expect(phone.connection == .live)
        }
    }

    @Test("@spec CHAT-3.18: If a device is no longer paired, then the application shall let it neither open the conversation nor act on it nor load earlier parts or details, also over a channel that is still open.")
    func anUnpairedDeviceGetsNothing() async throws {
        let big = String(repeating: "x", count: 300_000)
        let history = Self.asking + (1...5).map { Self.message("a\($0)", big, turn: "t1") }
        try await withHost(history) { host in
            let device = try await host.device("phone", kind: .iphone)
            guard case .attached(let page, let updates) = await device.open(nil) else { Issue.record("A paired device could not open Chat"); return }
            // The channel closes when nobody holds its updates, and then every refusal below would prove nothing.
            defer { withExtendedLifetime(updates) {} }
            let token = try #require(page.earlier)
            #expect(await device.detail("a1", 0) == Data("output".utf8))

            try host.store.remove(id: .init(value: "phone"))
            guard case .refused = await device.perform(answer("phone", "Merge")) else { Issue.record("It could answer"); return }
            #expect(await device.earlier(token) == nil)
            #expect(await device.detail("a1", 0) == nil)
            guard case .unavailable = await device.open(nil) else { Issue.record("It could open Chat"); return }
            #expect(await host.agent.performed.isEmpty)
            #expect(await host.agent.detailsRead == 1)
        }
    }

    @Test(arguments: [Operation.open, .earlier, .detail])
    func aDeviceThatIsUnpairedDuringARequestGetsNoReply(_ operation: Operation) async throws {
        let big = String(repeating: "x", count: 300_000)
        let history = Self.asking + (1...5).map { Self.message("a\($0)", big, turn: "t1") }
        try await withHost(history, during: { if $0 == operation { try? $1.remove(id: .init(value: "phone")) } }) { host in
            let device = try await host.device("phone", kind: .iphone)
            let feed = await device.open(nil)
            defer { withExtendedLifetime(feed) {} }
            if operation == .open {
                guard case .unavailable = feed else { Issue.record("It could open Chat"); return }
                return
            }
            guard case .attached(let page, _) = feed else { Issue.record("A paired device could not open Chat"); return }
            if operation == .earlier {
                let token = try #require(page.earlier)
                #expect(await device.earlier(token) == nil)
            } else {
                #expect(await device.detail("a1", 0) == nil)
                #expect(await host.agent.detailsRead == 1)
            }
        }
    }

    @Test func updatesStopWhenADeviceIsNoLongerPaired() async throws {
        try await withHost(Self.asking) { host in
            let device = try await host.device("phone", kind: .iphone)
            guard case .attached(_, let updates) = await device.open(nil) else { Issue.record("A paired device could not open Chat"); return }
            var iterator = updates.makeAsyncIterator()
            host.agent.emit(Self.message("a1", "Before", turn: "t1"))
            #expect(await iterator.next() != nil)
            try host.store.remove(id: .init(value: "phone"))
            host.agent.emit(Self.message("a2", "After", turn: "t1"))
            #expect(await iterator.next() == nil)
        }
    }

    @Test func aDeviceThatMissedManyUpdatesReceivesThemAll() async throws {
        let count = 600
        let history = Self.asking + (1...count).map { Self.message("a\($0)", "\($0)", turn: "t1") }
        try await withHost(history) { host in
            let device = try await host.device("phone", kind: .iphone)
            guard case .attached(let page, _) = await device.open(nil) else { Issue.record("It could not open Chat"); return }
            let session = try await host.session()
            for row in 1...count { #expect(await session.perform(.read(rowID: "a\(row)")) == .accepted) }

            guard case .resumed(let updates) = await device.open(page.cursor) else { Issue.record("It could not resume"); return }
            // Only a device that is too busy to read at once falls behind. After 250 ms the channel closes.
            try await Task.sleep(for: .milliseconds(50))
            var received = 0
            for await _ in updates {
                received += 1
                if received == count { break }
            }
            #expect(received == count)
        }
    }

    @Test func aHostWithoutTheNewChatSaysSo() async throws {
        try await withHost([], servesNewChat: false) { host in
            let device = try await host.device("mac", kind: .mac)
            guard case .olderHost = await device.open(nil) else { Issue.record("It served the new Chat"); return }
        }
    }
}
