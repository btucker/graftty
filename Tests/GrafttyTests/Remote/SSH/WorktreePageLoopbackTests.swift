#if canImport(Network)
import CryptoKit
import Foundation
import GrafttyHostAgent
@testable import GrafttyKit
import GrafttyProtocol
@testable import GrafttyRemoteClient
import GrafttyTunnel
import Network
import NIOConcurrencyHelpers
import Testing

@Suite(.serialized)
struct WorktreePageLoopbackTests {
    /// A host with one worktree, and a paired device that is connected to it.
    private final class Link: Sendable {
        struct Worktree {
            var ports: [UInt16] = []
            var id = UUID()
        }
        let directory = URL.temporaryDirectory.appendingPathComponent("page-ssh-\(UUID())")
        let hostKey = Curve25519.Signing.PrivateKey(), clientKey = Curve25519.Signing.PrivateKey()
        let worktree = NIOLockedValueBox(Worktree())
        let stillListens = NIOLockedValueBox(true)
        let pages: WorktreePageAccessStore
        let peer: TrustedPeer
        let devices: TrustedPeerStore
        let server: DirectSSHHostServer
        private let port = NIOLockedValueBox(0)

        init(supportsPages: Bool = true, pages shared: WorktreePageAccessStore? = nil, mutator: (@Sendable (WorktreeManagementRequest) async -> WorktreeManagementResponse)? = nil) throws {
            let worktree = worktree, stillListens = stillListens
            pages = shared ?? WorktreePageAccessStore(servers: .init(read: ListeningServerReader.live.read, isListening: { server in
                let isListening = await ListeningServerReader.live.isListening(server)
                return isListening && stillListens.withLockedValue { $0 }
            }))
            peer = TrustedPeer(id: RemoteDeviceID(value: "page-\(UUID())"), kind: .mac,
                publicKey: try RemoteIdentityPublicKey(rawRepresentation: clientKey.publicKey.rawRepresentation), displayName: "client",
                capabilities: PairedDeviceCapabilities(terminalControl: .allowed, portTunnel: .allowedLoopback, screenView: .disabled,
                                                       screenControl: .disabled, worktreeManagement: .allowed),
                pairedAt: Date(), lastSeenAt: nil)
            devices = TrustedPeerStore(directory: directory)
            try devices.add(peer)
            let listeners = WorktreeListeners(find: { path in
                guard path == "/project" else { return nil }
                return worktree.withLockedValue { worktree in
                    .init(worktreeID: worktree.id, bindings: worktree.ports.map {
                        .init(port: $0, scope: .loopback, processName: "test", pid: getpid(), host: "127.0.0.1")
                    })
                }
            })
            server = DirectSSHHostServer(hostKey: hostKey, trustedPeerStore: devices,
                streamFactory: { _, _ in throw CancellationError() }, panesStateSubscribe: { _ in .init {} },
                paneControlMutator: { _ in .ok }, worktreeManagementMutator: mutator,
                worktreeListeners: supportsPages ? listeners : nil, pageAccesses: pages,
                displayOwnershipStore: SessionDisplayOwnershipStore())
        }

        func start() async throws {
            let bound = try await server.start(host: "127.0.0.1", port: 0)
            port.withLockedValue { $0 = bound }
        }

        func connect() async throws -> DirectSSHHostConnection {
            let fingerprint = RemoteIdentityFingerprint(of: try RemoteIdentityPublicKey(rawRepresentation: hostKey.publicKey.rawRepresentation))
            let client = DirectSSHHostConnection(clientKey: clientKey, expectedHostFingerprint: fingerprint)
            try await client.connect(host: "127.0.0.1", port: port.withLockedValue { $0 })
            return client
        }

