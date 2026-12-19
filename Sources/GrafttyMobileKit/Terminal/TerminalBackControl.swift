#if canImport(UIKit)
import GrafttyCommandUI
import GrafttyProtocol
import GrafttyRemoteClient
import SwiftUI

/// The terminal's Back button and its pending count, which reads every
/// live host's rows from the shared feed in this small view.
struct TerminalBackControl: View {
    private struct CountInputs: Equatable {
        let feed: MultiHostFeedState?
        let hostRows: [WorktreePanes]
        let step: SessionStep
        let showsProjectRail: Bool
        let query: String
        let attention: UUID
    }

    @Environment(\.multiHostFeed) private var feed
    @State private var feedCount: Int?
    @State private var counts = SidebarProjectionCache<CountInputs, Int>()
    let step: SessionStep
    let hostRows: [WorktreePanes]
    let navigation: SidebarNavigationState?
    let showsProjectRail: Bool
    let entries: [MobileRecentPanes.Entry]
    let back: () -> Void
    let open: (MobileRecentPanes.Entry) -> Void

    var body: some View {
        let count = feed == nil ? pendingCount(in: nil) : feedCount ?? 0
        MobileTerminalBackButton(accessibilityLabel: label(for: count), pendingCount: count,
                                 entries: entries, back: back, open: open)
            .modifier(FollowsFeed(isFollowing: navigation != nil, read: { pendingCount(in: $0.state) },
                                  apply: { feedCount = $0 }))
    }

    var hostAccessibilityLabel: String {
        label(for: navigation.map { pendingCount(navigation: $0, feedState: nil) } ?? 0)
    }

    private func label(for count: Int) -> String {
        guard count > 0 else { return "Back to worktrees" }
        return "Back to worktrees, \(count) pending \(count == 1 ? "worktree" : "worktrees")"
    }

    private func pendingCount(in feedState: MultiHostFeedState?) -> Int {
        guard let navigation else { return 0 }
        // Keyboard layout can evaluate this control repeatedly in one UIKit
        // transaction. Merge and count only when the Back list changes.
        let inputs = CountInputs(feed: feedState, hostRows: hostRows, step: step, showsProjectRail: showsProjectRail,
                                 query: navigation.query, attention: navigation.contextVersion)
        return counts.value(for: inputs) { pendingCount(navigation: navigation, feedState: feedState) }
    }

    private func pendingCount(navigation: SidebarNavigationState, feedState: MultiHostFeedState?) -> Int {
        let current = step.worktreePath ?? hostRows.first {
            $0.layout?.leaves.contains { $0.sessionName == step.sessionName } == true
        }?.path
        let projectID = (showsProjectRail && !step.returnsToHome) ? step.worktreeProject?.id : nil
        // With the rail, Back opens the merged project, whose rows can come
        // from every host that has a checkout of it.
        let merged = projectID == nil || !navigation.query.isEmpty ? nil : feedState?.merged(localDeviceID: nil)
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
        let otherHostRows = feedState.map { state in
            state.liveRows.filter { state.hostID(for: $0) != step.host.id }
        } ?? []
        return MobilePaneAttention.pendingCount(hostRows: hostRows.filter(listed),
            otherHostRows: otherHostRows.filter(listed), currentWorktree: current, navigation: navigation)
    }
}
#endif
