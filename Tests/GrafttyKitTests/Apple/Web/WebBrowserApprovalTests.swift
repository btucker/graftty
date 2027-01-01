import CryptoKit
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

    private func makeGate(lifetime: Duration = .seconds(28800)) -> WebBrowserApproval {
        WebBrowserApproval(registry: .init(store: UserDefaults(suiteName: "web-\(UUID())")!), origin: "localhost",
                           lifetime: lifetime) { _ in true }
    }

    private func pair(_ gate: WebBrowserApproval) async throws -> WebBrowserApproval.Session {
        let key = Curve25519.Signing.PrivateKey()
        let challenge = try #require(gate.challenge(key: key.publicKey.rawRepresentation, invite: gate.invite()))
        let proof = try key.signature(for: challenge.message)
        return try #require(await gate.authenticate(challenge: challenge.message, signature: proof, name: "Test"))
    }

    @Test("@spec WEB-2.12: When a Tailscale Web Access connection comes from the Mac itself, the application shall require both Tailscale owner authorization and a separate Mac browser approval.")
    func localOwnerRequiresApproval() async throws {
        for allowed in [false, true] {
            let gate = makeGate()
            let host = try server(allowed: allowed, gate: gate)
            try await host.startAsync()
            defer { host.stop() }
            guard case let .listening(_, port) = host.status else { Issue.record("listener failed"); return }
            var request = URLRequest(url: URL(string: "https://localhost:\(port)/sessions")!)
            let (_, response) = try await trustAllData(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == (allowed ? 401 : 403))
            let session = try await pair(gate)
            request.setValue("Bearer " + session.token, forHTTPHeaderField: "Authorization")
            let (_, approved) = try await trustAllData(for: request)
            #expect((approved as? HTTPURLResponse)?.statusCode == (allowed ? 200 : 403))
        }
    }

    @Test("@spec WEB-2.10: When a browser invitation expires after two minutes or is cancelled, the application shall refuse its pending challenges without prompting.")
    func inviteExpiry() async throws {
        let gate = WebBrowserApproval(registry: .init(store: UserDefaults(suiteName: "web-\(UUID())")!), origin: "localhost",
                                      inviteLifetime: .milliseconds(150)) { _ in
            Issue.record("expired invite prompted")
            return true
        }
        let key = Curve25519.Signing.PrivateKey()
        for cancel in [true, false] {
            let invite = gate.invite()
            let challenge = try #require(gate.challenge(key: key.publicKey.rawRepresentation, invite: invite))
            if cancel { gate.cancelInvite() } else { try await Task.sleep(for: .milliseconds(200)) }
            let signature = try key.signature(for: challenge.message)
            #expect(await gate.authenticate(challenge: challenge.message, signature: signature, name: "") == nil)
            #expect(gate.challenge(key: key.publicKey.rawRepresentation, invite: invite) == nil)
        }
    }

    @Test("@spec WEB-2.11: While Web Access is listening, the application shall require browser approval before serving host data, commands or socket credentials and validate the HTTPS authority.")
    func protectedRoutes() async throws {
        let gate = makeGate()
        let host = try server(gate: gate)
        try await host.startAsync()
        defer { host.stop() }
        guard case let .listening(_, port) = host.status else { Issue.record("listener failed"); return }
        func request(_ path: String, token: String? = nil, post: Bool = false) -> URLRequest {
            let url = URL(string: "https://localhost:\(port)\(path)")!
            var request = post ? fixtureJSONPost(to: url) : URLRequest(url: url)
            request.setValue("localhost:\(port)", forHTTPHeaderField: "Host")
            request.setValue("https://localhost:\(port)", forHTTPHeaderField: "Origin")
            request.setValue("1", forHTTPHeaderField: "X-Graftty-Request")
            request.setValue("owner", forHTTPHeaderField: "Tailscale-User-Login")
            request.setValue("localhost:\(port)", forHTTPHeaderField: "X-Forwarded-Host")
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
        #expect(csp?.contains("wss://localhost:\(port)") == true)
        for path in ["/sessions", "/projects", "/repos", "/worktrees/panes", "/theme", "/ghostty-config",
                     "/host/previews", "/host/previews/read", "/ws-token", "/ws/chat", "/ws?session=x"] {
            #expect(try await status(request(path)) == 401)
        }
        for path in ["/worktrees", "/host/pane-control", "/host/worktree-management", "/host/previews/read"] {
            #expect(try await status(request(path, post: true)) == 401)
        }
        let key = Curve25519.Signing.PrivateKey()
        var begin = request("/browser/challenge", post: true)
        begin.httpBody = try JSONEncoder().encode(["key": key.publicKey.rawRepresentation.base64EncodedString(),
                                                    "invite": gate.invite()])
        let (first, _) = try await trustAllData(for: begin)
        let challenge = try JSONDecoder().decode(WebBrowserApproval.Challenge.self, from: first)
        var redeem = request("/browser/authenticate", post: true)
        redeem.httpBody = try JSONEncoder().encode(["message": challenge.message.base64EncodedString(),
            "signature": key.signature(for: challenge.message).base64EncodedString(), "name": "Safari"])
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
        let gate = makeGate(lifetime: manual ? .seconds(120) : .seconds(6))
        let host = try server(gate: gate)
        try await host.startAsync()
        defer { host.stop() }
        guard case let .listening(_, port) = host.status else { Issue.record("listener failed"); return }
        let token = try await pair(gate)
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
            gate.forget(try #require(gate.paired.first).key)
        }
        // Observe actual channel closure, independent of ping scheduling
        // and of URLSession buffering a response on a rejected upgrade.
        let limit = ContinuousClock.now + (manual ? Duration.seconds(2) : .seconds(8))
        while host.browsers.isConnected && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!host.browsers.isConnected)
        _ = try await pair(gate)
        #expect(await refused(unused))
        await host.stopAsync()
        #expect(!gate.accepts(["Bearer " + token.token]))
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

    @Test func independentRevocation() async throws {
        let gate = makeGate()
        let first = try await pair(gate)
        let other = try await pair(gate)
        gate.forget(try #require(gate.paired.first).key)
        #expect(!gate.accepts(["Bearer " + first.token]))
        #expect(gate.accepts(["Bearer " + other.token]))
        #expect(!gate.accepts(["Bearer " + other.token, "Bearer " + other.token]))
    }
}
