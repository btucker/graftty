import Foundation
import GrafttyProtocol
import NIOConcurrencyHelpers
import NIOCore
import NIOEmbedded
import NIOWebSocket
import Testing
#if os(macOS)
import Network
#endif
@testable import GrafttyKit

/// A remote pane whose output the test supplies, recording what it is sent.
private final class FakeRemotePane: TerminalByteStream, TerminalSizeReporting, @unchecked Sendable {
    enum Event: Equatable { case input(String), resize(Int, Int), closed }

    let inboundBytes: AsyncStream<Data>
    let output: AsyncStream<Data>.Continuation
    private let recorded = NIOLockedValueBox<[Event]>([])
    var events: [Event] { recorded.withLockedValue { $0 } }
    var onPTYSize: ((UInt16, UInt16) -> Void)? { didSet { onPTYSize?(132, 43) } }

    init() {
        (inboundBytes, output) = AsyncStream.makeStream()
    }

    private func record(_ event: Event) { recorded.withLockedValue { $0.append(event) } }
    func send(_ bytes: Data) async throws { record(.input(String(decoding: bytes, as: UTF8.self))) }
    func resize(cols: Int, rows: Int) async { record(.resize(cols, rows)) }
    func close() async { output.finish(); record(.closed) }
}

@Suite("WebServer - remote terminals", .timeLimit(.minutes(1)))
struct WebRemoteTerminalTests {
    private struct Unreachable: Error {}

    private static func channel(open: @escaping TerminalByteStreamFactory) async throws -> NIOAsyncTestingChannel {
        let channel = NIOAsyncTestingChannel()
        // A handler sees channelInactive only on a channel that was active.
        try await channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1))
        try await channel.testingEventLoop.executeInContext {
            let store = SessionDisplayOwnershipStore()
            try channel.pipeline.syncOperations.addHandler(WebRemoteTerminalHandler(
                sessionName: "relay-pane-1", open: open, ownershipStore: store,
                ownershipBroadcaster: DisplayOwnershipBroadcaster(store: store)))
        }
        return channel
    }

    private static func send(_ envelope: WebControlEnvelope, to channel: NIOAsyncTestingChannel) async throws {
        try await channel.writeInbound(WebSocketFrame(fin: true, opcode: .text, data: ByteBuffer(string: envelope.encoded())))
    }

    private static func takeControl(_ channel: NIOAsyncTestingChannel) async throws {
        let id = DisplayClientID("browser")
        try await send(.hello(clientID: id, kind: .web, role: .interactive, visible: true, cols: 80, rows: 24), to: channel)
        try await send(.takeControl(clientID: id, kind: .web, cols: 100, rows: 30), to: channel)
    }

    /// The next frame that matches, skipping ownership and size messages.
    private static func frame(_ opcode: WebSocketOpcode, containing text: String = "",
                              from channel: NIOAsyncTestingChannel) async throws -> String {
        try await eventually("a \(opcode) frame containing \(text)") {
            while let frame = try await channel.readOutbound(as: WebSocketFrame.self) {
                let payload = String(buffer: frame.data)
                if frame.opcode == opcode, text.isEmpty || payload.contains(text) { return payload }
            }
            return nil
        }
    }

    private struct TimedOut: Error { let waitingFor: String }

    /// Ends by itself, because a test that waits forever holds the shared build lock.
    private static func eventually<T>(_ what: String, _ check: () async throws -> T?) async throws -> T {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if let value = try await check() { return value }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw TimedOut(waitingFor: what)
    }

    private static func expect(_ events: [FakeRemotePane.Event], from pane: FakeRemotePane) async throws {
        _ = try? await eventually("events") { pane.events.count >= events.count ? true : nil }
        #expect(pane.events == events)
    }

    @Test("@spec WEB-12.1: When a browser opens a terminal that belongs to another Mac, the application shall carry its output, input and window size over the web connection in order, holding input until the other Mac has opened the terminal.")
    func carriesBytesBothWays() async throws {
        let pane = FakeRemotePane()
        let (gate, opened) = AsyncStream<Void>.makeStream()
        let channel = try await Self.channel { name, _ in
            #expect(name == "relay-pane-1")
            for await _ in gate { break }
            return pane
        }
        try await Self.takeControl(channel)
        try await channel.writeInbound(WebSocketFrame(fin: true, opcode: .binary, data: ByteBuffer(string: "ls\r")))
        opened.yield()

        try await Self.expect([.resize(100, 30), .input("ls\r")], from: pane)
        // The other Mac's own size reaches the browser, which follows it.
        _ = try await Self.frame(.text, containing: "132", from: channel)
        pane.output.yield(Data("README".utf8))
        #expect(try await Self.frame(.binary, from: channel) == "README")

        try await channel.close()
        try await Self.expect([.resize(100, 30), .input("ls\r"), .closed], from: pane)
    }

    @Test func inputFromAViewerWithoutControlIsNotSent() async throws {
        let pane = FakeRemotePane()
        let channel = try await Self.channel { _, _ in pane }
        try await Self.send(.hello(clientID: .init("browser"), kind: .web, role: .preview, visible: true, cols: 80, rows: 24), to: channel)
        try await channel.writeInbound(WebSocketFrame(fin: true, opcode: .binary, data: ByteBuffer(string: "rm\r")))
        try await channel.close()
        try await Self.expect([.closed], from: pane)
    }

    @Test func theBrowserIsToldWhenTheTerminalEndsOrCannotOpen() async throws {
        let pane = FakeRemotePane()
        let ended = try await Self.channel { _, _ in pane }
        pane.output.yield(Data("bye".utf8))
        pane.output.finish()
        #expect(try await Self.frame(.binary, from: ended) == "bye")
        _ = try await Self.frame(.connectionClose, from: ended)
        _ = try await Self.eventually("close") { ended.isActive ? nil : true }

        let failed = try await Self.channel { _, _ in throw Unreachable() }
        _ = try await Self.frame(.text, containing: "session unavailable", from: failed)
        _ = try await Self.eventually("close") { failed.isActive ? nil : true }
    }
}

