import Foundation
import GrafttyCommandUI
import GrafttyProtocol

@MainActor
enum MobilePaneAttention {
    static func openTarget(for context: SidebarWorktreeContext) -> SidebarActivityItem {
        context.pending.first ?? context.item
    }

    /// A legacy report can open the sole remaining pane without identifying it.
    /// Only an identified pane can take control on the user's behalf.
    static func canTakeControl(of resolvedPaneID: String?, for item: SidebarActivityItem) -> Bool {
        guard resolvedPaneID != nil else { return false }
        return item.paneID != nil || item.agentStop?.paneSlotID != nil
            || item.agentStop?.paneTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    static func pendingCount(worktrees: [WorktreePanes], currentWorktree: String?, navigation: SidebarNavigationState) -> Int {
        let pending = worktrees.filter { $0.path != currentWorktree && $0.state.hasOnDiskWorktree && !navigation.worktreeContext($0).pending.isEmpty }
        return Set(pending.map { SidebarProjection.projectID($0) + "\u{0}" + $0.path }).count
    }

    /// Pending worktrees in a terminal's Back list: its own host's rows other
    /// than the current worktree, and every other host's rows (IOS-4.73).
    /// Another host can have a worktree at the same path, so only the
    /// terminal's host's rows are matched against it.
    static func pendingCount(hostRows: [WorktreePanes], otherHostRows: [WorktreePanes], currentWorktree: String?,
                             navigation: SidebarNavigationState) -> Int {
        pendingCount(worktrees: hostRows.filter { $0.path != currentWorktree } + otherHostRows,
                     currentWorktree: nil, navigation: navigation)
    }

    static func displayedWorktrees(_ worktrees: [WorktreePanes]) -> [WorktreePanes] {
        WorktreePickerGrouping.regions(worktrees, searching: false).flatMap { region in
            region.groups.flatMap {
                SidebarWorktreeReportOrder.displayedWorktrees($0.worktrees,
                    section: region.sidebarSection)
            }
        }
    }

    @discardableResult
    static func open(worktrees: [WorktreePanes], projects: [SidebarProject], navigation: SidebarNavigationState,
                     session: MobileWorktreeListSession, currentWorktree: String? = nil,
                     isCurrent: (WorktreePanes) -> Bool = { _ in true }) -> SidebarActivityItem? {
        let otherWorktrees = displayedWorktrees(worktrees)
        guard let item = navigation.nextPendingWorktree(in: otherWorktrees, projectID: nil, after: currentWorktree,
                                                        isCurrent: isCurrent),
              projects.contains(where: { $0.id == item.projectID }) else { return nil }
        navigation.showProject(item.projectID)
        navigation.rememberedWorktrees[item.projectID] = item.worktreeID
        session.pendingRoute = item
        return item
    }
}
