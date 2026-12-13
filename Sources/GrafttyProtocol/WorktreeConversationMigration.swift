import Foundation

@MainActor
public enum WorktreeConversationMigration {
    public struct Failure: LocalizedError {
        public let errorDescription: String?
        public init(_ message: String) { errorDescription = message }
    }

    public enum State: Equatable {
        case waiting, copying, copied, resumed, failed(String), copiedOnly(String)
    }

    public static func check(_ reply: WorktreeManagementResponse) throws -> WorktreeManagementResponse {
        if case .error(let code, let message, _, _) = reply {
            throw Failure(code == "malformed-request" ? "Update Graftty on both hosts to move conversations." : message)
        }
        return reply
    }

    public static func choices(repository: String, origin: String, source: ProjectSetupSend) async throws -> [ConversationWorktree] {
        let response = try await check(source(.projectSetup(.conversations(.worktrees(repository: repository, origin: origin)))))
        guard case .projectSetup(.conversations(.worktrees(let trees))) = response else { throw unexpected }
        return trees
    }

    private static var unexpected: Failure { Failure("The host returned an unexpected migration reply. Check both hosts' Graftty versions.") }

    @discardableResult public static func run(tree: ConversationWorktree, repository: RemoteRepositoryInfo,
                           source: @escaping ProjectSetupSend, destination: @escaping ProjectSetupSend,
                           gitReady: (String, ConversationWorktree) -> Void, update: (NativeConversation, State) -> Void) async throws -> String {
        let request: ConversationTransferAction = tree.worktreeID == nil ? .inventory(path: tree.path) : .selectedInventory(tree)
        let inventory = try await check(source(.projectSetup(.conversations(request))))
        guard case let .projectSetup(.conversations(.inventory(commit, rows))) = inventory else { throw unexpected }
        for row in rows { update(row, row.issue.map(State.failed) ?? .waiting) }
        try await prepareBranch(tree: tree, repository: repository.id, commit: commit, source: source, destination: destination)
        let branch = repository.branches.first { $0.name == tree.branch && $0.source == .local }
        let path: String
        if let mounted = branch?.mountedWorktreeID { path = mounted }
        else {
            let name = WorktreeNameSanitizer.sanitize((tree.path as NSString).lastPathComponent)
            let result = try await check(destination(.create(repositoryID: repository.id, worktreeName: name, branchName: tree.branch,
                                                             existingSource: .local, launchDefaultAgent: false)))
            guard case .created(let created, _) = result else { throw unexpected }
            path = created
        }
        let target = try await check(destination(.projectSetup(.conversations(.destination(path: path, branch: tree.branch, commit: commit)))))
        let id: UUID
        let key: RemoteIdentityPublicKey?
        switch target {
        case .projectSetup(.conversations(.target(let worktreeID, let publicKey))): (id, key) = (worktreeID, publicKey)
        case .projectSetup(.conversations(.destination(let worktreeID))): (id, key) = (worktreeID, nil)
        default: throw unexpected
        }
        gitReady(commit, .init(path: path, branch: tree.branch, worktreeID: id))
        // Close additional writers first so a bounded child cannot keep its primary open.
        for row in rows.filter({ !$0.primary }) + rows.filter(\.primary) {
            try Task.checkCancellation()
            guard row.issue == nil else { continue }
            update(row, .copying)
            let state = try await move(row, tree: tree, destinationID: id, destinationKey: key, path: path, commit: commit,
                                       source: source, destination: destination, copied: { update(row, .copied) })
            update(row, state)
        }
        return path
    }

