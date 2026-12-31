import Testing
import Foundation
@testable import GrafttyKit
import GrafttyProtocol
import NIOCore
import NIOEmbedded
import NIOHTTP1

@Suite("WebServer — auth gate", .serialized)
struct WebServerAuthTests {

    private static func makeConfig(port: Int = 0) -> WebServer.Config {
        WebServer.Config(
            port: port,
            zmxExecutable: URL(fileURLWithPath: "/dev/null"),
            zmxDir: URL(fileURLWithPath: "/tmp")
        )
    }

    @Test func deniedRequestReturns403() async throws {
        let server = WebServer(
            config: Self.makeConfig(),
            auth: WebServer.AuthPolicy(isAllowed: { _ in false }),
            bindAddresses: ["127.0.0.1"],
            tlsProvider: try makeTestTLSProvider()
        )
        try server.start()
        defer { server.stop() }
        guard case let .listening(_, port) = server.status else {
            Issue.record("server not listening"); return
        }
        let (_, response) = try await trustAllData(from: URL(string: "https://localhost:\(port)/")!)
        let http = response as! HTTPURLResponse
        #expect(http.statusCode == 403)
    }

    @Test("@spec WEB-6.3: When the bundled web client requests a WebSocket credential, the application shall issue it only to an authorized peer with any required browser approval using the configured host and the Graftty request header, and shall send the credential with Cache-Control: no-store.")
    func webSocketCredentialRequiresAuthorizedRequest() async throws {
        let server = WebServer(
            config: Self.makeConfig(),
            auth: .init(isAllowed: { _ in true }),
            bindAddresses: ["127.0.0.1"],
            tlsProvider: try makeTestTLSProvider()
        )
        try server.start()
        defer { server.stop() }
        guard case let .listening(_, port) = server.status else {
            Issue.record("server not listening"); return
        }

        let url = URL(string: "https://localhost:\(port)/ws-token")!
        let (_, missingHeader) = try await trustAllData(from: url)
        #expect((missingHeader as? HTTPURLResponse)?.statusCode == 403)

        var request = URLRequest(url: url)
        request.setValue("1", forHTTPHeaderField: "X-Graftty-Request")
        let (body, response) = try await trustAllData(for: request)
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 200)
        #expect(http.value(forHTTPHeaderField: "Cache-Control") == "no-store")
        #expect(body.count == 43)
    }

    @Test("@spec WEB-2.6: When a client sends a POST request, the application shall require the configured Host and HTTPS Origin, same-origin fetch metadata, the Graftty request header, and an application/json content type before invoking a route.")
    func postRequiresSameOriginJSONRequest() async throws {
        let server = WebServer(
            config: Self.makeConfig(),
            auth: .init(isAllowed: { _ in true }),
            bindAddresses: ["127.0.0.1"],
            tlsProvider: try makeTestTLSProvider()
        )
        try server.start()
        defer { server.stop() }
        guard case let .listening(_, port) = server.status else {
            Issue.record("server not listening"); return
        }

        let url = URL(string: "https://localhost:\(port)/worktrees")!
        for (header, value, status) in [
            ("X-Graftty-Request", nil, 403),
            ("Origin", "https://other.example.test", 403),
            ("Sec-Fetch-Site", nil, 403),
            ("Content-Type", "text/plain", 415)
        ] {
            var request = fixtureJSONPost(to: url)
            request.setValue(value, forHTTPHeaderField: header)
            request.httpBody = Data("{}".utf8)
            let (_, response) = try await trustAllData(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == status, "Fixture header: \(header)")
        }
    }

    @Test("@spec WEB-2.9: When the head of a request arrives, the application shall authorize its peer, shall stop reading a body larger than 64 KiB until the peer is allowed, and shall let an allowed peer that keeps sending finish after the deadline for pending connections.")
    func allowedPeerMayUploadPastThePendingDeadline() async throws {
        let server = WebServer(
            config: .init(
                port: 0,
                zmxExecutable: URL(fileURLWithPath: "/dev/null"),
                zmxDir: URL(fileURLWithPath: "/tmp"),
                worktreeCreator: { _ in .success(.init(sessionName: "s", worktreePath: "/tmp/wt")) }
            ),
            auth: .init(isAllowed: { _ in true }),
            bindAddresses: ["127.0.0.1"],
            tlsProvider: try makeTestTLSProvider()
        )
        server.preAuthDeadlineForTests = .seconds(1)
        try server.start()
        defer { server.stop() }
        guard case let .listening(_, port) = server.status else {
            Issue.record("server not listening"); return
        }

        let body = try JSONEncoder().encode(WebServer.CreateWorktreeRequest(
            repoPath: "/tmp/repo", worktreeName: "feature-x", branchName: "feature-x"
        ))
        var input: InputStream?
        var output: OutputStream?
        Stream.getBoundStreams(withBufferSize: 64 * 1024, inputStream: &input, outputStream: &output)
        var request = fixtureJSONPost(to: URL(string: "https://localhost:\(port)/worktrees")!)
        request.httpBodyStream = input
        nonisolated(unsafe) let upload = try #require(output)
        let slowPhone = Task.detached {
            upload.open()
            defer { upload.close() }
            for part in [body.prefix(10), body.dropFirst(10)] {
                _ = part.withUnsafeBytes { upload.write($0.bindMemory(to: UInt8.self).baseAddress!, maxLength: part.count) }
                try await Task.sleep(for: .milliseconds(1500))
            }
        }
        defer { slowPhone.cancel() }
        let (_, response) = try await trustAllData(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
    }

    @Test(arguments: [true, false])
    func bodyWaitsUntilItsPeerIsKnown(allowed: Bool) async throws {
        let decision = AsyncStream<Bool>.makeStream()
        let handler = WebServer.HTTPHandler(
            config: Self.makeConfig(),
            auth: .init(isAllowed: { _ in
                for await decided in decision.stream { return decided }
                return false
            }),
            expectedHost: "localhost", credential: .init()
        )
        let channel = NIOAsyncTestingChannel()
        try await channel.pipeline.addHandler(handler)
        try await channel.connect(to: .init(ipAddress: "127.0.0.1", port: 1))
        @Sendable func reads() -> Bool? {
            channel.options.last { $0.option is ChannelOptions.Types.AutoReadOption }?.value as? Bool
        }
        let head = HTTPRequestHead(version: .http1_1, method: .POST, uri: "/worktrees")
        let part = ByteBuffer(repeating: UInt8(ascii: " "), count: 40 * 1024)
        try await channel.writeInbound(HTTPServerRequestPart.head(head))
        try await channel.writeInbound(HTTPServerRequestPart.body(part))
        #expect(reads() != false, "A body within the ordinary limit does not wait")
        try await channel.writeInbound(HTTPServerRequestPart.body(part))
        #expect(reads() == false, "An unknown peer must not fill memory")

        decision.continuation.yield(allowed)
        for _ in 0..<200 where reads() != true { try await Task.sleep(for: .milliseconds(10)) }
        #expect(reads() == true)
        let kept = try await channel.eventLoop.submit { handler.currentRequestBody.count }.get()
        #expect(kept == (allowed ? 80 * 1024 : 0))
        _ = try? await channel.finish()
    }

    @Test func connectionCapRejectsANewConnectionUntilASlotCloses() async throws {
        let providerEntered = AsyncStream<Void>.makeStream()
        let providerRelease = AsyncStream<Void>.makeStream()
        let server = WebServer(
            config: .init(
                port: 0,
                zmxExecutable: URL(fileURLWithPath: "/dev/null"),
                zmxDir: URL(fileURLWithPath: "/tmp"),
                sessionsProvider: {
                    providerEntered.continuation.yield(())
                    for await _ in providerRelease.stream {}
                    return []
                }
            ),
            auth: .init(isAllowed: { _ in true }),
            bindAddresses: ["127.0.0.1"],
            tlsProvider: try makeTestTLSProvider()
        )
        // The per-peer cap leaves room for the second connection, so the
        // listener must refuse it due to the total connection cap.
        server.connectionLimitForTests = .init(maximum: 1, pendingPerPeer: 2)
        try server.start()
        defer { server.stop() }
        guard case let .listening(_, port) = server.status else {
            Issue.record("server not listening"); return
        }

        let root = URL(string: "https://localhost:\(port)/")!
        let pendingRequest = Task {
            defer { providerEntered.continuation.finish() }
            return try await trustAllData(from: root.appendingPathComponent("sessions"))
        }
        defer {
            providerRelease.continuation.finish()
            pendingRequest.cancel()
        }
        var entries = providerEntered.stream.makeAsyncIterator()
        _ = try #require(await entries.next())
        do {
            _ = try await trustAllData(from: root)
            Issue.record("The listener accepted a connection beyond the configured limit")
        } catch is URLError {
            // The listener closed the connection before it could answer HTTP.
        }
        providerRelease.continuation.finish()
        let (_, released) = try await pendingRequest.value
        #expect((released as? HTTPURLResponse)?.statusCode == 200)
        for _ in 0..<10 {
            if let (_, subsequent) = try? await trustAllData(from: root) {
                #expect((subsequent as? HTTPURLResponse)?.statusCode == 200)
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("The listener did not release the closed connection's slot")
    }

    @Test func deniedSessionsRequestReturns403WithoutCallingProvider() async throws {
        let probe = SessionsProviderProbe()
        let server = WebServer(
            config: WebServer.Config(
                port: 0,
                zmxExecutable: URL(fileURLWithPath: "/dev/null"),
                zmxDir: URL(fileURLWithPath: "/tmp"),
                sessionsProvider: { await probe.sessions() }
            ),
            auth: WebServer.AuthPolicy(isAllowed: { _ in false }),
            bindAddresses: ["127.0.0.1"],
            tlsProvider: try makeTestTLSProvider()
        )
        try server.start()
        defer { server.stop() }
        guard case let .listening(_, port) = server.status else {
            Issue.record("server not listening"); return
        }
        let (_, response) = try await trustAllData(
            from: URL(string: "https://localhost:\(port)/sessions")!
        )
        let http = response as! HTTPURLResponse
        #expect(http.statusCode == 403)
        #expect(await probe.callCount == 0)
    }

    @Test("""
    @spec WEB-5.4: When a client requests `GET /sessions`, the application shall respond with a JSON array of the currently-running sessions, one entry per live pane across all running worktrees, with fields `name` (the zmx session name derived per `ZMX-2.1`), `worktreePath`, `repoDisplayName`, and `worktreeDisplayName`. The bundled client's root page (`/`) shall fetch this endpoint and render a clickable picker grouped by `repoDisplayName`, so a user who visits the server's root URL without a session query gets a functional entry point rather than a bare "no session" placeholder. Private access requires Tailscale owner authorization. The temporary gateway requires WEB-2.11.
    """)
    func sessionsEndpointReturnsJSONFromProvider() async throws {
        let expected = [
            SessionInfo(
                name: "graftty-alpha",
                worktreePath: "/repos/alpha",
                repoDisplayName: "alpha",
                worktreeDisplayName: "main"
            ),
            SessionInfo(
                name: "graftty-beta",
                worktreePath: "/repos/beta/.worktrees/feature",
                repoDisplayName: "beta",
                worktreeDisplayName: "feature"
            ),
        ]
        let server = WebServer(
            config: WebServer.Config(
                port: 0,
                zmxExecutable: URL(fileURLWithPath: "/dev/null"),
                zmxDir: URL(fileURLWithPath: "/tmp"),
                sessionsProvider: { expected }
            ),
            auth: WebServer.AuthPolicy(isAllowed: { _ in true }),
            bindAddresses: ["127.0.0.1"],
            tlsProvider: try makeTestTLSProvider()
        )
        try server.start()
        defer { server.stop() }
        guard case let .listening(_, port) = server.status else {
            Issue.record("server not listening"); return
        }
        let (data, response) = try await trustAllData(
            from: URL(string: "https://localhost:\(port)/sessions")!
        )
        let http = response as! HTTPURLResponse
        #expect(http.statusCode == 200)
        #expect(http.value(forHTTPHeaderField: "Content-Type") == "application/json; charset=utf-8")
        #expect(http.value(forHTTPHeaderField: "Cache-Control") == "no-store")
        let decoded = try JSONDecoder().decode([SessionInfo].self, from: data)
        #expect(decoded == expected)
    }

    @Test("@spec WEB-3.1: The application shall serve a single static page at `/` (and `/index.html`) that bootstraps the bundled web client.")
    func staticIndexRoutesServeHTML() async throws {
        let server = WebServer(
            config: Self.makeConfig(),
            auth: WebServer.AuthPolicy(isAllowed: { _ in true }),
            bindAddresses: ["127.0.0.1"],
            tlsProvider: try makeTestTLSProvider()
        )
        try server.start()
        defer { server.stop() }
        guard case let .listening(_, port) = server.status else {
            Issue.record("server not listening"); return
        }
        let (data, response) = try await trustAllData(from: URL(string: "https://localhost:\(port)/")!)
        let http = response as! HTTPURLResponse
        #expect(http.statusCode == 200)
        #expect(http.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("text/html") == true)
        #expect(http.value(forHTTPHeaderField: "Content-Security-Policy")?.contains("wss://localhost:\(port)") == true)
        let html = String(data: data, encoding: .utf8) ?? ""
        #expect(html.contains("<div id=\"root\">"))

        let (explicitData, explicitResponse) = try await trustAllData(
            from: URL(string: "https://localhost:\(port)/index.html")!
        )
        let explicitHTTP = explicitResponse as! HTTPURLResponse
        #expect(explicitHTTP.statusCode == 200)
        #expect(explicitHTTP.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("text/html") == true)
        let explicitHTML = String(data: explicitData, encoding: .utf8) ?? ""
        #expect(explicitHTML.contains("<div id=\"root\">"))
    }

    @Test("""
    @spec WEB-3.2: When a client requests a path outside the API and bundled asset routes, the application shall serve `index.html` with `Content-Type: text/html; charset=utf-8` so the web client can resolve routes such as `/session/<name>`.
    """)
    func spaFallbackServesIndexForUnknownPath() async throws {
        let server = WebServer(
            config: Self.makeConfig(),
            auth: WebServer.AuthPolicy(isAllowed: { _ in true }),
            bindAddresses: ["127.0.0.1"],
            tlsProvider: try makeTestTLSProvider()
        )
        try server.start()
        defer { server.stop() }
        guard case let .listening(_, port) = server.status else {
            Issue.record("server not listening"); return
        }
        let (data, response) = try await trustAllData(
            from: URL(string: "https://localhost:\(port)/session/whatever")!
        )
        let http = response as! HTTPURLResponse
        #expect(http.statusCode == 200)
        #expect(http.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("text/html") == true)
        let body = String(data: data, encoding: .utf8) ?? ""
        #expect(body.contains("<div id=\"root\">"), "SPA fallback should serve index.html body")
    }

    @Test func wsPathReturns404WithoutUpgradeHeader() async throws {
        let server = WebServer(
            config: Self.makeConfig(),
            auth: WebServer.AuthPolicy(isAllowed: { _ in true }),
            bindAddresses: ["127.0.0.1"],
            tlsProvider: try makeTestTLSProvider()
        )
        try server.start()
        defer { server.stop() }
        guard case let .listening(_, port) = server.status else {
            Issue.record("server not listening"); return
        }
        let (_, response) = try await trustAllData(
            from: URL(string: "https://localhost:\(port)/ws")!
        )
        let http = response as! HTTPURLResponse
        #expect(http.statusCode == 404, "/ws without Upgrade must NOT fall through to index.html")
    }

    @Test("""
    @spec REMOTE-5.1: When a private client requests a WebSocket upgrade to `/ws`, the application shall check Tailscale peer authorization even if the client has a valid WebSocket credential.
    """)
    func wsUpgradeRejectedWhenAuthDenies() async throws {
        let peer = PeerPermission()
        let sessionName = "registered-pane"
        let server = WebServer(
            config: .init(
                port: 0,
                zmxExecutable: URL(fileURLWithPath: "/dev/null"),
                zmxDir: URL(fileURLWithPath: "/tmp"),
                registeredSessionProvider: { $0 == sessionName ? .init(worktreePath: "/tmp") : nil },
                sessionSpawnProvider: { _ in
                    Issue.record("A denied peer reached spawn preparation")
                    return nil
                }
            ),
            auth: WebServer.AuthPolicy(isAllowed: { _ in await peer.allowed }),
            bindAddresses: ["127.0.0.1"],
            tlsProvider: try makeTestTLSProvider()
        )
        try server.start()
        defer { server.stop() }
        guard case let .listening(_, port) = server.status else {
            Issue.record("server not listening"); return
        }

        let request = try await fixtureWebSocketRequest(port: port, sessionName: sessionName)
        await peer.revoke()
        #expect(await Self.upgradeStatus(for: request) == 403)
    }

    @Test("@spec WEB-3.3: When a private client requests a WebSocket upgrade to /ws, the application shall require the configured Host and HTTPS Origin, a valid WebSocket credential, Tailscale peer authorization, and a registered pane before starting its terminal attachment.")
    func wsUpgradeRequiresConfiguredOriginAndCredential() async throws {
        let sessionName = "registered-pane"
        let server = WebServer(
            config: .init(
                port: 0,
                zmxExecutable: URL(fileURLWithPath: "/dev/null"),
                zmxDir: URL(fileURLWithPath: "/tmp"),
                registeredSessionProvider: { $0 == sessionName ? .init(worktreePath: "/tmp") : nil },
                sessionSpawnProvider: { _ in
                    Issue.record("An invalid handshake reached spawn preparation")
                    return nil
                }
            ),
            auth: .init(isAllowed: { _ in true }),
            bindAddresses: ["127.0.0.1"],
            tlsProvider: try makeTestTLSProvider()
        )
        try server.start()
        defer { server.stop() }
        guard case let .listening(_, port) = server.status else {
            Issue.record("server not listening"); return
        }

        let valid = try await fixtureWebSocketRequest(port: port, sessionName: sessionName)
        for (header, value) in [
            ("Origin", nil),
            ("Origin", "https://other.example.test"),
            ("Host", "other.example.test:\(port)"),
            ("Sec-WebSocket-Protocol", nil),
            ("Sec-WebSocket-Protocol", "graftty, graftty-auth.invalid")
        ] {
            var request = valid
            request.setValue(value, forHTTPHeaderField: header)
            #expect(await Self.upgradeStatus(for: request) == 403, "Fixture header: \(header)")
        }
    }

    @Test func wsUpgradeRejectsAnUnregisteredPaneBeforePreparingSpawn() async throws {
        let server = WebServer(
            config: .init(
                port: 0,
                zmxExecutable: URL(fileURLWithPath: "/dev/null"),
                zmxDir: URL(fileURLWithPath: "/tmp"),
                sessionSpawnProvider: { _ in
                    Issue.record("An unregistered pane reached spawn preparation")
                    return nil
                }
            ),
            auth: .init(isAllowed: { _ in true }),
            bindAddresses: ["127.0.0.1"],
            tlsProvider: try makeTestTLSProvider()
        )
        try server.start()
        defer { server.stop() }
        guard case let .listening(_, port) = server.status else {
            Issue.record("server not listening"); return
        }

        let request = try await fixtureWebSocketRequest(port: port, sessionName: "fixture-unregistered")
        #expect(await Self.upgradeStatus(for: request) == 403)
    }

    private static func upgradeStatus(for request: URLRequest) async -> Int? {
        let session = trustAllSession()
        defer { session.invalidateAndCancel() }
        let task = session.webSocketTask(with: request)
        task.resume()
        let deadline = Task {
            try await Task.sleep(for: .seconds(3))
            task.cancel(with: .goingAway, reason: nil)
        }
        defer { deadline.cancel() }
        // Check the HTTP status even when receiving a WebSocket frame fails.
        _ = try? await task.receive()
        return (task.response as? HTTPURLResponse)?.statusCode
    }

    @Test func servesAppJS() async throws {
        let server = WebServer(
            config: Self.makeConfig(),
            auth: WebServer.AuthPolicy(isAllowed: { _ in true }),
            bindAddresses: ["127.0.0.1"],
            tlsProvider: try makeTestTLSProvider()
        )
        try server.start()
        defer { server.stop() }
        guard case let .listening(_, port) = server.status else {
            Issue.record("server not listening"); return
        }
        let (data, response) = try await trustAllData(
            from: URL(string: "https://localhost:\(port)/app.js")!
        )
        let http = response as! HTTPURLResponse
        #expect(http.statusCode == 200)
        #expect(http.value(forHTTPHeaderField: "Content-Type") == "application/javascript; charset=utf-8")
        #expect(data.count > 100)
    }

    /// Regression for `bug-web-content-length-mismatch`: serving a large
    /// bundled asset like `app.js` (~318KB) must deliver the full declared
    /// `Content-Length` of bytes, all the way to EOF on a raw TCP read.
    /// The original server closed the channel immediately after
    /// `writeAndFlush` without waiting on the flush promise, so TCP send
    /// buffers that couldn't hold the whole body in one shot led Chrome
    /// to surface `ERR_CONTENT_LENGTH_MISMATCH`.
    #if false
    // TODO: rewrite over TLS (WEB-3.6 regression still needs coverage via
    // rawHTTPSGet using NWConnection + NWProtocolTLS). The original raw-
    // socket helper bypassed URLSession to reliably back up the server's
    // TCP send queue and catch the close-before-flush race; an HTTPS
    // rewrite needs the same byte-level control after the TLS handshake.
    @Test func appJSRawReadMatchesContentLength() async throws {}
    #endif

    @Test func appJSBodyLengthMatchesContentLength() async throws {
        let server = WebServer(
            config: Self.makeConfig(),
            auth: WebServer.AuthPolicy(isAllowed: { _ in true }),
            bindAddresses: ["127.0.0.1"],
            tlsProvider: try makeTestTLSProvider()
        )
        try server.start()
        defer { server.stop() }
        guard case let .listening(_, port) = server.status else {
            Issue.record("server not listening"); return
        }
        let expected = try WebStaticResources.asset(for: "/app.js").data.count
        var identityRequest = URLRequest(url: URL(string: "https://localhost:\(port)/app.js")!)
        identityRequest.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (data, response) = try await trustAllData(for: identityRequest)
        let http = response as! HTTPURLResponse
        #expect(http.statusCode == 200)
        #expect(http.value(forHTTPHeaderField: "Content-Length") == "\(expected)")
        #expect(data.count == expected,
                "expected full \(expected) bytes, got \(data.count) — content-length mismatch")

        // Default URLSession advertises gzip; verify compressed wire length + full decoded body.
        let (gzipDecoded, gzipResponse) = try await trustAllData(
            from: URL(string: "https://localhost:\(port)/app.js")!
        )
        let gzipHTTP = gzipResponse as! HTTPURLResponse
        #expect(gzipHTTP.statusCode == 200)
        #expect(gzipHTTP.value(forHTTPHeaderField: "Content-Encoding") == "gzip")
        let wireLength = try #require(gzipHTTP.value(forHTTPHeaderField: "Content-Length").flatMap(Int.init))
        #expect(wireLength < expected)
        #expect(gzipDecoded.count == expected)
    }

    @Test func certHotSwap_newConnectionsUseNewContext() async throws {
        let provider = try makeTestTLSProvider()
        let server = WebServer(
            config: Self.makeConfig(),
            auth: WebServer.AuthPolicy(isAllowed: { _ in true }),
            bindAddresses: ["127.0.0.1"],
            tlsProvider: provider
        )
        try server.start()
        defer { server.stop() }
        guard case let .listening(_, port) = server.status else {
            Issue.record("server not listening"); return
        }
        let session = trustAllSession()
        defer { session.invalidateAndCancel() }
        let (_, r1) = try await session.data(
            from: URL(string: "https://localhost:\(port)/")!
        )
        #expect((r1 as! HTTPURLResponse).statusCode == 200)

        // Swap in a freshly-built context for the same cert bytes and
        // confirm a new request still works (old context is released,
        // new context is picked up on the next accept).
        provider.swap(try makeTestTLSContext())
        let (_, r2) = try await session.data(
            from: URL(string: "https://localhost:\(port)/")!
        )
        #expect((r2 as! HTTPURLResponse).statusCode == 200)
    }
}

private actor PeerPermission {
    private(set) var allowed = true

    func revoke() { allowed = false }
}

private actor SessionsProviderProbe {
    private var calls = 0

    var callCount: Int { calls }

    func sessions() -> [SessionInfo] {
        calls += 1
        return []
    }
}
