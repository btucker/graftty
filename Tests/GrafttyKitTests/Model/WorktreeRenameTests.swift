import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

struct WorktreeRenameTests {
    @Test("@spec GIT-3.25: When a user renames a tracked worktree, the application shall persist its display name and resolve it by that name while preserving its Git path, branch, and terminal identity.")
    func renamesRunningWorktree() throws {
        var repo = RepoEntry(path: "/repo", displayName: "Repo")
        let path = "/repo/.worktrees/research/topic"
        var worktree = WorktreeEntry(path: path, branch: "research/topic", state: .running)
        let pane = PaneSlotID()
        worktree.splitTree = SplitTree(root: .leaf(pane))
        let sibling = WorktreeEntry(path: "/repo/.worktrees/research/other", branch: "research/other")
        repo.worktrees = [worktree, sibling]
        var state = AppState(repos: [repo])
        try state.renameWorktree(target: "research/topic", name: "  Auth investigation  ")

        let saved = try JSONEncoder().encode(state)
        let restored = try JSONDecoder().decode(AppState.self, from: saved)
        let renamed = try #require(restored.worktree(forPath: path))
        #expect(renamed.customName == "Auth investigation")
        #expect(renamed.id == worktree.id)
        #expect(renamed.branch == worktree.branch)
        #expect(state.worktree(forPath: path)?.splitTree == worktree.splitTree)
        #expect(WorktreeNameLookup.resolve(name: "Auth investigation", in: restored.repos) == .found(path))
        #expect(WorktreeNameLookup.resolve(name: "research/topic", in: restored.repos) == .found(path))
        #expect(WorktreeNameLookup.resolve(name: path, in: restored.repos) == .found(path))
        let nodes = SidebarWorktreeHierarchy.nodes(for: restored.repos[0].worktrees,
                                                  inRepoAtPath: repo.path, defaultBranch: nil)
        let folder = try #require(nodes.first?.children)
        #expect(folder.contains { node in
            if case .worktree(let entry, let label) = node {
                return entry.id == worktree.id && label == "Auth investigation"
            }
            return false
        })

        for invalid in [" ", "Auth\nInvestigation"] {
            #expect(throws: DisplayNameValidationError.self) {
                try state.renameWorktree(target: path, name: invalid)
            }
        }
        #expect(throws: WorktreeRenameError.self) {
            try state.renameWorktree(target: path, name: "/repo/other")
        }
        #expect(state.worktree(forPath: path)?.customName == "Auth investigation")
    }
    @Test func rejectsAmbiguousNamesAndInFlightWorktrees() throws {
        let first = WorktreeEntry(path: "/repo/.worktrees/first", branch: "first")
        let second = WorktreeEntry(path: "/repo/.worktrees/second", branch: "second")
        let creating = WorktreeEntry(path: "/repo/.worktrees/pending", branch: "pending", state: .creating)
        var state = AppState(repos: [
            RepoEntry(path: "/repo", displayName: "Repo", worktrees: [first, second, creating])
        ])
        try state.renameWorktree(target: first.path, name: "Review")
        try state.renameWorktree(target: second.path, name: "Review")

        #expect(throws: WorktreeRenameError.self) {
            try state.renameWorktree(target: "Review", name: "Other review")
        }
        #expect(throws: WorktreeRenameError.self) {
            try state.renameWorktree(target: "pending", name: "Draft")
        }
        #expect(state.worktree(forPath: creating.path) == creating)
        try state.renameWorktree(target: second.path, name: "Other review")
        #expect(state.worktree(forPath: first.path)?.customName == "Review")
        #expect(state.worktree(forPath: second.path)?.customName == "Other review")
    }

}
