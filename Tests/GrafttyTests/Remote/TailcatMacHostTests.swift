import CryptoKit
import Foundation
@testable import Graftty
import GrafttyHostAgent
import GrafttyKit
import GrafttyProtocol
import GrafttyTailcat
import Testing

@Suite("TailcatMacHost lifecycle and Mac invite enrollment")
struct TailcatMacHostTests {
    private struct MemoryListenerStore: TailcatListenerStateStore {
        func load() throws -> TailcatListenerState? { nil }
        func save(_ state: TailcatListenerState) throws {}
    }

    private struct ListenerError: Error {}

    private final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        private var _attempts = 0
        private var _sleeps: [Duration] = []
        private var _activeSleeps: [CheckedContinuation<Void, any Error>] = []
        private var _readyContinuations: [CheckedContinuation<Void, Never>] = []
        private var _runHandler: ((Int, @escaping @Sendable (TailcatEndpoint) async -> Void) async throws -> Void)?

        var attempts: Int { lock.withLock { _attempts } }
        var sleeps: [Duration] { lock.withLock { _sleeps } }

        func setRunHandler(_ handler: @escaping (Int, @escaping @Sendable (TailcatEndpoint) async -> Void) async throws -> Void) {
            lock.withLock { _runHandler = handler }
        }

        func run(onReady: @escaping @Sendable (TailcatEndpoint) async -> Void) async throws {
            let attempt = lock.withLock { () -> Int in
                _attempts += 1
                return _attempts
            }
            let handler = lock.withLock { _runHandler }
            if let handler {
                try await handler(attempt, onReady)
            }
        }