    private static func move(_ row: NativeConversation, tree: ConversationWorktree, destinationID: UUID, destinationKey: RemoteIdentityPublicKey?, path: String, commit: String,
                             source: @escaping ProjectSetupSend, destination: @escaping ProjectSetupSend,
                             copied: () -> Void) async throws -> State {
        var received = false
        var exportID: UUID?
        var upload: UUID?
        func capture(
            to owner: UUID?,
            fromOffset: Int? = nil,
            prefixSHA256: String? = nil
        ) async throws -> (snapshot: ConversationSnapshot, suffixOffset: Int) {
            let operation: ConversationTransferAction
            if let owner {
                guard let destinationKey else { throw Failure("Update the destination host to verify the writer handoff.") }
                operation = .handoff(
                    path: tree.path,
                    conversation: row.id,
                    destinationID: owner,
                    key: destinationKey,
                    fromOffset: fromOffset,
                    prefixSHA256: prefixSHA256
                )
            } else {
                operation = .export(
                    path: tree.path,
                    conversation: row.id,
                    destinationID: nil,
                    fromOffset: fromOffset,
                    prefixSHA256: prefixSHA256
                )
            }
            let response = try await check(source(.projectSetup(.conversations(operation))))
            let id: UUID
            let snapshot: ConversationSnapshot
            let confirmedOffset: Int
            switch response {
            case let .projectSetup(.conversations(.exportedSuffix(exportID, snap, fromOffset: offset))):
                id = exportID
                snapshot = snap
                confirmedOffset = offset
            case let .projectSetup(.conversations(.exported(exportID, snap))):
                id = exportID
                snapshot = snap
                confirmedOffset = 0
            default:
                throw unexpected
            }
            exportID = id
            guard snapshot.conversation.id == row.id else { throw unexpected }
            return (snapshot, confirmedOffset)
        }
        func stage(
            _ snapshot: ConversationSnapshot,
            fromOffset: Int? = nil,
            prefixSHA256: String? = nil
        ) async throws -> String? {
            guard let exportID else { throw unexpected }
            let begin = try await check(destination(.projectSetup(.conversations(
                .receive(path: path, commit: commit, snapshot: snapshot, fromOffset: fromOffset, prefixSHA256: prefixSHA256)
            ))))
            let id: UUID
            let startOffset: Int
            switch begin {
            case let .projectSetup(.conversations(.receivingSuffix(receiveID, fromOffset: offset))):
                guard let fromOffset, offset == fromOffset else { throw unexpected }
                id = receiveID
                startOffset = offset
            case let .projectSetup(.started(receiveID)):
                id = receiveID
                startOffset = 0
            default:
                throw unexpected
            }
            upload = id
            try await transfer(
                exportID: exportID,
                receiveID: id,
                startOffset: startOffset,
                size: snapshot.size,
                source: source,
                destination: destination
            )
            let result = try await check(destination(.projectSetup(.conversations(.install(id)))))
            switch result {
            case .projectSetup(.conversations(.copied)): break
            case .projectSetup(.conversations(.pending(let issue))): received = true; copied(); return issue
            default: throw unexpected
            }
            received = true
            copied()
            return snapshot.resumeIssue
        }
        func handoff() async throws -> State {
            let initial = try await capture(to: nil).snapshot
            if let issue = try await stage(initial) { return .copiedOnly(issue) }
            if let exportID { _ = try await source(.projectSetup(.close(exportID))) }
            exportID = nil
            // The receiver now holds a validated durable copy. Stop the writer and capture its final records.
            let finalCapture = try await capture(to: destinationID, fromOffset: initial.size, prefixSHA256: initial.sha256)
            let final = finalCapture.snapshot
            if final.sha256 == initial.sha256, let upload {
                guard case .ok = try await check(destination(.projectSetup(.conversations(.acceptHandoff(upload, final))))) else { throw unexpected }
            } else {
                if let upload { _ = try await destination(.projectSetup(.close(upload))) }
                upload = nil
                let suffixOffset = finalCapture.suffixOffset == initial.size ? initial.size : nil
                let prefixHash = suffixOffset != nil ? initial.sha256 : nil
                if let issue = try await stage(final, fromOffset: suffixOffset, prefixSHA256: prefixHash) { return .copiedOnly(issue) }
            }
            if let issue = final.resumeIssue { return .copiedOnly(issue) }
            guard let upload else { throw unexpected }
            let result = try await check(destination(.projectSetup(.conversations(.resume(upload)))))
            switch result {
            case .projectSetup(.conversations(.resumed)): return .resumed
            case .projectSetup(.conversations(.pending(let message))): return .copiedOnly(message)
            default: throw unexpected
            }
        }
        let outcome: Result<State, any Error>
        do { outcome = .success(try await handoff()) } catch { outcome = .failure(error) }
        if let exportID { await close(exportID, upload, source, destination) }
        else if let upload { _ = try? await destination(.projectSetup(.close(upload))) }
        switch outcome {
        case .success(let status): return status
        case .failure(let error):
            if error is CancellationError { throw error }
            return received ? .copiedOnly(error.localizedDescription) : .failed(error.localizedDescription)
        }
    }

    private static func prepareBranch(tree: ConversationWorktree, repository: String, commit: String,
                                      source: @escaping ProjectSetupSend, destination: @escaping ProjectSetupSend) async throws {
        let checkBranch = try await check(destination(.projectSetup(.conversations(.branch(repository: repository, name: tree.branch, commit: commit)))))
        if case .ok = checkBranch { return }
        guard case .projectSetup(.conversations(.pending)) = checkBranch else { throw unexpected }
        let export = try await check(source(.projectSetup(.conversations(.exportBranch(path: tree.path)))))
        guard case .projectSetup(.exported(let exportID, let info)) = export else { throw unexpected }
        var upload: UUID?
        do {
            guard info.branch == tree.branch, info.commit == commit else { throw unexpected }
            let receive = try await check(destination(.projectSetup(.conversations(.receiveBranch(repository: repository, info: info)))))
            guard case .projectSetup(.started(let id)) = receive else { throw unexpected }
            upload = id
            try await transfer(exportID: exportID, receiveID: id, size: info.size, source: source, destination: destination)
            guard case .ok = try await check(destination(.projectSetup(.conversations(.finishBranch(id))))) else { throw unexpected }
        } catch {
            await close(exportID, upload, source, destination)
            throw error
        }
        await close(exportID, upload, source, destination)
    }

    static func transfer(exportID: UUID, receiveID: UUID, startOffset: Int = 0, size: Int, source: ProjectSetupSend,
                         destination: ProjectSetupSend) async throws {
        let invalid = unexpected
        try await transferChunks(from: startOffset, size: size, limit: ProjectSetupAction.chunkSize,
                                 invalidChunk: invalid) { offset in
            let chunk = try await check(source(.projectSetup(.read(exportID, offset: offset))))
            guard case .projectSetup(.bytes(let bytes)) = chunk else { throw invalid }
            return bytes
        } append: { offset, bytes in
            guard case .ok = try await check(destination(.projectSetup(.append(receiveID, offset: offset, bytes: bytes)))) else { throw unexpected }
        }
    }

    private static func close(_ exportID: UUID, _ upload: UUID?, _ source: @escaping ProjectSetupSend,
                              _ destination: @escaping ProjectSetupSend) async {
        await Task { @MainActor in
            _ = try? await source(.projectSetup(.close(exportID)))
            if let upload { _ = try? await destination(.projectSetup(.close(upload))) }
        }.value
    }
}
