import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol

extension WebServer.CreateWorktreeRequest {
    /// Fills in what the browser left blank. The Mac and mobile forms name
    /// worktrees on the device showing them, but a browser has no model for it.
    func named(in repository: RemoteRepositoryInfo?,
               generate: @escaping WorktreeNameSuggestion.Generator = WorktreeNameSuggestion.onDevice) async throws -> Self {
        let names = try await WorktreeNameSuggestion.resolve(
            worktreeName: worktreeName, branchName: branchName, existing: existing,
            repositoryName: repository?.displayName ?? "", taskDescription: agent.taskDescription,
            reservedNames: Set(repository?.branches.map(\.name) ?? []).union(repository?.reservedWorktreeNames ?? []),
            generate: generate)
        var agent = agent
        agent.automaticWorktreeName = names.automatic
        // `resolve` trims dashes and dots, which are part of an existing branch's name.
        return Self(repoPath: repoPath, worktreeName: names.worktree, branchName: existing ? branchName : names.branch,
                    existing: existing, agent: agent)
    }
}
