import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

@MainActor
struct WebBrowserApprovalTests {
    private func server(allowed: Bool = true, gate: WebBrowserApproval? = nil) throws -> WebServer {
        WebServer(
            config: .init(port: 0, zmxExecutable: URL(fileURLWithPath: "/dev/null"),
                          zmxDir: URL(fileURLWithPath: "/tmp")),
            auth: .init { _ in allowed }, bindAddresses: ["127.0.0.1"],
            tlsProvider: try makeTestTLSProvider(), localApproval: gate
        )
    }

    @Test("@spec WEB-2.12: When a private Web Access connection comes from the Mac itself, the application shall require both Tailscale owner authorization and a separate Mac browser approval.")
    func localOwnerRequiresApproval() async throws {
        for allowed in [false, true] {
            let gate = WebBrowserApproval()
            let host = try server(allowed: allowed, gate: gate)
            try await host.startAsync()
            defer { host.stop() }
            guard case let .listening(_, port) = host.status else { Issue.record("listener failed"); return }
            var request = URLRequest(url: URL(string: "https://localhost:\(port)/sessions")!)
            let (_, response) = try await trustAllData(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == (allowed ? 401 : 403))
            gate.issue()
            guard case let .waiting(code, _) = gate.status else { Issue.record("expected code"); return }
            let session = try #require(gate.redeem(code))
            request.setValue("Bearer " + session.token, forHTTPHeaderField: "Authorization")
            let (_, approved) = try await trustAllData(for: request)
            #expect((approved as? HTTPURLResponse)?.statusCode == (allowed ? 200 : 403))
        }
    }

    @Test("@spec WEB-2.10: When the Mac preauthorizes a browser, the application shall throttle redemption attempts, accept the code once for eight hours from issue, and expire access at that same deadline or on revocation or stop.")
    func oneUseAndExpiry() async throws {
        let gate = WebBrowserApproval(lifetime: .milliseconds(150))
        gate.issue()
        guard case let .waiting(old, _) = gate.status else { Issue.record("expected code"); return }
        try await Task.sleep(for: .milliseconds(200))
        #expect(gate.redeem(old) == nil)
        gate.issue()
        guard case let .waiting(code, _) = gate.status else { Issue.record("expected code"); return }
        #expect(gate.redeem("wrong") == nil)
        let first = try #require(gate.redeem(code))
        #expect(gate.redeem(code) == nil)
        #expect(gate.accepts(["Bearer " + first.token]))
        #expect(!gate.accepts(["Bearer " + first.token, "Bearer " + first.token]))
        gate.revoke()
        #expect(!gate.accepts(["Bearer " + first.token]))
        gate.issue()
        guard case let .waiting(replacement, _) = gate.status else { Issue.record("expected code"); return }
        #expect(gate.redeem(replacement) != nil)
        #expect(!gate.accepts(["Bearer " + first.token]))
    }

    @Test("@spec WEB-2.11: While a temporary gateway is listening, the application shall bind only loopback TLS, use the selected external HTTPS authority, and require browser approval before any host data, command or socket credential.")
    func gateway() async throws {
        let host = try server(allowed: false)
        #expect(host.temporaryGateway(externalPort: 1234) == nil)
        let gateway = try #require(host.temporaryGateway(externalPort: 8443))
        let gate = try #require(gateway.browserApproval)
        try await gateway.startAsync()
        defer { gateway.stop() }
        guard case let .listening(addresses, port) = gateway.status else { Issue.record("listener failed"); return }
        #expect(addresses == ["127.0.0.1"])
        gate.issue()
        guard case let .waiting(code, _) = gate.status else { Issue.record("expected code"); return }
        func request(_ path: String, token: String? = nil, post: Bool = false) -> URLRequest {
            let url = URL(string: "https://localhost:\(port)\(path)")!
            var request = post ? fixtureJSONPost(to: url) : URLRequest(url: url)
            request.setValue("localhost:8443", forHTTPHeaderField: "Host")
            request.setValue("https://localhost:8443", forHTTPHeaderField: "Origin")
            request.setValue("1", forHTTPHeaderField: "X-Graftty-Request")
            request.setValue("owner", forHTTPHeaderField: "Tailscale-User-Login")
            request.setValue("localhost:8443", forHTTPHeaderField: "X-Forwarded-Host")
            if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
            return request
        }
        func status(_ request: URLRequest) async throws -> Int? {
            let (_, response) = try await trustAllData(for: request)
            return (response as? HTTPURLResponse)?.statusCode
        }
        let (page, headers) = try await trustAllData(for: request("/"))
        #expect(String(decoding: page, as: UTF8.self).contains("browser-approval"))
        let csp = (headers as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Security-Policy")
        #expect(csp?.contains("wss://localhost:8443") == true)
        for path in ["/sessions", "/projects", "/repos", "/worktrees/panes", "/theme", "/ghostty-config",
                     "/host/previews", "/host/previews/read", "/ws-token", "/ws/chat", "/ws?session=x"] {
            #expect(try await status(request(path)) == 401)
        }
        for path in ["/worktrees", "/host/pane-control", "/host/worktree-management", "/host/previews/read"] {
            #expect(try await status(request(path, post: true)) == 401)
        }
        var redeem = request("/browser/redeem", post: true)
        redeem.httpBody = try JSONEncoder().encode(code)
        for (name, value) in [("Origin", "https://localhost"), ("Host", "localhost"), ("Sec-Fetch-Site", "same-site"),
                              ("X-Graftty-Request", "0")] {
            var wrong = redeem
            wrong.setValue(value, forHTTPHeaderField: name)
            #expect(try await status(wrong) == 403)
        }
        let (body, response) = try await trustAllData(for: redeem)
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 200)
        #expect(http.value(forHTTPHeaderField: "Set-Cookie") == nil)
        #expect(http.value(forHTTPHeaderField: "Cache-Control") == "no-store")
        let token = try #require((try JSONSerialization.jsonObject(with: body) as? [String: Any])?["token"] as? String)
        #expect(try await status(redeem) == 403)
        #expect(try await status(request("/sessions")) == 401)
        #expect(try await status(request("/sessions", token: token)) == 200)
        #expect(try await status(request("/ws-token", token: token)) == 200)
        var wrongOrigin = request("/sessions", token: token)
        wrongOrigin.setValue("https://other.invalid", forHTTPHeaderField: "Origin")
        #expect(try await status(wrongOrigin) == 403)
        gate.revoke()
        #expect(try await status(request("/sessions", token: token)) == 401)
    }

