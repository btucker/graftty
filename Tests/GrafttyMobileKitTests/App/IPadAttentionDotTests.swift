#if canImport(UIKit)
import Foundation
import GrafttyProtocol
@testable import GrafttyMobileKit
import Testing

@MainActor
struct IPadAttentionDotTests {
    @Test("@spec IPAD-1.42: When the user taps the collapsed-sidebar attention dot, the application shall route to the next pending worktree across every live paired host, the same hosts the dot reflects, rather than only the selected host's worktrees.")
    func tapRoutesToPendingWorktreeOnAnotherHost() {
        let appState = MobileAppModel(defaults: UserDefaults(suiteName: "IPadAttentionDotTests-\(UUID().uuidString)")!)
        let selectedHostRow = row("current", project: "studio-project", pending: false)
        let otherHostRow = row("waiting", project: "laptop-project", pending: true)
        appState.latestWorktrees = [selectedHostRow]
        appState.selectedWorktreePath = selectedHostRow.path

        let item = IPadRootLayout.openNextPendingWorktree(appState: appState, liveRows: [selectedHostRow, otherHostRow],
                                                          hostID: { _ in nil })

        #expect(item?.worktreeID == otherHostRow.path)
        #expect(item?.projectID == "laptop-project")
        #expect(appState.worktreeList.pendingRoute?.worktreeID == otherHostRow.path)
    }

    @Test("@spec IPAD-1.43: When the user taps the collapsed-sidebar attention dot while a worktree is selected, the application shall continue after the selected host's row, even when another host has a worktree at the same path.")
    func tapContinuesAfterTheSelectedHostsRow() {
        let appState = MobileAppModel(defaults: UserDefaults(suiteName: "IPadAttentionDotTests-\(UUID().uuidString)")!)
        let first = UUID(), second = UUID()
        let firstHostApp = row("app", project: "first-project", pending: true)
        let selected = row("app", project: "second-project", pending: true)
        let next = row("next", project: "third-project", pending: true)
        let hosts = ["first-project": first, "second-project": second, "third-project": first]
        appState.select(hostID: second, worktreePath: selected.path, paneID: nil)

        let item = IPadRootLayout.openNextPendingWorktree(appState: appState, liveRows: [firstHostApp, selected, next],
                                                          hostID: { hosts[SidebarProjection.projectID($0)] })

        #expect(item?.worktreeID == next.path)
        #expect(item?.projectID == "third-project")
    }

    private func row(_ name: String, project: String, pending: Bool) -> WorktreePanes {
        WorktreePanes(path: "/\(name)", displayName: name, repoDisplayName: project, displayBranch: name,
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
            sidebar: .init(id: name, projectID: project, unseenAgentStop: pending
                ? .init(agentName: "Codex", stoppedAt: Date(timeIntervalSince1970: 100),
                    recap: .init(title: "Check", completed: "Done", next: "Review", need: "Which device?")) : nil))
    }
}
#endif
