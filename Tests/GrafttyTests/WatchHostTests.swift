import Foundation
import Testing
import GrafttyKit
import GrafttyProtocol
import GrafttyWatchKit
@testable import Graftty

@MainActor
struct WatchHostTests {
    private func row(_ question: String = "Go?") -> WorktreePanes {
        let stop = SidebarAgentStop(agentName: "Codex", stoppedAt: Date(timeIntervalSinceReferenceDate: 100),
            recap: .init(title: "Task", completed: "Built", next: "Check", need: question),
            paneSlotID: "slot", providerSessionKey: "agent")
        return .init(path: "/wt", displayName: "test", repoDisplayName: "Demo", displayBranch: "test",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: .leaf(sessionName: "pane", title: "codex", attentionText: nil, isBusy: false, attentionSource: nil),
            sidebar: .init(id: "/wt", projectID: "p", paneIDs: ["pane": "slot"], unseenAgentStop: stop, lastAgentStop: stop))
    }

    @Test("@spec WATCH-2.11: When projecting Watch Home, the application shall keep same-named projects distinct and classify non-question notifications as updates while retaining provider prompts as terminal decisions.")
    func homeProjectIdentityAndNotices() async throws {
        func request(_ name: String, project: String, source: AttentionSource) -> WorktreePanes {
            .init(path: "/" + name, displayName: name, repoDisplayName: "Demo", displayBranch: name,
                  state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
                  layout: .leaf(sessionName: name, title: "Shell", attentionText: name, isBusy: false, attentionSource: source),
                  sidebar: .init(id: name, projectID: project))
        }
        let rows = [
            request("first", project: "a", source: .agentStop),
            request("second", project: "b", source: .agentStop),
            request("ready", project: "a", source: .userNotify)
        ]
        let host = WatchHost(rows: { rows }, perform: { _ in .ok })
        guard case .snapshot(let snapshot) = await host.handle(.refresh, hostID: UUID()) else {
            Issue.record("No inbox"); return
        }
        let home = WatchHome(cards: snapshot.cards)
        #expect(home.projects.isEmpty)
        #expect(home.count(for: .terminal) == 2)
        #expect(Set(home.terminal.compactMap(\.projectID)) == ["a", "b"])
        #expect(home.notices.map(\.question) == ["ready"])
    }

    @Test("@spec WATCH-2.12: When projecting a worktree for Apple Watch, the application shall use its effective drawing, emoji or project identity and derive the wash from the same palette as the app header.")
    func worktreeArtwork() async throws {
        var sidebar = try #require(row().sidebar)
        sidebar.emoji = "🍒"
        sidebar.drawingRevision = "v1"
        let worktree = row().with(sidebar: sidebar)
        let host = WatchHost(rows: { [worktree] }, perform: { _ in .ok })
        guard case .snapshot(let snapshot) = await host.handle(.refresh, hostID: UUID()) else {
            Issue.record("No inbox"); return
        }
        let art = try #require(snapshot.cards.first?.artwork)
        #expect(art.glyph == "🍒")
        #expect(art.primary != nil)
        #expect(art.accent != nil)
        #expect(art.png == nil)
        let svg = "<svg viewBox='0 0 96 64'><rect x='12' y='8' width='60' height='40' fill='primary'/></svg>"
        let drawing = try #require(WorktreeDrawingRenderer.png(svg: svg, hue: 0.3))
        let illustrated = WatchHost(rows: { [worktree] }, identity: { _ in (nil, drawing) }, perform: { _ in .ok })
        guard case .snapshot(let result) = await illustrated.handle(.refresh, hostID: UUID()) else {
            Issue.record("No illustrated inbox"); return
        }
        let image = try #require(result.cards.first?.artwork)
        #expect(image.glyph == "🍒")
        let png = try #require(image.png)
        #expect(png.starts(with: [137, 80, 78, 71]))
        #expect(png.count < drawing.count)
    }

    @Test("@spec WATCH-5.5: When an enrolled watch replies directly, the Mac shall check the current host, question, occurrence and pane and deliver an accepted answer only once across retries.")
    func answersAndTerminals() async throws {
        var rows = [row()]
        var delivered = [WorktreeManagementRequest]()
        let host = WatchHost(rows: { rows }, perform: { request in
            delivered.append(request)
            if case .terminalText = request { return .terminalText("Read only") }
            return .ok
        })
        let id = UUID()
        guard case .snapshot(let snapshot) = await host.handle(.refresh, hostID: id) else {
            Issue.record("No inbox"); return
        }
        let card = try #require(snapshot.cards.first)
        let answer = WatchRequest.answer(id: UUID(), card: card, text: "Yes")
        rows = [row("Changed?")]
        #expect(await host.handle(answer, hostID: id) != .answered)
        rows = [row()]
        #expect(await host.handle(answer, hostID: UUID()) != .answered)
        var moved = card
        moved.target?.paneID = "other"
        #expect(await host.handle(.answer(id: UUID(), card: moved, text: "Yes"), hostID: id) != .answered)
        var stale = card
        stale.target?.occurrence = Data([9])
        #expect(await host.handle(.answer(id: UUID(), card: stale, text: "Yes"), hostID: id) != .answered)
        #expect(delivered.isEmpty)
        #expect(await host.handle(answer, hostID: id) == .answered)
        let phoneRetry = try #require(delivered.first)
        #expect(await host.answer(phoneRetry) == .ok)
        #expect(await host.handle(.answer(id: UUID(), card: card, text: "Yes"), hostID: id) == .answered)
        #expect(await host.handle(.answer(id: UUID(), card: card, text: "No"), hostID: id) != .answered)
        #expect(delivered.count == 1)
        let target = try #require(snapshot.terminals?.first)
        guard case .terminal(let frame) = await host.handle(.terminal(target), hostID: id) else {
            Issue.record("No terminal"); return
        }
        #expect(frame.text == "Read only")
        #expect(delivered.last == .terminalText(worktreeID: "/wt", paneID: "pane", lines: 200))
        rows = []
        _ = await host.handle(.terminal(target), hostID: id)
        #expect(delivered.count == 2)
    }

