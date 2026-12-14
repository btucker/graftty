import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyCommandUI

@MainActor
struct WorktreeMigrationSheetTests {
    @Test("@spec REMOTE-13.88: When WorktreeMigrationSheet opens for a specific worktree path, the application shall preselect that worktree's live entry rather than require picking it again.")
    func preselectsRequestedWorktreePath() {
        let main = ConversationWorktree(path: "/projects/app", branch: "main", worktreeID: UUID())
        let featureLive = ConversationWorktree(path: "/projects/app/.worktrees/feat", branch: "feat", worktreeID: UUID())
        let featureCopy = ConversationWorktree(path: "/projects/app/.worktrees/feat", branch: "feat", worktreeID: featureLive.worktreeID, isParentCopy: true)
        let trees = [main, featureCopy, featureLive]

        #expect(WorktreeMigrationSheet.initialSelection(in: trees, matchingPath: featureLive.path) == featureLive.id)
        #expect(WorktreeMigrationSheet.initialSelection(in: [main, featureCopy], matchingPath: featureLive.path) == featureCopy.id)
        #expect(WorktreeMigrationSheet.initialSelection(in: trees, matchingPath: "/projects/app/.worktrees/missing") == nil)
        #expect(WorktreeMigrationSheet.initialSelection(in: trees, matchingPath: nil) == nil)
        #expect(WorktreeMigrationSheet.initialSelection(in: [main], matchingPath: nil) == main.id)
    }
}
