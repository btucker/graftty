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
            enroll: { _, username, _, ep, _ in recorder.recordEnroll(username: username, endpoint: ep) },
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

    private static func invite(
        hostKey: Curve25519.Signing.PrivateKey,
        deviceID: String = "studio-mac",
        expiresAt: Date = Date().addingTimeInterval(3600),
        hostKind: RemoteDeviceKind = .mac
    ) -> HostInvite {
        HostInvite(
            identity: LinuxHostIdentity(
                deviceID: deviceID,
                displayName: "Studio Mac",
                publicKey: hostKey.publicKey.rawRepresentation.base64EncodedString(),
                port: 8801,
                supportsTailcat: true
            ),
            endpoint: TailcatEndpoint(address: "tailcat-secret", port: 8801),
            secret: Data(repeating: 3, count: 32),
            expiresAt: expiresAt,
            hostKind: hostKind
        )
    }

    /// Adding a host by invite after pairing it on the LAN keeps the routes the
    /// LAN pairing learned, so the WebRTC fallback still knows where the host is.
    @Test("@spec REMOTE-33.36: When a client redeems an invite for a host it already paired, the application shall keep the saved routes and wake-on-LAN details.")
    func redeemingAnInviteForAPairedHostKeepsItsRoutes() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tailcat-invite-routes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PinnedHostStore(directory: dir)
        let hostKey = Curve25519.Signing.PrivateKey()
        let hostPub = try RemoteIdentityPublicKey(rawRepresentation: hostKey.publicKey.rawRepresentation)
        let lan = RemoteConnectionRoute(kind: .lan, baseURL: URL(string: "http://studio.local:8799")!)
        let tailnet = RemoteConnectionRoute(kind: .tailscaleDNS, baseURL: URL(string: "http://studio.tail-net.ts.net:8799")!)
        try store.upsertAfterPairing(PinnedHost(
            id: RemoteDeviceID(value: "studio-mac"), kind: .mac, publicKey: hostPub, displayName: "Studio Mac",
            pinnedAt: Date(timeIntervalSince1970: 1_000), lastConnectedAt: nil,
            pairingURL: URL(string: "http://studio.local:8799/pair")!,
            routes: [lan, tailnet], lastSuccessfulRoute: tailnet
        ))
        let client = TailcatInviteClient(
            pinnedHostStore: store,
            enroll: { _, _, _, _, _ in },
            saveTailcatEndpoint: { _, _ in }
        )

        let pinned = try await client.redeem(
            invite: Self.invite(hostKey: hostKey),
            clientKey: Curve25519.Signing.PrivateKey(),
            clientDeviceID: RemoteDeviceID(value: "iphone-device"),
            clientDisplayName: "My iPhone",
            clientDeviceKind: .iphone
        )

        #expect(pinned.routes == [lan, tailnet])
        #expect(pinned.lastSuccessfulRoute == tailnet)
        let stored = try #require(try store.get(id: RemoteDeviceID(value: "studio-mac")))
        #expect(stored.routes == [lan, tailnet])
        #expect(stored.lastSuccessfulRoute == tailnet)
    }

    /// An expired invite fails with a clear message before anything is dialed.
    @Test("@spec REMOTE-33.37: If a client redeems an invite that a person entered and that has expired, then the application shall report that the invite expired without dialing the host.")
    func expiredInviteFailsBeforeDialing() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tailcat-invite-expired-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let recorder = Recorder()
        let client = TailcatInviteClient(
            pinnedHostStore: PinnedHostStore(directory: dir),
            enroll: { _, username, _, endpoint, _ in recorder.recordEnroll(username: username, endpoint: endpoint) },
            saveTailcatEndpoint: { _, _ in }
        )
        await #expect(throws: TailcatInviteClientError.expired) {
            try await client.redeem(
                invite: Self.invite(hostKey: Curve25519.Signing.PrivateKey(), expiresAt: Date().addingTimeInterval(-60)),
                clientKey: Curve25519.Signing.PrivateKey(),
                clientDeviceID: RemoteDeviceID(value: "iphone-device"),
                clientDisplayName: "My iPhone",
                clientDeviceKind: .iphone
            )
        }
        #expect(recorder.enrolled.isEmpty)
    }

    /// A host that rejects the enrollment (invite already used, expired there,
    /// or the host restarted) produces a readable error and pins nothing.
    @Test("@spec REMOTE-33.38: If a host refuses an invite, then the application shall report a readable error and pin nothing.")
    func refusedInviteReportsAReadableErrorAndPinsNothing() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tailcat-invite-refused-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PinnedHostStore(directory: dir)
        let client = TailcatInviteClient(
            pinnedHostStore: store,
            enroll: { _, _, _, _, _ in throw DirectSSHHostConnection.ConnectionError.authenticationRejected },
            saveTailcatEndpoint: { _, _ in }
        )
        await #expect(throws: TailcatInviteClientError.refused) {
            try await client.redeem(
                invite: Self.invite(hostKey: Curve25519.Signing.PrivateKey(), hostKind: .linux),
                clientKey: Curve25519.Signing.PrivateKey(),
                clientDeviceID: RemoteDeviceID(value: "iphone-device"),
                clientDisplayName: "My iPhone",
                clientDeviceKind: .iphone
            )
        }
        #expect(TailcatInviteClientError.refused.errorDescription?.isEmpty == false)
        #expect(try store.list().isEmpty)
    }

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var _codes: [String] = [], _usernames: [String] = [], _waits: [Bool] = []
        var codes: [String] { lock.withLock { _codes } }
        var usernames: [String] { lock.withLock { _usernames } }
        var waits: [Bool] { lock.withLock { _waits } }
        func code(_ code: String) { lock.withLock { _codes.append(code) } }
        func enroll(_ username: String, _ waits: Bool) { lock.withLock { _usernames.append(username); _waits.append(waits) } }
    }

    @Test("@spec REMOTE-34.10: When redeeming a Mac host's invite, the application shall show the verification code and wait for the host to accept, and when redeeming a runner's invite it shall do neither.",
          arguments: [RemoteDeviceKind.mac, .linux])
    func macInvitesShowACodeAndWait(hostKind: RemoteDeviceKind) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tailcat-invite-code-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let seen = Seen()
        let client = TailcatInviteClient(
            pinnedHostStore: PinnedHostStore(directory: dir),
            enroll: { _, username, _, _, waits in seen.enroll(username, waits) },
            saveTailcatEndpoint: { _, _ in }
        )
        let hostKey = Curve25519.Signing.PrivateKey(), clientKey = Curve25519.Signing.PrivateKey()
        let invite = Self.invite(hostKey: hostKey, hostKind: hostKind)
        try await client.redeem(invite: invite, clientKey: clientKey, clientDeviceID: RemoteDeviceID(value: "iphone-device"),
                                clientDisplayName: "My iPhone", clientDeviceKind: .iphone,
                                onAwaitingApproval: { seen.code($0) })
        let username = try #require(seen.usernames.first)
        let token = try #require(HostEnrollmentToken(username: username))
        #expect(seen.waits == [hostKind == .mac])
        if hostKind == .mac {
            let nonce = try #require(token.nonce)
            #expect(nonce.count == 16)
            #expect(seen.codes == [PairingVerificationCode.invite(
                hostKey: try RemoteIdentityPublicKey(rawRepresentation: hostKey.publicKey.rawRepresentation),
                deviceKey: try RemoteIdentityPublicKey(rawRepresentation: clientKey.publicKey.rawRepresentation),
                secret: invite.secret, nonce: nonce)])
        } else {
            #expect(token.nonce == nil)
            #expect(seen.codes.isEmpty)
        }
    }

    @Test("@spec REMOTE-34.11: If a Mac host does not accept an invite, then the application shall say the host did not accept and how to retry.",
          arguments: [DirectSSHHostConnection.ConnectionError.authenticationRejected, .timedOut])
    func macHostNotAccepting(_ failure: DirectSSHHostConnection.ConnectionError) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tailcat-invite-declined-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PinnedHostStore(directory: dir)
        let client = TailcatInviteClient(pinnedHostStore: store, enroll: { _, _, _, _, _ in throw failure },
                                         saveTailcatEndpoint: { _, _ in })
        await #expect(throws: TailcatInviteClientError.notAccepted) {
            try await client.redeem(invite: Self.invite(hostKey: Curve25519.Signing.PrivateKey()),
                                    clientKey: Curve25519.Signing.PrivateKey(),
                                    clientDeviceID: RemoteDeviceID(value: "iphone-device"),
                                    clientDisplayName: "My iPhone", clientDeviceKind: .iphone)
        }
        let message = try #require(TailcatInviteClientError.notAccepted.errorDescription)
        #expect(message.contains("Settings → Devices"))
        #expect(message.contains("copy a new invite"))
        #expect(try store.list().isEmpty)
    }
}
