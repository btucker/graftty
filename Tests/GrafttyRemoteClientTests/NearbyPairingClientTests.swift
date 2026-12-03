#if canImport(Network)
import CryptoKit
import Foundation
import GrafttyProtocol
@testable import GrafttyRemoteClient
import Network
import Testing

@Suite("Asking a nearby Mac to pair")
struct NearbyPairingClientTests {
    /// A host on the other end of an in-memory link, running the real host session.
    private final class FakeHost: @unchecked Sendable {
        enum Answer { case accept, acceptForAnotherHost, decline, hangUpBeforeCode, hangUpAfterCode, wait, silent }

        let key = try! RemoteIdentityPublicKey(rawRepresentation: Data(repeating: 2, count: 32))
        private let lock = NSLock()
        private var session: NearbyPairingHostSession
        private let answer: Answer
        private var outbox: [Data] = []
        private var waiter: CheckedContinuation<Data, Error>?
        private var _closed = false
        private var _code: String?
        private var _received = 0

        struct Closed: Error {}

        /// How long the invite lasts as this process's clock reads it. The
        /// host stamps the expiry by its own clock, so a host whose clock is
        /// behind this device's sends one that already reads as past.
        private let inviteLifetime: TimeInterval

        init(_ answer: Answer, inviteLifetime: TimeInterval = 120) {
            self.answer = answer
            self.inviteLifetime = inviteLifetime
            session = NearbyPairingHostSession(hostIdentityKey: key)
        }

        var code: String? { lock.withLock { _code } }
        var isClosed: Bool { lock.withLock { _closed } }
        var received: Int { lock.withLock { _received } }

        var advertised: NearbyHost {
            NearbyHost(txt: NearbyPairing.Advertisement(deviceID: "mac-1", displayName: "Studio Mac", kind: .mac, key: key).txt,
                       endpoint: .hostPort(host: "127.0.0.1", port: 9))!
        }

        func invite(key: RemoteIdentityPublicKey) -> HostInvite {
            HostInvite(
                identity: LinuxHostIdentity(deviceID: "mac-1", displayName: "Studio Mac",
                                            publicKey: key.rawRepresentation.base64EncodedString(), port: 8801, supportsTailcat: true),
                endpoint: TailcatEndpoint(address: "fixture-address", port: 8801), secret: Data(repeating: 9, count: 32),
                expiresAt: Date().addingTimeInterval(inviteLifetime), hostKind: .mac)
        }

        var link: NearbyPairingClient.Link {
            .init(send: { [self] in try receive($0) }, receive: { [self] in try await next() }, close: { [self] in close() })
        }

        private func receive(_ body: Data) throws {
            var replies: [Data] = []
            var hangUp = false
            try lock.withLock {
                guard !_closed else { throw Closed() }
                _received += 1
                if case .silent = answer { return }
                if _received == 1 {
                    replies.append(try session.receiveHello(body))
                    return
                }
                let revealed = try session.receiveReveal(body)
                if case .hangUpBeforeCode = answer { hangUp = true; return }
                _code = revealed.code
                replies.append(revealed.reply)
                let other = try RemoteIdentityPublicKey(rawRepresentation: Data(repeating: 7, count: 32))
                switch answer {
                case .accept, .acceptForAnotherHost:
                    let invite = invite(key: { if case .accept = answer { return key } else { return other } }())
                    let sealed = try NearbyPairing.seal(invite.encoded(), to: revealed.request.agreementKey, transcript: session.transcript)
                    replies.append(try NearbyPairing.encode(NearbyPairing.Outcome.accepted(sealedInvite: sealed)))
                case .decline:
                    replies.append(try NearbyPairing.encode(NearbyPairing.Outcome.declined))
                case .hangUpAfterCode: hangUp = true
                case .hangUpBeforeCode, .wait, .silent: break
                }
            }
            for reply in replies { deliver(reply) }
            if hangUp { hangUpWhenRead() }
        }

        private func deliver(_ body: Data) {
            let waiting = lock.withLock { () -> CheckedContinuation<Data, Error>? in
                guard let waiter else { outbox.append(body); return nil }
                self.waiter = nil
                return waiter
            }
            waiting?.resume(returning: body)
        }

        /// Closes once everything already sent has been read.
        private var closeWhenDrained = false
        private func hangUpWhenRead() {
            let now = lock.withLock { () -> Bool in closeWhenDrained = true; return outbox.isEmpty }
            if now { close() }
        }