#if os(macOS)
@Suite("WebServer - remote worktree endpoints", .serialized)
struct WebRemoteWorktreeEndpointTests {
    private static func row(_ path: String) -> WorktreePanes {
        WorktreePanes(path: path, displayName: path, repoDisplayName: "repo", displayBranch: "b", state: .running,
                      isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil)
    }

    private static let project = ProjectMerge.merge(
        [SidebarProject(id: "p", repositoryID: "/r", name: "app")], availability: { _ in .reachable }, localDeviceID: nil
    ).map(WebProject.init)[0]

    private static let theme = WebTheme(isDark: true, background: "#282c34", foreground: "#ffffff", sidebar: "#373b43", selected: "#575a62",
                                        raised: "#3c4047", code: "#1c2028", accent: "#81a2be", userBubble: "#81a2be",
                                        userBubbleText: "#14171f", palette: [], fontFamilies: ["Menlo"])

    private static func withServer(
        remote: WebRemoteWorktrees, allowed: Bool = true, _ body: (Int) async throws -> Void
    ) async throws {
        let config = WebServer.Config(
            port: 0, zmxExecutable: URL(fileURLWithPath: "/dev/null"), zmxDir: URL(fileURLWithPath: "/tmp"),
            worktreePanesProvider: { [row("/local")] }, relayedWorktreePanesProvider: { [row("relay-worktree-1")] },
            remoteWorktrees: remote, projectsProvider: { [project] }, themeProvider: { theme })
        let server = WebServer(config: config, auth: .init(isAllowed: { _ in allowed }),
                               bindAddresses: ["127.0.0.1"], tlsProvider: try makeTestTLSProvider())
        try await server.startAsync()
        guard case let .listening(_, port) = server.status else { throw NSError(domain: "test", code: 1) }
        do { try await body(port) } catch { await server.stopAsync(); throw error }
        await server.stopAsync()
    }

