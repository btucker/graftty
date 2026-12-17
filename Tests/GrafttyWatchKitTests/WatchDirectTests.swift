#if canImport(CryptoKit)
import Foundation
import Testing
@testable import GrafttyWatchKit

@MainActor
struct WatchDirectTests {
    let route = WatchGrant(hostID: UUID(), endpoint: URL(string: "https://desk.example/watch/v1")!)
    var card: WatchAttentionCard {
        .init(hostID: route.hostID, worktreeID: "/wt", project: "Demo", worktree: "test", host: "Desk",
              title: "Test", question: "Go?", context: nil, options: [], target: .init(paneID: "pane", occurrence: Data([42])), timestamp: nil)
    }

    @Test("@spec WATCH-5.15: When the transport switches during a pending terminal read, the Watch shall wait for it to finish before requesting a direct snapshot.")
    func terminalSwitch() async throws {
        let target = WatchTerminalTarget(hostID: route.hostID, worktreeID: "/wt", paneID: "pane",
            project: "Demo", worktree: "test", host: "Desk", title: "Shell")
        let model = WatchTerminalModel(target: target)
        var pending: CheckedContinuation<WatchResponse, Never>?
        let first = Task { await model.refresh { _ in await withCheckedContinuation { pending = $0 } } }
        while pending == nil { await Task.yield() }
        first.cancel()
        let reply = try #require(pending)
        Task { reply.resume(returning: .terminal(.init(targetID: target.id, text: "old"))) }
        await model.refreshWhenIdle { _ in .terminal(.init(targetID: target.id, text: "fresh")) }
        await first.value
        #expect(model.frame?.text == "fresh")
    }

    @Test("@spec WATCH-5.16: If a phone withdrawal predates a direct inbox, then the Watch shall discard withdrawn hosts’ cached questions and terminals while preserving newer data for remaining hosts.")
    func delayedWithdrawal() {
        var other = card
        other.hostID = UUID()
        let pane = WatchTerminalTarget(hostID: route.hostID, worktreeID: "/wt", paneID: "pane",
            project: "Demo", worktree: "test", host: "Desk", title: "Shell")
        let inbox = WatchAttentionSnapshot(cards: [card, other], updatedAt: .now, terminals: [pane])
        var earlier = WatchAttentionSnapshot(updatedAt: .now.addingTimeInterval(-10))
        earlier.directGrants = [route.hostID.uuidString: route.id]
        let withdrawal = WatchAttentionSnapshot(updatedAt: .now.addingTimeInterval(-5))
        let result = withdrawal.applyingPolicy(after: earlier, to: inbox)
        #expect(result.cards == [other])
        #expect(result.terminals?.isEmpty == true)
        #expect(result.updatedAt == inbox.updatedAt)
    }

    @Test("@spec WATCH-5.17: When a newer phone snapshot arrives during a direct refresh, the Watch shall preserve it after the direct request finishes.")
    func interveningUpdate() async {
        let inbox = WatchInboxModel()
        let router = WatchRouter(grants: [route]) { _, _ in
            inbox.receive(.init(updatedAt: .now))
            return .snapshot(.init(cards: [card]))
        }
        await inbox.refresh { request in
            try await router.send(request, previous: inbox.snapshot, reachable: false) { _ in .failure("offline") }
        }
        #expect(inbox.snapshot.cards.isEmpty)
    }

