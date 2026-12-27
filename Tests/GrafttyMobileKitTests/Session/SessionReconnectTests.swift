#if canImport(UIKit)
import CryptoKit
import Foundation
import GhosttyTerminal
import SwiftUI
import Testing
@testable import GrafttyMobileKit
import GrafttyProtocol

@Suite
@MainActor
struct SessionReconnectTests {

    final class FailingWS: WebSocketClient, @unchecked Sendable {
        func send(_ frame: WebSocketFrame) async throws {}
        func receive() async throws -> WebSocketFrame {
            throw URLError(.networkConnectionLost)
        }
        func close() {}
    }

    /// Parks every receive until the test finishes `release`, then fails it,
    /// so a test controls when the terminal channel fails instead of racing
    /// it. `receiveCalls` lets the test wait until the client is parked.
    final class GatedFailingWS: WebSocketClient, @unchecked Sendable {
        private let release: AsyncStream<Void>
        private let ended: Bool
        private let lock = NSLock()
        private var _receiveCalls = 0
        var receiveCalls: Int { lock.withLock { _receiveCalls } }
        init(release: AsyncStream<Void>, ended: Bool = false) {
            self.release = release
            self.ended = ended
        }
        func send(_ frame: WebSocketFrame) async throws {}
        func receive() async throws -> WebSocketFrame {
            lock.withLock { _receiveCalls += 1 }
            for await _ in release {}
            if ended { throw TerminalSessionClient.ClientError.sessionEnded(exitStatus: 0) }
            throw URLError(.networkConnectionLost)
        }
        func close() {}
    }

    final class IdleWS: WebSocketClient, @unchecked Sendable {
        func send(_ frame: WebSocketFrame) async throws {}
        func receive() async throws -> WebSocketFrame {
            try await Task.sleep(nanoseconds: 60_000_000_000)
            throw CancellationError()
        }
        func close() {}
    }

    final class EndedWS: WebSocketClient, @unchecked Sendable {
        let status: Int
        init(status: Int = 0) { self.status = status }
        func send(_ frame: WebSocketFrame) async throws {}
        func receive() async throws -> WebSocketFrame {
            throw TerminalSessionClient.ClientError.sessionEnded(exitStatus: status)
        }
        func close() {}
    }