        private func next() async throws -> Data {
            try await withCheckedThrowingContinuation { continuation in
                let ready = lock.withLock { () -> Result<Data, Error>? in
                    if !outbox.isEmpty { return .success(outbox.removeFirst()) }
                    if _closed || closeWhenDrained { _closed = true; return .failure(Closed()) }
                    waiter = continuation
                    return nil
                }
                if let ready { continuation.resume(with: ready) }
            }
        }

        func close() {
            let waiting = lock.withLock { () -> CheckedContinuation<Data, Error>? in
                _closed = true
                defer { waiter = nil }
                return waiter
            }
            waiting?.resume(throwing: Closed())
        }
    }

    private final class Codes: @unchecked Sendable {
        private let lock = NSLock()
        private var _seen: [String] = []
        var seen: [String] { lock.withLock { _seen } }
        func note(_ code: String) { lock.withLock { _seen.append(code) } }
    }

    private static let deviceKey = try! RemoteIdentityPublicKey(rawRepresentation: Data(repeating: 1, count: 32))

    private static func ask(_ host: FakeHost, advertised: NearbyHost? = nil, codes: Codes = Codes()) async throws -> HostInvite {
        try await NearbyPairingClient(transport: { _ in host.link }).requestInvite(
            from: advertised ?? host.advertised, deviceID: RemoteDeviceID(value: "phone-1"), displayName: "Test Phone",
            kind: .iphone, identityKey: deviceKey, onCode: { codes.note($0) })
    }

    @Test("@spec REMOTE-35.14: When a nearby host accepts this device, the application shall show the code that host derived and receive an invite for the host that answered.", .timeLimit(.minutes(1)))
    func acceptReturnsTheHostsInvite() async throws {
        let host = FakeHost(.accept)
        let codes = Codes()
        let invite = try await Self.ask(host, codes: codes)
        #expect(Data(base64Encoded: invite.identity.publicKey) == host.key.rawRepresentation)
        #expect(invite.endpoint.address == "fixture-address")
        #expect(codes.seen.count == 1)
        #expect(codes.seen.first == host.code)
        #expect(host.isClosed)
    }