        func recordSleep(_ duration: Duration) async throws {
            lock.withLock { _sleeps.append(duration) }
            try Task.checkCancellation()
        }
    }

    private static func makeDummyServer(
        trustedPeerStore: TrustedPeerStore,
        inviteBook: RunnerInviteBook
    ) async -> DirectSSHHostServer {
        let server = DirectSSHHostServer(
            hostKey: Curve25519.Signing.PrivateKey(),
            trustedPeerStore: trustedPeerStore,
            streamFactory: { _, _ in throw ListenerError() },
            panesStateSubscribe: { _ in .init {} },
            paneControlMutator: { _ in .ok },
            displayOwnershipStore: .init()
        )
        await server.setInviteEnrollment(TailcatMacHost.inviteEnrollment(book: inviteBook, trustedPeerStore: trustedPeerStore))
        return server
    }

    @Test("@spec REMOTE-33.26: When the Mac Tailcat listener fails or the Mac wakes from sleep or regains network connectivity, TailcatMacHost shall retry with exponential backoff (resetting delay after coming up) and restart immediately on wake or network recovery.")
    @MainActor
    func retriesWithBackoffAndRestartsOnWakeAndNetworkRecovery() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tailcat-mac-host-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = TrustedPeerStore(directory: dir)
        let probe = Probe()

        let reachedAttempt4 = AsyncStream<Void>.makeStream()
        let attempt4Park = AsyncStream<Void>.makeStream()
        let reachedAttempt5 = AsyncStream<Void>.makeStream()

        probe.setRunHandler { attempt, onReady in
            switch attempt {
            case 1:
                throw ListenerError()
            case 2:
                throw ListenerError()
            case 3:
                await onReady(TailcatEndpoint(address: "tailcat-fixture-3", port: 8801))
                throw ListenerError()
            case 4:
                await onReady(TailcatEndpoint(address: "tailcat-fixture-4", port: 8801))
                reachedAttempt4.continuation.yield(())
                for await _ in attempt4Park.stream { break }
            default:
                await onReady(TailcatEndpoint(address: "tailcat-fixture-\(attempt)", port: 8801))
                reachedAttempt5.continuation.yield(())
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
        }

        let host = TailcatMacHost(
            initialRetryDelay: .seconds(2),
            maxRetryDelay: .seconds(60),
            runListener: { _, _, _, onReady in
                try await probe.run(onReady: onReady)
            },
            sleep: { duration in
                try await probe.recordSleep(duration)
            },
            observeSystemEvents: false
        )
        defer { host.stop() }

        host.start(
            makeServer: { await Self.makeDummyServer(trustedPeerStore: store, inviteBook: host.inviteBook) },
            store: MemoryListenerStore()
        )

        // Wait until attempt 4 comes up (after 2s -> 4s -> came up on 3 -> reset to 2s!).
        var iter4 = reachedAttempt4.stream.makeAsyncIterator()
        _ = await iter4.next()
        #expect(probe.sleeps == [.seconds(2), .seconds(4), .seconds(2)])
        #expect(host.endpoint == TailcatEndpoint(address: "tailcat-fixture-4", port: 8801))

        // System wake must restart the listener immediately.
        host.handleSystemWake()
        var iter5 = reachedAttempt5.stream.makeAsyncIterator()
        _ = await iter5.next()
        #expect(probe.attempts >= 5)
        #expect(host.endpoint?.address == "tailcat-fixture-5")

        // Network path going offline then satisfied must trigger another restart.
        let beforeNet = probe.attempts
        host.handleNetworkPathSatisfied(false)
        host.handleNetworkPathSatisfied(true)
        let deadline = ContinuousClock.now + .seconds(2)
        while probe.attempts == beforeNet && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(probe.attempts > beforeNet)
    }

    /// NWPathMonitor reports the current path as soon as it starts. That first
    /// report must not cancel a listener that is still coming up.
    @Test("@spec REMOTE-33.40: When the Mac's network is already available as its Tailcat listener starts, the application shall not restart that listener.", .timeLimit(.minutes(1)))
    @MainActor
    func initialSatisfiedPathDoesNotRestartAListenerStillComingUp() async throws {
        let probe = Probe()
        let started = AsyncStream<Void>.makeStream()
        probe.setRunHandler { _, _ in
            started.continuation.yield(())
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
        }
        let host = TailcatMacHost(
            runListener: { _, _, _, onReady in try await probe.run(onReady: onReady) },
            sleep: { try await probe.recordSleep($0) },
            observeSystemEvents: false
        )
        defer { host.stop() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tailcat-mac-path-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = TrustedPeerStore(directory: dir)
        host.start(
            makeServer: { await Self.makeDummyServer(trustedPeerStore: store, inviteBook: host.inviteBook) },
            store: MemoryListenerStore()
        )
        var iterator = started.stream.makeAsyncIterator()
        _ = await iterator.next()

        host.handleNetworkPathSatisfied(true)
        host.handleNetworkPathSatisfied(true)
        try await Task.sleep(for: .milliseconds(200))
        #expect(probe.attempts == 1)
    }

    /// A path report while the listener waits out its backoff still retries at once.
    @Test(.timeLimit(.minutes(1)))
    @MainActor
    func satisfiedPathCutsBackoffShort() async throws {
        let probe = Probe()
        probe.setRunHandler { attempt, _ in
            if attempt == 1 { throw ListenerError() }
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
        }
        let sleeping = AsyncStream<Void>.makeStream()
        let host = TailcatMacHost(
            runListener: { _, _, _, onReady in try await probe.run(onReady: onReady) },
            sleep: { duration in
                try await probe.recordSleep(duration)
                sleeping.continuation.yield(())
                try await Task.sleep(for: .seconds(600))
            },
            observeSystemEvents: false
        )
        defer { host.stop() }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tailcat-mac-backoff-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = TrustedPeerStore(directory: dir)
        host.start(
            makeServer: { await Self.makeDummyServer(trustedPeerStore: store, inviteBook: host.inviteBook) },
            store: MemoryListenerStore()
        )
        var iterator = sleeping.stream.makeAsyncIterator()
        _ = await iterator.next()

        host.handleNetworkPathSatisfied(true)
        let deadline = ContinuousClock.now + .seconds(5)
        while probe.attempts < 2 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(probe.attempts == 2)
    }

    @Test("@spec REMOTE-33.27: When a Mac host issues a one-time Tailcat invite and a peer redeems it, the Mac shall trust the peer with its declared device kind and refuse secret reuse or conflicting key takeover for an existing device ID.")
    @MainActor
    func issuesMacInviteAndEnrollsPeerOnceWithoutReplacingExistingKey() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tailcat-mac-invite-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = TrustedPeerStore(directory: dir)
        let hostKey = Curve25519.Signing.PrivateKey()
        let identity = LinuxHostIdentity(
            deviceID: "mac-host-1",
            displayName: "Studio Mac",
            publicKey: hostKey.publicKey.rawRepresentation.base64EncodedString(),
            port: DirectSSHHostServer.defaultPort,
            supportsTailcat: true
        )

        let ready = AsyncStream<Void>.makeStream()
        let host = TailcatMacHost(
            runListener: { _, _, _, onReady in
                await onReady(TailcatEndpoint(address: "mac-tailcat-addr", port: 8801))
                ready.continuation.yield(())
                while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
            },
            observeSystemEvents: false
        )
        defer { host.stop() }
        // Before listener is ready, no invite is issued.
        #expect(host.makeInvite() == nil)

        host.start(
            makeServer: { await Self.makeDummyServer(trustedPeerStore: store, inviteBook: host.inviteBook) },
            store: MemoryListenerStore(),
            identityProvider: { identity }
        )

        // Issue & redeem synchronously via inviteBook and enrollment closure.
        let enroll = TailcatMacHost.inviteEnrollment(book: host.inviteBook, trustedPeerStore: store)
        let issued = host.inviteBook.issue()
        let invite = HostInvite(
            identity: identity,
            endpoint: TailcatEndpoint(address: "mac-tailcat-addr", port: 8801),
            secret: issued.secret,
            expiresAt: issued.expiresAt,
            hostKind: .mac
        )
        let roundTripped = try HostInvite(parsing: invite.encoded())
        #expect(roundTripped.effectiveHostKind == .mac)
        #expect(roundTripped.identity == identity)

        let iphoneKey = Curve25519.Signing.PrivateKey()
        let iphonePub = try RemoteIdentityPublicKey(rawRepresentation: iphoneKey.publicKey.rawRepresentation)
        let token = HostEnrollmentToken(secret: roundTripped.secret, deviceID: "iphone-1", displayName: "My iPhone", deviceKind: .iphone)
        let parsedToken = try #require(HostEnrollmentToken(username: token.username))
        #expect(parsedToken.effectiveDeviceKind == .iphone)

        // First redemption succeeds with .iphone kind.
        let peer = try #require(enroll(parsedToken, iphonePub))
        #expect(peer.id == RemoteDeviceID(value: "iphone-1"))
        #expect(peer.kind == .iphone)
        #expect(try store.get(id: peer.id)?.kind == .iphone)

        // Second redemption of the same one-time secret is refused.
        #expect(enroll(parsedToken, iphonePub) == nil)

        // A fresh invite cannot hijack the existing deviceID with a different key.
        let secondSecret = host.inviteBook.issue().secret
        let attackerKey = Curve25519.Signing.PrivateKey()
        let attackerPub = try RemoteIdentityPublicKey(rawRepresentation: attackerKey.publicKey.rawRepresentation)
        let hijackToken = HostEnrollmentToken(secret: secondSecret, deviceID: "iphone-1", displayName: "Attacker", deviceKind: .iphone)
        #expect(enroll(hijackToken, attackerPub) == nil)
        #expect(try store.get(id: RemoteDeviceID(value: "iphone-1"))?.publicKey == iphonePub)
    }
}
