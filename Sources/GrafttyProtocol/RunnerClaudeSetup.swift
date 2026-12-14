import Foundation

/// @spec REMOTE-28.25
/// If a Claude user skill cannot be copied to a runner, then the application shall leave that whole skill out of the profile and list its name with a short reason that names no source path, while copying every other skill.
public struct ClaudeProfileSkippedSkill: Codable, Sendable, Equatable {
    public static let differentSkillReason = "A different skill already uses this name on the destination."
    public let name: String
    public let reason: String
    public init(name: String, reason: String) { self.name = name; self.reason = reason }
}

public struct ClaudeProfileInfo: Codable, Sendable, Equatable {
    public let size: Int
    public let sha256: String
    /// Set by the exporting source for its client only; never sent to a runner.
    public let skipped: [ClaudeProfileSkippedSkill]?
    /// When true, the destination replaces existing user skills whose files differ.
    public let overwriteExistingSkills: Bool?
    public init(size: Int, sha256: String, skipped: [ClaudeProfileSkippedSkill]? = nil, overwriteExistingSkills: Bool? = nil) {
        self.size = size; self.sha256 = sha256; self.skipped = skipped; self.overwriteExistingSkills = overwriteExistingSkills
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
        try await transfer(repositoryID: repositoryID, destinationID: destinationID, origin: origin,
                           source: source, destination: destination, environment: false, provider: nil)
    }

    @MainActor public static func copyEnvironment(repositoryID: String, destinationID: String, origin: String, provider: TeamHookRuntime?,
                                                  overwriteExistingSkills: Bool = false,
                                                  source: @escaping ProjectSetupSend, destination: @escaping ProjectSetupSend) async throws -> [ClaudeProfileSkippedSkill] {
        try await transfer(repositoryID: repositoryID, destinationID: destinationID, origin: origin,
                           source: source, destination: destination, environment: true, provider: provider,
                           overwriteExistingSkills: overwriteExistingSkills)
    }

    @MainActor private static func transfer(repositoryID: String, destinationID: String, origin: String,
                                            source: @escaping ProjectSetupSend, destination: @escaping ProjectSetupSend,
                                            environment: Bool, provider: TeamHookRuntime?,
                                            overwriteExistingSkills: Bool = false) async throws -> [ClaudeProfileSkippedSkill] {
        func require(_ result: WorktreeManagementResponse) throws -> WorktreeManagementResponse {
            if case let .error(code, message, _, _) = result {
                throw Failure(code == "malformed-request" ? "Update Graftty on both hosts to copy project configuration." : message)
            }
            return result
        }
        let export: ProjectSetupAction = environment ? .exportEnvironment(repositoryID: repositoryID, originKey: origin, provider: provider)
            : .claudeProfile(.export(repositoryID: repositoryID, originKey: origin))
        let reply = try await source(.projectSetup(export))
        if environment, case .error(code: "malformed-request", message: _, forceAllowed: _, shortStatus: _) = reply {
            return [.init(name: "Source configuration", reason: "Update Graftty on the source host to copy the Git author, user skills, and plugins.")]
        }
        let response = try require(reply)
        let exportID: UUID, info: ClaudeProfileInfo
        switch response {
        case let .projectSetup(.exportedEnvironment(id, metadata)) where environment: (exportID, info) = (id, metadata)
        case let .projectSetup(.claudeProfile(id, metadata)) where !environment: (exportID, info) = (id, metadata)
        default: throw Failure("The source did not export the project profile.")
        }
        var skipped = info.skipped ?? []
        var upload: UUID?
        do {
            let metadata = ClaudeProfileInfo(size: info.size, sha256: info.sha256,
                                             overwriteExistingSkills: environment && overwriteExistingSkills ? true : nil)
            let receive: ProjectSetupAction = environment ? .receiveEnvironment(repositoryID: destinationID, originKey: origin, info: metadata)
                : .claudeProfile(.receive(repositoryID: destinationID, originKey: origin, info: metadata))
            let begin = try require(await destination(.projectSetup(receive)))
            guard case let .projectSetup(.started(id)) = begin else { throw Failure("The runner did not accept the project profile.") }
            upload = id
            var offset = 0
            while offset < info.size {
                try Task.checkCancellation()
                let reply = try require(await source(.projectSetup(.read(exportID, offset: offset))))
                guard case let .projectSetup(.bytes(bytes)) = reply, !bytes.isEmpty,
                      bytes.count <= min(info.size - offset, ProjectSetupAction.chunkSize),
                      case .ok = try require(await destination(.projectSetup(.append(id, offset: offset, bytes: bytes)))) else {
                    throw Failure("The project profile transfer was interrupted.")
                }
                offset += bytes.count
            }
            let installed = try require(await destination(.projectSetup(environment ? .installEnvironment(id) : .claudeProfile(.install(id)))))
            switch installed {
            case .ok: break
            case .projectSetup(.skippedPlugins(let items)) where environment: skipped += items
            default:
                throw Failure("The runner did not confirm the project profile.")
            }
        } catch {
            await Task { @MainActor in
                _ = try? await source(.projectSetup(.close(exportID)))
                if let upload { _ = try? await destination(.projectSetup(.close(upload))) }
            }.value
            throw error
        }
        _ = try? await source(.projectSetup(.close(exportID)))
        return skipped
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}
