import Foundation
import GrafttyProtocol
import GrafttyRemoteClient
import Network
import Testing
@testable import Graftty

/// The real listener on loopback, asked by the real client. Nothing is advertised.
@Suite("Nearby pairing listener", .serialized)
@MainActor
struct NearbyPairingListenerTests {
    private final class Codes: @unchecked Sendable {
        private let lock = NSLock()
        private var _seen: [String] = []
        var seen: [String] { lock.withLock { _seen } }
        func note(_ code: String) { lock.withLock { _seen.append(code) } }
    }

    @MainActor
    private final class Fixture {
        let visibility = PairingVisibility()
        let book = RunnerInviteBook()
        let hostKey = try! RemoteIdentityPublicKey(rawRepresentation: Data(repeating: 2, count: 32))
        let deviceKey = try! RemoteIdentityPublicKey(rawRepresentation: Data(repeating: 1, count: 32))
        let queue: PairingRequestQueue
        let gate: NearbyPairingGate
        let listener: NearbyPairingListener
        let identity: NearbyPairingListener.Identity
        /// Invites handed out, and whether one can be made at all.
        private(set) var issued = 0
        var canInvite = true

        init(messageDeadline: Duration = .seconds(10), port: NWEndpoint.Port = .any) {
            queue = PairingRequestQueue(visibility: visibility, acceptDelay: .zero)
            gate = NearbyPairingGate(visibility: visibility, hostReady: { true })
            let identity = NearbyPairingListener.Identity(
                deviceID: RemoteDeviceID(value: "mac-1"), displayName: "Studio Mac", kind: .mac, key: hostKey)
            self.identity = identity
            let box = Box()
            listener = NearbyPairingListener(
                gate: gate, queue: queue, identity: { identity },
                makeApprovedInvite: { [book, hostKey] key, deviceID in
                    guard box.fixture?.canInvite == true else { return nil }
                    box.fixture?.issued += 1
                    let issued = book.issueApproved(for: key, deviceID: deviceID)
                    return HostInvite(
                        identity: LinuxHostIdentity(deviceID: "mac-1", displayName: "Studio Mac",
                                                    publicKey: hostKey.rawRepresentation.base64EncodedString(), port: 8801,
                                                    supportsTailcat: true),
                        endpoint: TailcatEndpoint(address: "fixture-address", port: 8801), secret: issued.secret,
                        expiresAt: issued.expiresAt, hostKind: .mac)
                },
                messageDeadline: messageDeadline, port: port, advertise: false, retryDelay: .milliseconds(50))
            box.fixture = self
        }

        @MainActor private final class Box { weak var fixture: Fixture? }

        func show() async throws -> NWEndpoint {
            visibility.update(paneShown: true, windowOnScreen: true, screenLocked: false)
            return try await endpoint()
        }

