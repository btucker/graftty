import GrafttyKit
import SwiftUI

extension GrafttyApp {
    /// Switches auto-tracking and checks the worktree right away rather than at the next poll.
    @MainActor @discardableResult
    static func setAutoTracking(_ isEnabled: Bool, repositoryID: String, worktreeID: String,
                                appState: Binding<AppState>, statsStore: WorktreeStatsStore) -> Bool {
        guard let worktree = appState.wrappedValue.repos.first(where: { $0.path == repositoryID })?
                .worktrees.first(where: { $0.path == worktreeID }),
              GitAutoTracking.setEnabled(isEnabled, worktreeID: worktree.id, in: &appState.wrappedValue.repos) else { return false }
        statsStore.autoTracking.reset(worktreePath: worktreeID)
        statsStore.refresh(worktreePath: worktreeID, repoPath: repositoryID, branch: worktree.branch)
        statsStore.refreshAutoTracking(repoPath: repositoryID)
        return true
    }
}