    @Test("@spec WEB-12.2: When the web client asks for worktrees, the application shall append the worktrees on connected Macs and the cloud agents to its own, and shall send older clients only the rows they can open.")
    func rowsForTheWebClient() async throws {
        if skipInCI() { return }
        let remote = WebRemoteWorktrees(rows: { [Self.row("relay-worktree-1"), Self.row("graftty-cloud://host/agent")] })
        try await Self.withServer(remote: remote) { port in
            let expected: [String?: [String]] = [
                nil: ["/local"],
                RemoteWorktreeFeatures.oneHopRelay: ["/local", "relay-worktree-1"],
                RemoteWorktreeFeatures.webSidebar: ["/local", "relay-worktree-1", "graftty-cloud://host/agent"],
            ]
            for (feature, paths) in expected {
                var request = URLRequest(url: URL(string: "https://localhost:\(port)/worktrees/panes")!)
                request.setValue(feature, forHTTPHeaderField: RemoteWorktreeFeatures.headerName)
                let (data, _) = try await trustAllData(for: request)
                #expect(try JSONDecoder().decode([WorktreePanes].self, from: data).map(\.path) == paths)
            }
        }
    }

    @Test(arguments: [true, false]) func projectsAndThemeAreForTheOwnerOnly(allowed: Bool) async throws {
        if skipInCI() { return }
        try await Self.withServer(remote: WebRemoteWorktrees(), allowed: allowed) { port in
            let (data, response) = try await trustAllData(for: URLRequest(url: URL(string: "https://localhost:\(port)/projects")!))
            #expect((response as? HTTPURLResponse)?.statusCode == (allowed ? 200 : 403))
            if allowed { #expect(try JSONDecoder().decode([WebProject].self, from: data) == [Self.project]) }
            let (colors, answer) = try await trustAllData(for: URLRequest(url: URL(string: "https://localhost:\(port)/theme")!))
            #expect((answer as? HTTPURLResponse)?.statusCode == (allowed ? 200 : 403))
            if allowed { #expect(try JSONDecoder().decode(WebTheme.self, from: colors) == Self.theme) }
        }
    }

    @Test("@spec WEB-12.14: When a browser splits one terminal message into several WebSocket frames, as Chromium does for a large paste, the application shall deliver the whole message as one input, and if the frames do not form a message, then it shall close the connection.")
    func aLargePasteArrivesWhole() async throws {
        if skipInCI() { return }
        let pane = FakeRemotePane()
        let remote = WebRemoteWorktrees(hasTerminal: { _ in true }, openTerminal: { _, _ in pane })
        try await Self.withServer(remote: remote) { port in
            let browser = try await FrameClient(try await fixtureWebSocketRequest(port: port, sessionName: "relay-pane-1"), port: port)
            defer { browser.connection.cancel() }
            let id = DisplayClientID("browser")
            for envelope in [
                WebControlEnvelope.hello(clientID: id, kind: .web, role: .interactive, visible: true, cols: 80, rows: 24),
                .takeControl(clientID: id, kind: .web, cols: 100, rows: 30),
            ] {
                browser.send(.text, Data(envelope.encoded().utf8))
            }
            let parts = ["a", "b", "c"].map { String(repeating: $0, count: 70_000) }
            browser.send(.binary, Data(parts[0].utf8), isLast: false)
            browser.send(.continuation, Data(parts[1].utf8), isLast: false)
            browser.send(.continuation, Data(parts[2].utf8))
            browser.send(.binary, Data("\r".utf8))
            let whole: [FakeRemotePane.Event] = [.resize(100, 30), .input(parts.joined()), .input("\r")]
            #expect(await Self.settled(pane, count: whole.count) == whole)

            browser.send(.continuation, Data("stray".utf8))
            #expect(await Self.settled(pane, count: whole.count + 1) == whole + [.closed])
        }
    }

    /// The pane's events once there are `count`, or whatever came within five seconds.
    private static func settled(_ pane: FakeRemotePane, count: Int) async -> [FakeRemotePane.Event] {
        let deadline = ContinuousClock.now + .seconds(5)
        while pane.events.count < count, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return pane.events
    }

    /// Writes WebSocket frames one by one. URLSession sends each message as a single frame.
    private struct FrameClient {
        let connection: NWConnection

        /// Returns once the server has begun to answer the upgrade request.
        init(_ request: URLRequest, port: Int) async throws {
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { $2(true) }, .global())
            let connection = NWConnection(host: "127.0.0.1", port: .init(integerLiteral: UInt16(port)),
                                          using: NWParameters(tls: tls))
            self.connection = connection
            var head = "GET \(request.url!.path)?\(request.url!.query!) HTTP/1.1\r\nHost: localhost:\(port)\r\n"
            head += "Connection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: AAAAAAAAAAAAAAAAAAAAAA==\r\n"
            for (name, value) in request.allHTTPHeaderFields ?? [:] { head += "\(name): \(value)\r\n" }
            connection.start(queue: .global())
            connection.send(content: Data("\(head)\r\n".utf8), completion: .idempotent)
            let answer: Data? = try await withCheckedThrowingContinuation { answered in
                connection.receive(minimumIncompleteLength: 12, maximumLength: 4096) { data, _, _, error in
                    if let error { answered.resume(throwing: error) } else { answered.resume(returning: data) }
                }
            }
            try #require(String(decoding: answer ?? Data(), as: UTF8.self).hasPrefix("HTTP/1.1 101"))
            Self.answerClose(on: connection)
        }

        /// Reads until the server closes, then closes too. TLS holds the server's side open for that answer.
        private static func answerClose(on connection: NWConnection) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, isComplete, error in
                if isComplete || error != nil { connection.cancel() } else { answerClose(on: connection) }
            }
        }