    @Test("@spec WATCH-5.6: If the paired iPhone loses trust, either required capability, or its direct grant, then the Mac shall refuse watch requests before reading or changing worktree state.")
    func revocation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let peers = TrustedPeerStore(directory: directory)
        var phone = TrustedPeer(id: .generate(), kind: .iphone, publicKey: try .init(rawRepresentation: Data(repeating: 4, count: 32)),
            displayName: "Test phone", capabilities: .defaultsAfterPairing, pairedAt: .now, lastSeenAt: nil)
        try peers.add(phone)
        let identity = RemoteMacConnectionSummary.ID(deviceID: phone.id, fingerprint: phone.fingerprint)
        let endpoint = URL(string: "https://example.org/watch/v1")!
        var reads = 0
        let host = WatchHost(rows: { reads += 1; return [] }, perform: { _ in .ok })
        let service = WatchService(endpoint: endpoint, peers: peers, host: host)
        let id = UUID()
        guard case .error = await service.access(hostID: id, identity: nil) else { Issue.record("Missing identity"); return }
        func enroll() async throws -> WatchGrant {
            guard case .watchAccess(let data) = await service.access(hostID: id, identity: identity) else {
                throw CocoaError(.coderInvalidValue)
            }
            return try JSONDecoder().decode(WatchGrant.self, from: data)
        }
        let encoded = try JSONEncoder().encode(WorktreeManagementRequest.watchAccess(hostID: id))
        #expect(try JSONDecoder().decode(WorktreeManagementRequest.self, from: encoded) == .watchAccess(hostID: id))
        var grant = try await enroll()
        let call = try grant.seal(.refresh)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await service.respond(grant.id, body: call.body)
        }
        #expect(await cancelled.value == nil)
        let result = await service.respond(grant.id, body: call.body)
        #expect(result != nil)
        #expect(await service.respond(grant.id, body: call.body) == nil)
        #expect(await service.access(hostID: nil, identity: identity) == .ok)
        #expect(await service.respond(grant.id, body: try grant.seal(.refresh).body) == nil)
        grant = try await enroll()
        phone.capabilities.worktreeManagement = .disabled
        try peers.update(phone)
        #expect(await service.respond(grant.id, body: try grant.seal(.refresh).body) == nil)
        phone.capabilities = .defaultsAfterPairing
        try peers.update(phone)
        grant = try await enroll()
        phone.capabilities.terminalControl = .disabled
        try peers.update(phone)
        #expect(await service.respond(grant.id, body: try grant.seal(.refresh).body) == nil)
        phone.capabilities = .defaultsAfterPairing
        try peers.update(phone)
        grant = try await enroll()
        try peers.remove(id: phone.id)
        #expect(await service.respond(grant.id, body: try grant.seal(.refresh).body) == nil)
        #expect(reads == 1)
    }

    @Test("@spec WATCH-5.12: When a trusted phone requests a gateway grant, the Mac shall preserve an existing grant until successful registration and discard pending and active access on revocation.")
    func gatewayEnrollment() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let peers = TrustedPeerStore(directory: directory)
        let phone = TrustedPeer(id: .generate(), kind: .iphone, publicKey: try .init(rawRepresentation: Data(repeating: 5, count: 32)),
            displayName: "Test phone", capabilities: .defaultsAfterPairing, pairedAt: .now, lastSeenAt: nil)
        try peers.add(phone)
        let identity = RemoteMacConnectionSummary.ID(deviceID: phone.id, fingerprint: phone.fingerprint)
        let host = WatchHost(rows: { [] }, perform: { _ in .ok })
        let endpoint = URL(string: "https://relay.example/watch/v1")!
        var registrations = 0
        var registered: (UUID, String)?
        var running: Task<Void, Never>?
        var revoke: (() async -> Void)?
        let relay = WatchRelay(endpoint: endpoint) { id, token, expires, _ in
            registrations += 1
            if registrations == 1 || registrations == 3 { throw URLError(.notConnectedToInternet) }
            await revoke?()
            registered = (id, token)
            #expect(expires.timeIntervalSinceNow > 0 && expires.timeIntervalSinceNow <= 86400)
            let task = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
            running = task
            return task
        }
        let service = WatchService(peers: peers, host: host, relay: { relay })
        let id = UUID()
        guard case .error = await service.access(hostID: id, identity: nil) else { Issue.record("No identity"); return }
        #expect(registrations == 0)
        guard case .error = await service.access(hostID: id, identity: identity) else { Issue.record("Offline"); return }
        guard case .watchAccess(let data) = await service.access(hostID: id, identity: identity) else {
            Issue.record("Missing grant"); return
        }
        let grant = try JSONDecoder().decode(WatchGrant.self, from: data)
        #expect(grant.id == registered?.0 && grant.route == registered?.1)
        #expect(grant.endpoint == endpoint)
        guard case .error = await service.access(hostID: id, identity: identity) else {
            Issue.record("Expected renewal failure"); return
        }
        #expect(running?.isCancelled == false)
        let call = try grant.seal(.refresh)
        let result = await service.respond(grant.id, body: call.body)
        let bytes = try #require(result)
        guard case .snapshot = try grant.response(bytes, for: call.id) else { Issue.record("No inbox"); return }
        service.revokeAll()
        #expect(running?.isCancelled == true)
        #expect(await service.respond(grant.id, body: try grant.seal(.refresh).body) == nil)
        revoke = { [weak service] in _ = await service?.access(hostID: nil, identity: identity) }
        guard case .error = await service.access(hostID: id, identity: identity) else {
            Issue.record("Late registration restored access"); return
        }
        #expect(running?.isCancelled == true)
        revoke = nil
        guard case .watchAccess = await service.access(hostID: id, identity: identity) else {
            Issue.record("Failed to re-enroll"); return
        }
        try peers.remove(id: phone.id)
        for _ in 0..<100 where running?.isCancelled == false { await Task.yield() }
        #expect(running?.isCancelled == true)
    }

    @Test("@spec WATCH-5.13: When the gateway opens a stream, the Mac shall handle one encrypted Watch request on the stream and close after sending the response.")
    func gatewayStream() async throws {
        let grant = WatchGrant(hostID: UUID(), endpoint: URL(string: "https://relay.example/watch/v1")!, relayed: true)
        let call = try grant.seal(.refresh)
        var sockets: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
        let server = FileHandle(fileDescriptor: sockets[0], closeOnDealloc: true)
        let client = FileHandle(fileDescriptor: sockets[1], closeOnDealloc: true)
        let closed = try await WatchLoopbackServer.accept(server) { id, bytes in
            guard id == grant.id, let opened = try? grant.open(bytes) else { return nil }
            return try? grant.reply(.snapshot(.init()), to: opened.id)
        }
        try server.close()
        let header = ["POST /watch/v1 HTTP/1.1", "Host: watch", "Content-Type: application/octet-stream",
                      "X-Graftty-Grant: " + grant.id.uuidString, "Content-Length: " + String(call.body.count),
                      "", ""].joined(separator: "\r\n")
        try client.write(contentsOf: Data(header.utf8) + call.body)
        let response = try await Task.detached { try client.readToEnd() ?? Data() }.value
        await closed()
        #expect(response.starts(with: Data("HTTP/1.1 200".utf8)))
        let end = try #require(response.range(of: Data("\r\n\r\n".utf8)))
        #expect(try grant.response(Data(response[end.upperBound...]), for: call.id) == .snapshot(.init()))
    }

    @Test("@spec WATCH-5.9: When direct access is configured, the Mac shall accept sealed Watch POST requests on a dedicated loopback listener and reject other routes.")
    func loopback() async throws {
        let grant = WatchGrant(hostID: UUID(), endpoint: URL(string: "https://example.org/watch/v1")!)
        let server = try await WatchLoopbackServer.listen(port: 0) { id, body in
            guard id == grant.id, let call = try? grant.open(body), call.request == .refresh else { return nil }
            return try? grant.reply(.snapshot(.init()), to: call.id)
        }
        defer { withExtendedLifetime(server) {} }
        let port = try #require(server.port)
        let origin = "http://127.0.0.1:\(port)"
        let call = try grant.seal(.refresh)
        var request = URLRequest(url: URL(string: origin + "/watch/v1")!, timeoutInterval: 5)
        request.httpMethod = "POST"
        request.httpBody = call.body
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue(grant.id.uuidString, forHTTPHeaderField: "X-Graftty-Grant")
        let (body, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(try grant.response(body, for: call.id) == .snapshot(.init()))
        request.httpBody = Data([0])
        let (_, forbidden) = try await URLSession.shared.data(for: request)
        #expect((forbidden as? HTTPURLResponse)?.statusCode == 403)
        request.url = URL(string: origin + "/worktrees/panes")
        let (_, missing) = try await URLSession.shared.data(for: request)
        #expect((missing as? HTTPURLResponse)?.statusCode == 400)
    }
}
