import CryptoKit
import Foundation
import Testing
@testable import GrafttyHostAgent
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient

@Suite("DirectSSHHostServer re-verifies trust after registration (PORTS-5.34)")
struct DirectSSHHostServerRevocationTests {
    @Test("@spec PORTS-5.34: If a peer's authenticated identity or permissions change before SSH registration completes, then the application shall close the stale connection while preserving connections whose only changes are descriptive metadata.",
          arguments: ["port", "terminal", "key", "kind", "metadata"])
    func closesWhenAuthenticatedTrustChangesDuringRegistration(change: String) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("direct-ssh-revocation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let hostKey = Curve25519.Signing.PrivateKey()
        let clientKey = Curve25519.Signing.PrivateKey()
        let hostFingerprint = RemoteIdentityFingerprint(
            of: try RemoteIdentityPublicKey(rawRepresentation: hostKey.publicKey.rawRepresentation)
        )
        let store = TrustedPeerStore(directory: directory)
        var capabilities = PairedDeviceCapabilities.defaultsAfterPairing
        capabilities.portTunnel = .allowedLoopback
        let peer = TrustedPeer(
            id: RemoteDeviceID.generate(),
            kind: .iphone,
            publicKey: try RemoteIdentityPublicKey(rawRepresentation: clientKey.publicKey.rawRepresentation),
            displayName: "Client",
            capabilities: capabilities,
            pairedAt: Date(),
            lastSeenAt: nil
        )
        try store.add(peer)

        var replacement = peer
        switch change {
        case "port": replacement.capabilities.portTunnel = .disabled
        case "terminal": replacement.capabilities.terminalControl = .disabled
        case "key", "kind":
            let otherKey = try RemoteIdentityPublicKey(rawRepresentation: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
            replacement = TrustedPeer(
                id: peer.id,
                kind: change == "kind" ? .mac : peer.kind,
                publicKey: change == "key" ? otherKey : peer.publicKey,
                displayName: peer.displayName,
                capabilities: peer.capabilities,
                pairedAt: peer.pairedAt,
                lastSeenAt: peer.lastSeenAt
            )
        default:
            replacement.displayName = "Renamed device"
            replacement.lastSeenAt = Date()
        }
        let updatedPeer = replacement
        let client = DirectSSHHostConnection(clientKey: clientKey, expectedHostFingerprint: hostFingerprint)
        let registry = SSHConnectionRegistry()
        // Registration awaits the previous entry's close callback. Hold it
        // until the client has finished signing in so revocation cannot race
        // the client's lookup of its authentication handler.
        let (connected, signal) = AsyncStream<Void>.makeStream()
        defer { signal.finish() }
        await registry.register(deviceID: peer.id) {
            guard await connected.first(where: { _ in true }) != nil else { return }
            #expect(await client.state == .connected)
            do { try store.update(updatedPeer) }
            catch { Issue.record("Could not update trust during registration: \(error)") }
        }

        let server = DirectSSHHostServer(
            hostKey: hostKey,
            trustedPeerStore: store,
            streamFactory: { _, _ in fatalError("unused") },
            panesStateSubscribe: { _ in PanesStateChannelHandler.Cancellable(cancel: {}) },
            paneControlMutator: { _ in .ok },
            displayOwnershipStore: SessionDisplayOwnershipStore(),
            sshConnectionRegistry: registry
        )
        let port = try await server.start(host: "127.0.0.1", port: 0)
        defer { Task { await client.close(); await server.close() } }

        try await client.connect(host: "127.0.0.1", port: port)
        signal.yield(())
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        if change == "metadata" {
            while try store.get(id: peer.id)?.displayName != updatedPeer.displayName, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            try await Task.sleep(for: .milliseconds(200))
            #expect(await client.state == .connected)
        } else {
            while await client.state == .connected, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(await client.state.isTerminal)
        }
        let stored = try #require(try store.get(id: peer.id))
        #expect(stored.displayName == updatedPeer.displayName)
        #expect(stored.kind == updatedPeer.kind)
        #expect(stored.publicKey == updatedPeer.publicKey)
        #expect(stored.capabilities == updatedPeer.capabilities)
        await client.close()
        await server.close()
    }
}
