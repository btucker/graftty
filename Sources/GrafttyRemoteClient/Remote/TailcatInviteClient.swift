#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto
#endif
import Foundation
import GrafttyProtocol

public enum TailcatInviteClientError: Error, LocalizedError, Sendable, Equatable {
    case invalidPublicKey
    case identityConflict
    case expired
    case refused
    case hostKeyMismatch
    case unreachable

    public var errorDescription: String? {
        switch self {
        case .invalidPublicKey:
            return "The invite has an invalid public key."
        case .identityConflict:
            return "This host has a different saved Graftty identity. Remove its old pairing explicitly before adding it again."
        case .expired:
            return "This invite has expired. Copy a new invite from the host and paste the whole line."
        case .refused:
            return "The host refused this invite. It may have been used already, expired, or the host restarted. Copy a new invite from the host."
        case .hostKeyMismatch:
            return "The host's identity does not match this invite. Nothing was saved."
        case .unreachable:
            return "Could not reach the host over Tailcat. Check that it is running and has outbound internet access, then retry."
        }
    }
}

/// Shared Tailcat invite redemption for macOS and iOS clients: validates and
/// pins a Mac or Linux host from a one-time `graftty-invite-1:` token without
/// requiring LAN HTTP pairing or Bonjour.
public struct TailcatInviteClient: Sendable {
    public typealias Enroll = @Sendable (
        _ hostPublicKey: RemoteIdentityPublicKey,
        _ enrollmentUsername: String,
        _ clientKey: Curve25519.Signing.PrivateKey,
        _ endpoint: TailcatEndpoint
    ) async throws -> Void

    public typealias SaveTailcatEndpoint = @Sendable (
        _ endpoint: TailcatEndpoint,
        _ fingerprint: RemoteIdentityFingerprint
    ) throws -> Void

    private let pinnedHostStore: PinnedHostStore
    private let enrollKey: Enroll
    private let saveTailcatEndpoint: SaveTailcatEndpoint

    public init(
        pinnedHostStore: PinnedHostStore,
        enroll: Enroll? = nil,
        saveTailcatEndpoint: SaveTailcatEndpoint? = nil
    ) {
        self.pinnedHostStore = pinnedHostStore
        self.enrollKey = enroll ?? { hostPublicKey, username, clientKey, endpoint in
            #if canImport(GrafttyTailcat)
            try await RunnerInviteEnrollment.enroll(
                hostPublicKey: hostPublicKey,
                enrollmentUsername: username,
                clientKey: clientKey,
                endpoint: endpoint
            )
            #else
            throw RunnerInviteError.malformed
            #endif
        }
        self.saveTailcatEndpoint = saveTailcatEndpoint ?? { endpoint, fingerprint in
            #if canImport(GrafttyTailcat) && canImport(Security)
            try RemoteTailcatEndpointStore.save(endpoint, for: fingerprint)
            #endif
        }
    }

    /// Redeems a one-time `HostInvite` (from either a Mac host or a Linux runner),
    /// checks for conflicting pins before connecting, enrolls this device's key
    /// over Tailcat SSH, pins the host, and persists the Tailcat endpoint.
    @discardableResult
    public func redeem(
        inviteText: String,
        clientKey: Curve25519.Signing.PrivateKey,
        clientDeviceID: RemoteDeviceID,
        clientDisplayName: String,
        clientDeviceKind: RemoteDeviceKind
    ) async throws -> PinnedHost {
        let invite = try HostInvite(parsing: inviteText)
        return try await redeem(
            invite: invite,
            clientKey: clientKey,
            clientDeviceID: clientDeviceID,
            clientDisplayName: clientDisplayName,
            clientDeviceKind: clientDeviceKind
        )
    }

    @discardableResult
    public func redeem(
        invite: HostInvite,
        clientKey: Curve25519.Signing.PrivateKey,
        clientDeviceID: RemoteDeviceID,
        clientDisplayName: String,
        clientDeviceKind: RemoteDeviceKind
    ) async throws -> PinnedHost {
        try await enroll(invite: invite, clientKey: clientKey, clientDeviceID: clientDeviceID,
                         clientDisplayName: clientDisplayName, clientDeviceKind: clientDeviceKind)
        return try save(identity: invite.identity, hostKind: invite.effectiveHostKind, endpoint: invite.endpoint)
    }

    /// CLI callers enroll in their own process so only the public identity and endpoint cross the app socket.
    public func enroll(invite: HostInvite, clientKey: Curve25519.Signing.PrivateKey,
                       clientDeviceID: RemoteDeviceID, clientDisplayName: String, clientDeviceKind: RemoteDeviceKind) async throws {
        guard invite.expiresAt > Date() else { throw TailcatInviteClientError.expired }
        let host = try checkedHost(identity: invite.identity, kind: invite.effectiveHostKind)
        let token = HostEnrollmentToken(
            secret: invite.secret,
            deviceID: clientDeviceID.value,
            displayName: clientDisplayName,
            deviceKind: clientDeviceKind
        )
        // Callers show this error to the user, so map transport failures to readable ones.
        do {
            try await enrollKey(host.publicKey, token.username, clientKey, invite.endpoint)
        } catch is CancellationError {
            throw CancellationError()
        } catch PinnedHostKeyError.hostKeyMismatch {
            throw TailcatInviteClientError.hostKeyMismatch
        } catch DirectSSHHostConnection.ConnectionError.authenticationRejected {
            throw TailcatInviteClientError.refused
        } catch {
            throw TailcatInviteClientError.unreachable
        }
    }

    /// Recheck current pins after enrollment, which may have suspended while another invite was redeemed.
    public func save(identity: LinuxHostIdentity, hostKind: RemoteDeviceKind, endpoint: TailcatEndpoint) throws -> PinnedHost {
        let pinned = try checkedHost(identity: identity, kind: hostKind)
        try pinnedHostStore.upsertAfterPairing(pinned)
        try saveTailcatEndpoint(endpoint, pinned.fingerprint)
        return pinned
    }

    private func checkedHost(identity: LinuxHostIdentity, kind: RemoteDeviceKind) throws -> PinnedHost {
        try identity.validate()
        guard let bytes = Data(base64Encoded: identity.publicKey) else {
            throw TailcatInviteClientError.invalidPublicKey
        }
        let hostKey = try RemoteIdentityPublicKey(rawRepresentation: bytes)
        let hostID = RemoteDeviceID(value: identity.deviceID)

        let existingPins = try pinnedHostStore.list()
        guard existingPins.allSatisfy({ $0.id == hostID ? $0.publicKey == hostKey : $0.publicKey != hostKey }) else {
            throw TailcatInviteClientError.identityConflict
        }

        // A host already paired another way keeps the routes and wake details it learned.
        let existing = existingPins.first { $0.id == hostID }
        return PinnedHost(
            id: hostID,
            kind: kind,
            publicKey: hostKey,
            displayName: identity.displayName,
            pinnedAt: existing?.pinnedAt ?? Date(),
            lastConnectedAt: existing?.lastConnectedAt,
            pairingURL: existing?.pairingURL ?? URL(string: "tailcat:")!,
            routes: existing?.routes ?? [],
            lastSuccessfulRoute: existing?.lastSuccessfulRoute,
            wakeOnLAN: existing?.wakeOnLAN
        )
    }
}
