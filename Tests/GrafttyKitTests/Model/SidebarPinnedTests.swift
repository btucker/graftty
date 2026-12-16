import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

@Suite("Sidebar Pinned Agents")
struct SidebarPinnedTests {
    // Exercise the persisted format so these tests also cover migration.
    private func member(_ name: String, state: WorktreeState = .closed) throws -> WorktreeEntry {
        let entry = WorktreeEntry(path: "/repo/.worktrees/\(name)", branch: name, state: state)
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: Any])
        json["isPinned"] = true
        return try JSONDecoder().decode(WorktreeEntry.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @Test("@spec LAYOUT-2.102: When worktree state is saved and restored, the application shall preserve explicit pin state and decode older linked worktrees as temporary worktrees.")
    func membershipPersists() throws {
        let pinned = try member("architect")
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(pinned)) as? [String: Any])
        #expect(json["isPinned"] as? Bool == true)

        let legacy = """
        {"id":"\(UUID())","path":"/repo/.worktrees/fix","branch":"fix","state":"closed","splitTree":{"root":null}}
        """
        let task = try JSONDecoder().decode(WorktreeEntry.self, from: Data(legacy.utf8))
        let taskJSON = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(task)) as? [String: Any])
        #expect(taskJSON["isPinned"] as? Bool == false)
    }

    @Test("@spec LAYOUT-2.103: While the sidebar displays a repository, the application shall show its pinned agents as tiles above its temporary worktrees, put the default-branch checkout first among the tiles, and preserve manual pinned order even when temporary worktrees use recent activity order.")
    func pinnedPrecedesTemporaryWorktreesInStableOrder() throws {
        let main = WorktreeEntry(path: "/repo", branch: "main")
        var architect = try member("architect")
        var qa = try member("qa")
        var taskA = WorktreeEntry(path: "/repo/.worktrees/a", branch: "a")
        var taskB = WorktreeEntry(path: "/repo/.worktrees/b", branch: "b")
        architect.attention = Attention(text: "Review", timestamp: Date(timeIntervalSince1970: 400))
        qa.attention = Attention(text: "Test", timestamp: Date(timeIntervalSince1970: 500))
        taskA.attention = Attention(text: "A", timestamp: Date(timeIntervalSince1970: 100))
        taskB.attention = Attention(text: "B", timestamp: Date(timeIntervalSince1970: 200))
        let repo = RepoEntry(path: "/repo", displayName: "repo", worktrees: [architect, taskA, main, qa, taskB])
        #expect(SidebarHostNavigation.displayedWorktrees(in: repo).map(\.branch) == ["main", "architect", "qa", "b", "a"])
        #expect(repo.worktrees.map(\.branch) == ["architect", "a", "main", "qa", "b"])
    }

    @Test func defaultBranchLabelAndPlacementAreIndependentOfItsName() {
        let home = WorktreeEntry(path: "/repo", branch: "local-experiment")
        let task = WorktreeEntry(path: "/repo/.worktrees/fix", branch: "fix")
        let repo = RepoEntry(path: "/repo", displayName: "repo", worktrees: [home, task], defaultBranchHint: "trunk")
        #expect(SidebarHostNavigation.displayedWorktrees(in: repo).map(\.id) == [home.id, task.id])
        #expect(SidebarWorktreeLabel.text(for: home, inRepoAtPath: repo.path,
            siblingPaths: repo.worktrees.map(\.path), defaultBranch: repo.defaultBranchHint) == "trunk")
    }

    @Test("@spec LAYOUT-2.104: When a worktree is reordered in the sidebar, the application shall constrain the move to siblings within the same temporary or pinned section, allowing manual pinned moves while temporary worktrees use recent activity order.")
    func reordersStayWithinSections() throws {
        let pinnedA = try member("architect")
        let pinnedB = try member("qa")
        let task = WorktreeEntry(path: "/repo/.worktrees/fix", branch: "fix")
        var repo = RepoEntry(path: "/repo", displayName: "repo", worktrees: [pinnedA, task, pinnedB])
        var state = AppState(repos: [repo])
        #expect(!SidebarHostNavigation.moveWorktree(in: &state, repositoryID: repo.path,
            worktreeID: task.path, relativeTo: pinnedA.path, after: false))
        #expect(state.repos[0].worktrees == repo.worktrees)
        repo.worktreeOrderMode = .recentActivity
        state.repos = [repo]
        #expect(SidebarHostNavigation.moveWorktree(in: &state, repositoryID: repo.path,
            worktreeID: pinnedB.path, relativeTo: pinnedA.path, after: false))
        #expect(state.repos[0].worktrees.map(\.branch) == ["qa", "fix", "architect"])
    }

    @Test func linkedPinnedMoveAfterDefaultBranchKeepsItFirst() throws {
        let home = WorktreeEntry(path: "/repo", branch: "trunk")
        let architect = WorktreeEntry(path: "/repo/.worktrees/architect", branch: "architect")
        let qa = try member("qa")
        let task = WorktreeEntry(path: "/repo/.worktrees/fix", branch: "fix")
        var repo = RepoEntry(path: "/repo", displayName: "repo", worktrees: [architect, task, home, qa])
        repo.worktreeOrderMode = .recentActivity
        var state = AppState(repos: [repo])
        #expect(SidebarHostNavigation.setPinned(true, worktreeID: architect.id, in: &state.repos))
        #expect(!SidebarHostNavigation.moveWorktree(in: &state, repositoryID: repo.path,
            worktreeID: home.path, relativeTo: qa.path, after: true))
        #expect(!SidebarHostNavigation.moveWorktree(in: &state, repositoryID: repo.path,
            worktreeID: qa.path, relativeTo: home.path, after: false))
        #expect(!SidebarHostNavigation.moveWorktree(in: &state, repositoryID: repo.path,
            worktreeID: task.path, relativeTo: home.path, after: true))
        #expect(SidebarHostNavigation.moveWorktree(in: &state, repositoryID: repo.path,
            worktreeID: qa.path, relativeTo: home.path, after: true))
        #expect(SidebarHostNavigation.displayedWorktrees(in: state.repos[0]).map(\.id)
            == [home.id, qa.id, architect.id, task.id])
    }

    @Test("@spec LAYOUT-2.105: If a pinned worktree becomes stale, then the application shall retain its sidebar entry until the user explicitly dismisses it or removes its pin.")
    func stalePinnedIsRetained() throws {
        var pinned = try member("architect", state: .stale)
        let now = Date(timeIntervalSince1970: 10_000)
        pinned.staleSince = now.addingTimeInterval(-7_200)
        let task = WorktreeEntry(path: "/repo/.worktrees/fix", branch: "fix", state: .stale, staleSince: pinned.staleSince)
        let home = WorktreeEntry(path: "/repo", branch: "trunk", state: .stale, staleSince: pinned.staleSince)
        let state = AppState(repos: [RepoEntry(path: "/repo", displayName: "repo", worktrees: [pinned, task, home])])
        #expect(StaleWorktreeAutoDismissPolicy.expiredWorktreeIDs(in: state, now: now) == [task.id])
    }

    @Test("@spec LAYOUT-2.107: When a context menu or CLI changes an eligible worktree's pin state, the application shall change only its explicit pin state, preserving its identity, panes, and instructions and excluding the main checkout and in-flight worktrees.")
    func membershipChangesPreserveWorkspace() throws {
        let main = WorktreeEntry(path: "/repo", branch: "main")
        var task = WorktreeEntry(path: "/repo/.worktrees/fix", branch: "fix", state: .running,
            splitTree: SplitTree(root: .leaf(PaneSlotID())))
        _ = task.ensurePaneSession(for: task.splitTree.allLeaves[0])
        let creating = WorktreeEntry(path: "/repo/.worktrees/new", branch: "new", state: .creating)
        var repos = [RepoEntry(path: "/repo", displayName: "repo", worktrees: [main, task, creating])]
        #expect(!SidebarHostNavigation.setPinned(true, worktreeID: main.id, in: &repos))
        #expect(!SidebarHostNavigation.setPinned(true, worktreeID: creating.id, in: &repos))
        #expect(SidebarHostNavigation.setPinned(true, worktreeID: task.id, in: &repos))
        var expected = task
        expected.isPinned = true
        #expect(repos[0].worktrees[1] == expected)
        repos[0].worktrees[1].prepareForStop()
        #expect(repos[0].worktrees[1].isPinned)
        let saved = try JSONEncoder().encode(AppState(repos: repos))
        repos = try JSONDecoder().decode(AppState.self, from: saved).repos
        #expect(SidebarHostNavigation.setPinned(false, worktreeID: task.id, in: &repos))
        #expect(repos[0].worktrees[1].path == task.path)
        #expect(repos[0].worktrees[1].splitTree == task.splitTree)
        #expect(!repos[0].worktrees[1].isPinned)
    }

    @Test func reconciliationPreservesPinnedOrderAndState() throws {
        let architect = try member("architect")
        let qa = try member("qa")
        let result = WorktreeReconciler.reconcile(existing: [architect, qa], discovered: [
            DiscoveredWorktree(path: qa.path, branch: "new-qa-branch")
        ])
        #expect(result.merged.map(\.id) == [architect.id, qa.id])
        #expect(result.merged.allSatisfy { $0.isPinned })
        #expect(result.merged[0].state == .stale)
        #expect(result.merged[1].branch == "new-qa-branch")
    }

    @Test("@spec LAYOUT-2.108: When a host publishes sidebar metadata, the application shall include explicit pin state for remote clients while accepting older metadata without it.")
    func remoteMetadataPreservesMembership() throws {
        let pinned = try member("architect")
        let metadata = SidebarHostNavigation.metadata(for: pinned, projectID: "project", folders: [])
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(metadata)) as? [String: Any])
        #expect(json["isPinned"] as? Bool == true)
        var remoteJSON = json
        remoteJSON["isPinned"] = true
        let decoded = try JSONDecoder().decode(SidebarWorktreeMetadata.self,
            from: JSONSerialization.data(withJSONObject: remoteJSON))
        let roundTrip = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: Any])
        #expect(roundTrip["isPinned"] as? Bool == true)
        let old = try JSONDecoder().decode(SidebarWorktreeMetadata.self, from: Data(#"{"id":"wt","projectID":"p","folders":[]}"#.utf8))
        #expect(old.id == "wt")
        #expect(old.isPinned == nil)
    }

    @Test func publishedFoldersStayWithinSections() throws {
        let pinned = try member("research/architect")
        let task = WorktreeEntry(path: "/repo/.worktrees/research/fix", branch: "research/fix")
        let repo = RepoEntry(path: "/repo", displayName: "repo", worktrees: [pinned, task])
        // Each section has one worktree, so neither should acquire a folder
        // merely because its sibling in the other section shares a prefix.
        #expect(SidebarHostNavigation.folderAncestry(in: repo).values.allSatisfy { $0.isEmpty })
    }

    @Test func setWorktreePinnedSetsRankAndUnpinsSafely() throws {
        let main = WorktreeEntry(path: "/repo", branch: "main")
        var task = WorktreeEntry(path: "/repo/.worktrees/task", branch: "task", state: .running,
            splitTree: SplitTree(root: .leaf(PaneSlotID())))
        _ = task.ensurePaneSession(for: task.splitTree.allLeaves[0])
        var stalePinned = try member("stale-role", state: .stale)
        stalePinned.pinnedRank = "b"
        let staleTask = WorktreeEntry(path: "/repo/.worktrees/stale-task", branch: "stale-task", state: .stale)
        let creating = WorktreeEntry(path: "/repo/.worktrees/creating", branch: "creating", state: .creating)
        var state = AppState(repos: [RepoEntry(path: "/repo", displayName: "repo",
            worktrees: [main, task, stalePinned, staleTask, creating])])

        // Invalid rank or ineligible sources fail without mutating state.
        let before = state
        #expect(!SidebarHostNavigation.setWorktreePinned(true, repositoryID: "/repo", worktreeID: task.path, rank: "bad rank", in: &state))
        #expect(!SidebarHostNavigation.setWorktreePinned(true, repositoryID: "/repo", worktreeID: staleTask.path, rank: "a", in: &state))
        #expect(!SidebarHostNavigation.setWorktreePinned(true, repositoryID: "/repo", worktreeID: creating.path, rank: "a", in: &state))
        #expect(!SidebarHostNavigation.setWorktreePinned(false, repositoryID: "/repo", worktreeID: main.path, in: &state))
        #expect(state == before)

        // Pinning with an explicit rank preserves workspace and places the worktree by rank.
        #expect(SidebarHostNavigation.setWorktreePinned(true, repositoryID: "/repo", worktreeID: task.path, rank: "a", in: &state))
        let pinnedTask = try #require(state.worktree(forPath: task.path))
        #expect(pinnedTask.isPinned)
        #expect(pinnedTask.pinnedRank == "a")
        #expect(pinnedTask.splitTree == task.splitTree)
        #expect(SidebarHostNavigation.displayedWorktrees(in: state.repos[0]).prefix(3).map(\.id)
            == [main.id, task.id, stalePinned.id])

        // Unpinning clears pin state and rank while preserving workspace, including for stale pinned worktrees.
        #expect(SidebarHostNavigation.unpinWorktree(in: &state, repositoryID: "/repo", worktreeID: task.path))
        let unpinnedTask = try #require(state.worktree(forPath: task.path))
        #expect(!unpinnedTask.isPinned)
        #expect(unpinnedTask.pinnedRank == nil)
        #expect(unpinnedTask.splitTree == task.splitTree)
        #expect(!SidebarHostNavigation.unpinWorktree(in: &state, repositoryID: "/repo", worktreeID: task.path))
        #expect(SidebarHostNavigation.unpinWorktree(in: &state, repositoryID: "/repo", worktreeID: stalePinned.path))
        #expect(state.worktree(forPath: stalePinned.path)?.isPinned == false)
        #expect(state.worktree(forPath: stalePinned.path)?.pinnedRank == nil)
    }
}
