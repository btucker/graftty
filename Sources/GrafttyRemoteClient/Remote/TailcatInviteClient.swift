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
    /// A Mac host did not accept this device: declined, unanswered, or its Devices pane was closed.
    case notAccepted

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
        case .notAccepted:
            return "The host did not accept this device. Open Settings → Devices on it and try again. If it was declined or the invite was already used, copy a new invite."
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
        _ endpoint: TailcatEndpoint,
        _ awaitsApproval: Bool
    ) async throws -> Void

    /// Told the verification code to show while a Mac host is asked to accept.
    public typealias AwaitingApproval = @Sendable (_ code: String) -> Void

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
        self.enrollKey = enroll ?? { hostPublicKey, username, clientKey, endpoint, awaitsApproval in
            #if canImport(GrafttyTailcat)
            try await RunnerInviteEnrollment.enroll(
                hostPublicKey: hostPublicKey,
                enrollmentUsername: username,
                clientKey: clientKey,
                endpoint: endpoint,
                authenticationTimeout: awaitsApproval
                    ? DirectSSHHostConnection.approvalAuthenticationTimeout
                    : DirectSSHHostConnection.defaultAuthenticationTimeout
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
        clientDeviceKind: RemoteDeviceKind,
        onAwaitingApproval: AwaitingApproval? = nil
    ) async throws -> PinnedHost {
        let invite = try HostInvite(parsing: inviteText)
        return try await redeem(
            invite: invite,
            clientKey: clientKey,
            clientDeviceID: clientDeviceID,
            clientDisplayName: clientDisplayName,
            clientDeviceKind: clientDeviceKind,
            onAwaitingApproval: onAwaitingApproval
        )
    }

    /// `checksExpiry` is false only for an invite the host sent a moment ago:
    /// the host enforces that lifetime itself, and this device's clock may
    /// disagree with the host's by more than the invite lasts.
    @discardableResult
    public func redeem(
        invite: HostInvite,
        clientKey: Curve25519.Signing.PrivateKey,
        clientDeviceID: RemoteDeviceID,
        clientDisplayName: String,
        clientDeviceKind: RemoteDeviceKind,
        onAwaitingApproval: AwaitingApproval? = nil,
        checksExpiry: Bool = true
    ) async throws -> PinnedHost {
        try await enroll(invite: invite, clientKey: clientKey, clientDeviceID: clientDeviceID,
                         clientDisplayName: clientDisplayName, clientDeviceKind: clientDeviceKind,
                         onAwaitingApproval: onAwaitingApproval, checksExpiry: checksExpiry)
        return try save(identity: invite.identity, hostKind: invite.effectiveHostKind, endpoint: invite.endpoint)
    }

    /// CLI callers enroll in their own process so only the public identity and endpoint cross the app socket.
    public func enroll(invite: HostInvite, clientKey: Curve25519.Signing.PrivateKey,
                       clientDeviceID: RemoteDeviceID, clientDisplayName: String, clientDeviceKind: RemoteDeviceKind,
                       onAwaitingApproval: AwaitingApproval? = nil, checksExpiry: Bool = true) async throws {
        guard !checksExpiry || invite.expiresAt > Date() else { throw TailcatInviteClientError.expired }
        let host = try checkedHost(identity: invite.identity, kind: invite.effectiveHostKind)
        // A Mac asks a person to accept; a runner has no screen and enrolls on the secret.
        let awaitsApproval = invite.effectiveHostKind == .mac
        let nonce = awaitsApproval ? HostEnrollmentToken.makeNonce() : nil
        let token = HostEnrollmentToken(
            secret: invite.secret,
            deviceID: clientDeviceID.value,
            displayName: clientDisplayName,
            deviceKind: clientDeviceKind,
            nonce: nonce
        )
        if let nonce {
            let deviceKey = try RemoteIdentityPublicKey(rawRepresentation: clientKey.publicKey.rawRepresentation)
            onAwaitingApproval?(PairingVerificationCode.invite(
                hostKey: host.publicKey, deviceKey: deviceKey, secret: invite.secret, nonce: nonce))
        }
        // Callers show this error to the user, so map transport failures to readable ones.
        do {
            try await enrollKey(host.publicKey, token.username, clientKey, invite.endpoint, awaitsApproval)
        } catch is CancellationError {
            throw CancellationError()
        } catch PinnedHostKeyError.hostKeyMismatch {
            throw TailcatInviteClientError.hostKeyMismatch
        } catch DirectSSHHostConnection.ConnectionError.authenticationRejected {
            throw awaitsApproval ? TailcatInviteClientError.notAccepted : TailcatInviteClientError.refused
        } catch DirectSSHHostConnection.ConnectionError.timedOut where awaitsApproval {
            throw TailcatInviteClientError.notAccepted
        } catch {
            // A cancelled attempt closes its own connection; that is not a network failure.
            if Task.isCancelled { throw CancellationError() }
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
