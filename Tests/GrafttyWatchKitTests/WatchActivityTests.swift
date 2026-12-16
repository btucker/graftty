import Foundation
import Testing
@testable import GrafttyWatchKit

@MainActor
struct WatchActivityTests {
    @Test("@spec WATCH-1.11: When the watch receives a duplicate or older snapshot, the application shall skip replacing and persisting the inbox while accepting changed content at the same timestamp.")
    func repeatedDelivery() {
        let inbox = WatchInboxModel()
        var snapshot = WatchAttentionSnapshot(updatedAt: .now)
        #expect(inbox.receive(snapshot))
        #expect(!inbox.receive(snapshot))
        #expect(!inbox.receive(.init(updatedAt: .distantPast)))
        snapshot.isEnabled = false
        #expect(inbox.receive(snapshot))
        #expect(!inbox.snapshot.isEnabled)
    }

    @Test("@spec WATCH-1.12: While the watch is inactive, dimmed, disconnected or within 15 seconds of a successful inbox refresh, the application shall suppress automatic refreshes without delaying manual requests.")
    func rapidRaises() async {
        let start = ContinuousClock.now
        var time = start
        let inbox = WatchInboxModel(now: { time })
        var count = 0
        let send: WatchInboxModel.Send = { _ in
            count += 1
            return .snapshot(.init(updatedAt: .now))
        }
        for (active, dimmed, reachable) in [(false, false, true), (true, true, true), (true, false, false)] {
            let activity = WatchActivity(active: active, dimmed: dimmed, reachable: reachable)
            #expect(!activity.allowsUpdates)
            await inbox.refreshIfNeeded(activity: activity, using: send)
        }
        #expect(count == 0)
        let active = WatchActivity(active: true, dimmed: false, reachable: true)
        for second in 0..<15 {
            time = start + .seconds(second)
            await inbox.refreshIfNeeded(activity: active, using: send)
        }
        #expect(count == 1)
        time = start + .seconds(15)
        await inbox.refreshIfNeeded(activity: active, using: send)
        #expect(count == 2)
        await inbox.refresh { request in
            time += .seconds(20)
            return try await send(request)
        }
        // Measure freshness from completion, even after a slow manual fetch.
        await inbox.refreshIfNeeded(activity: active, using: send)
        #expect(count == 3)
    }

    @Test("A failed automatic inbox refresh can retry on reconnection")
    func retry() async {
        let inbox = WatchInboxModel()
        let active = WatchActivity(active: true, dimmed: false, reachable: true)
        await inbox.refreshIfNeeded(activity: active) { _ in throw URLError(.notConnectedToInternet) }
        #expect(inbox.error != nil)
        await inbox.refreshIfNeeded(activity: active) { _ in .snapshot(.init(updatedAt: .now)) }
        #expect(inbox.error == nil)
    }

    @Test("@spec WATCH-1.13: When the phone reconnects while an inbox refresh is pending, the watch shall wait for that request and retry once if it fails and the view is still active.", arguments: [true, false])
    func reconnectDuringRefresh(succeeds: Bool) async throws {
        let inbox = WatchInboxModel()
        let active = WatchActivity(active: true, dimmed: false, reachable: true)
        var pending: CheckedContinuation<WatchResponse, Never>?
        let first = Task {
            await inbox.refreshIfNeeded(activity: active) { _ in
                await withCheckedContinuation { pending = $0 }
            }
        }
        while pending == nil { await Task.yield() }
        let reply = try #require(pending)
        first.cancel() // The underlying WatchConnectivity exchange still completes.
        Task { reply.resume(returning: succeeds ? .snapshot(.init(updatedAt: .now)) : .failure("Offline")) }
        var retries = 0
        await inbox.refreshIfNeeded(activity: active) { _ in
            retries += 1
            return .snapshot(.init(updatedAt: .now))
        }
        await first.value
        #expect(retries == (succeeds ? 0 : 1))
        #expect(inbox.error == nil)
    }

    @Test("@spec WATCH-2.10: When the iPhone session activates, the application shall publish a missing or changed watch snapshot and skip an equivalent application context.")
    func activation() throws {
        let previous = WatchAttentionSnapshot(updatedAt: .now)
        let context = try previous.encodedForTransfer()
        var snapshot = WatchAttentionSnapshot(updatedAt: .now)
        #expect(snapshot.needsPush(over: nil))
        #expect(snapshot.needsPush(over: Data()))
        #expect(!snapshot.needsPush(over: context))
        snapshot.isEnabled = false
        #expect(snapshot.needsPush(over: context))
        #expect(!snapshot.needsPush(over: try snapshot.encodedForTransfer()))
    }

    @Test("Activation compares oversized snapshots against the data that fits on the watch")
    func boundedActivation() throws {
        let pane = WatchTerminalTarget(hostID: UUID(), worktreeID: "/watch", paneID: "agent",
                                       project: "Graftty", worktree: "watch", host: "Mac", title: "Shell")
        var large = pane
        large.paneID = "large"
        large.title = String(repeating: "x", count: 50_000)
        var snapshot = WatchAttentionSnapshot(updatedAt: .now, terminals: [pane, large])
        let context = try snapshot.encodedForTransfer()
        #expect(!snapshot.needsPush(over: context))
        snapshot.unavailableHosts = ["Mac"]
        #expect(snapshot.needsPush(over: context))
    }

    @Test("@spec WATCH-3.7: While an interactive watch terminal is visible and connected, the application shall poll changing output every three seconds after completion, slow down on repeated output or failures and resume normal polling when output changes.")
    func pollingCadence() async {
        let target = WatchTerminalTarget(hostID: UUID(), worktreeID: "/watch", paneID: "agent",
                                         project: "Graftty", worktree: "watch", host: "Mac", title: "Shell")
        let model = WatchTerminalModel(target: target)
        let first = WatchTerminalFrame(targetID: target.id, text: "first", capturedAt: .distantPast)
        await model.refresh { _ in .terminal(first) }
        #expect(model.refreshDelay == .seconds(3))
        for _ in 0..<5 {
            await model.refresh { _ in .terminal(.init(targetID: target.id, text: first.text)) }
        }
        #expect(model.frame == first)
        #expect(model.refreshDelay == .seconds(6))
        await model.refresh { _ in .terminal(.init(targetID: target.id, text: "second")) }
        #expect(model.refreshDelay == .seconds(3))
        for _ in 0..<5 { await model.refresh { _ in .failure("offline") } }
        #expect(model.frame?.text == "second")
        #expect(model.refreshDelay == .seconds(12))
        await model.refresh { _ in .terminal(.init(targetID: target.id, text: "second")) }
        #expect(model.error == nil)
        #expect(model.refreshDelay == .seconds(3))
        model.stop()
        #expect(model.refreshDelay == .seconds(3))
    }
}
