import CryptoKit
import Foundation
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient

/// Adds a paired host to the Mac sidebar after the shared invite client pins its identity.
@MainActor
struct RunnerInviteRedemption {
    let client: TailcatInviteClient

    /// Saves an invite already redeemed by the CLI.
    func save(identity: LinuxHostIdentity, endpoint: TailcatEndpoint, hostKind: RemoteDeviceKind = .linux, model: RemoteMacsModel) throws -> RemoteMac {
        try checkSavedIdentity(identity, in: model)
        let host = try client.save(identity: identity, hostKind: hostKind, endpoint: endpoint)
        return try record(host, in: model)
    }

    /// Redeems an invite pasted into Add Remote Mac. A Mac host asks a person
    /// to accept, and `onAwaitingApproval` is told the code to compare meanwhile.
    func redeem(inviteText: String, clientKey: Curve25519.Signing.PrivateKey,
                clientDeviceID: RemoteDeviceID, clientDisplayName: String, model: RemoteMacsModel,
                onAwaitingApproval: (@Sendable (_ hostName: String, _ code: String) -> Void)? = nil) async throws -> RemoteMac {
        let invite = try HostInvite(parsing: inviteText)
        try checkSavedIdentity(invite.identity, in: model)
        let hostName = invite.identity.displayName
        let host = try await client.redeem(invite: invite, clientKey: clientKey, clientDeviceID: clientDeviceID,
                                           clientDisplayName: clientDisplayName, clientDeviceKind: .mac,
                                           onAwaitingApproval: onAwaitingApproval.map { notify in { @Sendable code in notify(hostName, code) } })
        return try record(host, in: model)
    }

    private func checkSavedIdentity(_ identity: LinuxHostIdentity, in model: RemoteMacsModel) throws {
        guard let saved = model.savedRemoteMacs.first(where: { $0.id.value == identity.deviceID }) else { return }
        guard let bytes = Data(base64Encoded: identity.publicKey),
              saved.fingerprint == RemoteIdentityFingerprint(of: (try RemoteIdentityPublicKey(rawRepresentation: bytes))) else {
            throw TailcatInviteClientError.identityConflict
        }
    }

    private func record(_ host: PinnedHost, in model: RemoteMacsModel) throws -> RemoteMac {
        let existing = model.savedRemoteMacs.first { $0.id == host.id }
        guard existing == nil || existing?.fingerprint == host.fingerprint else { throw TailcatInviteClientError.identityConflict }
        // Keep the SSH maintenance route of a runner originally installed over SSH.
        try model.recordPairingResult(.paired(host), transport: .tailcat, directEndpoint: existing?.directEndpoint,
                                      maintenanceDestination: existing?.maintenanceDestination)
        guard let remote = model.savedRemoteMacs.first(where: { $0.id == host.id && $0.fingerprint == host.fingerprint }) else {
            throw LinuxHostSetupError.invalidPlan("Could not save the host. Add it again.")
        }
        return remote
    }
}
