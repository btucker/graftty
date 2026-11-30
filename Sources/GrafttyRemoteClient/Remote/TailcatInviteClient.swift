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

    public var errorDescription: String? {
        switch self {
        case .invalidPublicKey:
            return "The invite has an invalid public key."
        case .identityConflict:
            return "This host has a different saved Graftty identity. Remove its old pairing explicitly before adding it again."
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
    private let enroll: Enroll
    private let saveTailcatEndpoint: SaveTailcatEndpoint

    public init(
        pinnedHostStore: PinnedHostStore,
        enroll: Enroll? = nil,
        saveTailcatEndpoint: SaveTailcatEndpoint? = nil
    ) {
        self.pinnedHostStore = pinnedHostStore
        self.enroll = enroll ?? { hostPublicKey, username, clientKey, endpoint in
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
        try invite.identity.validate()
        guard let bytes = Data(base64Encoded: invite.identity.publicKey) else {
            throw TailcatInviteClientError.invalidPublicKey
        }
        let hostKey = try RemoteIdentityPublicKey(rawRepresentation: bytes)
        let hostID = RemoteDeviceID(value: invite.identity.deviceID)
        let fingerprint = RemoteIdentityFingerprint(of: hostKey)

        let existingPins = try pinnedHostStore.list()
        guard existingPins.allSatisfy({ $0.id == hostID ? $0.publicKey == hostKey : $0.publicKey != hostKey }) else {
            throw TailcatInviteClientError.identityConflict
        }

        let token = HostEnrollmentToken(
            secret: invite.secret,
            deviceID: clientDeviceID.value,
            displayName: clientDisplayName,
            deviceKind: clientDeviceKind
        )
        try await enroll(hostKey, token.username, clientKey, invite.endpoint)

        let existing = existingPins.first { $0.id == hostID }
        let pinned = PinnedHost(
            id: hostID,
            kind: invite.effectiveHostKind,
            publicKey: hostKey,
            displayName: invite.identity.displayName,
            pinnedAt: existing?.pinnedAt ?? Date(),
            lastConnectedAt: existing?.lastConnectedAt,
            pairingURL: existing?.pairingURL ?? URL(string: "tailcat:")!
        )
        try pinnedHostStore.upsertAfterPairing(pinned)
        try saveTailcatEndpoint(invite.endpoint, fingerprint)
        return pinned
    }
}
