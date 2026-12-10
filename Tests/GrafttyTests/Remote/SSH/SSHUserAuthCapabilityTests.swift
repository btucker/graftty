import CryptoKit
@testable import GrafttyHostAgent
import GrafttyKit
import GrafttyProtocol
import NIO
import NIOEmbedded
import NIOSSH
import XCTest

/// Tests for the capability check folded into `SSHUserAuthDelegate` per
/// R5's REMOTE-6.1/7.1 enforcement strategy.
final class SSHUserAuthCapabilityTests: XCTestCase {

    /// @spec REMOTE-6.1: A trusted peer with `terminalControl: .allowed`
    /// authenticates successfully.
    func testTrustedPeerWithCapAuthenticates() throws {
        let key = Curve25519.Signing.PrivateKey()
        let store = makeStore()
        try store.add(SSHUserAuthTestSupport.makePeer(key: key, terminalControl: .allowed))

        let outcome = try SSHUserAuthTestSupport.runUserAuth(key: key, store: store)
        XCTAssertTrue(SSHUserAuthTestSupport.isSuccess(outcome), "expected .success, got \(outcome)")
    }

    func testTrustedPeerWithCapRegistersActivePeer() throws {
        let key = Curve25519.Signing.PrivateKey()
        let peer = makePeer(key: key, terminalControl: .allowed)
        let store = makeStore()
        let registry = ActiveRemotePeerRegistry()
        try store.add(peer)

        let outcome = try runUserAuth(key: key, store: store, activePeerRegistry: registry)

        XCTAssertTrue(isSuccess(outcome), "expected .success, got \(outcome)")
        XCTAssertEqual(registry.entries(peerID: peer.id).map(\.fingerprint), [peer.fingerprint])
    }

    /// @spec REMOTE-7.1: When a client opens a channel with `channel_type: "pane_control"`
    /// over an authenticated `RemoteHostConnection`, the host shall accept the channel only
    /// when the requesting trusted peer holds the `terminal_control` capability.
    func testTrustedPeerWithoutCapRejected() throws {
        let key = Curve25519.Signing.PrivateKey()
        let store = makeStore()
        try store.add(SSHUserAuthTestSupport.makePeer(key: key, terminalControl: .disabled))

        let outcome = try SSHUserAuthTestSupport.runUserAuth(key: key, store: store)
        XCTAssertTrue(SSHUserAuthTestSupport.isFailure(outcome), "expected .failure, got \(outcome)")
    }

    func testTrustedPeerWithoutCapDoesNotRegisterActivePeer() throws {
        let key = Curve25519.Signing.PrivateKey()
        let peer = makePeer(key: key, terminalControl: .disabled)
        let store = makeStore()
        let registry = ActiveRemotePeerRegistry()
        try store.add(peer)

        let outcome = try runUserAuth(key: key, store: store, activePeerRegistry: registry)

        XCTAssertTrue(isFailure(outcome), "expected .failure, got \(outcome)")
        XCTAssertTrue(registry.entries(peerID: peer.id).isEmpty)
    }

    /// An unpaired key fails userauth (existing R3 behavior, preserved).
    func testUnpairedKeyRejected() throws {
        let key = Curve25519.Signing.PrivateKey()
        let store = makeStore()
        // No add — store is empty.

        let outcome = try SSHUserAuthTestSupport.runUserAuth(key: key, store: store)
        XCTAssertTrue(SSHUserAuthTestSupport.isFailure(outcome), "expected .failure, got \(outcome)")
    }

    func testCapacityRefusalPrecedesRegistration() throws {
        let key = Curve25519.Signing.PrivateKey()
        let store = makeStore()
        try store.add(makePeer(key: key, terminalControl: .allowed))
        let registry = ActiveRemotePeerRegistry()
        let outcome = try runUserAuth(key: key, store: store, activePeerRegistry: registry, admitAuthenticated: { false })
        XCTAssertTrue(isFailure(outcome))
        XCTAssertTrue(registry.entries.isEmpty)
    }

    func testUnpairedKeyDoesNotRegisterActivePeer() throws {
        let key = Curve25519.Signing.PrivateKey()
        let store = makeStore()
        let registry = ActiveRemotePeerRegistry()

        let outcome = try runUserAuth(key: key, store: store, activePeerRegistry: registry)

        XCTAssertTrue(isFailure(outcome), "expected .failure, got \(outcome)")
        XCTAssertTrue(registry.entries(peerID: RemoteDeviceID(value: "missing")).isEmpty)
        XCTAssertTrue(registry.entries.isEmpty)
    }

    /// @spec REMOTE-11.12: When signaling authenticates a connection for one
    /// paired device, the host shall reject SSH user authentication from a
    /// different device before it can open a subsystem channel.
    func testSignalingIdentityMismatchFailsBeforeSSHAuthenticationSucceeds() throws {
        let expectedKey = Curve25519.Signing.PrivateKey()
        let otherKey = Curve25519.Signing.PrivateKey()
        let expectedPeer = makePeer(key: expectedKey, terminalControl: .allowed)
        let otherPeer = makePeer(key: otherKey, terminalControl: .allowed)
        let store = makeStore()
        let registry = ActiveRemotePeerRegistry()
        try store.add(expectedPeer)
        try store.add(otherPeer)

        let outcome = try runUserAuth(
            key: otherKey,
            store: store,
            activePeerRegistry: registry,
            expectedDeviceID: expectedPeer.id
        )

        XCTAssertTrue(isFailure(outcome), "expected .failure, got \(outcome)")
        XCTAssertTrue(registry.entries.isEmpty)
    }

