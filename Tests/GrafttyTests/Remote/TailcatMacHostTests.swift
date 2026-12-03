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
        await server.setInviteEnrollment(TailcatMacHost.inviteEnrollment(
            book: inviteBook, trustedPeerStore: trustedPeerStore,
            hostKey: try! RemoteIdentityPublicKey(rawRepresentation: Data(repeating: 1, count: 32)),
            isAccepting: { true }, approve: { _ in .unavailable }, withdraw: { _ in }))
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
    func issuesMacInviteAndEnrollsPeerOnceWithoutReplacingExistingKey() async throws {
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

        let hostPub = try RemoteIdentityPublicKey(rawRepresentation: hostKey.publicKey.rawRepresentation)
        let approvals = Approvals()
        let enroll = TailcatMacHost.inviteEnrollment(
            book: host.inviteBook, trustedPeerStore: store, hostKey: hostPub,
            isAccepting: { true }, approve: { await approvals.decide($0) }, withdraw: { approvals.withdrawn($0) })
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
        let nonce = HostEnrollmentToken.makeNonce()
        let token = HostEnrollmentToken(secret: roundTripped.secret, deviceID: "iphone-1", displayName: "My iPhone",
                                        deviceKind: .iphone, nonce: nonce)
        let parsedToken = try #require(HostEnrollmentToken(username: token.username))
        #expect(parsedToken.effectiveDeviceKind == .iphone)

        // Accepted: enrolled with the declared kind, and the request carried the shared code.
        approvals.next = .accepted
        let peer = try #require(await Self.decision(enroll(parsedToken, iphonePub)))
        #expect(peer.id == RemoteDeviceID(value: "iphone-1"))
        #expect(peer.kind == .iphone)
        #expect(try store.get(id: peer.id)?.kind == .iphone)
        #expect(approvals.requests.last?.code == PairingVerificationCode.invite(
            hostKey: hostPub, deviceKey: iphonePub, secret: issued.secret, nonce: nonce))
        #expect(approvals.requests.last?.origin == .invite)

        // The secret is spent: a second device presenting it is refused without a prompt.
        let otherPub = try RemoteIdentityPublicKey(rawRepresentation: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        let reuse = HostEnrollmentToken(secret: issued.secret, deviceID: "ipad-1", displayName: "iPad", deviceKind: .ipad, nonce: nonce)
        #expect(Self.isRefused(enroll(reuse, otherPub)))

        // A fresh invite cannot hijack the existing deviceID with a different key,
        // and is not spent by the attempt (REMOTE-34.8).
        let secondSecret = host.inviteBook.issue().secret
        let attackerKey = Curve25519.Signing.PrivateKey()
        let attackerPub = try RemoteIdentityPublicKey(rawRepresentation: attackerKey.publicKey.rawRepresentation)
        let hijackToken = HostEnrollmentToken(secret: secondSecret, deviceID: "iphone-1", displayName: "Attacker",
                                              deviceKind: .iphone, nonce: nonce)
        let promptsBefore = approvals.requests.count
        #expect(Self.isRefused(enroll(hijackToken, attackerPub)))
        #expect(approvals.requests.count == promptsBefore)
        #expect(host.inviteBook.isOutstanding(secondSecret))
        #expect(try store.get(id: RemoteDeviceID(value: "iphone-1"))?.publicKey == iphonePub)
    }

    // MARK: - Approval (REMOTE-34)

    private final class Approvals: @unchecked Sendable {
        private let lock = NSLock()
        private var _requests: [PairingRequest] = []
        private var _withdrawn: [UUID] = []
        private var _next: PairingDecision = .unavailable
        private var _gate: CheckedContinuation<PairingDecision, Never>?
        private var _holdNext = false
        var requests: [PairingRequest] { lock.withLock { _requests } }
        var withdrawnIDs: [UUID] { lock.withLock { _withdrawn } }
        var next: PairingDecision {
            get { lock.withLock { _next } }
            set { lock.withLock { _next = newValue } }
        }
        /// The next request waits until `release` is called.
        func holdNext() { lock.withLock { _holdNext = true } }
        func release(_ decision: PairingDecision) {
            let gate = lock.withLock { () -> CheckedContinuation<PairingDecision, Never>? in defer { _gate = nil }; return _gate }
            gate?.resume(returning: decision)
        }
        var isHolding: Bool { lock.withLock { _gate != nil } }
        func decide(_ request: PairingRequest) async -> PairingDecision {
            let hold = lock.withLock { () -> Bool in _requests.append(request); defer { _holdNext = false }; return _holdNext }
            guard hold else { return next }
            return await withCheckedContinuation { continuation in lock.withLock { _gate = continuation } }
        }
        func withdrawn(_ id: UUID) { lock.withLock { _withdrawn.append(id) } }
    }

    private static func decision(_ start: InviteEnrollmentStart) async -> TrustedPeer? {
        guard case .pending(let decision, _) = start else { return start.enrolledPeer }
        return await decision()
    }

    private static func isRefused(_ start: InviteEnrollmentStart) -> Bool {
        if case .refused = start { return true }
        return false
    }

    private struct ApprovalFixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tailcat-approval-\(UUID().uuidString)")
        var book = RunnerInviteBook()
        let approvals = Approvals()
        let hostKey = try! RemoteIdentityPublicKey(rawRepresentation: Data(repeating: 1, count: 32))
        let deviceKey = try! RemoteIdentityPublicKey(rawRepresentation: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        var store: TrustedPeerStore { TrustedPeerStore(directory: directory) }
        var enroll: InviteEnrollment {
            let approvals = approvals
            return TailcatMacHost.inviteEnrollment(book: book, trustedPeerStore: store, hostKey: hostKey,
                isAccepting: { true }, approve: { await approvals.decide($0) }, withdraw: { approvals.withdrawn($0) })
        }
        func token(_ secret: Data, deviceID: String = "phone", nonce: Data? = HostEnrollmentToken.makeNonce()) -> HostEnrollmentToken {
            HostEnrollmentToken(secret: secret, deviceID: deviceID, displayName: "Phone", deviceKind: .iphone, nonce: nonce)
        }
        func cleanup() { try? FileManager.default.removeItem(at: directory) }
    }

    @Test("@spec REMOTE-34.3: When a device the Mac does not trust redeems an invite, the application shall enroll it only after a person accepts the request on the Devices pane.")
    func invitedDeviceIsEnrolledOnlyOnAccept() async throws {
        let f = ApprovalFixture(); defer { f.cleanup() }
        let secret = f.book.issue().secret
        f.approvals.holdNext()
        let start = f.enroll(f.token(secret), f.deviceKey)
        guard case .pending(let decision, _) = start else { Issue.record("A valid invite must wait for approval"); return }
        async let enrolled = decision()
        while !f.approvals.isHolding { await Task.yield() }
        // Nothing is trusted or spent while the request waits.
        #expect(try f.store.list().isEmpty)
        #expect(f.book.isOutstanding(secret))
        f.approvals.release(.accepted)
        #expect(await enrolled?.id == RemoteDeviceID(value: "phone"))
        #expect(try f.store.list().count == 1)
        #expect(!f.book.isOutstanding(secret))
    }

    @Test("@spec REMOTE-34.4: If a pairing request is declined, then the application shall spend its invite, and if it times out or the Devices pane stops accepting requests, then the application shall leave the invite usable.",
          arguments: [PairingDecision.declined, .expired, .unavailable])
    func onlyADeclineSpendsTheInvite(_ outcome: PairingDecision) async throws {
        let f = ApprovalFixture(); defer { f.cleanup() }
        let secret = f.book.issue().secret
        f.approvals.next = outcome
        #expect(await Self.decision(f.enroll(f.token(secret), f.deviceKey)) == nil)
        #expect(try f.store.list().isEmpty)
        #expect(f.book.isOutstanding(secret) == (outcome != .declined))
        // An invite that was not spent can be tried again.
        if outcome != .declined {
            f.approvals.next = .accepted
            #expect(await Self.decision(f.enroll(f.token(secret), f.deviceKey)) != nil)
        }
    }

    @Test("@spec REMOTE-34.5: While a request for an invite is waiting, the application shall refuse another sign-in presenting the same invite without spending it.")
    func onePendingRequestPerInvite() async throws {
        let f = ApprovalFixture(); defer { f.cleanup() }
        let secret = f.book.issue().secret
        let enroll = f.enroll
        f.approvals.holdNext()
        guard case .pending(let decision, let cancel) = enroll(f.token(secret), f.deviceKey) else {
            Issue.record("A valid invite must wait for approval"); return
        }
        async let first = decision()
        while !f.approvals.isHolding { await Task.yield() }
        let other = try RemoteIdentityPublicKey(rawRepresentation: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        #expect(Self.isRefused(enroll(f.token(secret, deviceID: "other"), other)))
        #expect(f.approvals.requests.count == 1)
        #expect(f.book.isOutstanding(secret))
        // The requester leaving withdraws the request and frees the invite.
        cancel()
        #expect(f.approvals.withdrawnIDs == f.approvals.requests.map(\.id))
        f.approvals.release(.unavailable)
        #expect(await first == nil)
        f.approvals.next = .accepted
        #expect(await Self.decision(enroll(f.token(secret), f.deviceKey)) != nil)
    }

    @Test("@spec REMOTE-34.8: If an invite is presented by a device ID already trusted with another key, by a token without a nonce, or after the invite was spent or expired, then the application shall refuse it without asking anyone and without spending an invite.")
    func refusesWithoutPrompting() async throws {
        let f = ApprovalFixture(); defer { f.cleanup() }
        let enroll = f.enroll
        let secret = f.book.issue().secret
        #expect(Self.isRefused(enroll(f.token(secret, nonce: nil), f.deviceKey)))
        #expect(Self.isRefused(enroll(f.token(Data(repeating: 9, count: 32)), f.deviceKey)))
        let original = Curve25519.Signing.PrivateKey()
        try f.store.enrollWithoutReplacingIdentity(TrustedPeer(
            id: RemoteDeviceID(value: "phone"), kind: .iphone,
            publicKey: try RemoteIdentityPublicKey(rawRepresentation: original.publicKey.rawRepresentation),
            displayName: "Original", capabilities: .defaultsAfterPairing, pairedAt: Date(), lastSeenAt: nil))
        #expect(Self.isRefused(enroll(f.token(secret), f.deviceKey)))
        #expect(f.approvals.requests.isEmpty)
        #expect(f.book.isOutstanding(secret))
    }

    @Test("@spec REMOTE-34.12: If the requesting connection ends before a person answers, then the application shall enroll nobody and leave the invite usable, even if Accept is clicked afterwards.")
    func acceptAfterTheDeviceLeftEnrollsNobody() async throws {
        let f = ApprovalFixture(); defer { f.cleanup() }
        let secret = f.book.issue().secret
        f.approvals.holdNext()
        guard case .pending(let decision, let cancel) = f.enroll(f.token(secret), f.deviceKey) else {
            Issue.record("A valid invite must wait for approval"); return
        }
        async let enrolled = decision()
        while !f.approvals.isHolding { await Task.yield() }
        cancel()
        // The prompt was still on screen and someone clicked Accept.
        f.approvals.release(.accepted)
        #expect(await enrolled == nil)
        #expect(try f.store.list().isEmpty)
        #expect(f.book.isOutstanding(secret))
        // Leaving before the request was even raised asks nobody.
        guard case .pending(let later, let cancelLater) = f.enroll(f.token(secret), f.deviceKey) else {
            Issue.record("A valid invite must wait for approval"); return
        }
        let asked = f.approvals.requests.count
        cancelLater()
        #expect(await later() == nil)
        #expect(f.approvals.requests.count == asked)
    }

    @Test("@spec REMOTE-34.13: While the Devices pane is not accepting requests, the application shall refuse an invite sign-in at once, without asking anyone, without spending the invite and without giving the connection longer to wait.")
    func refusesAtOnceWhileNotAccepting() async throws {
        let f = ApprovalFixture(); defer { f.cleanup() }
        let secret = f.book.issue().secret
        let approvals = f.approvals
        let enroll = TailcatMacHost.inviteEnrollment(
            book: f.book, trustedPeerStore: f.store, hostKey: f.hostKey, isAccepting: { false },
            approve: { await approvals.decide($0) }, withdraw: { approvals.withdrawn($0) })
        #expect(Self.isRefused(enroll(f.token(secret), f.deviceKey)))
        #expect(approvals.requests.isEmpty)
        #expect(f.book.isOutstanding(secret))
    }

    @Test("The real queue and visibility decide: accepted only by Accept on a pane in view", .timeLimit(.minutes(1)))
    @MainActor func realQueueAndVisibilityGateEnrollment() async throws {
        let f = ApprovalFixture(); defer { f.cleanup() }
        let visibility = PairingVisibility()
        let queue = PairingRequestQueue(visibility: visibility, acceptDelay: .zero)
        let enroll = TailcatMacHost.inviteEnrollment(
            book: f.book, trustedPeerStore: f.store, hostKey: f.hostKey, isAccepting: { queue.isAccepting },
            approve: { await queue.submit($0) },
            withdraw: { id in Task { @MainActor in queue.withdraw(id) } },
            onEnrolled: { Task { @MainActor in queue.noteEnrolled() } })
        let secret = f.book.issue().secret
        // Pane closed: refused outright.
        #expect(Self.isRefused(enroll(f.token(secret), f.deviceKey)))
        visibility.update(paneShown: true, windowOnScreen: true, screenLocked: false)
        // Pane closes while the request is shown: nobody is enrolled, invite kept.
        guard case .pending(let hidden, _) = enroll(f.token(secret), f.deviceKey) else { Issue.record("expected a request"); return }
        async let hiddenResult = hidden()
        while queue.current == nil { await Task.yield() }
        visibility.update(paneShown: false)
        #expect(await hiddenResult == nil)
        #expect(f.book.isOutstanding(secret))
        // Pane in view and Accept clicked: enrolled.
        visibility.update(paneShown: true)
        guard case .pending(let shown, _) = enroll(f.token(secret), f.deviceKey) else { Issue.record("expected a request"); return }
        async let shownResult = shown()
        while queue.current == nil { await Task.yield() }
        let request = try #require(queue.current)
        #expect(request.code.count == 6)
        queue.accept(request.id)
        #expect(await shownResult?.id == RemoteDeviceID(value: "phone"))
        #expect(try f.store.list().count == 1)
        while queue.enrolledCount == 0 { await Task.yield() }
    }

    @Test("An invite that expires while its request waits enrolls nobody")
    func acceptAfterTheInviteWasSpentEnrollsNobody() async throws {
        let f = ApprovalFixture(); defer { f.cleanup() }
        let secret = f.book.issue().secret
        f.approvals.holdNext()
        guard case .pending(let decision, _) = f.enroll(f.token(secret), f.deviceKey) else {
            Issue.record("A valid invite must wait for approval"); return
        }
        async let enrolled = decision()
        while !f.approvals.isHolding { await Task.yield() }
        #expect(f.book.redeem(secret))
        f.approvals.release(.accepted)
        #expect(await enrolled == nil)
        #expect(try f.store.list().isEmpty)
    }

    // MARK: - Invites approved for one device (REMOTE-35)

    private final class MutableClock: @unchecked Sendable {
        private let lock = NSLock()
        private var _now = Date(timeIntervalSince1970: 1_800_000_000)
        var now: Date { lock.withLock { _now } }
        func advance(_ seconds: TimeInterval) { lock.withLock { _now = _now.addingTimeInterval(seconds) } }
    }

    /// The enrollment hook with the Devices pane closed, as it is once a
    /// nearby request has been accepted and the person has moved on.
    private static func enrollWhileNotAccepting(_ f: ApprovalFixture) -> InviteEnrollment {
        let approvals = f.approvals
        return TailcatMacHost.inviteEnrollment(
            book: f.book, trustedPeerStore: f.store, hostKey: f.hostKey, isAccepting: { false },
            approve: { await approvals.decide($0) }, withdraw: { approvals.withdrawn($0) })
    }

    @Test("@spec REMOTE-35.5: When the device a nearby request was accepted for presents its approved invite, the application shall enroll it once without asking again, whether or not the Devices pane is still accepting requests.")
    func approvedInviteEnrollsItsDeviceOnce() async throws {
        let f = ApprovalFixture(); defer { f.cleanup() }
        let secret = f.book.issueApproved(for: f.deviceKey, deviceID: "phone").secret
        let enroll = Self.enrollWhileNotAccepting(f)
        let start = enroll(f.token(secret), f.deviceKey)
        #expect(start.enrolledPeer?.id == RemoteDeviceID(value: "phone"))
        #expect(start.enrolledPeer?.publicKey == f.deviceKey)
        #expect(try f.store.list().count == 1)
        #expect(f.approvals.requests.isEmpty)
        // Spent: a second presentation, even by the same device, is refused.
        try f.store.remove(id: RemoteDeviceID(value: "phone"))
        #expect(Self.isRefused(enroll(f.token(secret), f.deviceKey)))
        #expect(try f.store.list().isEmpty)
    }

    @Test("@spec REMOTE-35.6: If an approved invite is presented by another key or another device ID, or more than 120 seconds after it was issued, then the application shall refuse it without enrolling or asking anyone.")
    func approvedInviteIsRefusedForAnyoneElse() async throws {
        var f = ApprovalFixture(); defer { f.cleanup() }
        let clock = MutableClock()
        f.book = RunnerInviteBook(now: { clock.now })
        let secret = f.book.issueApproved(for: f.deviceKey, deviceID: "phone").secret
        // The pane is open here, so a leak into the ordinary path would raise a request.
        let enroll = f.enroll
        let other = try RemoteIdentityPublicKey(rawRepresentation: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        f.approvals.next = .accepted
        #expect(Self.isRefused(enroll(f.token(secret), other)))
        #expect(Self.isRefused(enroll(f.token(secret, deviceID: "tablet"), f.deviceKey)))
        // A device ID already trusted with another key is not replaced.
        #expect(try f.store.list().isEmpty)
        #expect(f.approvals.requests.isEmpty)

        clock.advance(121)
        #expect(Self.isRefused(enroll(f.token(secret), f.deviceKey)))
        #expect(try f.store.list().isEmpty)
        #expect(f.approvals.requests.isEmpty)

        // Still good at 119 seconds, and refused for a device ID trusted with another key.
        let fresh = f.book.issueApproved(for: f.deviceKey, deviceID: "phone").secret
        clock.advance(119)
        try f.store.enrollWithoutReplacingIdentity(TrustedPeer(
            id: RemoteDeviceID(value: "phone"), kind: .iphone, publicKey: other,
            displayName: "Original", capabilities: .defaultsAfterPairing, pairedAt: Date(), lastSeenAt: nil))
        #expect(Self.isRefused(enroll(f.token(fresh), f.deviceKey)))
        #expect(try f.store.get(id: RemoteDeviceID(value: "phone"))?.publicKey == other)
        try f.store.remove(id: RemoteDeviceID(value: "phone"))
        #expect(enroll(f.token(fresh), f.deviceKey).enrolledPeer != nil)
    }

    @Test("An ordinary invite still waits for a person while approved invites exist")
    func ordinaryInviteStillWaits() async throws {
        let f = ApprovalFixture(); defer { f.cleanup() }
        _ = f.book.issueApproved(for: f.deviceKey, deviceID: "phone")
        let secret = f.book.issue().secret
        #expect(Self.isRefused(Self.enrollWhileNotAccepting(f)(f.token(secret), f.deviceKey)))
        f.approvals.next = .declined
        guard case .pending(let decision, _) = f.enroll(f.token(secret), f.deviceKey) else {
            Issue.record("An ordinary invite must wait for approval"); return
        }
        #expect(await decision() == nil)
        #expect(f.approvals.requests.count == 1)
    }
}
