#if canImport(GrafttyTailcat)
import Foundation
import GrafttyProtocol
import GrafttyTailcat

extension DirectSSHHostConnection {
    /// Dials a host's Tailcat endpoint and runs the pinned SSH client over
    /// the stream. When `reuseWarmPeer` is true (default), dials through
    /// `SharedTailcatPeerPool.shared` so brief foreground/background
    /// transitions reuse the warm WireGuard/DERP `TailcatPeer` while still
    /// closing the individual TCP stream on disconnect.
    public func connect(tailcat endpoint: TailcatEndpoint, reuseWarmPeer: Bool = true) async throws {
        if reuseWarmPeer {
            let lease = try await SharedTailcatPeerPool.shared.dial(endpoint: endpoint)
            do {
                try await connect(input: lease.pipe.file, output: lease.pipe.file)
                try lease.pipe.file.close()
            } catch {
                await lease.release()
                throw error
            }
            onClose {
                await lease.release()
            }
            return
        }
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
