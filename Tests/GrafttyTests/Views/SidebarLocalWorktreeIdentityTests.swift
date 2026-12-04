import Testing
import GrafttyKit
import GrafttyProtocol
@testable import Graftty

@MainActor
struct SidebarLocalWorktreeIdentityTests {
    @Test("@spec PERF-1.66: When the Mac projects the selected local worktree after the sidebar, the application shall reuse the sidebar's metadata and row caches.")
    func selectedRowReusesSidebarProjection() throws {
        let worktree = WorktreeEntry(path: "/repo/.worktrees/topic", branch: "topic")
        let state = AppState(repos: [.init(path: "/repo", displayName: "Repo", worktrees: [worktree])])
        let owner = WorktreeOrigin(deviceID: .init(value: "local"), deviceLabel: "Mac", relayDepth: 0)
        var metadataBuilds = 0, rowBuilds = 0
        let metadata = SidebarLocalWorktreeMetadataCache { repo, branch in
            metadataBuilds += 1
            return SidebarLocalWorktreeMetadata(repo: repo, defaultBranch: branch)
        }
        let rows = SidebarLocalWorktreeRowCache { wt, repo, owner, name, titles, liveness, badge, folders in
            rowBuilds += 1
            return sidebarLocalWorktree(wt, repo: repo, owner: owner, displayName: name,
                                       titles: titles, liveness: liveness, prBadge: badge, folders: folders)
        }
        func selected() -> WorktreePanes? {
            sidebarLocalWorktree(atPath: worktree.path, state: state, owner: owner,
                                 titles: [:], liveness: [:], prBadge: nil, metadataCache: metadata, rowCache: rows)
        }
        let row = try #require(selected())
        #expect(metadataBuilds == 1 && rowBuilds == 1)
        #expect(sidebarLocalWorktrees(state: state, owner: owner, titles: [:], liveness: [:],
                                      metadataCache: metadata, rowCache: rows) == [row])
        #expect(selected() == row)
        #expect(metadataBuilds == 1 && rowBuilds == 1)
    }

    @Test func localSnapshotUsesWorktreeLabelAndKeepsBranchSeparate() throws {
        let worktree = WorktreeEntry(path: "/repo/.worktrees/research/lead", branch: "feature/different")
        let state = AppState(repos: [.init(path: "/repo", displayName: "Repo", worktrees: [worktree])])
        let owner = WorktreeOrigin(deviceID: .init(value: "local"), deviceLabel: "Mac", relayDepth: 0)
        let row = try #require(sidebarLocalWorktrees(state: state, owner: owner, titles: [:], liveness: [:]).first)
        #expect(row.displayName == "research/lead")
        #expect(row.displayBranch == "feature/different")
    }

    @Test(arguments: [nil, "master"] as [String?])
    func mainCheckoutUsesResolvedDefaultBranch(hint: String?) throws {
        let worktree = WorktreeEntry(path: "/repo", branch: "trunk")
        let state = AppState(repos: [.init(path: "/repo", displayName: "Repo", worktrees: [worktree], defaultBranchHint: hint)])
        let owner = WorktreeOrigin(deviceID: .init(value: "local"), deviceLabel: "Mac", relayDepth: 0)
        let row = try #require(sidebarLocalWorktrees(state: state, owner: owner, titles: [:], liveness: [:],
            defaultBranch: { _ in "trunk" }).first)
        #expect(row.displayName == "trunk")
        #expect(row.displayBranch == "trunk")
    }
}
