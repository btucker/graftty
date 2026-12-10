import AppKit
import CryptoKit
import Foundation
import GrafttyHostAgent
import GrafttyKit
import GrafttyProtocol
import os
import Testing
@testable import Graftty

@MainActor
@Suite("PortScanObserverTracker")
struct PortScanObserverTrackerTests {
    @Test("@spec PORTS-1.1: While a pane is registered, memory pressure is normal, and either the Mac application is active or a remote observer is connected, the application shall scan its process subtree's TCP listening sockets every two seconds, pausing inactive scans when no remote observer is attached and resuming immediately when the application becomes active or a remote observer connects.")
    func pausesWhenInactiveWithoutObserversAndResumesForPairedClientsOrActivation() async throws {
        let now = ContinuousClock.now
        let center = NotificationCenter()
        let tracker = PortScanObserverTracker(webLeaseDuration: .seconds(30), clock: { now })
        let ticker = PollingTicker(
            interval: .milliseconds(25),
            pressure: MacMemoryPressure(),
            notificationCenter: center,
            initialIsActive: { true },
            pauseWhenInactive: { !tracker.hasRemoteObservers }
        )
        tracker.onChange = { _ in ticker.reevaluatePauseState() }

        var ticks = 0
        ticker.start { ticks += 1 }
        defer { ticker.stop() }

        // Active Mac app scans normally.
        let activeDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ticks < 2 && ContinuousClock.now < activeDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(ticks >= 2)

        // Becoming inactive with no remote observers pauses background ticks.
        center.post(name: NSApplication.didResignActiveNotification, object: nil)
        try await Task.sleep(for: .milliseconds(60))
        let pausedCount = ticks
        try await Task.sleep(for: .milliseconds(120))
        #expect(ticks == pausedCount)

        // Connecting a paired client (panes-state feed subscriber) while Mac stays inactive resumes scanning immediately.
        tracker.setPanesFeedSubscribers(feed: .local, count: 1)
        let remoteDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ticks < pausedCount + 2 && ContinuousClock.now < remoteDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(ticks >= pausedCount + 2)

        // Disconnecting that paired client while still inactive pauses scanning again.
        tracker.setPanesFeedSubscribers(feed: .local, count: 0)
        try await Task.sleep(for: .milliseconds(60))
        let afterDisconnectCount = ticks
        try await Task.sleep(for: .milliseconds(120))
        #expect(ticks == afterDisconnectCount)

        // Returning to active Mac app resumes scanning immediately.
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        let resumeDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ticks <= afterDisconnectCount && ContinuousClock.now < resumeDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(ticks > afterDisconnectCount)
    }