    @Test("@spec WEB-2.13: When browser approval expires or is revoked, the application shall close its WebSockets and refuse the old credentials.", arguments: [true, false])
    func closesLiveSockets(manual: Bool) async throws {
        let gate = WebBrowserApproval(lifetime: manual ? .seconds(120) : .seconds(6))
        let host = try server(gate: gate)
        try await host.startAsync()
        defer { host.stop() }
        guard case let .listening(_, port) = host.status else { Issue.record("listener failed"); return }
        gate.issue()
        guard case let .waiting(code, _) = gate.status else { Issue.record("expected code"); return }
        let token = try #require(gate.redeem(code))
        var request = URLRequest(url: URL(string: "https://localhost:\(port)/ws-token")!)
        request.setValue("1", forHTTPHeaderField: "X-Graftty-Request")
        request.setValue("Bearer " + token.token, forHTTPHeaderField: "Authorization")
        func ticket() async throws -> URLRequest {
            let (data, _) = try await trustAllData(for: request)
            var upgrade = URLRequest(url: URL(string: "wss://localhost:\(port)/ws/presence")!)
            upgrade.setValue("https://localhost:\(port)", forHTTPHeaderField: "Origin")
            upgrade.setValue("graftty, graftty-auth." + String(decoding: data, as: UTF8.self), forHTTPHeaderField: "Sec-WebSocket-Protocol")
            return upgrade
        }
        let client = trustAllSession()
        defer { client.invalidateAndCancel() }
        let upgrade = try await ticket()
        let socket = client.webSocketTask(with: upgrade)
        socket.resume()
        defer { socket.cancel(with: .goingAway, reason: nil) }
        for _ in 0..<300 where !host.browsers.isConnected { try await Task.sleep(for: .milliseconds(10)) }
        try #require(host.browsers.isConnected)
        let unused = try await ticket()
        if manual {
            #expect(await refused(upgrade))
            gate.revoke()
        }
        // Observe actual channel closure, independent of ping scheduling
        // and of URLSession buffering a response on a rejected upgrade.
        let limit = ContinuousClock.now + (manual ? Duration.seconds(2) : .seconds(8))
        while host.browsers.isConnected && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!host.browsers.isConnected)
        gate.issue()
        guard case let .waiting(next, _) = gate.status else { Issue.record("expected code"); return }
        #expect(gate.redeem(next) != nil)
        #expect(await refused(unused))
        await host.stopAsync()
        guard case .off = gate.status else { Issue.record("approval survived shutdown"); return }
    }

    private func refused(_ request: URLRequest) async -> Bool {
        let session = trustAllSession()
        defer { session.invalidateAndCancel() }
        let task = session.webSocketTask(with: request)
        task.resume()
        let deadline = Task {
            try await Task.sleep(for: .seconds(3))
            task.cancel(with: .goingAway, reason: nil)
        }
        defer { deadline.cancel() }
        _ = try? await task.receive()
        return (task.response as? HTTPURLResponse)?.statusCode == 401
    }

    @Test func redemptionNearEightHoursIsThrottledAndDoesNotExtendTheGrant() throws {
        final class Clock: @unchecked Sendable {
            let lock = NSLock()
            var instant = ContinuousClock.now
            func read() -> ContinuousClock.Instant { lock.withLock { instant } }
            func advance(_ seconds: Int) { lock.withLock { instant += .seconds(seconds) } }
        }
        let clock = Clock()
        let gate = WebBrowserApproval(now: { clock.read() })
        gate.issue()
        guard case let .waiting(code, expires) = gate.status else { Issue.record("expected code"); return }
        #expect(abs(expires.timeIntervalSinceNow - 28800) < 2)
        for _ in 0..<8 { #expect(gate.redeem("invalid") == nil) }
        #expect(gate.redeem(code) == nil)
        clock.advance(28799)
        let session = try #require(gate.redeem(code))
        #expect(session.expires == expires.timeIntervalSince1970)
        clock.advance(1)
        #expect(!gate.accepts(["Bearer " + session.token]))
    }
}