        func send(_ opcode: WebSocketOpcode, _ payload: Data, isLast: Bool = true) {
            var frame = Data([(isLast ? 0x80 : 0) | UInt8(webSocketOpcode: opcode), 0x80 | 127])
            withUnsafeBytes(of: UInt64(payload.count).bigEndian) { frame.append(contentsOf: $0) }
            // A client must mask its frames. A zero key leaves the payload as it is.
            frame.append(contentsOf: [0, 0, 0, 0])
            connection.send(content: frame + payload, completion: .idempotent)
        }
    }

    @Test("@spec WEB-12.3: If a request for a remote terminal lacks the page's credential or origin, comes from another user, or names a terminal that no connected Mac offers, then the application shall refuse it without contacting the other Mac.")
    func remoteTerminalsKeepEveryCheck() async throws {
        if skipInCI() { return }
        let opened = AsyncStream<String>.makeStream()
        let remote = WebRemoteWorktrees(hasTerminal: { $0 == "relay-pane-1" }, openTerminal: { name, _ in
            opened.continuation.yield(name)
            let pane = FakeRemotePane()
            pane.output.yield(Data("hello".utf8))
            return pane
        })
        func refuses(_ request: URLRequest) async throws {
            try await withTrustAllSession { session in
                let socket = session.webSocketTask(with: request)
                socket.resume()
                await #expect(throws: (any Error).self) { _ = try await socket.receive() }
            }
        }
        try await Self.withServer(remote: remote) { port in
            try await refuses(try await fixtureWebSocketRequest(port: port, sessionName: "relay-pane-2"))
            var anonymous = try await fixtureWebSocketRequest(port: port, sessionName: "relay-pane-1")
            anonymous.setValue("graftty", forHTTPHeaderField: "Sec-WebSocket-Protocol")
            try await refuses(anonymous)
            var foreign = try await fixtureWebSocketRequest(port: port, sessionName: "relay-pane-1")
            foreign.setValue("https://example.com", forHTTPHeaderField: "Origin")
            try await refuses(foreign)

            let request = try await fixtureWebSocketRequest(port: port, sessionName: "relay-pane-1")
            try await withTrustAllSession { session in
                let socket = session.webSocketTask(with: request)
                socket.resume()
                while true {
                    guard case .data(let data) = try await socket.receive() else { continue }
                    #expect(data == Data("hello".utf8))
                    break
                }
                socket.cancel(with: .normalClosure, reason: nil)
            }
        }
        try await Self.withServer(remote: remote, allowed: false) { port in
            var request = URLRequest(url: URL(string: "wss://localhost:\(port)/ws?session=relay-pane-1")!)
            request.setValue("https://localhost:\(port)", forHTTPHeaderField: "Origin")
            request.setValue("graftty, graftty-auth.none", forHTTPHeaderField: "Sec-WebSocket-Protocol")
            try await refuses(request)
        }
        opened.continuation.finish()
        var names: [String] = []
        for await name in opened.stream { names.append(name) }
        #expect(names == ["relay-pane-1"])
    }
}
#endif
