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
        guard case .error = service.access(hostID: id, identity: nil) else { Issue.record("Missing identity"); return }
        func enroll() throws -> WatchGrant {
            guard case .watchAccess(let data) = service.access(hostID: id, identity: identity) else {
                throw CocoaError(.coderInvalidValue)
            }
            return try JSONDecoder().decode(WatchGrant.self, from: data)
        }
        let encoded = try JSONEncoder().encode(WorktreeManagementRequest.watchAccess(hostID: id))
        #expect(try JSONDecoder().decode(WorktreeManagementRequest.self, from: encoded) == .watchAccess(hostID: id))
        var grant = try enroll()
        let call = try grant.seal(.refresh)
        let result = await service.respond(grant.id, body: call.body)
        #expect(result != nil)
        #expect(await service.respond(grant.id, body: call.body) == nil)
        #expect(service.access(hostID: nil, identity: identity) == .ok)
        #expect(await service.respond(grant.id, body: try grant.seal(.refresh).body) == nil)
        grant = try enroll()
        phone.capabilities.worktreeManagement = .disabled
        try peers.update(phone)
        #expect(await service.respond(grant.id, body: try grant.seal(.refresh).body) == nil)
        phone.capabilities = .defaultsAfterPairing
        try peers.update(phone)
        grant = try enroll()
        phone.capabilities.terminalControl = .disabled
        try peers.update(phone)
        #expect(await service.respond(grant.id, body: try grant.seal(.refresh).body) == nil)
        phone.capabilities = .defaultsAfterPairing
        try peers.update(phone)
        grant = try enroll()
        try peers.remove(id: phone.id)
        #expect(await service.respond(grant.id, body: try grant.seal(.refresh).body) == nil)
        #expect(reads == 1)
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