    @Test("@spec WATCH-5.18: If a reply exceeds the Mac’s 2000-character limit, then the Watch shall reject the reply before transmission.")
    func oversizedAnswer() throws {
        let text = String(repeating: "a", count: 2_000)
        _ = try WatchRequest.answer(id: UUID(), card: card, text: text).encodedForTransfer()
        #expect(throws: WatchRequest.TransferError.self) {
            try WatchRequest.answer(id: UUID(), card: card, text: text + "b").encodedForTransfer()
        }
    }

    @Test("@spec WATCH-5.14: While the iPhone is unreachable and direct access is available, the active undimmed Watch shall allow inbox updates and one terminal snapshot without automatic terminal polling.")
    func directActivity() {
        let direct = WatchActivity(active: true, dimmed: false, reachable: false, direct: true)
        #expect(direct.allowsUpdates && !direct.pollsTerminal)
        let phone = WatchActivity(active: true, dimmed: false, reachable: true, direct: true)
        #expect(phone != direct && phone.pollsTerminal)
        for (active, dimmed) in [(true, true), (false, false)] {
            let idle = WatchActivity(active: active, dimmed: dimmed, reachable: false, direct: true)
            #expect(!idle.allowsUpdates && !idle.pollsTerminal)
        }
    }

    @Test("@spec WATCH-5.10: When using a gateway, the Watch shall send only opaque route and grant identifiers with an encrypted request and accept only the matching encrypted response.")
    func gateway() throws {
        let relay = WatchGrant(hostID: route.hostID, endpoint: route.endpoint, relayed: true)
        let token = try #require(relay.route)
        #expect(token.count == 64 && token.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        let answer = WatchRequest.answer(id: UUID(), card: card, text: "Sensitive answer")
        let (id, post) = try relay.post(answer)
        #expect(post.httpMethod == "POST")
        #expect(post.url == relay.endpoint)
        #expect(post.allHTTPHeaderFields == ["X-Graftty-Grant": relay.id.uuidString,
            "X-Graftty-Route": token, "Content-Type": "application/octet-stream"])
        let bytes = try #require(post.httpBody)
        #expect(bytes.range(of: Data("Sensitive answer".utf8)) == nil)
        #expect(try relay.open(bytes).request == answer)
        let result = try relay.reply(.answered, to: id)
        #expect(try relay.response(result, for: id) == .answered)
        #expect(throws: (any Error).self) { try relay.response(result, for: UUID()) }
        #expect(try route.post(.refresh).request.value(forHTTPHeaderField: "X-Graftty-Route") == nil)
    }

    @Test("@spec WATCH-5.1: When the iPhone is unreachable, the watch shall refresh enrolled Macs over HTTPS and keep unavailable hosts’ cached questions marked as stale.")
    func routing() async throws {
        var offline = card
        offline.hostID = UUID()
        offline.host = "Laptop"
        let previous = WatchAttentionSnapshot(cards: [offline])
        var calls = 0
        let router = WatchRouter(grants: [route]) { _, request in
            calls += 1
            #expect(request == .refresh)
            return .snapshot(.init(cards: [card]))
        }
        let response = try await router.send(.refresh, previous: previous, reachable: false) { _ in
            Issue.record("Unreachable phone"); return .failure("offline")
        }
        guard case .snapshot(let fresh) = response else { Issue.record("Missing snapshot"); return }
        #expect(fresh.cards == [card, offline])
        #expect(fresh.unavailableHosts == ["Laptop"])
        let phone = try await router.send(.refresh, previous: fresh, reachable: true) { _ in .snapshot(previous) }
        #expect(phone == .snapshot(previous))
        #expect(calls == 1)
    }

    @Test("@spec WATCH-5.2: If delivery through the phone is uncertain, then the watch shall never automatically submit the reply through a second route.")
    func uncertain() async throws {
        let router = WatchRouter(grants: [route]) { _, _ in Issue.record("Repeated reply"); return .answered }
        let inbox = WatchInboxModel(snapshot: .init(cards: [card]))
        await inbox.answer(card, text: "Yes") { request in
            try await router.send(request, previous: inbox.snapshot, reachable: true) { _ in throw URLError(.timedOut) }
        }
        guard case .failed = inbox.replyState(for: card) else { Issue.record("No confirmation"); return }
    }

    @Test("@spec WATCH-5.3: If a direct refresh fails, then the watch shall preserve its last update, permit a manual retry and discard results after access is disabled.")
    func offlineRetry() async throws {
        let cached = WatchAttentionSnapshot(cards: [card], updatedAt: .now)
        let inbox = WatchInboxModel(snapshot: cached)
        var attempts = 0
        let router = WatchRouter(grants: [route]) { _, _ in
            attempts += 1
            if attempts == 1 { throw URLError(.notConnectedToInternet) }
            return .snapshot(.init())
        }
        let send: WatchInboxModel.Send = { request in
            try await router.send(request, previous: inbox.snapshot, reachable: false) { _ in .failure("phone") }
        }
        await inbox.refresh(using: send)
        #expect(inbox.snapshot == cached)
        #expect(inbox.error != nil)
        await inbox.refresh(using: send)
        #expect(inbox.snapshot.cards.isEmpty)
        #expect(inbox.error == nil)
        var pending: WatchRouter!
        pending = WatchRouter(grants: [route]) { _, _ in
            pending.replace([])
            return .snapshot(cached)
        }
        let response = try await pending.send(.refresh, previous: cached, reachable: false) { _ in .failure("phone") }
        guard case .failure = response else { Issue.record("Late response restored disabled access"); return }
    }

    @Test("@spec WATCH-5.7: When a newer phone policy removes a Mac or disables the Watch, the watch shall discard the corresponding direct grants even if its inbox was refreshed more recently.")
    func policy() {
        let router = WatchRouter(grants: [route])
        router.reconcile(.init(updatedAt: route.enrolledAt.addingTimeInterval(-1)))
        #expect(router.grants == [route])
        var policy = WatchAttentionSnapshot(updatedAt: .now)
        policy.directGrants = [route.hostID.uuidString: route.id]
        router.reconcile(policy)
        #expect(router.grants == [route])
        policy.directGrants = [:]
        router.reconcile(policy)
        #expect(router.grants.isEmpty)
        router.replace([route])
        router.reconcile(.init(updatedAt: .now, isEnabled: false))
        #expect(router.grants.isEmpty)
    }

    @Test("@spec WATCH-5.8: When the iPhone is unreachable, the watch shall send replies and terminal reads only to the enrolled Mac for the selected target.")
    func directTargets() async throws {
        let target = WatchTerminalTarget(hostID: route.hostID, worktreeID: "/wt", paneID: "pane",
            project: "Demo", worktree: "test", host: "Desk", title: "Shell")
        let other = WatchGrant(hostID: UUID(), endpoint: route.endpoint)
        var requests = [WatchRequest]()
        let router = WatchRouter(grants: [other, route]) { grant, request in
            #expect(grant == route)
            requests.append(request)
            if case .terminal = request { return .terminal(.init(targetID: target.id, text: "ok")) }
            return .answered
        }
        let snapshot = WatchAttentionSnapshot(cards: [card], terminals: [target])
        let inbox = WatchInboxModel(snapshot: snapshot)
        let send: WatchInboxModel.Send = { request in
            try await router.send(request, previous: snapshot, reachable: false) { _ in
                Issue.record("Unexpected phone message"); return .failure("offline")
            }
        }
        await inbox.answer(card, text: "Yes", using: send)
        #expect(inbox.replyState(for: card) == .sent)
        let terminal = WatchTerminalModel(target: target)
        await terminal.refresh(using: send)
        #expect(terminal.frame?.text == "ok")
        var unknown = target
        unknown.hostID = UUID()
        guard case .failure = try await send(.terminal(unknown)) else { Issue.record("Wrong route"); return }
        #expect(requests.count == 2)
    }

    @Test("@spec WATCH-5.4: When the watch uses a direct grant, the application shall authenticate and encrypt each request and bind the response to that request and grant.")
    func exchange() throws {
        let first = try route.seal(.refresh)
        let second = try route.seal(.refresh)
        let opened = try route.open(first.body)
        #expect(opened.request == .refresh)
        let response = try route.reply(.snapshot(.init(cards: [card])), to: opened.id)
        #expect(try route.response(response, for: first.id) == .snapshot(.init(cards: [card])))
        #expect(throws: (any Error).self) { try route.response(response, for: second.id) }
        let other = WatchGrant(hostID: route.hostID, endpoint: route.endpoint)
        #expect(throws: (any Error).self) { try other.open(first.body) }
        #expect(throws: (any Error).self) { try route.open(first.body, now: .now.addingTimeInterval(120)) }
        #expect(!WatchGrant.validEndpoint(URL(string: "http://desk.example/watch/v1")!))
        #expect(!WatchGrant.validEndpoint(URL(string: "https://user@desk.example/watch/v1")!))
    }
}
#endif
