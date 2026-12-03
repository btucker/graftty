import Foundation
import GrafttyProtocol

/// The limits on devices asking to pair over the local network, with no
/// sockets in it. The listener asks here before it accepts a connection or
/// shows a request, and reports how each request ended.
///
/// @spec REMOTE-35.7
/// When three nearby requests have reached the code and not ended in Accept, the application shall turn nearby pairing off until a person clicks Make Visible.
@MainActor
final class NearbyPairingGate: ObservableObject {
    static let maxConnections = 8
    /// Each request that reaches the code gives someone relaying between two
    /// devices one chance in a million of matching both screens.
    static let strikeLimit = 3

    enum State: Equatable {
        /// The Devices pane is not accepting requests.
        case off
        /// The pane is, but this Mac cannot issue an invite yet.
        case starting
        case visible
        /// Too many requests were not accepted; a person must turn it back on.
        case turnedOff
    }

    @Published private(set) var state = State.off

    private let visibility: PairingVisibility
    private let hostReady: () -> Bool
    private var openConnections = 0
    private var strikes = 0
    /// Requests that have reached the code and have no answer yet.
    private var undecided = 0
    private var declinedKeys: Set<RemoteIdentityPublicKey> = []
    private var declinedAddresses: Set<String> = []

    init(visibility: PairingVisibility, hostReady: @escaping () -> Bool) {
        self.visibility = visibility
        self.hostReady = hostReady
        visibility.observe { [weak self] visible in
            guard let self else { return }
            // A declined device may ask again once the pane is next shown. The
            // strike count is not forgiven that way: only Make Visible clears it.
            if visible {
                declinedKeys = []
                declinedAddresses = []
            }
            evaluate()
        }
        evaluate()
    }

    func admitConnection(from address: String) -> Bool {
        guard state == .visible, openConnections < Self.maxConnections,
              !declinedAddresses.contains(address) else { return false }
        openConnections += 1
        return true
    }

    /// Call once for each connection `admitConnection` let in.
    func connectionClosed(from address: String) {
        openConnections = max(0, openConnections - 1)
    }

    /// Whether a request that has just reached the code may be shown. A
    /// request still waiting counts toward the limit, so several connections
    /// at once buy no more guesses than several in a row.
    func admitRequest(key: RemoteIdentityPublicKey, address: String) -> Bool {
        guard state == .visible, strikes + undecided < Self.strikeLimit,
              !declinedKeys.contains(key), !declinedAddresses.contains(address) else { return false }
        undecided += 1
        return true
    }

    /// A request `admitRequest` let in was never shown, so its device was
    /// never sent what it needs to derive a code. That is not a guess.
    func requestNotShown() {
        undecided = max(0, undecided - 1)
    }

    /// Call once for each request `admitRequest` let in and shown.
    func requestEnded(_ decision: PairingDecision, key: RemoteIdentityPublicKey, address: String) {
        undecided = max(0, undecided - 1)
        if decision != .accepted { strikes += 1 }
        if decision == .declined {
            declinedKeys.insert(key)
            declinedAddresses.insert(address)
        }
        evaluate()
    }

    /// The Make Visible button.
    func makeVisible() {
        strikes = 0
        visibility.resume()
        evaluate()
    }

    func hostReadinessChanged() { evaluate() }

    private func evaluate() {
        let next: State
        if !visibility.isVisible {
            next = .off
        } else if strikes >= Self.strikeLimit {
            next = .turnedOff
        } else if !hostReady() {
            next = .starting
        } else {
            next = .visible
        }
        if state != next { state = next }
    }
}
