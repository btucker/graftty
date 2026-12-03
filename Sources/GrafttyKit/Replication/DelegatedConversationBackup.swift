import Foundation
import GrafttyProtocol

/// The parent pulls only placements the runner attributed to the authenticated connection.
/// The latest receipt and its bytes outlive the SSH channel.
@MainActor
public struct DelegatedConversationBackup {
    struct Receipt: Codable, Sendable {
        let worktreePath: String
        let source: ConversationSnapshot
        let sourceCommit: String
        let received: Date
        var peerFingerprint: RemoteIdentityFingerprint? = nil
    }

    private static var refreshing: Set<URL> = []
    private let root: URL
    public init(root: URL = AppState.defaultDirectory.appendingPathComponent("delegated-conversations")) { self.root = root }

    public func refresh(peer: RemoteMacConnectionSummary.ID, send: @escaping ProjectSetupSend) async throws {
        let directory = root.appendingPathComponent(NativeConversationStore.digest(peer.fingerprint.rawBytes + Data(peer.deviceID.value.utf8)))
        let reply = try await WorktreeConversationMigration.check(send(.projectSetup(.conversations(.delegations))))
        guard case .projectSetup(.conversations(.delegations(let trees))) = reply else { return }
        for tree in trees {
            try Task.checkCancellation()
            let target = directory.appendingPathComponent(tree.generation.uuidString)
            while !Self.refreshing.insert(target).inserted { try await Task.sleep(for: .milliseconds(50)) }
            defer { Self.refreshing.remove(target) }
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var failures: [String: String] = [:]
            do {
                let inventory = try await WorktreeConversationMigration.check(send(.projectSetup(.conversations(.inventory(path: tree.path, generation: tree.generation)))))
                guard case let .projectSetup(.conversations(.inventory(commit, rows))) = inventory else { throw CocoaError(.fileReadCorruptFile) }
                for row in rows {
                    try Task.checkCancellation()
                    if let issue = row.issue { failures[row.id] = issue; continue }
                    do { try await copy(row, tree: tree, commit: commit, to: target, fingerprint: peer.fingerprint, send: send) }
                    catch is CancellationError { throw CancellationError() }
                    catch { failures[row.id] = error.localizedDescription }
                }
            } catch is CancellationError { throw CancellationError() }
            catch { failures["worktree"] = error.localizedDescription }
            try JSONEncoder().encode(failures).write(to: target.appendingPathComponent("failures.json"), options: .atomic)
        }
    }

    private func copy(_ row: NativeConversation, tree: DelegatedConversationWorktree, commit: String, to directory: URL,
                      fingerprint: RemoteIdentityFingerprint, send: @escaping ProjectSetupSend) async throws {
        let reply = try await WorktreeConversationMigration.check(send(.projectSetup(.conversations(.export(path: tree.path, conversation: row.id, destinationID: nil)))))
        guard case let .projectSetup(.conversations(.exported(id, snapshot))) = reply else { throw CocoaError(.fileReadCorruptFile) }
        do {
            guard snapshot.conversation.id == row.id, snapshot.size > 0, snapshot.size <= NativeConversationStore.limit else { throw CocoaError(.fileReadCorruptFile) }
            let receipt = directory.appendingPathComponent(NativeConversationStore.digest(Data(row.id.lowercased().utf8)) + ".json")
            let store = NativeConversationStore(replicas: directory.appendingPathComponent("history"))
            let previous = (try? Data(contentsOf: receipt)).flatMap { try? JSONDecoder().decode(Receipt.self, from: $0) }
            let valid = await OffMainIO.run { store.hasCopy(snapshot, at: tree.path) }
            if !valid {
                var data = Data()
                while data.count < snapshot.size {
                    try Task.checkCancellation()
                    let reply = try await WorktreeConversationMigration.check(send(.projectSetup(.read(id, offset: data.count))))
                    guard case .projectSetup(.bytes(let bytes)) = reply, !bytes.isEmpty,
                          bytes.count <= min(ProjectSetupAction.chunkSize, snapshot.size - data.count) else { throw CocoaError(.fileReadCorruptFile) }
                    data.append(bytes)
                }
                let received = data
                try await OffMainIO.run { try store.receive(received, snapshot: snapshot, at: tree.path) }
            }
            try await OffMainIO.run {
                if let previous, (previous.source.sha256 == snapshot.sha256 || store.hasCopy(previous.source, at: tree.path)),
                   !store.supersedes(previous.source, with: snapshot, at: tree.path) {
                    // An append-only native history can be truncated cleanly on a record boundary.
                    // Keep the last known complete copy and let the next refresh retry the source.
                    if previous.source.sha256 != snapshot.sha256 { try store.discardCopy(snapshot, at: tree.path) }
                    throw LinuxHostSetupError.invalidPlan("The source history shortened, diverged, or became incompatible. The previous backup is still available.")
                }
                let updated = Receipt(worktreePath: tree.path, source: snapshot, sourceCommit: commit, received: Date(), peerFingerprint: fingerprint)
                try JSONEncoder().encode(updated).write(to: receipt, options: .atomic)
                if let previous, previous.source.sha256 != snapshot.sha256 { try? store.discardCopy(previous.source, at: tree.path) }
            }
        } catch {
            _ = try? await send(.projectSetup(.close(id)))
            throw error
        }
        _ = try? await send(.projectSetup(.close(id)))
    }
}