    /// @spec REMOTE-8.7: When a connection reaches five authentication attempts rejected by the Graftty delegate, the host shall terminate its sign-in and reject subsequent requests.
    func testAuthenticationFailureLimit() throws {
        let loop = EmbeddedEventLoop()
        defer { try! loop.syncShutdownGracefully() }
        let delegate = SSHUserAuthDelegate(store: makeStore())
        let request = NIOSSHUserAuthenticationRequest(username: "graftty", serviceName: "ssh-connection", request: .none)
        for attempt in 1...6 {
            let promise = loop.makePromise(of: NIOSSHUserAuthenticationOutcome.self)
            delegate.requestReceived(request: request, responsePromise: promise)
            if attempt < 5 {
                XCTAssertTrue(try isFailure(promise.futureResult.wait()))
            } else {
                XCTAssertThrowsError(try promise.futureResult.wait())
            }
        }
    }

    /// @spec REMOTE-8.8: While SSH connections await authentication, the host shall track them under a separate limit and release a pending slot on authentication or disconnect.
    func testIndependentAdmissionLimits() {
        let connections = DirectSSHConnections(maximumPending: 1, maximumAuthenticated: 1)
        let first = EmbeddedChannel()
        let next = EmbeddedChannel()
        XCTAssertTrue(connections.insert(first))
        XCTAssertFalse(connections.insert(next))
        XCTAssertTrue(connections.authenticate(first))
        XCTAssertTrue(connections.insert(next))
        XCTAssertFalse(connections.authenticate(next))
        connections.remove(first)
        XCTAssertTrue(connections.authenticate(next))
        connections.remove(next)
        XCTAssertTrue(connections.insert(first))
        connections.remove(first)
        XCTAssertTrue(connections.insert(next))
        XCTAssertEqual(connections.stop().count, 1)
        XCTAssertFalse(connections.insert(first))
        _ = try? first.finish()
        _ = try? next.finish()
    }

    // MARK: - helpers

    private func makeStore() -> TrustedPeerStore {
        SSHUserAuthTestSupport.makeStore(prefix: "graftty-r5-userauth")
    }

    private func makePeer(
        key: Curve25519.Signing.PrivateKey,
        terminalControl: PairedDeviceCapabilities.TerminalControl
    ) -> TrustedPeer {
        let publicKey = try! RemoteIdentityPublicKey(rawRepresentation: key.publicKey.rawRepresentation)
        return TrustedPeer(
            id: RemoteDeviceID(value: UUID().uuidString),
            kind: .iphone,
            publicKey: publicKey,
            displayName: "test",
            capabilities: PairedDeviceCapabilities(
                terminalControl: terminalControl,
                portTunnel: .disabled,
                screenView: .disabled,
                screenControl: .disabled
            ),
            pairedAt: Date(),
            lastSeenAt: nil
        )
    }

    /// Runs a single userauth roundtrip against a `SSHUserAuthDelegate` and
    /// returns the resulting outcome. `requestReceived` resolves its promise
    /// synchronously (no channel I/O involved), so `wait()` returns immediately
    /// without blocking any event loop thread.
    private func runUserAuth(
        key: Curve25519.Signing.PrivateKey,
        store: TrustedPeerStore,
        activePeerRegistry: ActiveRemotePeerRegistry? = nil,
        expectedDeviceID: RemoteDeviceID? = nil,
        admitAuthenticated: (@Sendable () -> Bool)? = nil
    ) throws -> NIOSSHUserAuthenticationOutcome {
        let loop = EmbeddedEventLoop()
        defer { try! loop.syncShutdownGracefully() }
        let delegate = SSHUserAuthDelegate(
            store: store,
            expectedDeviceID: expectedDeviceID,
            activePeerRegistry: activePeerRegistry,
            admitAuthenticated: admitAuthenticated,
            closeActiveTransport: {}
        )
        let publicKey = NIOSSHPrivateKey(ed25519Key: key).publicKey
        let request = NIOSSHUserAuthenticationRequest(
            username: "graftty",
            serviceName: "ssh-connection",
            request: .publicKey(.init(publicKey: publicKey))
        )
        let promise = loop.makePromise(of: NIOSSHUserAuthenticationOutcome.self)
        delegate.requestReceived(request: request, responsePromise: promise)
        return try promise.futureResult.wait()
    }

    private func isSuccess(_ outcome: NIOSSHUserAuthenticationOutcome) -> Bool {
        if case .success = outcome { return true }
        return false
    }

    private func isFailure(_ outcome: NIOSSHUserAuthenticationOutcome) -> Bool {
        if case .failure = outcome { return true }
        return false
    }
}
