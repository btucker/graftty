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
        let runtime = environment ? provider : .claude
        var failure = ProjectSetupFailure(environment && provider == nil ? .sourceAuthor : .export, provider: runtime)
        func send(_ channel: ProjectSetupSend, _ action: ProjectSetupAction) async throws -> WorktreeManagementResponse {
            let result: WorktreeManagementResponse
            do { result = try await channel(.projectSetup(action)) }
            catch is CancellationError { throw CancellationError() }
            catch { throw ProjectSetupFailure(.transfer, provider: runtime) }
            if case let .error(code, message, _, _) = result {
                if case .exportEnvironment = action, code == "malformed-request" { return result }
                throw ProjectSetupFailure.configuration(code: code, message: message, fallback: failure)
            }
            return result
        }
        let export: ProjectSetupAction = environment ? .exportEnvironment(repositoryID: repositoryID, originKey: origin, provider: provider)
            : .claudeProfile(.export(repositoryID: repositoryID, originKey: origin))
        let reply = try await send(source, export)
        if environment, case .error(code: "malformed-request", message: _, forceAllowed: _, shortStatus: _) = reply {
            return [.init(name: "Source configuration", reason: "Update Graftty on the source host to copy the Git author, user skills, and plugins.")]
        }
        let exportID: UUID, info: ClaudeProfileInfo
        switch reply {
        case let .projectSetup(.exportedEnvironment(id, metadata)) where environment: (exportID, info) = (id, metadata)
        case let .projectSetup(.claudeProfile(id, metadata)) where !environment: (exportID, info) = (id, metadata)
        default: throw failure
        }
        var skipped = info.skipped ?? []
        failure = ProjectSetupFailure(.transfer, provider: runtime)
        var upload: UUID?
        do {
            let metadata = ClaudeProfileInfo(size: info.size, sha256: info.sha256,
                                             overwriteExistingSkills: environment && overwriteExistingSkills ? true : nil)
            let receive: ProjectSetupAction = environment ? .receiveEnvironment(repositoryID: destinationID, originKey: origin, info: metadata)
                : .claudeProfile(.receive(repositoryID: destinationID, originKey: origin, info: metadata))
            let begin = try await send(destination, receive)
            guard case let .projectSetup(.started(id)) = begin else { throw failure }
            upload = id
            var offset = 0
            while offset < info.size {
                try Task.checkCancellation()
                let reply = try await send(source, .read(exportID, offset: offset))
                guard case let .projectSetup(.bytes(bytes)) = reply, !bytes.isEmpty,
                      bytes.count <= min(info.size - offset, ProjectSetupAction.chunkSize),
                      case .ok = try await send(destination, .append(id, offset: offset, bytes: bytes)) else {
                    throw failure
                }
                offset += bytes.count
            }
            let stage: ProjectSetupFailure.Stage = environment ? (provider == nil ? .author : .configuration) : .profile
            failure = ProjectSetupFailure(stage, provider: runtime)
            let installed = try await send(destination, environment ? .installEnvironment(id) : .claudeProfile(.install(id)))
            switch installed {
            case .ok: break
            case .projectSetup(.skippedPlugins(let items)) where environment: skipped += items
            default:
                throw failure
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
}
