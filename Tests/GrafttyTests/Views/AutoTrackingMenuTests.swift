@testable import GrafttyProtocol
import SwiftUI
import Testing
@testable import GrafttyKit
@testable import Graftty

@Suite("Auto-tracking context menu")
struct AutoTrackingMenuTests {
    @Test("@spec GIT-6.6: While an on-disk Git worktree is the main checkout or an explicitly pinned agent, the application shall offer an auto-tracking context-menu toggle that is checked when enabled and labeled Auto-Track Remote for the main checkout or Auto-Track Default Branch for linked agents.")
    func onlyEligibleWorktreesHaveToggle() {
        let repo = RepoEntry(path: "/repo", displayName: "Repo")
        var home = WorktreeEntry(path: repo.path, branch: "trunk")
        var role = WorktreeEntry(path: "/repo/role", branch: "role")
        #expect(GitAutoTracking.menuTitle(worktree: home, repo: repo) == "Auto-Track Remote")
        #expect(GitAutoTracking.menuTitle(worktree: role, repo: repo) == nil)
        role.isPinned = true
        #expect(GitAutoTracking.menuTitle(worktree: role, repo: repo) == "Auto-Track Default Branch")
        for state in [WorktreeState.stale, .creating, .deleting] {
            home.state = state
            role.state = state
            #expect(GitAutoTracking.menuTitle(worktree: home, repo: repo) == nil)
            #expect(GitAutoTracking.menuTitle(worktree: role, repo: repo) == nil)
        }
        var folder = repo
        folder.isGitTracked = false
        home.state = .running
        #expect(GitAutoTracking.menuTitle(worktree: home, repo: folder) == nil)
    }

    @Test("@spec GIT-6.21: While a connected host reports that it can auto-track a worktree, the application shall offer that worktree's auto-tracking toggle in its menu on paired Macs and mobile devices, and shall change the setting on the owning host.")
    func hostReportsTheToggleToPairedDevices() {
        let repo = RepoEntry(path: "/repo", displayName: "Repo")
        var role = WorktreeEntry(path: "/repo/role", branch: "role")
        func row(_ entry: WorktreeEntry, offered: Bool = true) -> WorktreePanes {
            WorktreePanes(entry: entry, repo: repo, inputs: .init(
                origin: nil, projectID: "p", displayName: "", offersAutoTracking: offered))
        }
        #expect(row(role).autoTrack == nil)
        role.isPinned = true
        #expect(row(role).autoTrack == WorktreeAutoTrack(title: "Auto-Track Default Branch", isEnabled: false))
        #expect(row(role, offered: false).autoTrack == nil)
        var main = WorktreeEntry(path: repo.path, branch: "main")
        main.autoTrackEnabled = true
        #expect(row(main).autoTrack == WorktreeAutoTrack(title: "Auto-Track Remote", isEnabled: true))
    }

    @MainActor
    @Test func aPairedDevicesRequestChangesOnlyAnEligibleWorktree() {
        var role = WorktreeEntry(path: "/repo/role", branch: "role")
        role.isPinned = true
        let task = WorktreeEntry(path: "/repo/task", branch: "task")
        var state = AppState(repos: [RepoEntry(path: "/repo", displayName: "Repo", worktrees: [role, task])])
        let binding = Binding(get: { state }, set: { state = $0 })
        let stats = WorktreeStatsStore()
        func set(_ enabled: Bool, _ path: String, repo: String = "/repo") -> Bool {
            GrafttyApp.setAutoTracking(enabled, repositoryID: repo, worktreeID: path, appState: binding, statsStore: stats)
        }
        #expect(set(true, role.path))
        #expect(state.worktree(forPath: role.path)?.autoTrackEnabled == true)
        #expect(set(false, role.path))
        #expect(state.worktree(forPath: role.path)?.autoTrackEnabled == false)
        #expect(!set(true, task.path))
        #expect(!set(true, role.path, repo: "/other"))
    }

    @Test func staleMenuCannotEnableTrackingOnUnpinnedAgent() {
        var role = WorktreeEntry(path: "/repo/role", branch: "role")
        role.isPinned = true
        var repos = [RepoEntry(path: "/repo", displayName: "Repo", worktrees: [role])]
        #expect(GitAutoTracking.setEnabled(true, worktreeID: role.id, in: &repos))
        #expect(repos[0].worktrees[0].autoTrackEnabled)
        repos[0].worktrees[0].isPinned = false
        #expect(!GitAutoTracking.setEnabled(true, worktreeID: role.id, in: &repos))
    }
}
