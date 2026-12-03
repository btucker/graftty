#if canImport(UIKit)
import GrafttyProtocol
import SwiftUI

/// @spec IPAD-1.24: While the iPad layout displays a paired host, the application shall apply the host's pushed panes-state frames to the shared worktree state from outside the split view's columns, so that state stays current while the sidebar list is off screen.
struct IPadWorktreeFeed: ViewModifier {
    let hostID: UUID?
    let feed: MultiHostFeed?
    let appState: MobileAppModel
    /// Runs after each applied frame, for the layout's pending pane mutations.
    let didApply: @MainActor ([WorktreePanes]) -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: feed?.selectionFrame(for: hostID), initial: true) {
                guard hostID == appState.selectedHostId, let frame = feed?.selectionFrame(for: hostID) else { return }
                IPadRootLayout.onWorktreeListChanged(appState: appState, list: frame.rows)
                didApply(frame.rows)
            }
    }
}
#endif
