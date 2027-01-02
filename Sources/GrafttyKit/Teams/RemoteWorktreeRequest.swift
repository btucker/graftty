import Foundation
import GrafttyProtocol

public enum RemoteWorktreeRequest: Codable, Sendable, Equatable {
    case create(RemoteWorktreeCreation)
    /// Older hosts reject this case instead of creating a shell-only worktree.
    case createDefaultAgent(RemoteWorktreeCreation)
    /// A new case prevents older hosts from ignoring explicit launch settings.
    case createWithSelection(RemoteWorktreeCreation, AgentLaunchSelection)
    case status(operationID: String)

    public static func statusCommand(operationID: String, target: String?) -> String {
        let remote = target.map { " --remote " + WorktreeAgentLaunchCommand.shellLiteral($0) } ?? ""
        return "graftty worktree status \(WorktreeAgentLaunchCommand.shellLiteral(operationID))\(remote)"
    }

    public static func recoveryAdvice(operationID: String, target: String) -> String {
        let command = statusCommand(operationID: operationID, target: target)
        return "Do not launch again. Once connected, check with \(command)"
    }

    public var selection: AgentLaunchSelection? {
        if case .createWithSelection(_, let selection) = self { return selection }
        return nil
    }

    public var creation: RemoteWorktreeCreation? {
        switch self {
        case .create(let creation), .createDefaultAgent(let creation), .createWithSelection(let creation, _): creation
        case .status: nil
        }
    }

    /// The same launch in a checkout the destination already registered.
    public func targeting(project: String) -> Self {
        func retarget(_ creation: RemoteWorktreeCreation) -> RemoteWorktreeCreation {
            var result = creation
            result.project = project
            return result
        }
        switch self {
        case .create(let creation): return .create(retarget(creation))
        case .createDefaultAgent(let creation): return .createDefaultAgent(retarget(creation))
        case .createWithSelection(let creation, let selection): return .createWithSelection(retarget(creation), selection)
        case .status: return self
        }
    }

    public var operationID: String {
        switch self {
        case .create(let request), .createDefaultAgent(let request), .createWithSelection(let request, _): request.operationID
        case .status(let operationID): operationID
        }
    }
}

/// Contains prompt bytes, never a prompt-file path belonging to the source Mac.
public struct RemoteWorktreeCreation: Codable, Sendable, Equatable {
    public var callerWorktree: String
    public var project: String?
    public var origin: GitRepositoryOrigin?
    public let worktreeName: String
    public let branchName: String
    public let existing: Bool
    public let base: String?
    public let command: String?
    public let agentRuntime: TeamHookRuntime?
    public let agentPrompt: String?
    public let operationID: String

    public init(callerWorktree: String, project: String?, worktreeName: String,
                branchName: String, existing: Bool, base: String?, command: String?,
                agentRuntime: TeamHookRuntime?, agentPrompt: String?, operationID: String) {
        self.callerWorktree = callerWorktree
        self.project = project
        self.worktreeName = worktreeName
        self.branchName = branchName
        self.existing = existing
        self.base = base
        self.command = command
        self.agentRuntime = agentRuntime
        self.agentPrompt = agentPrompt
        self.operationID = operationID
    }

    public func historyOrigin(at date: Date = Date()) -> WorktreeHistory.Origin {
        // The source path belongs to another device. Retain its name without
        // turning that absolute path into a destination-local navigation route.
        .init(date: date, source: .worktree, worktreeName: URL(fileURLWithPath: callerWorktree).lastPathComponent)
    }

    public func resolvingSourceProject(
        in repos: [RepoEntry],
        readOrigin: GitRepositoryOrigin.Loader? = nil
    ) async throws -> Self {
        var result = self
        if project == nil {
            guard repos.contains(where: { repo in
                repo.worktrees.contains { $0.path == callerWorktree }
            }) else {
                throw RemoteWorktreeError("Caller is not inside a tracked project; use --project with a destination project name or absolute path")
            }
            let detectedOrigin: GitRepositoryOrigin?
            if let readOrigin {
                detectedOrigin = try await readOrigin(callerWorktree)
            } else {
                detectedOrigin = try await GitRepositoryOrigin.detect(repoPath: callerWorktree)
            }
            guard let origin = detectedOrigin else {
                throw RemoteWorktreeError("Caller project has no network origin; use --project with a destination name or absolute path")
            }
            result.origin = origin
        }
        return result
    }

    public func destinationRepository(
        in repos: [RepoEntry],
        readOrigin: GitRepositoryOrigin.Loader? = nil
    ) async throws -> RepoEntry {
        do {
            if let project {
                guard !project.isEmpty else { throw RemoteWorktreeError("Destination project must not be empty") }
                return try TrackedProjectLookup.resolve(project, in: repos)
            }
            guard let origin else {
                throw RemoteWorktreeError("Remote worktree creation requires the caller's Git origin or an explicit --project")
            }
            let matches = try await origin.matchingCheckouts(in: repos, using: readOrigin ?? { try await GitRepositoryOrigin.detect(repoPath: $0) })
            return try TrackedProjectLookup.requireUnique(matches, selector: TrackedProjectLookup.originSelector, in: repos)
        } catch let error as TrackedProjectLookup.LookupError {
            throw RemoteWorktreeError(error.description)
        }
    }
}

public struct RemoteWorktreeError: Error, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}
