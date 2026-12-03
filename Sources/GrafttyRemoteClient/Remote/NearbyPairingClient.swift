#if canImport(Network)
import CryptoKit
import Foundation
import GrafttyProtocol
import Network

/// A Mac found on this network that is offering to pair.
public struct NearbyHost: Identifiable, Equatable, Sendable {
    public let advertisement: NearbyPairing.Advertisement
    public let endpoint: NWEndpoint

    /// The host's device ID, as it advertises it.
    public var id: String { advertisement.deviceID }
    public var displayName: String { advertisement.displayName }
    public var kind: RemoteDeviceKind { advertisement.kind }
    public var fingerprint: String { advertisement.fingerprint }

    /// Nil for another protocol version or a record that is missing a field.
    public init?(txt: [String: String], endpoint: NWEndpoint) {
        guard let advertisement = NearbyPairing.Advertisement(txt: txt) else { return nil }
        self.advertisement = advertisement
        self.endpoint = endpoint
    }
}

public enum NearbyPairingError: Error, Equatable, LocalizedError, Sendable {
    case declined
    /// The Mac that answered is not the one advertised, or sent an invite for another host.
    case hostMismatch
    case unreachable
    /// The Mac closed the request before showing it.
    case unavailable
    /// The Mac showed the request and nobody accepted it.
    case notAccepted
    /// The person here did not confirm that the Mac shows the same code.
    case notConfirmed

    public var errorDescription: String? {
        switch self {
        case .declined:
            return "That Mac declined this device."
        case .hostMismatch:
            return "The Mac that answered is not the one that was listed. Nothing was saved."
        case .unreachable:
            return "Could not reach that Mac on this network. Check that Settings → Devices is still open on it, then try again."
        case .unavailable:
            return "That Mac is not taking nearby requests right now. Open Settings → Devices on it, click Make Visible if it is offered, then try again."
        case .notAccepted:
            return "That Mac did not accept this device. Keep Settings → Devices open on it and try again."
        case .notConfirmed:
            return "The code was not confirmed on this device. Nothing was saved."
        }
    }
}

/// Asks a nearby Mac to pair and returns the invite it sends once a person
/// there accepts. The caller redeems that invite the ordinary way.
public struct NearbyPairingClient: Sendable {
    /// One connection to a host, carrying whole message bodies.
    public struct Link: Sendable {
        public let send: @Sendable (Data) async throws -> Void
        public let receive: @Sendable () async throws -> Data
        public let close: @Sendable () -> Void

        public init(send: @escaping @Sendable (Data) async throws -> Void,
                    receive: @escaping @Sendable () async throws -> Data, close: @escaping @Sendable () -> Void) {
            self.send = send
            self.receive = receive
            self.close = close
        }
    }

    public typealias Transport = @Sendable (NWEndpoint) async throws -> Link

    private let transport: Transport
    private let exchangeDeadline: Duration
    private let decisionDeadline: Duration

    /// - Parameters:
    ///   - exchangeDeadline: how long the host has to show its code. An honest one answers at once.
    ///   - decisionDeadline: how long to wait for a person's answer after that. The host gives up sooner.
    public init(transport: @escaping Transport = NearbyPairingClient.network,
                exchangeDeadline: Duration = .seconds(15), decisionDeadline: Duration = .seconds(150)) {
        self.transport = transport
        self.exchangeDeadline = exchangeDeadline
        self.decisionDeadline = decisionDeadline
    }

    /// Closes the link if the host goes quiet, so no one is left watching a spinner.
    private static func deadline(_ limit: Duration, on link: Link) -> Task<Void, Never> {
        Task {
            guard (try? await Task.sleep(for: limit)) != nil else { return }
            link.close()
        }
    }

    /// Runs the exchange, reports the code to show, and waits for the host's
    /// answer. Cancelling the task closes the connection, which withdraws the
    /// request on the host.
    public func requestInvite(from host: NearbyHost, deviceID: RemoteDeviceID, displayName: String,
                              kind: RemoteDeviceKind, identityKey: RemoteIdentityPublicKey,
                              onCode: @escaping @Sendable (String) -> Void) async throws -> HostInvite {
        try Task.checkCancellation()
        let link: Link
        do { link = try await transport(host.endpoint) } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw NearbyPairingError.unreachable
        }
        return try await withTaskCancellationHandler {
            var watchdog = Self.deadline(exchangeDeadline, on: link)
            defer { watchdog.cancel(); link.close() }
            var session = NearbyPairingDeviceSession(deviceID: deviceID.value, displayName: displayName, kind: kind,
                                                     identityKey: identityKey)
            // Until the code is on screen, a closed connection means the host would not take the request.
            var failure = NearbyPairingError.unavailable
            do {
                try await link.send(session.hello())
                let reveal = try session.receiveHostHello(try await link.receive())
                // Catches a stale or mistaken record. It proves nothing about who
                // answered: the record can be copied. The code does that.
                guard let answered = session.hostKey, NearbyPairing.fingerprint(of: answered) == host.fingerprint else {
                    throw NearbyPairingError.hostMismatch
                }
                try await link.send(reveal)
                let revealed = try session.receiveHostReveal(try await link.receive())
                try Task.checkCancellation()
                onCode(revealed.code)
                failure = .notAccepted
                watchdog.cancel()
                watchdog = Self.deadline(decisionDeadline, on: link)
                guard let text = try session.openOutcome(try await link.receive()) else { throw NearbyPairingError.declined }
                let invite = try HostInvite(parsing: text)
                guard invite.effectiveHostKind == .mac, invite.identity.deviceID == host.id,
                      Data(base64Encoded: invite.identity.publicKey) == revealed.hostKey.rawRepresentation
                else { throw NearbyPairingError.hostMismatch }
                return invite
            } catch let error as NearbyPairingError {
                throw error
            } catch {
                if Task.isCancelled { throw CancellationError() }
                throw failure
            }
        } onCancel: {
            link.close()
        }
    }

    /// A TCP connection to the advertised service.
    public static let network: Transport = { endpoint in
        let link = NearbyNetworkLink(endpoint: endpoint)
        try await link.open()
        return Link(send: { try await link.send($0) }, receive: { try await link.receive() }, close: { link.close() })
    }
}

