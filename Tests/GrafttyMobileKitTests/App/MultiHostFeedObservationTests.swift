#if canImport(UIKit)
import Foundation
import GrafttyProtocol
import Observation
@testable import GrafttyMobileKit
import Testing

@Suite("MultiHostFeed — one observation per host")
@MainActor
struct MultiHostFeedObservationTests {
    @Test("@spec IOS-10.13: While the mobile feed is observing paired hosts, when the host list changes, the application shall start observing only added hosts and stop only removed ones, leaving every other host's stream open even when its label or last-used time changes.", .timeLimit(.minutes(1)))
    func hostListChangesKeepUnchangedStreams() async throws {
        let subscriptions = Subscriptions()
        let feed = MultiHostFeed(coordinator: nil, updates: { host in subscriptions.open(host.id) })
        var first = Host(label: "Studio", baseURL: URL(string: "tailcat:")!, remoteDeviceID: .init(value: "studio"))
        let second = Host(label: "Laptop", baseURL: URL(string: "tailcat:")!, remoteDeviceID: .init(value: "laptop"))
        feed.setHosts([first])
        let observation = Task { await feed.observe() }
        defer { observation.cancel() }
        try await waitUntil { subscriptions.opened == [first.id] }

        // Using a host bumps lastUsedAt; renaming it changes its label.
        first.lastUsedAt = Date()
        first.label = "Studio Mac"
        feed.setHosts([first])
        feed.setHosts([first, second])
        try await waitUntil { subscriptions.opened == [first.id, second.id] }
        #expect(subscriptions.ended.isEmpty)

        feed.setHosts([second])
        try await waitUntil { subscriptions.ended == [first.id] }
        #expect(subscriptions.opened == [first.id, second.id])

        observation.cancel()
        try await waitUntil { subscriptions.ended == [first.id, second.id] }
    }

    @Test("A host whose address changes is dialed again at its new address", .timeLimit(.minutes(1)))
    func addressChangeRestartsTheStream() async throws {
        let subscriptions = Subscriptions()
        var dialed: [URL] = []
        let feed = MultiHostFeed(coordinator: nil, updates: { host in
            dialed.append(host.baseURL)
            return subscriptions.open(host.id)
        })
        var studio = Host(label: "Studio", baseURL: URL(string: "https://studio-old.local")!, remoteDeviceID: .init(value: "studio"))
        feed.setHosts([studio])
        let observation = Task { await feed.observe() }
        defer { observation.cancel() }
        try await waitUntil { subscriptions.opened == [studio.id] }

        // A Bonjour refresh moves the Mac to a new address.
        studio.baseURL = URL(string: "https://studio-new.local")!
        feed.setHosts([studio])
        try await waitUntil { subscriptions.ended == [studio.id] && subscriptions.opened == [studio.id, studio.id] }
        #expect(dialed.last == studio.baseURL)
    }

    @Test("@spec PERF-1.72: While a paired host remains live in MultiHostFeed, subsequent panes-state deltas from that host shall not invalidate observers of liveHostIDs, and state-change callbacks shall debounce rapid deltas.", .timeLimit(.minutes(1)))
    func liveHostIDsIsolatedFromSubsequentDeltasAndDebouncesStateChange() async throws {
        var callbackCount = 0
        let feed = MultiHostFeed(
            coordinator: nil,
            updates: { _ in nil },
            onStateChange: { _ in callbackCount += 1 },
            stateChangeDebounce: .milliseconds(30)
        )
        let host = Host(label: "Studio", baseURL: URL(string: "tailcat:")!, remoteDeviceID: .init(value: "studio"))
        feed.setHosts([host])

        func makeRow(_ title: String) -> WorktreePanes {
            WorktreePanes(
                path: "/repo/wt", displayName: title, repoDisplayName: "Repo", displayBranch: "main",
                state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
                layout: nil, origin: .init(deviceID: .init(value: "studio"), deviceLabel: "Studio", relayDepth: 0)
            )
        }

        // First live frame flips liveHostIDs from empty -> {host.id}.
        var liveChanges = 0
        withObservationTracking {
            _ = feed.isLive(host.id)
        } onChange: {
            Task { @MainActor in liveChanges += 1 }
        }
        feed.receive(.frame(.snapshot([makeRow("one")])), from: host)
        try await waitUntil { liveChanges == 1 }
        #expect(feed.isLive(host.id))

        // Subsequent deltas while host remains live must NOT invalidate observers of liveHostIDs.
        liveChanges = 0
        withObservationTracking {
            _ = feed.isLive(host.id)
        } onChange: {
            Task { @MainActor in liveChanges += 1 }
        }
        callbackCount = 0
        for index in 0..<5 {
            feed.receive(.frame(.snapshot([makeRow("delta-\(index)")])), from: host)
        }
        try await waitUntil { callbackCount >= 1 }
        try await Task.sleep(for: .milliseconds(60))
        #expect(liveChanges == 0)
        // Rapid burst coalesced into a single debounced state-change callback.
        #expect(callbackCount == 1)

        // Going unavailable flips liveHostIDs back -> invalidates observer once.
        feed.receive(.unavailable, from: host)
        try await waitUntil { liveChanges == 1 }
        #expect(!feed.isLive(host.id))
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Condition not met in time")
    }
}

/// Records each update stream the feed opens and each one it ends.
@MainActor
private final class Subscriptions {
    private(set) var opened: [UUID] = []
    private(set) var ended: [UUID] = []

    func open(_ id: UUID) -> AsyncStream<RemoteWorktreeUpdate> {
        opened.append(id)
        let (stream, continuation) = AsyncStream<RemoteWorktreeUpdate>.makeStream()
        continuation.onTermination = { _ in Task { @MainActor in self.ended.append(id) } }
        return stream
    }
}
#endif
