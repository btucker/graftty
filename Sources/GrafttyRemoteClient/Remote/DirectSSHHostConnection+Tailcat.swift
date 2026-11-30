#if canImport(GrafttyTailcat)
import Foundation
import GrafttyProtocol
import GrafttyTailcat

extension DirectSSHHostConnection {
    /// Dials a host's Tailcat endpoint and runs the pinned SSH client over
    /// the stream. The Tailcat peer and stream close with this connection.
    public func connect(tailcat endpoint: TailcatEndpoint) async throws {
        let peer = try TailcatPeer.client(address: endpoint.address)
        let pipe: TailcatPipe
        do { pipe = try await peer.dial(port: endpoint.port) } catch { await peer.close(); throw error }
        do {
            try await connect(input: pipe.file, output: pipe.file)
            try pipe.file.close()
        } catch {
            await pipe.close()
            await peer.close()
            throw error
        }
        onClose {
            await pipe.close()
            await peer.close()
        }
    }
}

#if canImport(Security)
/// Client-facing Keychain helpers for per-host Tailcat endpoints so modules
/// depending on `GrafttyRemoteClient` (like `GrafttyMobileKit`) don't need to
/// import `GrafttyTailcat` directly.
public enum RemoteTailcatEndpointStore {
    public static func endpoint(for fingerprint: RemoteIdentityFingerprint) throws -> TailcatEndpoint? {
        try TailcatCredentials.endpoint(for: fingerprint)
    }

    public static func save(_ endpoint: TailcatEndpoint?, for fingerprint: RemoteIdentityFingerprint) throws {
        try TailcatCredentials.saveEndpoint(endpoint, for: fingerprint)
    }
}
#endif
#endif
