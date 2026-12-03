import Foundation
import GrafttyProtocol

/// Read the parent’s received history even when its previous writer is unreachable.
struct SavedConversationCopies: Sendable {
    var root = AppState.defaultDirectory.appendingPathComponent("delegated-conversations")

    struct Copy: Sendable {
        let receipt: DelegatedConversationBackup.Receipt
        let directory: URL
        let lastFailure: String?

        var row: NativeConversation {
            var row = receipt.source.conversation
            row.copyProgress = .init(received: receipt.received, sourceCommit: receipt.sourceCommit,
                                     writerActive: receipt.source.writerActive, latestFailure: lastFailure)
            return row
        }

        func capture() throws -> (ConversationSnapshot, Data) {
            let source = receipt.source
            let bytes = try NativeConversationStore(replicas: directory.appendingPathComponent("history"))
                .archive(source, at: receipt.worktreePath)
            // A backup acknowledges durable bytes. Only the owner can issue a new writer grant.
            let reason = "Saved parent copy. Reconnect the host that owns the writer to resume this conversation."
            var result = ConversationSnapshot(conversation: row, sourcePath: source.sourcePath, size: source.size,
                sha256: source.sha256, resumeIssue: reason, version: source.version)
            result.containerConfigurationDigest = source.containerConfigurationDigest
            result.writerActive = source.writerActive
            return (result, bytes)
        }
    }

    func copies(for tree: WorktreeEntry) throws -> [String: Copy] {
        guard let owners = tree.conversationDestinations, !owners.isEmpty, let fingerprints = tree.conversationWriterHosts else { return [:] }
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return [:] }
        func directories(_ parent: URL) throws -> [URL] {
            try fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: .skipsHiddenFiles)
                .filter {
                    let state = try $0.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    return state.isDirectory == true && state.isSymbolicLink != true
                }
        }
        var result: [String: Copy] = [:]
        for peer in try directories(root) {
            for placement in try directories(peer) {
                for (key, owner) in owners {
                    guard let expected = fingerprints[key] else { continue }
                    let file = placement.appendingPathComponent(NativeConversationStore.digest(Data(key.utf8)) + ".json")
                    guard let data = try? NativeHistoryFile.read(file, under: root, limit: 256 * 1024),
                          let receipt = try? JSONDecoder().decode(DelegatedConversationBackup.Receipt.self, from: data),
                          receipt.source.sourceWorktreeID == owner, receipt.source.conversation.id.lowercased() == key,
                          receipt.peerFingerprint == expected, result[key].map({ $0.receipt.received < receipt.received }) ?? true else { continue }
                    let failures = (try? NativeHistoryFile.read(placement.appendingPathComponent("failures.json"), under: root, limit: 1024 * 1024))
                        .flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }
                    result[key] = Copy(receipt: receipt, directory: placement, lastFailure: failures?[receipt.source.conversation.id] ?? failures?["worktree"])
                }
            }
        }
        return result
    }
}
