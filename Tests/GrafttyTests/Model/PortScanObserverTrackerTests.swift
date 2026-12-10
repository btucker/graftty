import AppKit
import CryptoKit
import Foundation
import GrafttyHostAgent
import GrafttyKit
import GrafttyProtocol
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
        let tracker = PortScanObserverTracker(webLeaseDuration: .seconds(30), clock: { now })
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

        tracker.recordWebPanesPoll(scheduleExpiry: false)
        #expect(tracker.hasRemoteObservers)
        #expect(changes == [true, false, true])

        now = now.advanced(by: .seconds(31))
        tracker.refreshWebLeaseExpiration()
        #expect(!tracker.hasRemoteObservers)
        #expect(changes == [true, false, true, false])
    }

    @Test("ActiveRemotePeerRegistry and RemoteAttachmentRegistry notify presence transitions")
    func registriesNotifyObserverTransitions() async throws {
        let peerRegistry = ActiveRemotePeerRegistry()
        let peerCounts = LockedBox<Int>([])
        peerRegistry.onCountChanged = { count in peerCounts.append(count) }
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
        #expect(peerCounts.snapshot() == [1, 0])

        let attachmentRegistry = RemoteAttachmentRegistry()
        let attachmentStates = LockedBox<Bool>([])
        attachmentRegistry.onAnyAttachmentChanged = { attached in attachmentStates.append(attached) }
        #expect(!attachmentRegistry.hasAnyRemoteAttachment)
        attachmentRegistry.attach(sessionName: "s1")
        attachmentRegistry.attach(sessionName: "s2")
        #expect(attachmentRegistry.hasAnyRemoteAttachment)
        attachmentRegistry.detach(sessionName: "s1")
        #expect(attachmentRegistry.hasAnyRemoteAttachment)
        attachmentRegistry.detach(sessionName: "s2")
        #expect(!attachmentRegistry.hasAnyRemoteAttachment)
        #expect(attachmentStates.snapshot() == [true, false])
    }
}

private final class LockedBox<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Element]
    init(_ initial: [Element]) { self.values = initial }
    func append(_ value: Element) { lock.withLock { values.append(value) } }
    func snapshot() -> [Element] { lock.withLock { values } }
}
