import Foundation

public typealias ProjectSetupSend = @MainActor (WorktreeManagementRequest) async throws -> WorktreeManagementResponse
public typealias OpenProjectSetupChannel = @MainActor () async throws -> ProjectSetupSend

/// IDs are scoped to the authenticated setup channel. File paths on the sender
/// are repository identifiers and must resolve to a registered checkout.
public enum ProjectSetupAction: Codable, Equatable, Sendable {
    public static let chunkSize = 256 * 1024
    case claudeProfile(ClaudeProfileAction)
    case exportEnvironment(repositoryID: String, originKey: String, provider: TeamHookRuntime?)
    case receiveEnvironment(repositoryID: String, originKey: String, info: ClaudeProfileInfo)
    case installEnvironment(UUID)
    case conversations(ConversationTransferAction)
    case check(RemoteProjectSetup)
    case export(repositoryID: String, originKey: String)
    case read(UUID, offset: Int)
    case receive(RemoteProjectSetup, ProjectBundleInfo)
    case append(UUID, offset: Int, bytes: Data)
    case clone(RemoteProjectSetup)
    case terminal(UUID, input: Data, cols: UInt16, rows: UInt16)
    case finish(UUID)
    case close(UUID)
}

public struct ProjectBundleInfo: Codable, Equatable, Sendable {
    public let branch: String
    public let commit: String
    public let size: Int
    public let shallowCommits: [String]?
    public init(branch: String, commit: String, size: Int, shallowCommits: [String]? = nil) {
        self.branch = branch
        self.commit = commit
        self.size = size
        self.shallowCommits = shallowCommits
    }
}

public struct ProjectTerminalOutput: Codable, Equatable, Sendable {
    public let bytes: Data
    public let exitStatus: Int32?
    public init(bytes: Data, exitStatus: Int32?) {
        self.bytes = bytes
        self.exitStatus = exitStatus
    }
}

public enum ProjectSetupReply: Codable, Equatable, Sendable {
    case exportedEnvironment(UUID, ClaudeProfileInfo)
    case skippedPlugins([ClaudeProfileSkippedSkill])
    case claudeProfile(UUID, ClaudeProfileInfo)
    case conversations(ConversationTransferReply)
    case exported(UUID, ProjectBundleInfo)
    case started(UUID)
    case bytes(Data)
    case terminal(ProjectTerminalOutput)
}

public enum ProjectHistoryCopy {
    public typealias Send = @MainActor (ProjectSetupAction) async throws -> WorktreeManagementResponse

    private struct TransferFailure: Error {
        let reply: WorktreeManagementResponse
    }

    private static func failure(_ message: String) -> WorktreeManagementResponse {
        .error(code: "project-setup-failed", message: message, forceAllowed: false, shortStatus: nil)
    }

    private static func unexpected(_ reply: WorktreeManagementResponse, from host: String) -> WorktreeManagementResponse {
        if case .error(let code, _, _, _) = reply {
            if code == "malformed-request" { return failure("Update Graftty on \(host) to copy committed history.") }
            return reply
        }
        return failure("Unexpected reply from \(host) during the Git transfer.")
    }

    @MainActor public static func run(repositoryID: String, sourceName: String, setup: RemoteProjectSetup,
                                      openSource: OpenProjectSetupChannel, destination: @escaping Send,
                                      progress: (Int, Int) -> Void = { _, _ in }) async throws -> WorktreeManagementResponse {
        guard let key = setup.expectedOriginKey else { return failure("The source checkout needs a known Git origin.") }
        let check = try await destination(.check(setup))
        if case .repositories = check { return check }
        guard case .ok = check else { return unexpected(check, from: "the destination host") }
        try Task.checkCancellation()
        let source = try await openSource()
        let snapshot = try await source(.projectSetup(.export(repositoryID: repositoryID, originKey: key)))
        guard case .projectSetup(.exported(let exportID, let info)) = snapshot else { return unexpected(snapshot, from: sourceName) }
        var uploadID: UUID?
        func copy() async throws -> WorktreeManagementResponse {
            try Task.checkCancellation()
            let begin = try await destination(.receive(setup, info))
            guard case .projectSetup(.started(let id)) = begin else { return unexpected(begin, from: "the destination host") }
            uploadID = id
            progress(0, info.size)
            do {
                let incomplete = failure("The source checkout returned an incomplete Git bundle.")
                try await transferChunks(size: info.size, limit: ProjectSetupAction.chunkSize,
                                         invalidChunk: TransferFailure(reply: incomplete)) { offset in
                    let chunk = try await source(.projectSetup(.read(exportID, offset: offset)))
                    guard case .projectSetup(.bytes(let bytes)) = chunk else {
                        throw TransferFailure(reply: unexpected(chunk, from: sourceName))
                    }
                    return bytes
                } append: { offset, bytes in
                    let ack = try await destination(.append(id, offset: offset, bytes: bytes))
                    guard case .ok = ack else {
                        throw TransferFailure(reply: unexpected(ack, from: "the destination host"))
                    }
                    progress(offset + bytes.count, info.size)
                }
            } catch let error as TransferFailure {
                return error.reply
            }
            try Task.checkCancellation()
            return try await destination(.finish(id))
        }

        let result: Result<WorktreeManagementResponse, any Error>
        do { result = .success(try await copy()) } catch { result = .failure(error) }
        await Task { @MainActor in
            _ = try? await source(.projectSetup(.close(exportID)))
            if let uploadID { _ = try? await destination(.close(uploadID)) }
        }.value
        return try result.get()
    }
}
