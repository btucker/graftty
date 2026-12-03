import CryptoKit
import Foundation
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient
import GrafttyTailcat

/// Saves a runner added by invite, after the invite was redeemed. The runner
/// is reached over Tailcat only and has no OpenSSH destination, so it is never
/// offered Update Runner or project import.
@MainActor
struct RunnerInviteRedemption {
    let pinnedHostStore: PinnedHostStore
    /// Keychain by default; the endpoint is a secret and never enters the saved host list.
    var saveTailcatEndpoint: (TailcatEndpoint, RemoteIdentityFingerprint) throws -> Void = { endpoint, fingerprint in
        try TailcatCredentials.saveEndpoint(endpoint, for: fingerprint)
    }

    /// Pins the host key and saves the host. A host already saved with
    /// the same key is replaced; a device or key that conflicts is refused.
    func save(identity: LinuxHostIdentity, endpoint: TailcatEndpoint, hostKind: RemoteDeviceKind = .linux, model: RemoteMacsModel) throws -> RemoteMac {
        try identity.validate()
        guard let bytes = Data(base64Encoded: identity.publicKey) else {
            throw LinuxHostSetupError.invalidPlan("The invite has an invalid public key.")
        }
        let key = try RemoteIdentityPublicKey(rawRepresentation: bytes)
        let id = RemoteDeviceID(value: identity.deviceID)
        let fingerprint = RemoteIdentityFingerprint(of: key)
        let pins = try pinnedHostStore.list()
        let saved = model.savedRemoteMacs.filter { $0.id == id }
        guard pins.allSatisfy({ $0.id == id ? $0.publicKey == key : $0.publicKey != key }),
              saved.allSatisfy({ $0.fingerprint == fingerprint }) else {
            throw LinuxHostSetupError.invalidPlan("This host has a different saved Graftty identity. Remove its old pairing explicitly before adding it again.")
        }
        let existing = pins.first { $0.id == id }
        let host = PinnedHost(id: id, kind: hostKind, publicKey: key, displayName: identity.displayName,
                              pinnedAt: existing?.pinnedAt ?? Date(), lastConnectedAt: existing?.lastConnectedAt,
                              pairingURL: existing?.pairingURL ?? URL(string: "tailcat:")!,
                              routes: existing?.routes ?? [], lastSuccessfulRoute: existing?.lastSuccessfulRoute,
                              wakeOnLAN: existing?.wakeOnLAN)
        try pinnedHostStore.upsertAfterPairing(host)
        try saveTailcatEndpoint(endpoint, fingerprint)
        // A runner first installed over SSH keeps what Update Runner needs.
        try model.recordPairingResult(.paired(host), transport: .tailcat, directEndpoint: saved.first?.directEndpoint,
                                      maintenanceDestination: saved.first?.maintenanceDestination)
        guard let remote = model.savedRemoteMacs.first(where: { $0.id == id && $0.fingerprint == fingerprint }) else {
            throw LinuxHostSetupError.invalidPlan("Could not save the host. Add it again.")
        }
        return remote
    }

    /// Redeems an invite pasted into Add Remote Mac: enrolls this Mac's key
    /// with the host over Tailcat, then saves the host with its invite kind.
    func redeem(inviteText: String, client: TailcatInviteClient, clientKey: Curve25519.Signing.PrivateKey,
                clientDeviceID: RemoteDeviceID, clientDisplayName: String, model: RemoteMacsModel,
                onAwaitingApproval: (@Sendable (_ hostName: String, _ code: String) -> Void)? = nil) async throws -> RemoteMac {
        let invite = try HostInvite(parsing: inviteText)
        let hostName = invite.identity.displayName
        try await client.redeem(invite: invite, clientKey: clientKey, clientDeviceID: clientDeviceID,
                                clientDisplayName: clientDisplayName, clientDeviceKind: .mac,
                                onAwaitingApproval: onAwaitingApproval.map { notify in { @Sendable code in notify(hostName, code) } })
        return try save(identity: invite.identity, endpoint: invite.endpoint, hostKind: invite.effectiveHostKind, model: model)
    }
}