    final class FactoryRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _creations = 0
        var creations: Int { lock.withLock { _creations } }
        var nextProvider: @Sendable () -> WebSocketClient = { IdleWS() }
        func make() -> WebSocketClient {
            lock.withLock {
                _creations += 1
                return nextProvider()
            }
        }
    }

    /// Wait briefly so the spawned receive Task reaches the await point.
    /// Use `waitUntil` when assertions depend on an async state transition.
    func quiesce() async {
        try? await Task.sleep(nanoseconds: 50_000_000)
    }

    /// Waits for an async state transition without assuming a fixed amount of
    /// scheduler progress. Simulator startup and CryptoKit key construction
    /// can make the remote-provider path take longer than `quiesce()` on CI.
    func waitUntil(
        timeout: TimeInterval = 2.0,
        _ condition: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    @Test("""
    @spec IOS-7.18: When the scene becomes active and unlocked after the retained pane pool suspends, the application shall resume and revalidate each mounted non-ended pane once, even if its view missed suspension, without redialing healthy panes.
    """)
    func missedPaneSuspension() async throws {
        let pool = RetainedPaneClientPool<RetainedMobilePane>()
        defer { pool.stopAll() }
        let hostID = UUID()
        let a = MountedPane("a", hostID: hostID, pool: pool)
        let b = MountedPane("b", hostID: hostID, pool: pool)
        await waitUntil { a.dials == 1 && b.dials == 1 }
        try #require(a.dials == 1 && b.dials == 1)

        pool.suspendAll()
        // Only B's background task ran before SwiftUI cancelled the old tasks.
        await b.drive(.background)
        #expect(a.connection == .live)
        #expect(b.connection == .suspended)
        #expect(a.pane.requiresValidation && b.pane.requiresValidation)
        await a.drive(.active, unlocked: false)
        await b.drive(.active, unlocked: false)
        #expect(a.pane.client.renderPace == .reduced(interval: SessionClient.reducedRenderPaceInterval))
        #expect(b.pane.client.renderPace == .reduced(interval: SessionClient.reducedRenderPaceInterval))
        #expect(a.validations == 0 && b.validations == 0)
        #expect(a.pane.requiresValidation && b.pane.requiresValidation)

        for pane in [a, b] {
            await pane.drive(.active)
            await pane.drive(.active)
        }
        await waitUntil { a.dials == 2 && b.dials == 2 }
        #expect(a.dials == 2)
        #expect(b.dials == 2)
        #expect(a.validations == 1)
        #expect(b.validations == 1)
        #expect(!a.pane.requiresValidation)
        #expect(!b.pane.requiresValidation)
    }

    @Test("Unlock resumes only the suspended pane while a healthy sibling stays connected")
    func healthySiblingSkipsResume() async throws {
        let pool = RetainedPaneClientPool<RetainedMobilePane>()
        defer { pool.stopAll() }
        let hostID = UUID()
        let a = MountedPane("a", hostID: hostID, pool: pool)
        let b = MountedPane("b", hostID: hostID, pool: pool)
        await waitUntil { a.dials == 1 && b.dials == 1 }
        try #require(a.dials == 1 && b.dials == 1)

        a.pane.suspend()
        await a.drive(.active, unlocked: false)
        await a.drive(.inactive)
        #expect(a.pane.client.renderPace == .reduced(interval: SessionClient.reducedRenderPaceInterval))
        #expect(a.validations == 0)
        #expect(a.pane.requiresValidation)
        await a.drive(.active)
        await b.drive(.active)
        await waitUntil { a.dials == 2 }
        #expect(a.dials == 2)
        #expect(a.validations == 1)
        #expect(b.dials == 1)
        #expect(b.validations == 0)
    }

    @Test("Suspension after EOF cannot revive a pane even before its view observes the exit")
    func staleLivePaneAfterEOF() async throws {
        let pool = RetainedPaneClientPool<RetainedMobilePane>()
        defer { pool.stopAll() }
        let factory = FactoryRecorder()
        factory.nextProvider = { EndedWS() }
        let ended = MountedPane("ended", hostID: UUID(), pool: pool, factory: factory)
        await waitUntil { ended.pane.client.connectionState == .ended }
        try #require(ended.pane.client.connectionState == .ended)
        pool.suspendAll()
        await ended.drive(.active)
        ended.connection = .ended
        await ended.drive(.active)
        #expect(ended.validations == 0)
        #expect(ended.dials == 1)
    }

    @MainActor
    private final class MountedPane {
        let pane: RetainedMobilePane
        let factory: FactoryRecorder
        var connection = SingleSessionView.ConnectionState.live
        var validations = 0
        var dials: Int { factory.creations }

        init(_ name: String, hostID: UUID, pool: RetainedPaneClientPool<RetainedMobilePane>,
             factory: FactoryRecorder = FactoryRecorder()) {
            self.factory = factory
            let key = RetainedPaneClientPool<RetainedMobilePane>.Key(hostID: hostID, sessionName: name)
            pool.attach(key, owner: UUID())
            pane = pool.acquire(key) {
                RetainedMobilePane(client: SessionClient(sessionName: name, webSocketFactory: { factory.make() }))
            }
        }

        func drive(_ scene: ScenePhase, unlocked: Bool = true) async {
            await SingleSessionView.driveConnection(
                scene: scene, gateUnlocked: unlocked,
                connection: .init(get: { self.connection }, set: { self.connection = $0 }),
                client: pane.client, retainedPane: pane,
                openTerminal: { Issue.record("Unexpected cold open") },
                verifyThenOpen: {
                    validations += 1
                    pane.resume()
                    connection = .live
                }
            )
        }
    }

    @Test("""
    @spec IOS-7.4: On authenticated terminal-channel failure for a pane whose session name is still present in the latest paired panes-state snapshot, the application shall display a per-pane "disconnected" banner with "Reconnect" and "Back to worktrees" buttons. While the host view is visible, the application shall retry automatically with exponential backoff: the delay starts at 1 second, doubles after each successive failure, and is capped at 30 seconds. Each successful connect resets the delay to 1 second. When the host view is not visible, no automatic retry shall occur.
    """)
    func receiveErrorTransitionsToReconnecting() async throws {
        let clock = VirtualClock()
        let factory = FactoryRecorder()
        let failure = AsyncStream<Void>.makeStream()
        let ws = GatedFailingWS(release: failure.stream)
        factory.nextProvider = { ws }
        let client = SessionClient(
            sessionName: "s",
            webSocketFactory: { factory.make() },
            clock: clock,
            backoffSchedule: [1, 2, 4, 8, 16, 30]
        )
        defer { client.stop() }
        client.start()
        // The client is parked in receive on the dialled channel, with its
        // failure still held back. The client starts out `.live`, so wait for
        // the receive, not the state.
        await waitUntil { ws.receiveCalls == 1 }
        #expect(factory.creations == 1)
        #expect(ws.receiveCalls == 1)
        #expect(client.connectionState == .live)

        failure.continuation.finish()
        // A fixed sleep could read the state before the failure landed and
        // see `.live` (#632), so wait for the transition. The virtual clock
        // never advances, so the client stays parked in its first 1 s backoff
        // and no second dial can follow.
        await waitUntil {
            client.connectionState == .reconnecting(attempt: 1) &&
                clock.hasPendingSleep(for: 1.0)
        }
        #expect(client.connectionState == .reconnecting(attempt: 1))
        #expect(clock.hasPendingSleep(for: 1.0))
        #expect(factory.creations == 1)
    }

    @Test("""
    @spec IOS-7.5: When the host reports that a live terminal process reached EOF, the iPad application shall mark that pane ended and shall not reconnect its terminal channel. Clean process exit is distinct from the retryable authenticated-channel failures in `IOS-7.4`; reattaching after EOF can recreate the zmx session before the host removes the pane from its authoritative split tree.
    """)
    func cleanTerminalExitStopsWithoutReconnect() async throws {
        let clock = VirtualClock()
        let factory = FactoryRecorder()
        let failure = AsyncStream<Void>.makeStream()
        defer { failure.continuation.finish() }
        let ws = GatedFailingWS(release: failure.stream, ended: true)
        factory.nextProvider = { ws }
        let client = SessionClient(
            sessionName: "s",
            webSocketFactory: { factory.make() },
            clock: clock,
            backoffSchedule: [1, 2, 4]
        )
        defer { client.stop() }
        client.start()
        await waitUntil { ws.receiveCalls == 1 }
        try #require(ws.receiveCalls == 1)
        try #require(client.connectionState == .live)
        failure.continuation.finish()
        await waitUntil { client.connectionState == .ended }
        try #require(client.connectionState == .ended)
        #expect(factory.creations == 1)
        // A retry would have registered the first 1 s backoff sleep.
        #expect(!clock.hasPendingSleep(for: 1))
    }

    @Test("@spec IOS-7.16: When a host reports a terminal exit, mobile shall retain the status for diagnosis and prevent automatic reconnection even after a signal exit.", arguments: [0, 137])
    func terminallyEndedClientCannotBeRevived(status: Int) async {
        let factory = FactoryRecorder()
        factory.nextProvider = { EndedWS(status: status) }
        let client = SessionClient(
            sessionName: "s",
            webSocketFactory: { factory.make() },
            backoffSchedule: [1]
        )
        defer { client.stop() }
        client.start()
        await waitUntil {
            client.connectionState == .ended
        }
        #expect(client.connectionState == .ended)

        #expect(client.terminalExitStatus == status)
        client.forceReconnectNow()
        await quiesce()
        client.suspend()
        client.resume()
        await quiesce()

        #expect(client.connectionState == .ended)
        #expect(factory.creations == 1)
    }

    @Test
    func backoffEscalatesAcrossRepeatedFailures() async throws {
        let clock = VirtualClock()
        let factory = FactoryRecorder()
        factory.nextProvider = { FailingWS() }
        let client = SessionClient(
            sessionName: "s",
            webSocketFactory: {
                // Exercise a dial that takes longer than the old 50ms wait.
                try await Task.sleep(nanoseconds: 100_000_000)
                return factory.make()
            },
            clock: clock,
            backoffSchedule: [1, 2, 4]
        )
        defer { client.stop() }
        client.start()
        await waitUntil {
            client.connectionState == .reconnecting(attempt: 1) &&
                factory.creations == 1 && clock.hasPendingSleep(for: 1.0)
        }
        // After first failure, attempt 1 with 1s delay pending.
        #expect(client.connectionState == .reconnecting(attempt: 1))
        #expect(factory.creations == 1)
        try #require(clock.hasPendingSleep(for: 1.0))
        clock.advance(by: 1.0)
        await waitUntil {
            client.connectionState == .reconnecting(attempt: 2) &&
                factory.creations == 2 && clock.hasPendingSleep(for: 2.0)
        }
        // Second WS attempted, fails, attempt 2 with 2s delay pending.
        #expect(client.connectionState == .reconnecting(attempt: 2))
        #expect(factory.creations == 2)
        try #require(clock.hasPendingSleep(for: 2.0))
        clock.advance(by: 2.0)
        await waitUntil {
            client.connectionState == .reconnecting(attempt: 3) &&
                factory.creations == 3 && clock.hasPendingSleep(for: 4.0)
        }
        #expect(client.connectionState == .reconnecting(attempt: 3))
        #expect(factory.creations == 3)
        #expect(clock.hasPendingSleep(for: 4.0))
    }

    @Test
    func successfulConnectResetsAttemptCounter() async throws {
        let clock = VirtualClock()
        let factory = FactoryRecorder()
        // FactoryRecorder.make runs nextProvider under its lock, so this
        // counter is only ever touched serially despite the Sendable closure.
        nonisolated(unsafe) var calls = 0
        factory.nextProvider = {
            calls += 1
            return calls == 1 ? FailingWS() : IdleWS()
        }
        let client = SessionClient(
            sessionName: "s",
            webSocketFactory: {
                // A slow dial exposes fixed-delay assumptions on busy CI runners.
                try await Task.sleep(nanoseconds: 100_000_000)
                return factory.make()
            },
            clock: clock,
            backoffSchedule: [1, 2, 4]
        )
        defer { client.stop() }
        client.start()
        await waitUntil {
            client.connectionState == .reconnecting(attempt: 1) &&
                factory.creations == 1 && clock.hasPendingSleep(for: 1.0)
        }
        #expect(client.connectionState == .reconnecting(attempt: 1))
        try #require(clock.hasPendingSleep(for: 1.0),
                     "the first backoff sleep must be registered before time advances")
        clock.advance(by: 1.0)
        await waitUntil {
            factory.creations == 2 && client.connectionState == .live
        }
        #expect(factory.creations == 2)
        // Second WS is IdleWS — receive parks → state is .live.
        #expect(client.connectionState == .live)
    }

    @Test
    func forceReconnectNowCancelsBackoffSleep() async throws {
        let clock = VirtualClock()
        let factory = FactoryRecorder()
        let failure = AsyncStream<Void>.makeStream()
        defer { failure.continuation.finish() }
        let ws = GatedFailingWS(release: failure.stream)
        factory.nextProvider = { ws }
        let client = SessionClient(
            sessionName: "s",
            webSocketFactory: { factory.make() },
            clock: clock,
            backoffSchedule: [30]  // long enough we won't auto-trigger
        )
        defer { client.stop() }
        client.start()
        await waitUntil { ws.receiveCalls == 1 }
        try #require(ws.receiveCalls == 1)
        try #require(client.connectionState == .live)
        failure.continuation.finish()
        await waitUntil {
            client.connectionState == .reconnecting(attempt: 1) && clock.hasPendingSleep(for: 30)
        }
        try #require(client.connectionState == .reconnecting(attempt: 1))
        try #require(clock.hasPendingSleep(for: 30))
        let beforeForce = factory.creations
        client.forceReconnectNow()
        await waitUntil {
            factory.creations == beforeForce + 1 && ws.receiveCalls == 2 &&
                clock.hasPendingSleep(for: 30)
        }
        #expect(factory.creations == beforeForce + 1)
        #expect(ws.receiveCalls == 2)
        #expect(clock.hasPendingSleep(for: 30))
    }

    @Test(arguments: [false, true])
    func stopDuringBackoffCancelsCleanly(slowDial: Bool) async throws {
        let clock = VirtualClock()
        let factory = FactoryRecorder()
        factory.nextProvider = { FailingWS() }
        let client = SessionClient(
            sessionName: "s",
            webSocketFactory: {
                // Exercise a dial that outlasts the former fixed 50ms wait.
                if slowDial { try await Task.sleep(for: .milliseconds(100)) }
                return factory.make()
            },
            clock: clock,
            backoffSchedule: [10]  // long enough we'd never reach it
        )
        defer { client.stop() }
        client.start()
        await waitUntil {
            client.connectionState == .reconnecting(attempt: 1) &&
                factory.creations == 1 && clock.hasPendingSleep(for: 10.0)
        }
        try #require(client.connectionState == .reconnecting(attempt: 1),
                     "the initial receive failure must reach backoff before stop")
        try #require(clock.hasPendingSleep(for: 10.0),
                     "the virtual backoff must be registered before stop")
        let snapshot = factory.creations
        #expect(snapshot == 1)
        client.stop()
        await waitUntil { !clock.hasPendingSleep(for: 10.0) }
        try #require(!clock.hasPendingSleep(for: 10.0),
                     "stop must cancel the registered backoff sleep")
        // No additional factory calls after stop, even past the retry deadline.
        clock.advance(by: 10.0)
        await quiesce()
        #expect(factory.creations == snapshot)
    }

    // MARK: - W3 Task 4 / Task-3 finding 1: per-dial coordinator re-consult

    /// Builds a `RemoteHostConnection` that was never negotiated —
    /// `openTerminalSession` throws `ConnectionError.notConnected`
    /// synchronously (no networking, no WebRTC handshake), which is
    /// exactly what a connection looks like once
    /// `RemoteConnectionCoordinator.invalidate(host:)` has torn it down
    /// out from under a still-dialing `SessionClient`.
    private nonisolated static func makeDeadConnection() -> DirectSSHHostConnection {
        let key = Curve25519.Signing.PrivateKey()
        let fingerprint = RemoteIdentityFingerprint(
            of: try! RemoteIdentityPublicKey(rawRepresentation: key.publicKey.rawRepresentation)
        )
        return DirectSSHHostConnection(clientKey: key, expectedHostFingerprint: fingerprint)
    }

    /// Thread-safe counter recording how many times
    /// `remoteConnectionProvider` was invoked. Each call returns a FRESH
    /// dead connection (never the same instance twice) — mirroring what
    /// `RemoteConnectionCoordinator.connection(for:)` does after an
    /// eviction: hand back a newly negotiated (here: newly *constructed*,
    /// deliberately never negotiated) connection rather than the same
    /// stale one.
    private final class ProviderRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _invocationCount = 0
        var invocationCount: Int { lock.withLock { _invocationCount } }

        func provide() async -> DirectSSHHostConnection? {
            lock.withLock { _invocationCount += 1 }
            return makeDeadConnection()
        }
    }

    @Test("""
    W3 Task 4 (closes Task-3 finding 1, HIGH): `SessionClient.live`'s `remoteConnectionProvider` shall be re-consulted on EVERY dial the internal backoff loop performs, not resolved once and baked into the WebSocket factory closure — the prior behavior redialed a dead `RemoteHostConnection` forever, recoverable only by an external re-dial (a scenePhase flip).
    """)
    func remoteConnectionProviderIsReconsultedOnEveryBackoffAttempt() async throws {
        let clock = VirtualClock()
        let provider = ProviderRecorder()
        let client = SessionClient.live(
            sessionName: "s",
            remoteConnectionProvider: { await provider.provide() },
            clock: clock,
            backoffSchedule: [1, 2, 4]
        )
        defer { client.stop() }
        client.physicalViewportDidBecomeReady(InMemoryTerminalViewport(columns: 80, rows: 24,
            widthPixels: 960, heightPixels: 576, cellWidthPixels: 12, cellHeightPixels: 24))
        client.start()
        await waitUntil {
            provider.invocationCount == 1 &&
                client.connectionState == .reconnecting(attempt: 1) &&
                clock.hasPendingSleep(for: 1.0)
        }
        // First dial: the provider hands back a dead connection whose
        // `openTerminalSession` throws immediately, feeding the same
        // backoff path a plain socket failure would.
        #expect(provider.invocationCount == 1)
        #expect(client.connectionState == .reconnecting(attempt: 1))
        #expect(
            clock.hasPendingSleep(for: 1.0),
            "the first backoff sleep must be registered before time advances"
        )

        clock.advance(by: 1.0)
        await waitUntil {
            provider.invocationCount == 2 &&
                client.connectionState == .reconnecting(attempt: 2) &&
                clock.hasPendingSleep(for: 2.0)
        }
        // Second dial. Before this fix, the connection resolved for the
        // FIRST dial was captured by value in the factory closure and
        // reused forever — this asserts the provider closure itself,
        // not a cached connection, is what `SessionClient`'s backoff
        // loop calls on every attempt.
        #expect(provider.invocationCount == 2, "the provider must be asked again on the second dial, not just the first")
        #expect(client.connectionState == .reconnecting(attempt: 2))
        #expect(
            clock.hasPendingSleep(for: 2.0),
            "the second backoff sleep must be registered before time advances"
        )

        clock.advance(by: 2.0)
        await waitUntil {
            provider.invocationCount == 3 &&
                client.connectionState == .reconnecting(attempt: 3) &&
                clock.hasPendingSleep(for: 4.0)
        }
        #expect(provider.invocationCount == 3, "and again on the third dial")
        #expect(client.connectionState == .reconnecting(attempt: 3))
    }
}
#endif
