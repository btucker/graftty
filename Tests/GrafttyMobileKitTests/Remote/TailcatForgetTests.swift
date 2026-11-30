#if canImport(UIKit)
import CryptoKit
import Foundation
import GrafttyProtocol
@testable import GrafttyMobileKit
import Testing

@Suite("RemoteConnectionCoordinator Tailcat credential cleanup")
struct TailcatForgetTests {
    @Test("@spec REMOTE-33.30: When a mobile client forgets a paired host, RemoteConnectionCoordinator.forget shall clear that host's cached Tailcat endpoint alongside its trust pin.")
    @MainActor
    func forgetClearsCachedTailcatEndpoint() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mobile-tailcat-forget-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let hostKey = Curve25519.Signing.PrivateKey()
        let hostPub = try RemoteIdentityPublicKey(rawRepresentation: hostKey.publicKey.rawRepresentation)
        let deviceID = RemoteDeviceID(value: "paired-mac-1")
        let pin = PinnedHost(
            id: deviceID,
            kind: .mac,
            publicKey: hostPub,
            displayName: "Studio Mac",
            pinnedAt: Date(),
            lastConnectedAt: nil,
            pairingURL: URL(string: "tailcat:")!
        )
        try PinnedHostStore(directory: dir).upsertAfterPairing(pin)

        let cleared = LockBox<[RemoteIdentityFingerprint]>([])
        let coordinator = RemoteConnectionCoordinator(directory: dir)
        coordinator.setClearTailcatEndpointForTesting { fp in
            cleared.withValue { $0.append(fp) }
        }
        let host = Host(label: "Studio Mac", baseURL: URL(string: "tailcat:")!, remoteDeviceID: deviceID)
        try await coordinator.forget(host)

        #expect(cleared.withValue { $0 } == [pin.fingerprint])
        #expect(try PinnedHostStore(directory: dir).get(id: deviceID) == nil)
    }
}

private final class LockBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func withValue<R>(_ body: (inout T) -> R) -> R { lock.withLock { body(&value) } }
}
#endif
