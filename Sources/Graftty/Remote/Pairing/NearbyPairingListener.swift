import Combine
import Foundation
import GrafttyProtocol
import GrafttyRemoteClient
import Network

/// Advertises this Mac on the local network and takes pairing requests, only
/// while the Devices pane is accepting them.
///
/// Everything a stranger can reach is here and in `NearbyPairingHostSession`:
/// a TCP accept and the parser for two messages. Nothing in this file reads a
/// trust store, a terminal or the Tailcat listener. A request becomes a
/// trusted device only through `PairingRequestQueue`, by a person's Accept.
///
/// @spec REMOTE-35.11
/// When the Devices pane stops accepting requests, the application shall stop advertising, close its nearby pairing listener and every open connection, and end the nearby request it was showing.
@MainActor
final class NearbyPairingListener: ObservableObject {
    struct Identity: Equatable {
        let deviceID: RemoteDeviceID
        let displayName: String
        let kind: RemoteDeviceKind
        let key: RemoteIdentityPublicKey
    }

    /// The port being listened on, or nil while this Mac is not visible.
    @Published private(set) var port: UInt16?
    /// macOS refused this app the local network, so nothing can find this Mac.
    @Published private(set) var localNetworkDenied = false

    private let gate: NearbyPairingGate
    private let queue: PairingRequestQueue
    private let identity: () -> Identity?
    private let makeApprovedInvite: (RemoteIdentityPublicKey, String) -> HostInvite?
    private let messageDeadline: Duration
    private let connectionLimit: Duration
    private let requestedPort: NWEndpoint.Port
    private let advertise: Bool
    private let retryDelay: Duration
    /// The gate wants this Mac found. The listener may still be coming up, or have failed.
    private var wanted = false
    private var retry: Task<Void, Never>?
    private var listener: NWListener?
    private var peers: [ObjectIdentifier: Peer] = [:]
    private var gateState: AnyCancellable?

    /// One device's connection.
    @MainActor
    private final class Peer {
        let connection: NWConnection
        let address: String
        var session: NearbyPairingHostSession
        var framer = NearbyPairing.Framer()
        var greeted = false
        /// Message 3 arrived and matched its commitment.
        var revealed = false
        /// Set while this peer's request waits in the queue.
        var request: PairingRequest?
        /// The answer is on its way out; the connection closes when it is sent.
        var answering = false
        var closed = false
        var timers: [Task<Void, Never>] = []

        init(connection: NWConnection, address: String, session: NearbyPairingHostSession) {
            self.connection = connection
            self.address = address
            self.session = session
        }
    }

    /// - Parameter advertise: false keeps the listener on loopback with no
    ///   Bonjour record, for tests.
    init(gate: NearbyPairingGate, queue: PairingRequestQueue, identity: @escaping () -> Identity?,
         makeApprovedInvite: @escaping (RemoteIdentityPublicKey, String) -> HostInvite?,
         messageDeadline: Duration = .seconds(10), connectionLimit: Duration = .seconds(300),
         port: NWEndpoint.Port = .any, advertise: Bool = true, retryDelay: Duration = .seconds(2)) {
        self.retryDelay = retryDelay
        self.gate = gate
        self.queue = queue
        self.identity = identity
        self.makeApprovedInvite = makeApprovedInvite
        self.messageDeadline = messageDeadline
        self.connectionLimit = connectionLimit
        requestedPort = port
        self.advertise = advertise
        // `@Published` reports the new value before the property holds it.
        gateState = gate.$state.removeDuplicates().sink { [weak self] state in
            MainActor.assumeIsolated { self?.gateChanged(to: state) }
        }
    }

    static func txtRecord(for identity: Identity) -> [String: String] {
        NearbyPairing.Advertisement(deviceID: identity.deviceID.value, displayName: identity.displayName,
                                    kind: identity.kind, key: identity.key).txt
    }

    private func gateChanged(to state: NearbyPairingGate.State) {
        wanted = state == .visible
        if wanted { start() } else { stop() }
    }

