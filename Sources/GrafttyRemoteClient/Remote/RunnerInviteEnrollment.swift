#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto
#endif
import Foundation
import GrafttyProtocol

/// Redeems a runner invite: connects pinned to the invite's host key while
/// signing with this Mac's key and sending the enrollment token as the SSH
/// username. The runner trusts the key on success; the connection then closes.
public enum RunnerInviteEnrollment {
    public static func enroll(
        hostPublicKey: RemoteIdentityPublicKey,
        enrollmentUsername: String,
        clientKey: Curve25519.Signing.PrivateKey,
        authenticationTimeout: Duration = DirectSSHHostConnection.defaultAuthenticationTimeout,
        connect: @Sendable (DirectSSHHostConnection) async throws -> Void
    ) async throws {
        let connection = DirectSSHHostConnection(clientKey: clientKey,
            expectedHostFingerprint: RemoteIdentityFingerprint(of: hostPublicKey), username: enrollmentUsername,
            authenticationTimeout: authenticationTimeout)
        // Cancelling ends the wait for a host's approval instead of leaving it to time out.
        try await withTaskCancellationHandler {
            do { try await connect(connection) } catch { await connection.close(); throw error }
            await connection.close()
            try Task.checkCancellation()
        } onCancel: {
            Task { await connection.close() }
        }
    }

    #if canImport(GrafttyTailcat)
    /// Redeems over the runner's Tailcat endpoint.
    public static func enroll(
        hostPublicKey: RemoteIdentityPublicKey,
        enrollmentUsername: String,
        clientKey: Curve25519.Signing.PrivateKey,
        endpoint: TailcatEndpoint,
        authenticationTimeout: Duration = DirectSSHHostConnection.defaultAuthenticationTimeout
    ) async throws {
        try await enroll(hostPublicKey: hostPublicKey, enrollmentUsername: enrollmentUsername, clientKey: clientKey,
                         authenticationTimeout: authenticationTimeout) {
            try await $0.connect(tailcat: endpoint, reuseWarmPeer: false)
        }
    }
    #endif
}
