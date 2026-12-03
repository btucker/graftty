import Foundation
import GrafttyProtocol
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

extension ConversationSnapshot {
    /// Authenticate the entire manifest, including copy-only diagnoses and the intended runtime environment.
    private func signingBytes() throws -> Data {
        var manifest = self
        manifest.sourceSignature = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try Data("graftty conversation manifest v2\0".utf8) + encoder.encode(manifest)
    }

    mutating func sign(using key: Curve25519.Signing.PrivateKey) throws {
        sourcePublicKey = try RemoteIdentityPublicKey(rawRepresentation: key.publicKey.rawRepresentation)
        sourceSignature = try key.signature(for: signingBytes())
    }

    var verifiedParent: RemoteIdentityFingerprint? {
        guard let sourcePublicKey, let sourceSignature, let bytes = try? signingBytes(),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: sourcePublicKey.rawRepresentation),
              key.isValidSignature(sourceSignature, for: bytes) else { return nil }
        return .init(of: sourcePublicKey)
    }

    func writerGrant(to localKey: RemoteIdentityPublicKey, worktree: UUID, commit: String) -> RemoteIdentityFingerprint? {
        guard destinationPublicKey == localKey, destinationID == worktree, sourceCommit == commit,
              let sourceWorktreeID, sourceWorktreeID != worktree, let handoffEpoch, handoffEpoch > 0,
              writerActive == false, resumeIssue == nil else { return nil }
        return verifiedParent
    }
}