    @Test("Tracks panes feeds, active SSH peers, remote terminal attachments, and web poll leases")
    func aggregatesAllRemoteObserverSources() async throws {
        var now = ContinuousClock.now
        let gate = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
        let sleepCalls = OSAllocatedUnfairLock(initialState: 0)
        let tracker = PortScanObserverTracker(
            webLeaseDuration: .seconds(30),
            clock: { now },
            sleep: { _ in
                sleepCalls.withLock { $0 += 1 }
                await withCheckedContinuation { continuation in
                    gate.withLock { $0 = continuation }
                }
            }
        )
        var changes: [Bool] = []
        tracker.onChange = { changes.append($0) }

        #expect(!tracker.hasRemoteObservers)

        tracker.setActiveRemotePeerCount(1)
        #expect(tracker.hasRemoteObservers)
        #expect(changes == [true])

        tracker.setHasRemoteAttachments(true)
        #expect(changes == [true]) // Already active; no duplicate flip.

        tracker.setActiveRemotePeerCount(0)
        #expect(tracker.hasRemoteObservers)
        #expect(changes == [true])

        tracker.setHasRemoteAttachments(false)
        #expect(!tracker.hasRemoteObservers)
        #expect(changes == [true, false])

        // Repeated polls while a lease is active reuse one expiry task without churn.
        tracker.recordWebPanesPoll()
        tracker.recordWebPanesPoll()
        #expect(tracker.hasRemoteObservers)
        #expect(changes == [true, false, true])

        let waitDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while gate.withLock({ $0 == nil }) && ContinuousClock.now < waitDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(sleepCalls.withLock { $0 } == 1)

        now = now.advanced(by: .seconds(31))
        gate.withLock { continuation -> CheckedContinuation<Void, Never>? in
            let current = continuation
            continuation = nil
            return current
        }?.resume()

        let expireDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while changes.count < 4 && ContinuousClock.now < expireDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!tracker.hasRemoteObservers)
        #expect(changes == [true, false, true, false])
    }

    @Test("ActiveRemotePeerRegistry and RemoteAttachmentRegistry notify presence transitions")
    func registriesNotifyObserverTransitions() async throws {
        let peerRegistry = ActiveRemotePeerRegistry()
        defer { peerRegistry.onCountChanged = nil }
        let peerCounts = OSAllocatedUnfairLock(initialState: [Int]())
        peerRegistry.onCountChanged = {
            peerCounts.withLock { $0.append(peerRegistry.count) }
        }
        let key = Curve25519.Signing.PrivateKey()
        let publicKey = try RemoteIdentityPublicKey(rawRepresentation: key.publicKey.rawRepresentation)
        let entryID = peerRegistry.register(
            peerID: RemoteDeviceID(value: "iphone"),
            fingerprint: RemoteIdentityFingerprint(of: publicKey),
            close: {}
        )
        #expect(peerRegistry.count == 1)
        peerRegistry.unregister(entryID: entryID)
        #expect(peerRegistry.count == 0)
        #expect(peerCounts.withLock { $0 } == [1, 0])

        let attachmentRegistry = RemoteAttachmentRegistry()
        defer { attachmentRegistry.onAnyAttachmentChanged = nil }
        let attachmentStates = OSAllocatedUnfairLock(initialState: [Bool]())
        attachmentRegistry.onAnyAttachmentChanged = {
            attachmentStates.withLock { $0.append(attachmentRegistry.hasAnyRemoteAttachment) }
        }
        #expect(!attachmentRegistry.hasAnyRemoteAttachment)
        attachmentRegistry.attach(sessionName: "s1")
        attachmentRegistry.attach(sessionName: "s2")
        #expect(attachmentRegistry.hasAnyRemoteAttachment)
        attachmentRegistry.detach(sessionName: "s1")
        #expect(attachmentRegistry.hasAnyRemoteAttachment)
        attachmentRegistry.detach(sessionName: "s2")
        #expect(!attachmentRegistry.hasAnyRemoteAttachment)
        #expect(attachmentStates.withLock { $0 } == [true, false])
    }

    @Test("Deallocating SharedPanesStateFeed with active subscribers resets observer count to zero")
    func deallocatingPanesFeedClearsObserverCount() async throws {
        let tracker = PortScanObserverTracker()
        let changes = AppStateChanges()
        var feed: SharedPanesStateFeed? = SharedPanesStateFeed(
            changes: changes,
            settle: { _ in },
            ticks: { AsyncStream { $0.finish() } },
            onSubscriberCountChanged: { [weak tracker] count in
                tracker?.setPanesFeedSubscribers(feed: .local, count: count)
            },
            snapshot: { .snapshot([], sidebar: SidebarSnapshot(projects: [])) }
        )
        let cancellable = await feed!.subscribe { _ in }
        #expect(tracker.hasRemoteObservers)
        // Release the feed before cancellation cleanup executes.
        feed = nil
        cancellable.cancel()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while tracker.hasRemoteObservers && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!tracker.hasRemoteObservers)
    }

    @Test("SharedPanesStateV3Feed tracks active subscribers and clears observer count on deallocation")
    func v3PanesFeedTracksAndClearsObserverCount() async throws {
        let tracker = PortScanObserverTracker()
        let changes = AppStateChanges()
        var feed: SharedPanesStateV3Feed? = SharedPanesStateV3Feed(
            localDeviceID: RemoteDeviceID(value: "local-mac"),
            changes: changes,
            settle: { _ in },
            ticks: { AsyncStream { $0.finish() } },
            onSubscriberCountChanged: { [weak tracker] count in
                tracker?.setPanesFeedSubscribers(feed: .relayedV3, count: count)
            },
            snapshot: { _ in .snapshot([], sidebar: SidebarSnapshot(projects: [])) }
        )
        let handle = await feed!.subscribe(.init()) { _ in }
        #expect(tracker.hasRemoteObservers)
        feed = nil
        handle.cancel()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while tracker.hasRemoteObservers && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!tracker.hasRemoteObservers)
    }
}