    @Test("@spec REMOTE-35.15: If a nearby host declines, answers with a key other than the one it advertised, or sends an invite for another host, then the application shall save nothing and report why.", .timeLimit(.minutes(1)))
    func refusalsAreReported() async throws {
        await #expect(throws: NearbyPairingError.declined) { try await Self.ask(FakeHost(.decline)) }
        await #expect(throws: NearbyPairingError.hostMismatch) { try await Self.ask(FakeHost(.acceptForAnotherHost)) }

        // Another Mac answers for the advertised one: stopped before this device reveals its nonce.
        let impostor = FakeHost(.accept)
        let codes = Codes()
        let other = try RemoteIdentityPublicKey(rawRepresentation: Data(repeating: 5, count: 32))
        let listed = try #require(NearbyHost(
            txt: NearbyPairing.Advertisement(deviceID: "mac-1", displayName: "Studio Mac", kind: .mac, key: other).txt,
            endpoint: .hostPort(host: "127.0.0.1", port: 9)))
        await #expect(throws: NearbyPairingError.hostMismatch) { try await Self.ask(impostor, advertised: listed, codes: codes) }
        #expect(codes.seen.isEmpty)
        #expect(impostor.received == 1)
        #expect(impostor.isClosed)

        await #expect(throws: NearbyPairingError.unavailable) { try await Self.ask(FakeHost(.hangUpBeforeCode)) }
        await #expect(throws: NearbyPairingError.notAccepted) { try await Self.ask(FakeHost(.hangUpAfterCode)) }
        struct Down: Error {}
        await #expect(throws: NearbyPairingError.unreachable) {
            try await NearbyPairingClient(transport: { _ in throw Down() }).requestInvite(
                from: FakeHost(.accept).advertised, deviceID: RemoteDeviceID(value: "phone-1"), displayName: "Test Phone",
                kind: .iphone, identityKey: Self.deviceKey, onCode: { _ in })
        }
    }

    @Test("@spec REMOTE-35.18: When a nearby host accepts this device, the application shall redeem the invite it sent and save that host, showing no code other than the one already compared.", .timeLimit(.minutes(1)))
    func acceptedHostIsRedeemedAndPinnedWithOneCode() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("nearby-flow-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PinnedHostStore(directory: directory)
        let host = FakeHost(.accept)
        let codes = Codes()
        let enrolled = Codes()
        let clientKey = Curve25519.Signing.PrivateKey()
        let flow = NearbyPairingFlow(
            inviteClient: TailcatInviteClient(
                pinnedHostStore: store,
                enroll: { hostKey, username, _, endpoint, _ in
                    #expect(hostKey == host.key)
                    #expect(endpoint.address == "fixture-address")
                    enrolled.note(username)
                },
                saveTailcatEndpoint: { _, _ in }),
            client: NearbyPairingClient(transport: { _ in host.link }))
        let paired = try await flow.pair(with: host.advertised, clientKey: clientKey, deviceID: RemoteDeviceID(value: "phone-1"),
                                         displayName: "Test Phone", kind: .iphone, onCode: { codes.note($0) }, confirm: { true })
        #expect(paired.pinned.publicKey == host.key)
        #expect(paired.pinned.id == RemoteDeviceID(value: "mac-1"))
        #expect(try store.list().map(\.id) == [RemoteDeviceID(value: "mac-1")])
        // One code only: the one the host derived for the nearby request.
        #expect(codes.seen == [host.code].compactMap { $0 })
        let token = try #require(enrolled.seen.first.flatMap(HostEnrollmentToken.init(username:)))
        #expect(token.secret == Data(repeating: 9, count: 32))
        #expect(token.deviceID == "phone-1")

        // Declined: nothing is redeemed or pinned.
        let other = PinnedHostStore(directory: directory.appendingPathComponent("declined"))
        let refusing = NearbyPairingFlow(
            inviteClient: TailcatInviteClient(pinnedHostStore: other, enroll: { _, _, _, _, _ in Issue.record("Nothing to redeem") },
                                              saveTailcatEndpoint: { _, _ in }),
            client: NearbyPairingClient(transport: { _ in FakeHost(.decline).link }))
        await #expect(throws: NearbyPairingError.declined) {
            try await refusing.pair(with: host.advertised, clientKey: clientKey, deviceID: RemoteDeviceID(value: "phone-1"),
                                    displayName: "Test Phone", kind: .iphone, onCode: { _ in }, confirm: { true })
        }
        #expect(try other.list().isEmpty)
    }

    @Test("@spec REMOTE-35.21: If the invite a nearby host has just sent reads as expired by this device's clock, then the application shall redeem it all the same and leave its lifetime to the host.", .timeLimit(.minutes(1)))
    func anInviteJustSentIsRedeemedWhateverThisDevicesClockSays() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("nearby-skew-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PinnedHostStore(directory: directory)
        // The host's clock is ten minutes behind this device's, so its 120-second invite reads as long past.
        let host = FakeHost(.accept, inviteLifetime: 120 - 600)
        let enrolled = Codes()
        let flow = NearbyPairingFlow(
            inviteClient: TailcatInviteClient(pinnedHostStore: store,
                                              enroll: { _, username, _, _, _ in enrolled.note(username) },
                                              saveTailcatEndpoint: { _, _ in }),
            client: NearbyPairingClient(transport: { _ in host.link }))
        let paired = try await flow.pair(with: host.advertised, clientKey: Curve25519.Signing.PrivateKey(),
                                         deviceID: RemoteDeviceID(value: "phone-1"), displayName: "Test Phone", kind: .iphone,
                                         onCode: { _ in }, confirm: { true })
        #expect(paired.pinned.id == RemoteDeviceID(value: "mac-1"))
        #expect(enrolled.seen.count == 1)
        #expect(try store.list().map(\.id) == [RemoteDeviceID(value: "mac-1")])
    }

    @Test("@spec REMOTE-35.24: When a nearby host accepts this device, the application shall redeem its invite and save that host only after a person confirms on this device that the host shows the same code.", .timeLimit(.minutes(1)))
    func aHostThatAcceptsByItselfIsNotSavedUnconfirmed() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("nearby-confirm-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        func attempt(_ name: String) -> (store: PinnedHostStore, enrolled: Codes, flow: NearbyPairingFlow, host: NearbyHost) {
            let store = PinnedHostStore(directory: directory.appendingPathComponent(name))
            let enrolled = Codes()
            // Accepts at once, as a host nobody is sitting at would.
            let host = FakeHost(.accept)
            let flow = NearbyPairingFlow(
                inviteClient: TailcatInviteClient(pinnedHostStore: store,
                                                  enroll: { _, username, _, _, _ in enrolled.note(username) },
                                                  saveTailcatEndpoint: { _, _ in }),
                client: NearbyPairingClient(transport: { _ in host.link }))
            return (store, enrolled, flow, host.advertised)
        }
        @Sendable func pair(_ a: (store: PinnedHostStore, enrolled: Codes, flow: NearbyPairingFlow, host: NearbyHost),
                  _ confirmation: NearbyCodeConfirmation) async throws -> PinnedHost {
            try await a.flow.pair(with: a.host, clientKey: Curve25519.Signing.PrivateKey(), deviceID: RemoteDeviceID(value: "phone-1"),
                                  displayName: "Test Phone", kind: .iphone, onCode: { _ in },
                                  confirm: { await confirmation.value() }).pinned
        }

        // Nobody has answered here: nothing is redeemed or saved, however long the host has been ready.
        let waiting = attempt("waiting")
        let answer = NearbyCodeConfirmation()
        async let paired = pair(waiting, answer)
        try await Task.sleep(for: .milliseconds(300))
        #expect(waiting.enrolled.seen.isEmpty)
        #expect(try waiting.store.list().isEmpty)
        answer.resolve(true)
        #expect(try await paired.id == RemoteDeviceID(value: "mac-1"))
        #expect(waiting.enrolled.seen.count == 1)

        // The codes differ.
        let refused = attempt("refused")
        let no = NearbyCodeConfirmation()
        no.resolve(false)
        await #expect(throws: NearbyPairingError.notConfirmed) { _ = try await pair(refused, no) }
        #expect(refused.enrolled.seen.isEmpty)
        #expect(try refused.store.list().isEmpty)

        // Leaving the screen is a no.
        let left = attempt("left")
        let never = NearbyCodeConfirmation()
        let leaving = Task { try await pair(left, never) }
        try await Task.sleep(for: .milliseconds(200))
        leaving.cancel()
        await #expect(throws: CancellationError.self) { _ = try await leaving.value }
        #expect(left.enrolled.seen.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func aHostThatGoesQuietIsGivenUpOn() async throws {
        func ask(_ host: FakeHost) async throws -> HostInvite {
            try await NearbyPairingClient(transport: { _ in host.link }, exchangeDeadline: .milliseconds(100),
                                          decisionDeadline: .milliseconds(100)).requestInvite(
                from: host.advertised, deviceID: RemoteDeviceID(value: "phone-1"), displayName: "Test Phone",
                kind: .iphone, identityKey: Self.deviceKey, onCode: { _ in })
        }
        // Accepts the connection and never answers.
        let silent = FakeHost(.silent)
        await #expect(throws: NearbyPairingError.unavailable) { try await ask(silent) }
        #expect(silent.isClosed)
        // Shows its code and never answers.
        let waiting = FakeHost(.wait)
        await #expect(throws: NearbyPairingError.notAccepted) { try await ask(waiting) }
        #expect(waiting.isClosed)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingClosesTheConnection() async throws {
        let host = FakeHost(.wait)
        let codes = Codes()
        let asking = Task { try await Self.ask(host, codes: codes) }
        while codes.seen.isEmpty { await Task.yield() }
        #expect(!host.isClosed)
        asking.cancel()
        await #expect(throws: CancellationError.self) { try await asking.value }
        #expect(host.isClosed)
    }

    @Test("@spec REMOTE-35.17: The Nearby list shall offer Connect for each host found, shall mark a host that is already saved as already added with no button, and shall leave out the device it is shown on.")
    func nearbyRows() throws {
        func host(_ id: String, _ name: String) throws -> NearbyHost {
            let key = try RemoteIdentityPublicKey(rawRepresentation: Data(repeating: 3, count: 32))
            return try #require(NearbyHost(
                txt: NearbyPairing.Advertisement(deviceID: id, displayName: name, kind: .mac, key: key).txt,
                endpoint: .hostPort(host: "127.0.0.1", port: 9)))
        }
        let found = [try host("a", "Attic Mac"), try host("me", "This Mac"), try host("s", "Studio Mac")]
        let rows = NearbyHostRows.rows(found: found, savedDeviceIDs: ["s"], ownDeviceID: "me")
        #expect(rows.map(\.id) == ["a", "s"])
        #expect(rows.map(\.isAdded) == [false, true])
        #expect(NearbyHostRows.rows(found: [], savedDeviceIDs: [], ownDeviceID: nil).isEmpty)
        #expect(NearbyHostRows.lookingTitle == "Looking for hosts on this network…")
        #expect(NearbyHostRows.lookingHint == "To find a Mac, open Settings → Devices on it and keep it open.")
        #expect(NearbyHostRows.alreadyAdded == "Already added")

        // A record from another protocol version is not a host.
        var txt = found[0].advertisement.txt
        txt["v"] = "2"
        #expect(NearbyHost(txt: txt, endpoint: .hostPort(host: "127.0.0.1", port: 9)) == nil)
    }

    @Test("@spec REMOTE-35.20: If one device ID is advertised nearby with more than one identity key fingerprint, then the application shall list none of them.")
    func anImpersonatedHostIsNotListed() throws {
        func record(_ id: String, _ name: String, key: UInt8, port: UInt16) throws -> (endpoint: NWEndpoint, metadata: NWBrowser.Result.Metadata) {
            let key = try RemoteIdentityPublicKey(rawRepresentation: Data(repeating: key, count: 32))
            let txt = NearbyPairing.Advertisement(deviceID: id, displayName: name, kind: .mac, key: key).txt
            return (.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!), .bonjour(NWTXTRecord(txt)))
        }
        // The same Mac seen on two interfaces is one row.
        let twice = [try record("studio", "Studio Mac", key: 2, port: 1), try record("studio", "Studio Mac", key: 2, port: 2),
                     try record("attic", "Attic Mac", key: 3, port: 3)]
        #expect(NearbyHostBrowser.hosts(in: twice).map(\.id) == ["attic", "studio"])
        // A copy of its record under another key: nobody can tell which is real, so neither is offered.
        for order in [[0, 1], [1, 0]] {
            let pair = [try record("studio", "Studio Mac", key: 2, port: 1), try record("studio", "Studio Mac", key: 9, port: 2)]
            let found = NearbyHostBrowser.hosts(in: order.map { pair[$0] } + [try record("attic", "Attic Mac", key: 3, port: 3)])
            #expect(found.map(\.id) == ["attic"])
        }
        #expect(NearbyHostBrowser.hosts(in: [(.hostPort(host: "127.0.0.1", port: 1), .none)]).isEmpty)
    }

    @Test func aRefusedLocalNetworkPermissionIsToldApart() {
        #expect(NearbyHostBrowser.state(for: .waiting(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied)))) == .denied)
        #expect(NearbyHostBrowser.state(for: .failed(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied)))) == .denied)
        #expect(NearbyHostBrowser.state(for: .ready) == .looking)
        if case .failed = NearbyHostBrowser.state(for: .failed(.posix(.ENETDOWN))) {} else { Issue.record("Another failure is reported as a failure") }
        #expect(NearbyHostBrowser.state(for: .setup) == nil)
    }

    /// Browsers the test holds and never starts, so nothing touches the network.
    @MainActor private final class Browsers {
        var made: [NWBrowser] = []
    }

    @Test("@spec REMOTE-35.23: If the search for nearby hosts fails, then the application shall report the failure and search again shortly afterwards, until it is told to stop.", .timeLimit(.minutes(1)))
    @MainActor
    func aFailedSearchIsStartedAgain() async throws {
        let browsers = Browsers()
        let nearby = NearbyHostBrowser(retryDelay: .milliseconds(20), startBrowser: { browsers.made.append($0) })
        nearby.start()
        let first = try #require(browsers.made.first)
        first.stateUpdateHandler?(.ready)
        #expect(nearby.state == .looking)

        first.stateUpdateHandler?(.failed(.posix(.ENETDOWN)))
        for _ in 0..<200 where browsers.made.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(browsers.made.count == 2)
        // The failure stays on show until the new search is under way.
        if case .failed = nearby.state {} else { Issue.record("The failure is reported until a search works") }
        browsers.made.last?.stateUpdateHandler?(.ready)
        #expect(nearby.state == .looking)

        // Stopping ends the retries too.
        browsers.made.last?.stateUpdateHandler?(.failed(.posix(.ENETDOWN)))
        nearby.stop()
        let made = browsers.made.count
        try await Task.sleep(for: .milliseconds(200))
        #expect(browsers.made.count == made)
        #expect(nearby.state == .stopped)
    }
}
#endif
