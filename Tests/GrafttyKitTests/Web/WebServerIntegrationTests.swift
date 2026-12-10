import Testing
import Foundation
@testable import GrafttyKit
import GrafttyProtocol

@Suite("WebServer — integration (requires vendored zmx)")
struct WebServerIntegrationTests {

    /// Allocate an isolated ZMX_DIR under `/tmp` (see
    /// `ZmxSurvivalIntegrationTests.withScopedZmxDir` for why `/tmp` rather
    /// than `NSTemporaryDirectory()` — the 104-byte Unix-socket path limit).
    private static func scopedZmxDir() throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp")
            .appendingPathComponent("zmx-web-it-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("@spec WEB-3.8: While a client uses the browser WebSocket transport, the application shall assign it the web display client kind regardless of client declarations.")
    func webSocketAttachesAsWebAndOutlivesTheAuthorizationDeadline() async throws {
        let root = URL(fileURLWithPath: "/tmp")
            .appendingPathComponent("zmx-web-cwd-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let worktree = root.appendingPathComponent("repo/.worktrees/feature", isDirectory: true)
        let zmxDir = root.appendingPathComponent("zmx", isDirectory: true)
        let fakeZmx = root.appendingPathComponent("zmx-fake")
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: zmxDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let expectedCwds = [worktree.path, "/private\(worktree.path)"]

        try """
        #!/bin/sh
        printf 'cwd:%s\\n' "$PWD"
        sleep 3
        printf 'after-authorization-deadline\\n'
        sleep 1
        """.write(to: fakeZmx, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeZmx.path)

        let sessionName = "graftty-cwd-test"
        let ownershipStore = SessionDisplayOwnershipStore()
        let server = WebServer(
            config: WebServer.Config(
                port: 0,
                zmxExecutable: fakeZmx,
                zmxDir: zmxDir,
                registeredSessionProvider: { requested in
                    requested == sessionName ? .init(worktreePath: worktree.path) : nil
                },
                displayOwnershipStore: ownershipStore
            ),
            auth: WebServer.AuthPolicy(isAllowed: { _ in true }),
            bindAddresses: ["127.0.0.1"],
            tlsProvider: try makeTestTLSProvider()
        )
        server.preAuthDeadlineForTests = .seconds(2)
        try server.start()
        defer { server.stop() }
        guard case let .listening(_, port) = server.status else {
            Issue.record("server not listening"); return
        }

        var request = try await fixtureWebSocketRequest(port: port, sessionName: sessionName)
        request.setValue("ios", forHTTPHeaderField: "X-Graftty-Client-Kind")
        let wsSession = trustAllSession()
        defer { wsSession.invalidateAndCancel() }
        let wsTask = wsSession.webSocketTask(with: request)
        wsTask.resume()
        defer { wsTask.cancel(with: .goingAway, reason: nil) }
        try await Self.claimControl(task: wsTask, clientID: "fixture-web-client", declaredKind: .ios)
        let text = try await Self.readUntil(task: wsTask, marker: "after-authorization-deadline", deadline: 6.0)

        #expect(expectedCwds.contains(where: { text.contains("cwd:\($0)") }),
                "WebSocket zmx attach should start in resolved worktree; saw \(text.count) bytes: \(text)")
        #expect(text.contains("after-authorization-deadline"))
        #expect(ownershipStore.snapshot(sessionName: sessionName).ownerKind == .web)
    }

    /// `WEB-5.6`: The server must handle a client dropping its WebSocket
    /// and then immediately reopening one to the same session name —
    /// which is what the client does on visibility-change or on a
    /// network wobble. The daemon session survives per WEB-4.5; only
    /// the `zmx attach` child is SIGTERM'd, so a second attach to the
    /// same session must succeed.
    ///
    /// Why this test exists: the client's auto-reconnect loop is
    /// worthless if the server can't accept the reconnected socket. We
    /// exercise the reconnect loop in TerminalPane.test.tsx. This test
    /// covers the server-side contract the client relies on.
    @Test("""
    @spec WEB-5.6: When the client's WebSocket closes while the page is mounted and no explicit session-ended message has arrived, the client shall automatically attempt to reconnect to the same `/ws?session=<name>` URL with exponential backoff starting at 500 ms and capped at 8 s, with ±25 % jitter per attempt, keeping the `Terminal` instance and its scrollback alive across reconnects; on `visibilitychange` to `visible`, if the socket is not `OPEN` the client shall reset backoff and reconnect immediately rather than wait out any pending timeout. On each successful `open`, the client shall send a fresh `hello` control frame with its current grid. If the ownership snapshot confirms that client as display owner after reconnect, it shall then publish the current grid with `ownerResize`; reconnecting as a follower shall not resize the remote PTY. Rationale: without this, every transient drop required a full page refresh — a refresh loses the URL-bound session-picker state and visually blanks the terminal for the ~300 ms of wasm re-init. The daemon session surviving per `WEB-4.5` makes reconnection a safe retry rather than a "recreate from scratch" cost.
    """)
    func wsReconnectToSameSessionSucceeds() async throws {
        if skipInCI() { return }
        let zmx = try #require(
            ZmxSurvivalIntegrationTests.vendoredZmx(),
            "zmx is not prepared — run scripts/deps prepare zmx"
        )
        let zmxDir = try Self.scopedZmxDir()
        defer { try? FileManager.default.removeItem(at: zmxDir) }

        let sessionName = "graftty-it\(UUID().uuidString.prefix(6).lowercased())"
        let cwd = FileManager.default.currentDirectoryPath
        let server = WebServer(
            config: WebServer.Config(
                port: 0, zmxExecutable: zmx, zmxDir: zmxDir,
                registeredSessionProvider: { $0 == sessionName ? .init(worktreePath: cwd) : nil }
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

        let request = try await fixtureWebSocketRequest(port: port, sessionName: sessionName)

        // First attach — creates the daemon session.
        let wsSession = trustAllSession()
        defer { wsSession.invalidateAndCancel() }
        let first = wsSession.webSocketTask(with: request)
        first.resume()
        try await Self.claimControl(task: first, clientID: "web-it-first")
        try await first.send(.data(Data("echo ONE\n".utf8)))

        // Drain until we see the marker, then hang up — the server's
        // channelInactive runs SIGTERM on the attach child but leaves
        // the daemon session alive per WEB-4.5.
        _ = try await Self.readUntil(task: first, marker: "ONE", deadline: 8.0)
        first.cancel(with: .goingAway, reason: nil)

        // Give the server a moment to reap the attach child. The
        // daemon session survives; a new WebSocket should be able to
        // re-attach by name.
        try await Task.sleep(nanoseconds: 500_000_000)

        let second = wsSession.webSocketTask(with: request)
        second.resume()
        try await Self.claimControl(task: second, clientID: "web-it-second")
        try await second.send(.data(Data("echo TWO\n".utf8)))
        let text = try await Self.readUntil(task: second, marker: "TWO", deadline: 8.0)
        #expect(text.contains("TWO"),
                "reconnected WebSocket should see its own echo — saw \(text.count) bytes")
        second.cancel(with: .goingAway, reason: nil)

        // Clean up the daemon session so this test doesn't leak state.
        let launcher = ZmxLauncher(executable: zmx, zmxDir: zmxDir)
        launcher.kill(sessionName: sessionName)
    }

    /// Read from a WebSocketTask until `marker` is seen or `deadline`
    /// seconds elapse. Returns the accumulated string (may be partial
    /// at deadline). Extracted so the reconnect test can reuse the same
    /// "wait for echo" pattern the original round-trip test introduced.
    private static func readUntil(
        task: URLSessionWebSocketTask,
        marker: String,
        deadline seconds: Double
    ) async throws -> String {
        let cancelTask = Task {
            try await Task.sleep(for: .seconds(seconds))
            task.cancel(with: .goingAway, reason: nil)
        }
        defer { cancelTask.cancel() }

        var collected = Data()
        while true {
            let msg: URLSessionWebSocketTask.Message
            do {
                msg = try await task.receive()
            } catch {
                break
            }
            switch msg {
            case .data(let d): collected.append(d)
            case .string(let s): collected.append(Data(s.utf8))
            @unknown default: break
            }
            if let s = String(data: collected, encoding: .utf8), s.contains(marker) { break }
        }
        return String(data: collected, encoding: .utf8) ?? ""
    }

    private static func claimControl(
        task: URLSessionWebSocketTask, clientID: String, declaredKind: DisplayClientKind = .web
    ) async throws {
        let id = DisplayClientID(clientID)
        try await task.send(.string(WebControlEnvelope.hello(
            clientID: id,
            kind: declaredKind,
            role: .interactive,
            visible: true,
            cols: 80,
            rows: 24
        ).encoded()))
        try await task.send(.string(WebControlEnvelope.takeControl(
            clientID: id,
            kind: declaredKind,
            cols: 80,
            rows: 24
        ).encoded()))
    }

    @Test func wsEchoRoundTrip() async throws {
        // Skipped in CI until the end-to-end zmx-attach + NIO + URLSession
        // WebSocket path is hardened against environment quirks that
        // manifest on GitHub Actions runners (see PR #14 discussion). The
        // WebServer → WebSession → PtyProcess unit path is covered by
        // WebServerAuthTests + WebStaticResourcesTests + PtyProcessTests.
        //
        // Plain early-return rather than `#require` because Swift Testing
        // treats `#require` failure as a test failure, not a skip.
        if skipInCI() { return }
        let zmx = try #require(
            ZmxSurvivalIntegrationTests.vendoredZmx(),
            "zmx is not prepared — run scripts/deps prepare zmx"
        )
        let zmxDir = try Self.scopedZmxDir()
        defer { try? FileManager.default.removeItem(at: zmxDir) }

        let sessionName = "graftty-it\(UUID().uuidString.prefix(6).lowercased())"
        let cwd = FileManager.default.currentDirectoryPath
        let server = WebServer(
            config: WebServer.Config(
                port: 0, zmxExecutable: zmx, zmxDir: zmxDir,
                registeredSessionProvider: { $0 == sessionName ? .init(worktreePath: cwd) : nil }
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

        let request = try await fixtureWebSocketRequest(port: port, sessionName: sessionName)
        let wsSession = trustAllSession()
        defer { wsSession.invalidateAndCancel() }
        let wsTask = wsSession.webSocketTask(with: request)
        wsTask.resume()

        try await Self.claimControl(task: wsTask, clientID: "web-it-echo")
        try await wsTask.send(.data(Data("echo HELLO_INTEG\n".utf8)))

        // URLSessionWebSocketTask.receive() blocks until a frame arrives —
        // there's no built-in timeout. If `zmx attach` hangs or the PTY
        // produces no output (seen on CI), receive() blocks forever and
        // the per-loop `Date() < deadline` check never runs. Schedule an
        // out-of-band cancel at the deadline so receive() throws and we
        // exit cleanly.
        let cancelTask = Task {
            try? await Task.sleep(nanoseconds: 8 * 1_000_000_000)
            wsTask.cancel(with: .goingAway, reason: nil)
        }
        defer { cancelTask.cancel() }

        var collected = Data()
        while true {
            let msg: URLSessionWebSocketTask.Message
            do {
                msg = try await wsTask.receive()
            } catch {
                break
            }
            switch msg {
            case .data(let d): collected.append(d)
            case .string(let s): collected.append(Data(s.utf8))
            @unknown default: break
            }
            if let s = String(data: collected, encoding: .utf8), s.contains("HELLO_INTEG") { break }
        }
        let text = String(data: collected, encoding: .utf8) ?? ""
        #expect(text.contains("HELLO_INTEG"))

        wsTask.cancel(with: .goingAway, reason: nil)

        // Best-effort clean up the session.
        let launcher = ZmxLauncher(executable: zmx, zmxDir: zmxDir)
        launcher.kill(sessionName: sessionName)
    }
}