/// Everything a device does to pair with a nearby Mac: ask, wait for a person
/// there to accept, then redeem the invite that comes back and pin the host.
///
/// @spec REMOTE-35.18
/// When a nearby host accepts this device, the application shall redeem the invite it sent and save that host, showing no code other than the one already compared.
public struct NearbyPairingFlow: Sendable {
    private let client: NearbyPairingClient
    private let inviteClient: TailcatInviteClient

    public init(inviteClient: TailcatInviteClient, client: NearbyPairingClient = NearbyPairingClient()) {
        self.inviteClient = inviteClient
        self.client = client
    }

    /// - Parameter confirm: asks the person here whether the host shows the
    ///   code passed to `onCode`. A host can accept by itself, so its answer
    ///   alone proves nothing to this device: without this, anything on the
    ///   network could advertise a familiar name and be saved.
    public func pair(with host: NearbyHost, clientKey: Curve25519.Signing.PrivateKey, deviceID: RemoteDeviceID,
                     displayName: String, kind: RemoteDeviceKind,
                     onCode: @escaping @Sendable (String) -> Void,
                     confirm: @escaping @Sendable () async -> Bool) async throws -> (invite: HostInvite, pinned: PinnedHost) {
        let identityKey = try RemoteIdentityPublicKey(rawRepresentation: clientKey.publicKey.rawRepresentation)
        let invite = try await client.requestInvite(from: host, deviceID: deviceID, displayName: displayName, kind: kind,
                                                    identityKey: identityKey, onCode: onCode)
        guard await confirm() else {
            try Task.checkCancellation()
            throw NearbyPairingError.notConfirmed
        }
        // The host enrolls an approved invite at once. Its own code is not
        // shown: the person has already compared one, and a second would differ.
        // The invite lasts two minutes by the host's clock, and this device's
        // clock can differ from it by more, so only the host judges its expiry.
        let pinned = try await inviteClient.redeem(invite: invite, clientKey: clientKey, clientDeviceID: deviceID,
                                                   clientDisplayName: displayName, clientDeviceKind: kind,
                                                   onAwaitingApproval: nil, checksExpiry: false)
        return (invite, pinned)
    }
}

/// Frames message bodies over one `NWConnection`. All state is touched only on `queue`.
final class NearbyNetworkLink: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "com.graftty.nearby-pairing.link")
    private var framer = NearbyPairing.Framer()
    private var bodies: [Data] = []
    private var opening: CheckedContinuation<Void, Error>?

    /// The connection ended. What that means depends on how far the exchange had got, so the caller says.
    struct Closed: Error {}

    init(endpoint: NWEndpoint) {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = false
        connection = NWConnection(to: endpoint, using: parameters)
    }

    func open() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async {
                    self.opening = continuation
                    self.connection.stateUpdateHandler = { state in
                        switch state {
                        case .ready: self.finishOpening(nil)
                        // A host on this network either answers or it does not; do not wait for a path.
                        case .waiting, .failed, .cancelled:
                            self.finishOpening(NearbyPairingError.unreachable)
                            self.connection.cancel()
                        default: break
                        }
                    }
                    self.connection.start(queue: self.queue)
                }
            }
        } onCancel: {
            close()
        }
    }

    private func finishOpening(_ error: Error?) {
        guard let opening else { return }
        self.opening = nil
        if let error { opening.resume(throwing: error) } else { opening.resume() }
    }

    func send(_ body: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: NearbyPairing.Framer.frame(body), completion: .contentProcessed { error in
                if error != nil { continuation.resume(throwing: Closed()) } else { continuation.resume() }
            })
        }
    }

    func receive() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { self.pump(continuation) }
        }
    }

    private func pump(_ continuation: CheckedContinuation<Data, Error>) {
        if !bodies.isEmpty { return continuation.resume(returning: bodies.removeFirst()) }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 2 * NearbyPairing.maxMessageBytes) { data, _, isComplete, error in
            if let data, !data.isEmpty {
                do { self.bodies += try self.framer.append(data) } catch { return continuation.resume(throwing: error) }
            }
            if !self.bodies.isEmpty { return continuation.resume(returning: self.bodies.removeFirst()) }
            if isComplete || error != nil { return continuation.resume(throwing: Closed()) }
            self.pump(continuation)
        }
    }

    func close() { connection.cancel() }
}
#endif
