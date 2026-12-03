import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

struct ConversationTransferIdentityTests {
    @Test func signatureBindsRuntimeInputsOwnerCommitAndDestinationIdentity() throws {
        let signer = Curve25519.Signing.PrivateKey()
        let receiver = try RemoteIdentityPublicKey(rawRepresentation: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        let other = try RemoteIdentityPublicKey(rawRepresentation: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        let tree = UUID()
        let row = NativeConversation(provider: .codex, sessionID: UUID().uuidString, assignmentID: nil, name: "Synthetic", primary: true)
        var snapshot = ConversationSnapshot(conversation: row, sourcePath: "/old", size: 42, sha256: String(repeating: "a", count: 64),
                                            destinationID: tree, resumeIssue: nil)
        snapshot.sourceWorktreeID = UUID()
        snapshot.handoffEpoch = 3
        snapshot.destinationPublicKey = receiver
        snapshot.backupClientKey = other
        snapshot.sourceCommit = String(repeating: "b", count: 40)
        snapshot.writerActive = false
        snapshot.containerConfigurationDigest = "config"
        try snapshot.sign(using: signer)
        let commit = try #require(snapshot.sourceCommit)
        #expect(snapshot.writerGrant(to: receiver, worktree: tree, commit: commit) != nil)
        #expect(snapshot.writerGrant(to: other, worktree: tree, commit: commit) == nil)
        #expect(snapshot.writerGrant(to: receiver, worktree: UUID(), commit: commit) == nil)
        #expect(snapshot.writerGrant(to: receiver, worktree: tree, commit: "other") == nil)
        let data = try JSONEncoder().encode(snapshot)
        let original = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for (key, value) in [("writerActive", true as Any), ("sourcePath", "/elsewhere"), ("version", 2),
                             ("size", 40), ("containerConfigurationDigest", "different"), ("resumeIssue", "incompatible"),
                             ("sha256", String(repeating: "d", count: 64)), ("handoffEpoch", 4)] {
            var modified = original
            modified[key] = value
            let edited = try JSONDecoder().decode(ConversationSnapshot.self, from: JSONSerialization.data(withJSONObject: modified))
            #expect(edited.verifiedParent == nil)
        }
        snapshot.backupClientKey = receiver
        #expect(snapshot.verifiedParent == nil)
        snapshot.backupClientKey = other
        snapshot.sourceSignature = nil
        #expect(snapshot.writerGrant(to: receiver, worktree: tree, commit: commit) == nil)
    }
}