    private func start() {
        guard wanted, listener == nil else { return }
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = false
        if !advertise { parameters.requiredInterfaceType = .loopback }
        guard let identity = identity(), let listener = try? NWListener(using: parameters, on: requestedPort) else {
            return startAgainLater()
        }
        if advertise {
            listener.service = NWListener.Service(
                type: NearbyPairing.serviceType, txtRecord: NWTXTRecord(Self.txtRecord(for: identity)))
        }
        self.listener = listener
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            MainActor.assumeIsolated {
                guard let self, let listener, self.listener === listener else { return }
                self.listenerChanged(to: state, listener: listener)
            }
        }
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            MainActor.assumeIsolated {
                guard let self, let listener, self.listener === listener else { return connection.cancel() }
                self.accept(connection, as: identity)
            }
        }
        listener.start(queue: .main)
    }

    private func listenerChanged(to state: NWListener.State, listener: NWListener) {
        switch state {
        case .ready:
            localNetworkDenied = false
            port = listener.port?.rawValue
        case .waiting(let error), .failed(let error):
            // Refused permission stays refused until the person changes it; anything else may pass.
            if NearbyHostBrowser.isLocalNetworkDenial(error) { localNetworkDenied = true }
            stop()
            startAgainLater()
        default: break
        }
    }

    /// The listener could not start or has failed while this Mac should be
    /// found. `port` stays nil meanwhile, which the Devices pane reports.
    private func startAgainLater() {
        retry?.cancel()
        retry = Task { [weak self, retryDelay] in
            guard (try? await Task.sleep(for: retryDelay)) != nil else { return }
            self?.start()
        }
    }

    private func stop() {
        retry?.cancel()
        retry = nil
        listener?.cancel()
        listener = nil
        if port != nil { port = nil }
        for peer in Array(peers.values) { close(peer) }
    }

    private func accept(_ connection: NWConnection, as identity: Identity) {
        let address = Self.address(of: connection.endpoint)
        guard gate.admitConnection(from: address) else { return connection.cancel() }
        let peer = Peer(connection: connection, address: address,
                        session: NearbyPairingHostSession(hostIdentityKey: identity.key))
        peers[ObjectIdentifier(peer)] = peer
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                switch state {
                case .failed, .cancelled: self?.close(peer)
                default: break
                }
            }
        }
        // A connection that has not shown its nonce in time is not a device pairing.
        peer.timers.append(Task { [weak self, messageDeadline] in
            guard (try? await Task.sleep(for: messageDeadline)) != nil, !peer.revealed else { return }
            self?.close(peer)
        })
        peer.timers.append(Task { [weak self, connectionLimit] in
            guard (try? await Task.sleep(for: connectionLimit)) != nil else { return }
            self?.close(peer)
        })
        connection.start(queue: .main)
        read(from: peer)
    }

    private func read(from peer: Peer) {
        peer.connection.receive(minimumIncompleteLength: 1, maximumLength: 2 * NearbyPairing.maxMessageBytes) {
            [weak self] data, _, isComplete, error in
            MainActor.assumeIsolated {
                guard let self, !peer.closed else { return }
                if let data, !data.isEmpty {
                    do {
                        for body in try peer.framer.append(data) {
                            try self.handle(body, from: peer)
                            if peer.closed { return }
                        }
                    } catch {
                        return self.close(peer)
                    }
                }
                if isComplete || error != nil { return self.close(peer) }
                self.read(from: peer)
            }
        }
    }

    private func handle(_ body: Data, from peer: Peer) throws {
        guard !peer.revealed else { throw NearbyPairing.Failure.unexpected }
        guard peer.greeted else {
            let reply = try peer.session.receiveHello(body)
            peer.greeted = true
            return send(reply, to: peer)
        }
        let revealed = try peer.session.receiveReveal(body)
        peer.revealed = true
        let hello = revealed.request
        let key = try RemoteIdentityPublicKey(rawRepresentation: hello.identityKey)
        // The device cannot derive the code until it has message 4, so a
        // request that is refused here has cost it nothing and learned nothing.
        guard gate.admitRequest(key: key, address: peer.address) else { return close(peer) }
        let request = PairingRequest(
            id: UUID(), deviceID: RemoteDeviceID(value: hello.deviceID), displayName: hello.displayName,
            kind: hello.deviceKind, publicKey: key, origin: .nearby, code: revealed.code)
        guard let pending = queue.enqueue(request) else {
            gate.requestNotShown()
            return close(peer)
        }
        peer.request = request
        send(revealed.reply, to: peer)
        // In the same turn as the click: an Accept must not be lost to the
        // pane closing a moment later.
        pending.onDecision { [weak self] decision in
            self?.finish(request, from: peer, agreementKey: hello.agreementKey, decision: decision)
        }
    }

    private func finish(_ request: PairingRequest, from peer: Peer, agreementKey: Data, decision: PairingDecision) {
        peer.request = nil
        // Accepted for a device that has gone: there is nobody to give an invite to.
        var outcome = peer.closed && decision == .accepted ? PairingDecision.unavailable : decision
        if !peer.closed {
            switch outcome {
            case .accepted:
                // The only moment this Mac's Tailcat address crosses the network:
                // inside an invite that only the accepted key and ID can redeem,
                // sealed to the key that device sent under the code just compared.
                if let invite = makeApprovedInvite(request.publicKey, request.deviceID.value),
                   let sealed = try? NearbyPairing.seal(invite.encoded(), to: agreementKey, transcript: peer.session.transcript),
                   let body = try? NearbyPairing.encode(NearbyPairing.Outcome.accepted(sealedInvite: sealed)),
                   body.count <= NearbyPairing.maxMessageBytes {
                    answer(body, to: peer)
                } else {
                    // Nothing was sent, so the device was not paired; count it like any other request that was not.
                    outcome = .unavailable
                    close(peer)
                }
            case .declined:
                if let body = try? NearbyPairing.encode(NearbyPairing.Outcome.declined) { answer(body, to: peer) } else { close(peer) }
            case .expired, .unavailable:
                close(peer)
            }
        }
        // Last, because a third strike stops the listener and closes every peer.
        gate.requestEnded(outcome, key: request.publicKey, address: peer.address)
    }

    private func send(_ body: Data, to peer: Peer) {
        peer.connection.send(content: NearbyPairing.Framer.frame(body), completion: .contentProcessed { _ in })
    }

    /// Sends the last message and closes once it has gone.
    private func answer(_ body: Data, to peer: Peer) {
        peer.answering = true
        let connection = peer.connection
        connection.send(content: NearbyPairing.Framer.frame(body), completion: .contentProcessed { _ in connection.cancel() })
        close(peer)
    }

    private func close(_ peer: Peer) {
        guard !peer.closed else { return }
        peer.closed = true
        peer.timers.forEach { $0.cancel() }
        peers[ObjectIdentifier(peer)] = nil
        gate.connectionClosed(from: peer.address)
        // The device left: take its request off the screen. Its answer comes back as unavailable.
        if let request = peer.request { queue.withdraw(request.id) }
        if !peer.answering { peer.connection.cancel() }
    }

    /// The address a connection came from, without port or interface scope.
    static func address(of endpoint: NWEndpoint) -> String {
        guard case .hostPort(let host, _) = endpoint else { return "\(endpoint)" }
        return String("\(host)".split(separator: "%", maxSplits: 1).first ?? "")
    }
}