        func endpoint() async throws -> NWEndpoint {
            while listener.port == nil { try await Task.sleep(for: .milliseconds(10)) }
            return .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: listener.port!)!)
        }

        func host(at endpoint: NWEndpoint) -> NearbyHost {
            NearbyHost(txt: NearbyPairingListener.txtRecord(for: identity), endpoint: endpoint)!
        }

        func ask(_ endpoint: NWEndpoint, codes: Codes = Codes(), deviceID: String = "phone-1") -> Task<HostInvite, Error> {
            let host = host(at: endpoint), deviceKey = deviceKey
            return Task {
                try await NearbyPairingClient().requestInvite(
                    from: host, deviceID: RemoteDeviceID(value: deviceID), displayName: "Test Phone", kind: .iphone,
                    identityKey: deviceKey, onCode: { codes.note($0) })
            }
        }

        func shownRequest() async throws -> PairingRequest {
            while queue.current == nil { try await Task.sleep(for: .milliseconds(10)) }
            return queue.current!
        }
    }

    @Test("@spec REMOTE-35.10: When a device completes the nearby exchange while the Devices pane is accepting requests, the application shall show its request with the code that device derived, and on Accept shall send it an invite only that device can open and redeem.", .timeLimit(.minutes(1)))
    func acceptedDeviceReceivesItsInvite() async throws {
        let f = Fixture()
        #expect(f.listener.port == nil)
        let endpoint = try await f.show()
        let codes = Codes()
        let asking = f.ask(endpoint, codes: codes)
        let request = try await f.shownRequest()
        #expect(request.origin == .nearby)
        #expect(request.displayName == "Test Phone")
        #expect(request.deviceID == RemoteDeviceID(value: "phone-1"))
        #expect(request.publicKey == f.deviceKey)
        while codes.seen.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(codes.seen == [request.code])

        f.queue.accept(request.id)
        let invite = try await asking.value
        #expect(Data(base64Encoded: invite.identity.publicKey) == f.hostKey.rawRepresentation)
        #expect(f.book.approval(of: invite.secret, key: f.deviceKey, deviceID: "phone-1") == .approved)
        #expect(f.book.approval(of: invite.secret, key: f.hostKey, deviceID: "phone-1") == .approvedForAnother)
        #expect(f.gate.state == .visible)
    }

    @Test("@spec REMOTE-35.11: When the Devices pane stops accepting requests, the application shall stop advertising, close its nearby pairing listener and every open connection, and end the nearby request it was showing.", .timeLimit(.minutes(1)))
    func hidingThePaneEndsEverything() async throws {
        let f = Fixture()
        let endpoint = try await f.show()
        let codes = Codes()
        let asking = f.ask(endpoint, codes: codes)
        _ = try await f.shownRequest()
        while codes.seen.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        f.visibility.update(paneShown: false)
        #expect(f.listener.port == nil)
        #expect(f.queue.current == nil)
        await #expect(throws: NearbyPairingError.notAccepted) { try await asking.value }
        // Nothing is listening where it was.
        await #expect(throws: NearbyPairingError.self) { try await f.ask(endpoint).value }
        #expect(f.queue.current == nil)
        // Shown again, it listens again.
        _ = try await f.show()
    }

    @Test("@spec REMOTE-35.12: If a nearby connection has not completed the exchange within the message deadline, or sends malformed or oversized input, then the application shall close it without showing a request.", .timeLimit(.minutes(1)))
    func stalledOrBadConnectionsAreClosed() async throws {
        let f = Fixture(messageDeadline: .milliseconds(300))
        let endpoint = try await f.show()
        let session = NearbyPairingDeviceSession(deviceID: "phone-1", displayName: "Test Phone", kind: .iphone,
                                                 identityKey: f.deviceKey)

        // Says hello, then nothing.
        let stalled = try await NearbyPairingClient.network(endpoint)
        try await stalled.send(session.hello())
        _ = try await stalled.receive()
        await #expect(throws: (any Error).self) { try await stalled.receive() }

        let garbage = try await NearbyPairingClient.network(endpoint)
        try await garbage.send(Data("not a pairing message".utf8))
        await #expect(throws: (any Error).self) { try await garbage.receive() }

        let oversized = try await NearbyPairingClient.network(endpoint)
        try await oversized.send(Data(repeating: 0x20, count: NearbyPairing.maxMessageBytes + 1))
        await #expect(throws: (any Error).self) { try await oversized.receive() }

        #expect(f.queue.current == nil)
        #expect(f.gate.state == .visible)
        // None of that used up the room for honest devices.
        let asking = f.ask(endpoint)
        let request = try await f.shownRequest()
        f.queue.accept(request.id)
        _ = try await asking.value
    }

    @Test(.timeLimit(.minutes(1)))
    func aDeclinedDeviceIsToldAndThenIgnored() async throws {
        let f = Fixture()
        let endpoint = try await f.show()
        let asking = f.ask(endpoint)
        let request = try await f.shownRequest()
        f.queue.decline(request.id)
        await #expect(throws: NearbyPairingError.declined) { try await asking.value }
        await #expect(throws: NearbyPairingError.self) { try await f.ask(endpoint).value }
        #expect(f.queue.current == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func aDeviceThatLeavesTakesItsRequestWithIt() async throws {
        let f = Fixture()
        let endpoint = try await f.show()
        let asking = f.ask(endpoint)
        let request = try await f.shownRequest()
        asking.cancel()
        while f.queue.current != nil { try await Task.sleep(for: .milliseconds(10)) }
        // Accept arriving after the device left issues nothing.
        f.queue.accept(request.id)
        _ = try? await asking.value
        #expect(f.gate.state == .visible)
        #expect(f.issued == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func acceptStandsEvenIfThePaneIsHiddenAtOnce() async throws {
        let f = Fixture()
        let endpoint = try await f.show()
        let codes = Codes()
        let asking = f.ask(endpoint, codes: codes)
        let request = try await f.shownRequest()
        while codes.seen.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        // Accept, then switch tabs before anything else runs.
        f.queue.accept(request.id)
        f.visibility.update(paneShown: false)
        let invite = try await asking.value
        #expect(f.book.approval(of: invite.secret, key: f.deviceKey, deviceID: "phone-1") == .approved)
        #expect(f.issued == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func anAcceptThatCannotBeAnsweredCountsAgainstTheLimit() async throws {
        let f = Fixture()
        f.canInvite = false
        let endpoint = try await f.show()
        for index in 0..<3 {
            let codes = Codes()
            let asking = f.ask(endpoint, codes: codes, deviceID: "phone-\(index)")
            let request = try await f.shownRequest()
            while codes.seen.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
            f.queue.accept(request.id)
            await #expect(throws: NearbyPairingError.notAccepted) { try await asking.value }
        }
        while f.gate.state != .turnedOff { try await Task.sleep(for: .milliseconds(10)) }
    }

    @Test(.timeLimit(.minutes(1)))
    func aListenerThatCannotStartKeepsTrying() async throws {
        let first = Fixture()
        guard case .hostPort(_, let port) = try await first.show() else { return }
        // The port is taken, so the second listener cannot come up yet.
        let second = Fixture(port: port)
        second.visibility.update(paneShown: true, windowOnScreen: true, screenLocked: false)
        try await Task.sleep(for: .milliseconds(300))
        #expect(second.gate.state == .visible)
        #expect(second.listener.port == nil)
        first.visibility.update(paneShown: false)
        #expect(try await second.endpoint() == .hostPort(host: "127.0.0.1", port: port))
    }

    @Test(.timeLimit(.minutes(1)))
    func aFourthRequestAtOnceIsRefusedBeforeItLearnsACode() async throws {
        let f = Fixture()
        let endpoint = try await f.show()
        var waiting: [(Task<HostInvite, Error>, Codes)] = []
        for index in 0..<3 {
            let codes = Codes()
            waiting.append((f.ask(endpoint, codes: codes, deviceID: "phone-\(index)"), codes))
            while codes.seen.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        }
        // Three guesses are out. A fourth connection gets no message 4, so no code to test.
        let extra = Codes()
        await #expect(throws: NearbyPairingError.unavailable) { try await f.ask(endpoint, codes: extra, deviceID: "phone-3").value }
        #expect(extra.seen.isEmpty)
        for (task, _) in waiting { task.cancel() }
        for (task, _) in waiting { _ = try? await task.value }
    }

    @Test(.timeLimit(.minutes(1)))
    func threeUnacceptedRequestsStopTheListener() async throws {
        let f = Fixture()
        let endpoint = try await f.show()
        for index in 0..<3 {
            let asking = f.ask(endpoint, deviceID: "phone-\(index)")
            _ = try await f.shownRequest()
            asking.cancel()
            _ = try? await asking.value
            while f.queue.current != nil { try await Task.sleep(for: .milliseconds(10)) }
        }
        while f.gate.state != .turnedOff { try await Task.sleep(for: .milliseconds(10)) }
        #expect(f.listener.port == nil)
        f.gate.makeVisible()
        _ = try await f.endpoint()
    }
}
