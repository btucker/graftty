import Foundation
import GrafttyKit
import GrafttyProtocol
import Testing

@testable import Graftty

// MARK: - RemoteDeviceKind.displayLabel

@Suite("RemoteDeviceKind displayLabel Tests")
struct RemoteDeviceKindDisplayLabelTests {

    @Test("maps every kind to its human-readable label", arguments: [
        (RemoteDeviceKind.mac, "Mac"),
        (RemoteDeviceKind.iphone, "iPhone"),
        (RemoteDeviceKind.ipad, "iPad"),
    ])
    func mapsKindToLabel(kind: RemoteDeviceKind, expected: String) {
        #expect(kind.displayLabel == expected)
    }
}

// MARK: - SettingsFingerprintFormat

@Suite("@spec REMOTE-33.58: When the Mac Devices pane lists a paired device, the application shall show the first eight fingerprint characters in its row and the full fingerprint in its details.")
struct SettingsFingerprintFormatTests {
    @Test("extracts the leading 8-character hex block for compact rows")
    func shortExtractsLeadingBlock() {
        let display = "F4B8863A 8E7D1F99 1893540A A583944D 59B04A48 7ACCFD7E 28BC2199 F67BC083"
        #expect(SettingsFingerprintFormat.short(display) == "F4B8863A")
    }

    @Test("splits an 8-block fingerprint into two balanced lines of four blocks")
    func multilineSplitsEightBlocksEvenly() {
        let display = "F4B8863A 8E7D1F99 1893540A A583944D 59B04A48 7ACCFD7E 28BC2199 F67BC083"
        #expect(
            SettingsFingerprintFormat.multiline(display)
                == "F4B8863A 8E7D1F99 1893540A A583944D\n59B04A48 7ACCFD7E 28BC2199 F67BC083"
        )
    }

    @Test("passes through unexpected block counts unchanged")
    func multilinePreservesUnexpectedInput() {
        #expect(SettingsFingerprintFormat.multiline("ABCD 1234") == "ABCD 1234")
    }
}

// MARK: - PairedDevicesSection.performRemove

/// Collects the device IDs passed to a spy `revoke` closure. An actor
/// (rather than a plain class) since `performRemove` awaits the closure
/// from an async context and Swift Testing runs `@Test func` bodies
/// concurrently with other tests.
private actor RevokeSpy {
    private(set) var revokedIDs: [RemoteDeviceID] = []
    func revoke(_ id: RemoteDeviceID) {
        revokedIDs.append(id)
    }
}

/// @spec REMOTE-3.3: When a host operator removes a paired device from
/// Settings, the application shall close that device's live session
/// immediately rather than waiting for its next attach attempt to fail,
/// and shall not close any session if the device could not be removed
/// from the trust store.
@Suite("PairedDevicesSection.performRemove Tests")
struct PairedDevicesSectionPerformRemoveTests {

    private static func tempDir() -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("graftty-paired-devices-remove-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func makePeer(id: RemoteDeviceID) -> TrustedPeer {
        TrustedPeer(
            id: id,
            kind: .iphone,
            publicKey: try! RemoteIdentityPublicKey(rawRepresentation: Data(repeating: 0xCC, count: 32)),
            displayName: "Ben's iPhone",
            capabilities: .defaultsAfterPairing,
            pairedAt: Date(timeIntervalSince1970: 0),
            lastSeenAt: nil
        )
    }

    @Test("@spec PORTS-5.33: When the host changes a paired device's port permission, the application shall persist that permission, clear endpoint approvals, and close its existing connection only after a successful update.")
    func updatesPortPermissionBeforeRevocation() async throws {
        let directory = Self.tempDir()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TrustedPeerStore(directory: directory)
        let peer = Self.makePeer(id: RemoteDeviceID(value: "ports-peer"))
        try store.add(peer)
        BrowserTunnelApprovalStore.shared.approve(deviceID: peer.id, port: 3000, until: .now.addingTimeInterval(60))
        defer { BrowserTunnelApprovalStore.shared.revoke(deviceID: peer.id) }
        let error = await PairedDevicesSection.performPortPermissionUpdate(peerID: peer.id,
            permission: .allowedLoopback, store: store) { id in
                #expect(id == peer.id)
                #expect((try? store.get(id: id)?.capabilities.portTunnel) == .allowedLoopback)
                #expect(!BrowserTunnelApprovalStore.shared.isApproved(deviceID: id, host: "localhost", port: 3000))
            }
        #expect(error == nil)
        let missing = await PairedDevicesSection.performPortPermissionUpdate(peerID: .init(value: "missing"),
            permission: .disabled, store: store) { _ in Issue.record("Must not revoke after failed update") }
        #expect(missing != nil)
    }

    @Test("on a successful store removal, revokes the peer's live connection AFTER it leaves the store")
    func revokesAfterSuccessfulRemoval() async throws {
        let store = TrustedPeerStore(directory: Self.tempDir())
        let peerID = RemoteDeviceID(value: "peer-1")
        try store.add(Self.makePeer(id: peerID))
        BrowserTunnelApprovalStore.shared.approve(deviceID: peerID, port: 3000, until: .now.addingTimeInterval(60))
        defer { BrowserTunnelApprovalStore.shared.revoke(deviceID: peerID) }
        let spy = RevokeSpy()

        let error = await PairedDevicesSection.performRemove(
            peerID: peerID,
            store: store,
            revoke: {
                #expect(!BrowserTunnelApprovalStore.shared.isApproved(deviceID: $0, host: "localhost", port: 3000))
                await spy.revoke($0)
            }
        )

        #expect(error == nil)
        #expect(try store.list().isEmpty)
        let revokedIDs = await spy.revokedIDs
        #expect(revokedIDs == [peerID])
    }

    @Test("when the store fails to remove the peer, does NOT revoke — the peer is still considered paired")
    func doesNotRevokeWhenStoreRemoveFails() async throws {
        let store = TrustedPeerStore(directory: Self.tempDir())
        let peerID = RemoteDeviceID(value: "never-added")
        let spy = RevokeSpy()

        let error = await PairedDevicesSection.performRemove(
            peerID: peerID,
            store: store,
            revoke: { await spy.revoke($0) }
        )

        #expect(error != nil)
        let revokedIDs = await spy.revokedIDs
        #expect(revokedIDs.isEmpty)
    }
}