        func stop() async {
            await server.close()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func withLink(_ link: Link, _ body: (DirectSSHHostConnection) async throws -> Void) async throws {
        do {
            try await link.start()
            let client = try await link.connect()
            do { try await body(client) } catch { await client.close(); throw error }
            await client.close()
        } catch { await link.stop(); throw error }
        await link.stop()
    }

    private func url(_ port: UInt16) -> URL { URL(string: "http://localhost:\(port)/")! }

    @Test(.timeLimit(.minutes(1)))
    func oneAccessReachesEveryPortOfTheWorktreeAndNoOther() async throws {
        let first = try EchoServer(), second = try EchoServer(), outside = try EchoServer()
        defer { first.stop(); second.stop(); outside.stop() }
        let ports = try await (first.start(), second.start(), outside.start())
        let link = try Link()
        link.worktree.withLockedValue { $0.ports = [ports.0] }
        try await withLink(link) { client in
            let page = try #require(try await client.openPage(url(ports.0), in: "/project"))
            #expect(try await roundTrip(client, page, ports.0) == greeting)
            link.worktree.withLockedValue { $0.ports = [ports.0, ports.1] }
            #expect(try await roundTrip(client, page, ports.1) == greeting)
            await #expect(throws: PageRefusal.outsideWorktree) { try await roundTrip(client, page, ports.2) }
            #expect(outside.accepted == 0)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func accessSurvivesAReconnect() async throws {
        let echo = try EchoServer(); defer { echo.stop() }
        let port = try await echo.start()
        let link = try Link()
        link.worktree.withLockedValue { $0.ports = [port] }
        try await withLink(link) { client in
            let page = try #require(try await client.openPage(url(port), in: "/project"))
            await client.close()
            let again = try await link.connect()
            let reply = try? await roundTrip(again, page, port)
            await again.close()
            #expect(reply == greeting)
        }
    }

    enum Ending: CaseIterable { case close, unpair, permission, removal }

    @Test(.timeLimit(.minutes(1)), arguments: Ending.allCases)
    func endingAccessClosesItsOpenConnections(ending: Ending) async throws {
        let echo = try EchoServer(); defer { echo.stop() }
        let port = try await echo.start()
        // Pairing changes reach only the host's own accesses.
        let link = try Link(pages: .shared)
        defer { WorktreePageAccessStore.shared.revoke(link.peer.id) }
        link.worktree.withLockedValue { $0.ports = [port] }
        try await withLink(link) { client in
            let page = try #require(try await client.openPage(url(port), in: "/project"))
            let other = try #require(try await client.openPage(url(port), in: "/project"))
            let open = try await SocketPair(), unrelated = try await SocketPair()
            defer { open.cancel(); unrelated.cancel() }
            try await client.openPageTunnel(open.device, access: page, host: "localhost", port: Int(port), handshakeReply: Data())
            try await client.openPageTunnel(unrelated.device, access: other, host: "localhost", port: Int(port), handshakeReply: Data())
            #expect(try await open.exchange(greeting) == greeting)
            #expect(try await unrelated.exchange(greeting) == greeting)
            switch ending {
            case .close: await client.closePage(page)
            case .unpair: try link.devices.remove(id: link.peer.id)
            case .permission:
                var changed = link.peer
                changed.capabilities.portTunnel = .askEachTime
                try link.devices.update(changed)
            case .removal: link.pages.removeWorktree("/project")
            }
            #expect(await open.ends())
            if ending == .close { #expect(try await unrelated.exchange(greeting) == greeting) }
            await #expect(throws: (any Error).self) { try await roundTrip(client, page, port) }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func programThatTakesThePortGetsNoBytes() async throws {
        let echo = try EchoServer(); defer { echo.stop() }
        let port = try await echo.start()
        let link = try Link()
        link.worktree.withLockedValue { $0.ports = [port] }
        try await withLink(link) { client in
            let page = try #require(try await client.openPage(url(port), in: "/project"))
            link.stillListens.withLockedValue { $0 = false }
            await #expect(throws: (any Error).self) { try await roundTrip(client, page, port) }
            #expect(echo.received == 0)
        }
    }

    /// Another worktree can use the same port on the other localhost address.
    @Test(.timeLimit(.minutes(1)))
    func linkToLocalhostReachesTheServerThatTheHostFound() async throws {
        let outside = try EchoServer(); defer { outside.stop() }
        let port = try await outside.start()
        let own = try EchoServer(on: "::1", port: port); defer { own.stop() }
        _ = try await own.start()
        let link = try Link(), approvals = BrowserTunnelApprovalStore.shared
        defer { approvals.revoke(deviceID: link.peer.id) }
        let server = try #require(ListeningServerReader.live.read(
            .init(port: port, scope: .loopback, processName: "test", pid: getpid(), host: "::1")))
        approvals.approve(deviceID: link.peer.id, port: port, until: .now.addingTimeInterval(60),
                          server: .init(link: try #require(BrowserDestination(url: url(port))), worktree: "/project", listening: server))
        try await withLink(link) { client in
            let sockets = try await SocketPair()
            defer { sockets.cancel() }
            try await client.openBrowserTunnel(sockets.device, host: "localhost", port: Int(port), handshakeReply: Data())
            #expect(try await sockets.exchange(greeting) == greeting)
        }
        #expect(own.received == greeting.count)
        #expect(outside.accepted == 0)
    }

    @Test("@spec PORTS-5.129: If a host doesn't support worktree pages, then the application shall open the page the way it did before.",
          .timeLimit(.minutes(1)), arguments: ["malformed-request", "unsupported"])
    func olderHostGivesNoAccess(code: String) async throws {
        let link = try Link(supportsPages: false) { _ in .error(code: code, message: "", forceAllowed: false, shortStatus: nil) }
        try await withLink(link) { client in
            for worktree in ["/project", "relay-worktree-1"] {
                let page = try await client.openPage(url(3000), in: worktree)
                #expect(page == nil)
            }
        }
    }

    private let greeting = Data("page".utf8)

    private func roundTrip(_ client: DirectSSHHostConnection, _ page: WorktreePageAccess, _ port: UInt16) async throws -> Data {
        let sockets = try await SocketPair()
        defer { sockets.cancel() }
        try await client.openPageTunnel(sockets.device, access: page, host: "localhost", port: Int(port), handshakeReply: Data())
        return try await sockets.exchange(greeting)
    }
}

/// A browser's socket and the device's end of the same connection.
private final class SocketPair: Sendable {
    let browser: NWConnection
    let device: NWConnection
    private let listener: NWListener
    private static let queue = DispatchQueue(label: "page-test-sockets")

    init() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let (accepted, accept) = AsyncStream<NWConnection>.makeStream()
        let (ready, isReady) = AsyncStream<NWEndpoint.Port>.makeStream()
        listener.newConnectionHandler = { accept.yield($0) }
        listener.stateUpdateHandler = { state in
            if case .ready = state, let port = listener.port { isReady.yield(port) }
            if case .failed = state { isReady.finish() }
        }
        listener.start(queue: Self.queue)
        guard let port = await ready.first(where: { _ in true }) else { throw CancellationError() }
        let browser = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        browser.start(queue: Self.queue)
        guard let device = await accepted.first(where: { _ in true }) else { throw CancellationError() }
        device.start(queue: Self.queue)
        (self.listener, self.browser, self.device) = (listener, browser, device)
    }

    func exchange(_ bytes: Data) async throws -> Data {
        let deadline = Task { try await Task.sleep(for: .seconds(10)); browser.cancel() }
        defer { deadline.cancel() }
        try await BrowserProxy.send(bytes, to: browser)
        return try await receive(bytes.count)
    }

    func ends() async -> Bool {
        let expired = NIOLockedValueBox(false)
        let deadline = Task { try await Task.sleep(for: .seconds(10)); expired.withLockedValue { $0 = true }; browser.cancel() }
        defer { deadline.cancel() }
        let rest = try? await receive(1)
        return rest?.isEmpty != false && !expired.withLockedValue { $0 }
    }

    private func receive(_ count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            browser.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: data ?? Data()) }
            }
        }
    }

