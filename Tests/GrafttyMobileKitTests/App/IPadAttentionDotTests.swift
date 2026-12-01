#if canImport(UIKit)
import Foundation
import GrafttyProtocol
@testable import GrafttyMobileKit
import Testing

@MainActor
struct IPadAttentionDotTests {
    @Test("@spec IPAD-1.42: When the user taps the collapsed-sidebar attention dot, the application shall route to the next pending worktree across every live paired host, the same hosts the dot reflects, rather than only the selected host's worktrees.")
    func tapRoutesToPendingWorktreeOnAnotherHost() {
        let appState = IPadAppState(defaults: UserDefaults(suiteName: "IPadAttentionDotTests-\(UUID().uuidString)")!)
        defer { MobilePaneAttention.consumePendingRoute(for: appState.sidebarNavigation) }
        let selectedHostRow = row("current", project: "studio-project", pending: false)
        let otherHostRow = row("waiting", project: "laptop-project", pending: true)
        appState.latestWorktrees = [selectedHostRow]
        appState.selectedWorktreePath = selectedHostRow.path

        let item = IPadRootLayout.openNextPendingWorktree(appState: appState, liveRows: [selectedHostRow, otherHostRow])

        #expect(item?.worktreeID == otherHostRow.path)
        #expect(item?.projectID == "laptop-project")
        #expect(MobilePaneAttention.pendingRoute(for: appState.sidebarNavigation)?.worktreeID == otherHostRow.path)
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
