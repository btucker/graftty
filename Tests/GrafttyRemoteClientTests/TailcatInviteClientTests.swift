#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import GrafttyProtocol
@testable import GrafttyRemoteClient
import Testing

@Suite("TailcatInviteClient and Tailcat-only dialing")
struct TailcatInviteClientTests {
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _enrolled: [(username: String, endpoint: TailcatEndpoint)] = []
        private var _savedEndpoints: [RemoteIdentityFingerprint: TailcatEndpoint] = [:]

        var enrolled: [(username: String, endpoint: TailcatEndpoint)] { lock.withLock { _enrolled } }
        var savedEndpoints: [RemoteIdentityFingerprint: TailcatEndpoint] { lock.withLock { _savedEndpoints } }

        func recordEnroll(username: String, endpoint: TailcatEndpoint) {
            lock.withLock { _enrolled.append((username, endpoint)) }
        }
        func recordEndpoint(_ endpoint: TailcatEndpoint, for fingerprint: RemoteIdentityFingerprint) {
            lock.withLock { _savedEndpoints[fingerprint] = endpoint }
        }
    }

    @Test("@spec REMOTE-33.28: When a client redeems a HostInvite from either a Mac or Linux host, TailcatInviteClient shall enroll with the client's device kind, pin the host with effectiveHostKind and tailcat: pairing URL, save the Tailcat endpoint, and refuse conflicting saved identities before dialing.", arguments: [RemoteDeviceKind.mac, .linux])
    func redeemsMacAndLinuxInvitesAndRejectsIdentityConflict(hostKind: RemoteDeviceKind) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tailcat-invite-client-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PinnedHostStore(directory: dir)
        let recorder = Recorder()

        let hostKey = Curve25519.Signing.PrivateKey()
        let hostPub = try RemoteIdentityPublicKey(rawRepresentation: hostKey.publicKey.rawRepresentation)
        let identity = LinuxHostIdentity(
            deviceID: "host-\(hostKind.rawValue)",
            displayName: hostKind == .mac ? "Studio Mac" : "Build Runner",
            publicKey: hostKey.publicKey.rawRepresentation.base64EncodedString(),
            port: 8801,
            supportsTailcat: true
        )
        let endpoint = TailcatEndpoint(address: "tailcat-\(hostKind.rawValue)-secret", port: 8801)
        let invite = HostInvite(
            identity: identity,
            endpoint: endpoint,
            secret: Data(repeating: 7, count: 32),
            expiresAt: Date().addingTimeInterval(3600),
            hostKind: hostKind == .mac ? .mac : nil
        )

        let client = TailcatInviteClient(
            pinnedHostStore: store,
            enroll: { _, username, _, ep in recorder.recordEnroll(username: username, endpoint: ep) },
            saveTailcatEndpoint: { ep, fp in recorder.recordEndpoint(ep, for: fp) }
        )

        let clientKey = Curve25519.Signing.PrivateKey()
        let pinned = try await client.redeem(
            inviteText: invite.encoded(),
            clientKey: clientKey,
            clientDeviceID: RemoteDeviceID(value: "iphone-device"),
            clientDisplayName: "My iPhone",
            clientDeviceKind: .iphone
        )

        #expect(pinned.kind == hostKind)
        #expect(pinned.pairingURL == URL(string: "tailcat:")!)
        #expect(pinned.publicKey == hostPub)
        #expect(recorder.savedEndpoints[pinned.fingerprint] == endpoint)
        let enrollCall = try #require(recorder.enrolled.first)
        let parsedToken = try #require(HostEnrollmentToken(username: enrollCall.username))
        #expect(parsedToken.effectiveDeviceKind == .iphone)
        #expect(parsedToken.deviceID == "iphone-device")

        // A conflicting key for the same host device ID must fail BEFORE dialing.
        let differentKey = Curve25519.Signing.PrivateKey()
        let conflictingInvite = HostInvite(
            identity: LinuxHostIdentity(
                deviceID: identity.deviceID,
                displayName: "Impostor",
                publicKey: differentKey.publicKey.rawRepresentation.base64EncodedString(),
                port: 8801,
                supportsTailcat: true
            ),
            endpoint: endpoint,
            secret: Data(repeating: 9, count: 32),
            expiresAt: Date().addingTimeInterval(3600),
            hostKind: hostKind
        )
        await #expect(throws: TailcatInviteClientError.identityConflict) {
            try await client.redeem(
                invite: conflictingInvite,
                clientKey: clientKey,
                clientDeviceID: RemoteDeviceID(value: "iphone-device"),
                clientDisplayName: "My iPhone",
                clientDeviceKind: .iphone
            )
        }
        #expect(recorder.enrolled.count == 1)
    }

    #if canImport(GrafttyTailcat) && canImport(WebRTC)
    @Test("@spec REMOTE-33.29: If a host is pinned with a tailcat: pairing URL and its Tailcat endpoint is missing or unreachable, then RemoteHostDialer.negotiate shall fail with tailcatUnavailable without falling back to WebRTC signaling.")
    func tailcatOnlyPinNeverFallsBackToWebRTCSignaling() async throws {
        let hostKey = Curve25519.Signing.PrivateKey()
        let hostPub = try RemoteIdentityPublicKey(rawRepresentation: hostKey.publicKey.rawRepresentation)
        let pinned = PinnedHost(
            id: RemoteDeviceID(value: "tailcat-only-host"),
            kind: .mac,
            publicKey: hostPub,
            displayName: "Studio Mac",
            pinnedAt: Date(),
            lastConnectedAt: nil,
            pairingURL: URL(string: "tailcat:")!
        )
        let clientKey = Curve25519.Signing.PrivateKey()
        let link = RemoteHostConnection(clientKey: clientKey, expectedHostFingerprint: pinned.fingerprint)
        await #expect(throws: RemoteHostDialer.DialError.tailcatUnavailable) {
            _ = try await RemoteHostDialer.negotiate(
                link,
                signaling: SignalingClient(),
                pinnedHost: pinned,
                routes: [],
                clientKey: clientKey,
                clientDeviceID: RemoteDeviceID(value: "client-1"),
                replacingExistingConnection: false,
                allowsWake: false,
                preferTailcat: false,
                connectedAt: { Date() }
            )
        }
    }
    #endif
}