    func cancel() { browser.cancel(); device.cancel(); listener.cancel() }
}

private final class EchoServer: Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "page-test-echo")
    private let counts = NIOLockedValueBox((accepted: 0, received: 0))
    private let sockets = NIOLockedValueBox<[NWConnection]>([])
    var accepted: Int { counts.withLockedValue { $0.accepted } }
    var received: Int { counts.withLockedValue { $0.received } }

    init(on host: NWEndpoint.Host = "127.0.0.1", port: UInt16 = 0) throws {
        let parameters = NWParameters.tcp
        // Without this, Network refuses a port that is in use at another address.
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: host, port: .init(integerLiteral: port))
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> UInt16 {
        let (ready, isReady) = AsyncStream<UInt16>.makeStream()
        listener.stateUpdateHandler = { [listener] state in
            if case .ready = state, let port = listener.port { isReady.yield(port.rawValue) }
            if case .failed = state { isReady.finish() }
        }
        listener.newConnectionHandler = { [weak self] socket in
            guard let self else { return }
            counts.withLockedValue { $0.accepted += 1 }
            sockets.withLockedValue { $0.append(socket) }
            socket.start(queue: queue)
            echo(socket)
        }
        listener.start(queue: queue)
        guard let port = await ready.first(where: { _ in true }) else { throw CancellationError() }
        return port
    }

    private func echo(_ socket: NWConnection) {
        socket.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, complete, error in
            guard let self, let data, !data.isEmpty else { socket.cancel(); return }
            counts.withLockedValue { $0.received += data.count }
            socket.send(content: data, completion: .contentProcessed { _ in })
            if complete || error != nil { socket.cancel() } else { echo(socket) }
        }
    }

    func stop() {
        listener.cancel()
        sockets.withLockedValue { $0.forEach { $0.cancel() } }
    }
}
#endif
