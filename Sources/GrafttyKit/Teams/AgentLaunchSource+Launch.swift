import Foundation
import GrafttyProtocol

extension AgentLaunchSource {
    /// The launch source for an agent started by `callerAgentID` in `callerTree` (CONTEXT-107). Words come only
    /// from the launcher's active user-started turn; without one this records who launched it and when. A turn
    /// started by the launcher's own launch prompt was written by an agent, not the user, so it binds no words.
    static func launch(by launcher: ManagedAgent?, callerAgentID: String, in callerTree: WorktreeEntry,
                       repo: RepoEntry, turnIsCurrent: Bool = true, at date: Date = Date()) -> AgentLaunchSource {
        let worktreeName = SidebarWorktreeLabel.text(for: callerTree, inRepoAtPath: repo.path,
            siblingPaths: repo.worktrees.map(\.path), defaultBranch: repo.defaultBranchHint)
        let fallbackName = callerTree.branch.isEmpty ? URL(fileURLWithPath: callerTree.path).lastPathComponent : callerTree.branch
        // Before its native identity binds, the launcher may be any agent in the caller's worktree.
        let candidates = launcher.map { [$0] } ?? callerTree.agents
        let input = turnIsCurrent ? callerTree.activeTurnInput(for: callerAgentID)
            .flatMap { input in candidates.contains { $0.isLaunchPrompt(input) } ? nil : input } : nil
        let words = input.flatMap(userWords(from:))
        var proposal: String?
        // Only the launcher's own session answered the short reply; another agent's response is not its context.
        if let input, let session = input.sessionID, let words,
           words.text.split(whereSeparator: \.isWhitespace).count < shortReplyWordCount {
            proposal = callerTree.history?.responses.last { $0.timestamp < input.timestamp && $0.sessionID == session }?.text
        }
        let chain = launcher?.launchSource.map {
            ($0.viaChain ?? []) + [Hop(name: $0.launcherName, worktreeName: $0.launcherWorktreeName)]
        }
        return AgentLaunchSource(
            launcherName: launcher?.name ?? fallbackName, launcherWorktreePath: callerTree.path,
            launcherWorktreeName: worktreeName, launchedAt: date,
            inputID: input?.id, inputAt: input.map { Date(timeIntervalSinceReferenceDate: $0.timestamp) },
            words: words?.text, wordsTruncated: words?.truncated, answeredProposal: proposal, viaChain: chain)
    }
}
