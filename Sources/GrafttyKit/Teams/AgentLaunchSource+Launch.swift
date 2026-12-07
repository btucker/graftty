import Foundation
import GrafttyProtocol

extension AgentLaunchSource {
    /// The launch source for an agent started by `callerAgentID` in `callerTree` (CONTEXT-107). Words come only
    /// from the launcher's active user-started turn; without one this records who launched it and when.
    static func launch(by launcher: ManagedAgent?, callerAgentID: String, in callerTree: WorktreeEntry,
                       repo: RepoEntry, at date: Date = Date()) -> AgentLaunchSource {
        let worktreeName = SidebarWorktreeLabel.text(for: callerTree, inRepoAtPath: repo.path,
            siblingPaths: repo.worktrees.map(\.path), defaultBranch: repo.defaultBranchHint)
        let fallbackName = callerTree.branch.isEmpty ? URL(fileURLWithPath: callerTree.path).lastPathComponent : callerTree.branch
        let input = callerTree.activeTurnInput(for: callerAgentID)
        let words = input.flatMap(userWords(from:))
        var proposal: String?
        if let input, let words, words.text.split(whereSeparator: \.isWhitespace).count < shortReplyWordCount {
            proposal = callerTree.history?.responses.last { $0.timestamp < input.timestamp }?.text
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
