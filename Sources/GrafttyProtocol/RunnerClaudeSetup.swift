import Foundation

public struct ClaudeProfileInfo: Codable, Sendable, Equatable {
    public let size: Int
    public let sha256: String
    public init(size: Int, sha256: String) { self.size = size; self.sha256 = sha256 }
}

public enum ClaudeProfileAction: Codable, Sendable, Equatable {
    case export(repositoryID: String, originKey: String)
    case receive(repositoryID: String, originKey: String, info: ClaudeProfileInfo)
    case install(UUID)
}

public enum RunnerClaudeSetup {
    /// Captured from the live SSH channel before worktree creation starts.
    @TaskLocal public static var client: RemoteIdentityFingerprint?

    @MainActor public static func copy(repositoryID: String, destinationID: String, origin: String,
                                       source: @escaping ProjectSetupSend, destination: @escaping ProjectSetupSend) async throws {
        func require(_ result: WorktreeManagementResponse) throws -> WorktreeManagementResponse {
            if case let .error(code, message, _, _) = result {
                throw Failure(code == "malformed-request" ? "Update Graftty on both hosts to copy Claude configuration." : message)
            }
            return result
        }
        let response = try require(await source(.projectSetup(.claudeProfile(.export(repositoryID: repositoryID, originKey: origin)))))
        guard case let .projectSetup(.claudeProfile(exportID, info)) = response else { throw Failure("The source did not export a Claude profile.") }
        var upload: UUID?
        do {
            let begin = try require(await destination(.projectSetup(.claudeProfile(.receive(repositoryID: destinationID, originKey: origin, info: info)))))
            guard case let .projectSetup(.started(id)) = begin else { throw Failure("The runner did not accept the Claude profile.") }
            upload = id
            var offset = 0
            while offset < info.size {
                try Task.checkCancellation()
                let reply = try require(await source(.projectSetup(.read(exportID, offset: offset))))
                guard case let .projectSetup(.bytes(bytes)) = reply, !bytes.isEmpty,
                      bytes.count <= min(info.size - offset, ProjectSetupAction.chunkSize),
                      case .ok = try require(await destination(.projectSetup(.append(id, offset: offset, bytes: bytes)))) else {
                    throw Failure("The Claude profile transfer was interrupted.")
                }
                offset += bytes.count
            }
            guard case .ok = try require(await destination(.projectSetup(.claudeProfile(.install(id))))) else {
                throw Failure("The runner did not confirm the Claude profile.")
            }
        } catch {
            await Task { @MainActor in
                _ = try? await source(.projectSetup(.close(exportID)))
                if let upload { _ = try? await destination(.projectSetup(.close(upload))) }
            }.value
            throw error
        }
        _ = try? await source(.projectSetup(.close(exportID)))
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}
