import Foundation
import GrafttyProtocol
import Testing
@testable import Graftty

@Suite("Limits on nearby pairing requests")
@MainActor
struct NearbyPairingGateTests {
    private final class Host { var ready = true }

    private static func key(_ byte: UInt8) -> RemoteIdentityPublicKey {
        try! RemoteIdentityPublicKey(rawRepresentation: Data(repeating: byte, count: 32))
    }

    private static func make(shown: Bool = true) -> (NearbyPairingGate, PairingVisibility, Host) {
        let visibility = PairingVisibility()
        let host = Host()
        let gate = NearbyPairingGate(visibility: visibility, hostReady: { host.ready })
        if shown { visibility.update(paneShown: true, windowOnScreen: true, screenLocked: false) }
        return (gate, visibility, host)
    }

    @Test("@spec REMOTE-35.7: When three nearby requests have reached the code and not ended in Accept, the application shall turn nearby pairing off until a person clicks Make Visible.")
    func threeUnacceptedRequestsTurnNearbyPairingOff() {
        let (gate, visibility, _) = Self.make()
        #expect(gate.state == .visible)
        for (index, decision) in [PairingDecision.expired, .unavailable, .declined].enumerated() {
            let key = Self.key(UInt8(index + 1))
            #expect(gate.admitConnection(from: "10.0.0.\(index)"))
            #expect(gate.admitRequest(key: key, address: "10.0.0.\(index)"))
            gate.requestEnded(decision, key: key, address: "10.0.0.\(index)")
            gate.connectionClosed(from: "10.0.0.\(index)")
        }
        #expect(gate.state == .turnedOff)
        #expect(!gate.admitConnection(from: "10.0.0.9"))
        #expect(!gate.admitRequest(key: Self.key(9), address: "10.0.0.9"))
        // Closing and reopening the pane does not turn it back on.
        visibility.update(paneShown: false)
        #expect(gate.state == .off)
        visibility.update(paneShown: true)
        #expect(gate.state == .turnedOff)
        gate.makeVisible()
        #expect(gate.state == .visible)
        #expect(gate.admitConnection(from: "10.0.0.9"))
    }

    @Test func anAcceptedRequestIsNotCountedAgainstTheLimit() {
        let (gate, _, _) = Self.make()
        for index in 0..<5 {
            #expect(gate.admitRequest(key: Self.key(UInt8(index + 1)), address: "a"))
            gate.requestEnded(.accepted, key: Self.key(UInt8(index + 1)), address: "a")
        }
        #expect(gate.state == .visible)
    }

    @Test func aRequestThatWasNeverShownIsNotAGuess() {
        let (gate, _, _) = Self.make()
        for index in 0..<5 {
            #expect(gate.admitRequest(key: Self.key(UInt8(index + 1)), address: "a"))
            gate.requestNotShown()
        }
        #expect(gate.state == .visible)
        #expect(gate.admitRequest(key: Self.key(9), address: "a"))
    }

    @Test func requestsStillWaitingCountTowardTheLimit() {
        let (gate, _, _) = Self.make()
        // Three connections at once must not buy a fourth guess.
        for index in 0..<3 { #expect(gate.admitRequest(key: Self.key(UInt8(index + 1)), address: "a\(index)")) }
        #expect(!gate.admitRequest(key: Self.key(4), address: "a4"))
        gate.requestEnded(.expired, key: Self.key(1), address: "a0")
        #expect(!gate.admitRequest(key: Self.key(4), address: "a4"))
        gate.requestEnded(.accepted, key: Self.key(2), address: "a1")
        #expect(gate.admitRequest(key: Self.key(4), address: "a4"))
    }

    @Test("@spec REMOTE-35.8: While the Devices pane is shown, the application shall hold at most eight nearby pairing connections, and shall ignore a declined device key and its address until the pane is next shown.")
    func limitsConnectionsAndIgnoresDeclinedDevices() {
        let (gate, visibility, _) = Self.make()
        for index in 0..<8 { #expect(gate.admitConnection(from: "10.0.1.\(index)")) }
        #expect(!gate.admitConnection(from: "10.0.1.8"))
        gate.connectionClosed(from: "10.0.1.0")
        #expect(gate.admitConnection(from: "10.0.1.8"))
        for index in 1...8 { gate.connectionClosed(from: "10.0.1.\(index)") }

        #expect(gate.admitRequest(key: Self.key(1), address: "10.0.1.1"))
        gate.requestEnded(.declined, key: Self.key(1), address: "10.0.1.1")
        #expect(!gate.admitConnection(from: "10.0.1.1"))
        #expect(!gate.admitRequest(key: Self.key(1), address: "10.0.1.2"))
        #expect(gate.admitRequest(key: Self.key(2), address: "10.0.1.2"))
        gate.requestEnded(.accepted, key: Self.key(2), address: "10.0.1.2")
        // A request that merely expired is not held against the device.
        #expect(gate.admitRequest(key: Self.key(3), address: "10.0.1.3"))
        gate.requestEnded(.expired, key: Self.key(3), address: "10.0.1.3")
        #expect(gate.admitConnection(from: "10.0.1.3"))
        gate.connectionClosed(from: "10.0.1.3")

        visibility.update(paneShown: false)
        #expect(!gate.admitConnection(from: "10.0.1.5"))
        visibility.update(paneShown: true)
        #expect(gate.admitConnection(from: "10.0.1.1"))
        #expect(gate.admitRequest(key: Self.key(1), address: "10.0.1.1"))
    }

    @Test("@spec REMOTE-35.9: While this Mac cannot yet issue an invite, the application shall not offer nearby pairing and shall report that it is starting, and while the Devices pane is not accepting requests it shall report nearby pairing as off.")
    func reportsStartingAndOff() {
        let (gate, visibility, host) = Self.make(shown: false)
        #expect(gate.state == .off)
        host.ready = false
        visibility.update(paneShown: true, windowOnScreen: true, screenLocked: false)
        #expect(gate.state == .starting)
        #expect(!gate.admitConnection(from: "a"))
        host.ready = true
        gate.hostReadinessChanged()
        #expect(gate.state == .visible)
        visibility.update(screenLocked: true)
        #expect(gate.state == .off)
        #expect(!gate.admitConnection(from: "a"))
    }
}
