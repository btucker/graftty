import Foundation

/// @spec REMOTE-28.25
/// If a Claude user skill cannot be copied to a runner, then the application shall leave that whole skill out of the profile and list its name with a short reason that names no source path, while copying every other skill.
public struct ClaudeProfileSkippedSkill: Codable, Sendable, Equatable {
    public let name: String
    public let reason: String
    public init(name: String, reason: String) { self.name = name; self.reason = reason }
}

public struct ClaudeProfileInfo: Codable, Sendable, Equatable {
    public let size: Int
    public let sha256: String
    /// Set by the exporting source for its client only; never sent to a runner.
    public let skipped: [ClaudeProfileSkippedSkill]?
    public init(size: Int, sha256: String, skipped: [ClaudeProfileSkippedSkill]? = nil) {
        self.size = size; self.sha256 = sha256; self.skipped = skipped
    }
}

public enum ClaudeProfileAction: Codable, Sendable, Equatable {
    case export(repositoryID: String, originKey: String)
    case receive(repositoryID: String, originKey: String, info: ClaudeProfileInfo)
    case install(UUID)
}

public enum RunnerClaudeSetup {
    /// Captured from the live SSH channel before worktree creation starts.
    @TaskLocal public static var client: RemoteIdentityFingerprint?

    /// Returns the skills the source left out of the profile.
    @MainActor public static func copy(repositoryID: String, destinationID: String, origin: String,
                                       source: @escaping ProjectSetupSend, destination: @escaping ProjectSetupSend) async throws -> [ClaudeProfileSkippedSkill] {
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
            let begin = try require(await destination(.projectSetup(.claudeProfile(.receive(repositoryID: destinationID, originKey: origin,
                                                                                                 info: ClaudeProfileInfo(size: info.size, sha256: info.sha256))))))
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
        return info.skipped ?? []
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}
