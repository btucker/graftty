#if canImport(UIKit)
import GrafttyCommandUI
import GrafttyProtocol
import SwiftUI

/// The terminal's Back button and its pending count, which reads every
/// live host's rows from the shared feed in this small view.
struct TerminalBackControl: View {
    @Environment(\.multiHostFeed) private var feed
    let step: SessionStep
    let hostRows: [WorktreePanes]
    let navigation: SidebarNavigationState?
    let showsProjectRail: Bool
    let entries: [MobileRecentPanes.Entry]
    let back: () -> Void
    let open: (MobileRecentPanes.Entry) -> Void

    var body: some View {
        MobileTerminalBackButton(accessibilityLabel: accessibilityLabel, pendingCount: pendingCount,
                                 entries: entries, back: back, open: open)
    }

    var accessibilityLabel: String {
        let count = pendingCount
        guard count > 0 else { return "Back to worktrees" }
        return "Back to worktrees, \(count) pending \(count == 1 ? "worktree" : "worktrees")"
    }

    private var pendingCount: Int {
        guard let navigation else { return 0 }
        let current = step.worktreePath ?? hostRows.first {
            $0.layout?.leaves.contains { $0.sessionName == step.sessionName } == true
        }?.path
        let projectID = showsProjectRail ? step.worktreeProject?.id : nil
        // With the rail, Back opens the merged project, whose rows can come
        // from every host that has a checkout of it.
        let merged = projectID == nil ? nil : feed?.state.merged(localDeviceID: nil)
        let destination = projectID.map { merged?.selectedProjectID(for: $0) ?? $0 }
        func listed(_ row: WorktreePanes) -> Bool {
            if !navigation.query.isEmpty {
                return navigation.worktreeContext(row).matches(query: navigation.query)
            }
            guard let destination else { return true }
            let member = SidebarProjection.projectID(row)
            return (merged?.mergedID(forMember: member) ?? member) == destination
        }
        // Back's list shows every live host's worktrees, not only this terminal's host.
        let otherHostRows = feed.map { feed in
            feed.state.liveRows.filter { feed.state.hostID(for: $0) != step.host.id }
        } ?? []
        return MobilePaneAttention.pendingCount(hostRows: hostRows.filter(listed),
            otherHostRows: otherHostRows.filter(listed), currentWorktree: current, navigation: navigation)
    }
}
#endif
