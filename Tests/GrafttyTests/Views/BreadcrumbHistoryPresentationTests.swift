import AppKit
import SwiftUI
import Testing
import GrafttyKit
import GrafttyProtocol
@testable import Graftty

@Suite("Breadcrumb history presentation")
struct BreadcrumbHistoryPresentationTests {
    @MainActor
    @Test("@spec LAYOUT-1.19: When the Mac breadcrumb renders an unchanged local selection and recent history, the application shall reuse their repository labels and update them when the worktrees or default branch change.")
    func localSelectionAndHistoryShareLabels() throws {
        let home = WorktreeEntry(path: "/project", branch: "topic")
        let linked = WorktreeEntry(path: "/project/.worktrees/feature", branch: "feature")
        var state = AppState(repos: [RepoEntry(path: home.path, displayName: "Project", worktrees: [home, linked])])
        let cache = LocalBreadcrumbCache()
        let metadata = SidebarLocalWorktreeMetadataCache()
        var requests = 0
        var branch = "main"
        var selection = home.id
        var visits: [WorktreeNavigationTarget] = [.local(linked.path), .local(home.path)]
        func render() -> LocalBreadcrumbCache.Rows {
            cache.rows(in: state, selectedID: selection, recent: visits,
                       defaultBranch: { _ in branch }, metadata: { repo, branch in
                requests += 1
                return metadata.metadata(for: repo, defaultBranch: branch)
            })
        }
        #expect(render().selectedName == "main")
        #expect(render().history.items { _, _ in nil }.map(\.worktreeName) == ["feature", "main"])
        #expect(requests == 1)
        branch = "trunk"
        #expect(render().selectedName == "trunk")
        #expect(requests == 2)
        selection = linked.id
        #expect(render().selectedName == "feature")
        visits.reverse()
        #expect(render().history.items { _, _ in nil }.map(\.path) == [home.path, linked.path])
        let mac = RemoteMacIdentity(id: .init(value: "mac"), fingerprint: try .init(rawBytes: Data(repeating: 1, count: 32)))
        let remote = BreadcrumbHistoryItem(target: .remote(mac, home.path), repoName: "Remote project",
            worktreeName: "remote", branchName: "topic", remoteMacName: "Mac")
        visits.insert(remote.target, at: 1)
        let mixed = render().history
        #expect(mixed.items { _, _ in remote }.map(\.target) == visits)
        #expect(mixed.items { _, _ in nil }.map(\.path) == [home.path, linked.path])
        state.repos[0].worktrees.removeLast()
        let afterRemoval = render()
        #expect(afterRemoval.selectedName == nil)
        #expect(afterRemoval.history.items { _, _ in nil }.map(\.path) == [home.path])
    }

    @MainActor
    @Test("@spec LAYOUT-1.11: When assistive technology focuses the breadcrumb button, the application shall expose the selected repository, worktree, and branch alongside the recent-worktrees action.")
    func accessibilityIncludesCurrentLocation() {
        let bar = BreadcrumbBar(repoName: "Graftty", worktreeDisplayName: "header-nav", worktreeEmoji: nil,
            worktreePath: "/repo/header-nav", branchName: "feature/header", isHomeCheckout: false,
            prInfo: nil, theme: .fallback,
            canGoBack: false, canGoForward: false, historyItems: [], currentTarget: .local("/repo/header-nav"),
            onGoBack: {}, onGoForward: {}, onSelectHistory: { _ in }, onRefreshPR: {})
        #expect(bar.currentLocationAccessibilityValue == "Graftty, header-nav, Branch feature/header")
        let empty = BreadcrumbBar(repoName: nil, worktreeDisplayName: nil, worktreeEmoji: nil,
            worktreePath: nil, branchName: nil, isHomeCheckout: false,
            prInfo: nil, theme: .fallback,
            canGoBack: false, canGoForward: false, historyItems: [], currentTarget: nil,
            onGoBack: {}, onGoForward: {}, onSelectHistory: { _ in }, onRefreshPR: {})
        #expect(empty.currentLocationAccessibilityValue.isEmpty)
    }

    @Test("Recent entries identify their repository, branch, and remote Mac")
    func menuTitles() {
        let local = BreadcrumbHistoryItem(target: .local("/repo/feature"), repoName: "repo",
            worktreeName: "feature", branchName: "feat/header", remoteMacName: nil)
        #expect(local.menuTitle == "repo / feature (feat/header)")
        #expect(local.path == "/repo/feature")
        let remote = BreadcrumbHistoryItem(target: local.target, repoName: local.repoName,
            worktreeName: local.worktreeName, branchName: local.branchName, remoteMacName: "Studio")
        #expect(remote.menuTitle == "repo / feature (feat/header) · Studio")
    }

    @MainActor
    @Test("Long breadcrumbs leave room for navigation in either sidebar state")
    func longBreadcrumbsStayBounded() {
        for sidebarHidden in [false, true] {
            let item = BreadcrumbHistoryItem(target: .local("/repo/feature"),
                repoName: String(repeating: "long-repository-", count: 8),
                worktreeName: String(repeating: "long-worktree-", count: 8),
                branchName: String(repeating: "long-branch-", count: 8), remoteMacName: nil)
            let bar = BreadcrumbBar(repoName: item.repoName, worktreeDisplayName: item.worktreeName, worktreeEmoji: nil,
                worktreePath: item.path, branchName: item.branchName, isHomeCheckout: false,
                prInfo: nil, theme: .fallback,
                canGoBack: true, canGoForward: false, historyItems: [item], currentTarget: item.target,
                onGoBack: {}, onGoForward: {}, onSelectHistory: { _ in }, onRefreshPR: {})
            // The header finds its place beside the sidebar when it is laid out.
            let sidebar: CGFloat = sidebarHidden ? 0 : 200
            let controller = NSHostingController(rootView: bar.padding(.leading, sidebar))
            controller.view.frame.size = CGSize(width: sidebar + 400, height: 44)
            controller.view.layoutSubtreeIfNeeded()
            let size = controller.sizeThatFits(in: CGSize(width: sidebar + 400, height: 1000))
            #expect(size.width <= sidebar + 400.5)
            #expect(size.height <= 44)
        }
    }
}
