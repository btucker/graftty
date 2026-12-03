import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

struct SavedConversationCopiesTests {
    @Test func restoredParentCopyCannotGrantAWriterAndIsBoundToBothHostsAndTheSelectedRow() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("paired-runner").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let session = UUID().uuidString.lowercased()
        let row = NativeConversation(provider: .codex, sessionID: session, assignmentID: nil, name: "Fixture")
        let bytes = Data(("{\"type\":\"session_meta\",\"payload\":{\"id\":\"" + session + "\",\"cwd\":\"/runner\"}}\n").utf8)
        let owner = UUID()
        var snapshot = ConversationSnapshot(conversation: row, sourcePath: "/runner", size: bytes.count,
            sha256: NativeConversationStore.digest(bytes), resumeIssue: nil)
        snapshot.sourceWorktreeID = owner
        snapshot.writerActive = true
        let fingerprint = RemoteIdentityFingerprint(of: try RemoteIdentityPublicKey(rawRepresentation: Data(repeating: 7, count: 32)))
        let receipt = DelegatedConversationBackup.Receipt(worktreePath: "/runner", source: snapshot, sourceCommit: String(repeating: "c", count: 40),
                                                          received: Date(), peerFingerprint: fingerprint)
        try JSONEncoder().encode(receipt).write(to: directory.appendingPathComponent(NativeConversationStore.digest(Data(row.id.utf8)) + ".json"))
        let store = NativeConversationStore(replicas: directory.appendingPathComponent("history"))
        try store.receive(bytes, snapshot: snapshot, at: "/runner")
        var worktree = WorktreeEntry(path: "/parent", branch: "main")
        worktree.conversationDestinations = [row.id: owner]
        #expect(try SavedConversationCopies(root: root).copies(for: worktree).isEmpty)
        worktree.conversationWriterHosts = [row.id: fingerprint]
        let copy = try #require(SavedConversationCopies(root: root).copies(for: worktree)[row.id])
        let (saved, data) = try copy.capture()
        #expect(data == bytes)
        #expect(saved.resumeIssue?.contains("writer") == true)
        #expect(saved.destinationID == nil)
        #expect(saved.sourceSignature == nil)
        #expect(saved.conversation.copyProgress?.writerActive == true)
        worktree.conversationDestinations = [row.id: UUID()]
        #expect(try SavedConversationCopies(root: root).copies(for: worktree).isEmpty)
    }
}
