import Foundation
import SwiftUI
import Testing
import GrafttyKit
import GrafttyProtocol
@testable import Graftty

@MainActor
struct MainWindowWorktreeMutationTests {
    @Test("@spec LAYOUT-2.282: When background state changes while the project icon picker is open, the application shall preserve those changes on confirmation and cancellation.", arguments: [false, true])
    func choosingIconPreservesLiveState(confirmed: Bool) {
        let repo = RepoEntry(path: "/project", displayName: "Project")
        let added = RepoEntry(path: "/new", displayName: "New project")
        let png = Data([1, 2, 3])
        var state = AppState(repos: [repo])
        let binding = Binding(get: { state }, set: { state = $0 })

        SidebarHostController.shared.chooseIcon(for: repo.id, state: binding) {
            state.repos.insert(added, at: 0)
            state.sidebarWidth = 480
            return confirmed ? png : nil
        }

        #expect(state.repos.map(\.id) == [added.id, repo.id])
        #expect(state.repos.first?.iconOverride == nil)
        #expect(state.repos.last?.iconOverride == (confirmed ? .image(png) : nil))
        #expect(state.sidebarWidth == 480)
    }

    @Test("@spec LAYOUT-2.283: While a local workspace has a worktree binding, the application shall resolve reads and writes by worktree ID after reordering and discard writes after removal.")
    func bindingFollowsWorktreeIdentity() {
        let worktree = WorktreeEntry(path: "/project/task", branch: "task", state: .running)
        let other = WorktreeEntry(path: "/project/other", branch: "other", state: .closed)
        let repo = RepoEntry(path: "/project", displayName: "Project", worktrees: [worktree, other])
        let added = RepoEntry(path: "/new", displayName: "New project")
        var state = AppState(repos: [repo])
        let binding = MainWindow.worktreeBinding(for: worktree, in: Binding(get: { state }, set: { state = $0 }))

        state.repos[0].worktrees.swapAt(0, 1)
        state.repos.insert(added, at: 0)
        state.repos[1].worktrees[1].branch = "updated elsewhere"
        #expect(binding.wrappedValue.branch == "updated elsewhere")
        binding.wrappedValue.branch = "updated through binding"
        #expect(state.repos[1].worktrees[0] == other)
        #expect(state.repos[1].worktrees[1].branch == "updated through binding")

        let replacement = WorktreeEntry(path: worktree.path, branch: "replacement", state: .closed)
        state.repos[1].worktrees[1] = replacement
        binding.wrappedValue.branch = "late write"
        #expect(state.repos[1].worktrees == [other, replacement])
        state.repos = []
        #expect(binding.wrappedValue.id == worktree.id)
        binding.wrappedValue.branch = "later write"
        #expect(state.repos.isEmpty)
    }

    @Test("@spec TERM-1.5: When the user confirms Stop after the worktree changes during the dialog, the application shall stop the current terminals of the same worktree if it still exists.", arguments: [false, true])
    func stopUsesLiveWorktreeAfterConfirmation(removed: Bool) async {
        let original = PaneSlotID(), live = PaneSlotID(), unrelated = PaneSlotID()
        let target = WorktreeEntry(path: "/project/task", branch: "task", state: .running,
            splitTree: SplitTree(root: .leaf(original)))
        let other = WorktreeEntry(path: "/other", branch: "main", state: .running,
            splitTree: SplitTree(root: .leaf(unrelated)))
        let stale = WorktreeEntry(path: target.path, branch: "old-task", state: .stale)
        let targetRepo = RepoEntry(path: "/project", displayName: "Project", worktrees: [target])
        var state = AppState(repos: [
            .init(path: "/other", displayName: "Other", worktrees: [other, stale]),
            targetRepo
        ])
        let binding = Binding(get: { state }, set: { state = $0 })
        var destroyed: [[PaneSlotID]] = []

        await MainWindow.stopWorktree(target.path, in: binding, confirm: { _, entry in
            #expect(entry.id == target.id)
            state.repos.swapAt(0, 1)
            if removed {
                state.repos.removeFirst()
            } else {
                state.repos[0].worktrees[0].splitTree = SplitTree(root: .leaf(live))
            }
            return true
        }, destroySurfaces: { destroyed.append($0) })

        #expect(destroyed == (removed ? [] : [[live]]))
        #expect(state.worktree(forPath: other.path) == other)
        #expect(state.repos.first { $0.id == targetRepo.id }?.worktrees.first?.state == (removed ? nil : .closed))
        #expect(state.repos.last?.worktrees.last == stale)
    }
}
