#if canImport(UIKit)
import Foundation
import Observation
import SwiftUI
import GrafttyProtocol
import GrafttyCommandUI
import GrafttyRemoteClient

/// Observable selection state for the iPad regular-width layout.
/// `selectedHostId`, `sidebarWidth`, `recentPanes`, and `sidebarNavigation`
/// persist to the injected `UserDefaults` (IPAD-1.30);
/// `selectedWorktreePath`, `focusedPaneId`, and `theme` are in-memory
/// only — they're cheap to re-derive on launch from the persisted
/// host + a fresh worktrees fetch.
///
/// Owned at `RootView` level so values survive size-class transitions
/// (Split View resize from regular → compact and back).
///
/// @spec IPAD-7.2
/// When `horizontalSizeClass` transitions between `.regular` and
/// `.compact`, the application shall preserve `selectedHostId`,
/// `selectedWorktreePath`, and `focusedPaneId` so the user lands on
/// the equivalent leaf in the new layout.
///
/// @spec IPAD-1.4
/// When the user opens a pane from an attention request at iPad regular
/// width, the application shall set `IPadAppState.focusedPaneId` to
/// that leaf's `sessionName` without pushing a new navigation stack
/// frame.
@Observable
@MainActor
public final class IPadAppState {

    public var selectedHostId: UUID? {
        didSet {
            guard oldValue != selectedHostId else { return }
            if let id = selectedHostId {
                defaults.set(id.uuidString, forKey: Keys.selectedHostId)
            } else {
                defaults.removeObject(forKey: Keys.selectedHostId)
            }
        }
    }

    public var sidebarNavigation: SidebarNavigationState
    let recentPanes: MobileRecentPanes
    let workspaceStore: MobileWorkspaceStore
    public var navigationWindowWidth: Double = 1100
    public var selectedWorktreePath: String?
    public var focusedPaneId: String?
    /// IPAD-1.32: toolbar back/forward through visited worktrees.
    var worktreeHistory = NavigationHistory<String>()
    public var latestWorktrees: [WorktreePanes] = []
    /// Shared by the iPhone Projects list and each pushed project list.
    let worktreeList = MobileWorktreeListSession()
    /// Preserve the compact picker across layout changes before iPad data loads.
    /// A different selected project invalidates this fallback; host switches clear it.
    var worktreePickerProject: SidebarProject?
    public private(set) var focusRequestCount: Int = 0
    /// How much of `focusRequestCount` has been honored with a successful
    /// keyboard focus. Lives here — the same scope as the counter — so a
    /// recreated detail view sees zero pending requests instead of
    /// replaying honored ones (IPAD-8.9).
    public private(set) var consumedFocusRequestCount: Int = 0

    public var pendingFocusRequests: Int {
        max(0, focusRequestCount - consumedFocusRequestCount)
    }

    public func consumeFocusRequests() {
        consumedFocusRequestCount = focusRequestCount
    }

    /// Sidebar/detail visibility for the iPad NavigationSplitView.
    /// In-memory only — a fresh launch always lands on both columns
    /// visible; user-driven hide/show during a session lives here so the
    /// binding survives view-tree rebuilds.
    public var columnVisibility: NavigationSplitViewVisibility = .all

    /// Cached `true` iff any worktree (or any pane leaf) in the most
    /// recent authenticated panes-state snapshot has a non-nil
    /// `attentionText`. Maintained by `IPadRootLayout
    /// .onWorktreeListChanged`. The detail-column toolbar reads this
    /// to decide whether to show an attention dot beside the system
    /// sidebar-toggle button while `columnVisibility != .all`
    /// (IPAD-1.11).
    public var anyWorktreeHasAttention: Bool = false

    public var sidebarWidth: Double {
        didSet {
            guard oldValue != sidebarWidth else { return }
            defaults.set(sidebarWidth, forKey: Keys.sidebarWidth)
        }
    }

    public var theme: GhosttyThemeColors

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        recentPanes = MobileRecentPanes(defaults: defaults)
        workspaceStore = MobileWorkspaceStore(defaults: defaults)
        sidebarNavigation = SidebarNavigationState(prefix: "sidebar.mobile", defaults: defaults, collapsed: true)

        if let idString = defaults.string(forKey: Keys.selectedHostId),
           let id = UUID(uuidString: idString) {
            self.selectedHostId = id
        } else {
            self.selectedHostId = nil
        }

        self.selectedWorktreePath = nil
        self.focusedPaneId = nil

        let savedWidth = defaults.double(forKey: Keys.sidebarWidth)
        self.sidebarWidth = savedWidth > 0 ? savedWidth : 320

        self.theme = .fallback
    }

    public func requestActiveTerminal() {
        focusRequestCount &+= 1
    }

    /// Writes the selected host, worktree and pane together; pane moves
    /// within the selected worktree write `focusedPaneId` alone. Only a
    /// regular-width selection requests terminal focus: its detail column
    /// consumes `pendingFocusRequests`, while a compact terminal focuses
    /// itself and never consumes them, so a compact request would linger and
    /// summon the keyboard after a later regular-width transition (IPAD-8.10).
    func select(hostID: UUID?, worktreePath: String?, paneID: String?, requestsTerminalFocus: Bool = false) {
        selectedHostId = hostID
        selectedWorktreePath = worktreePath
        focusedPaneId = paneID
        if requestsTerminalFocus { requestActiveTerminal() }
    }

    private enum Keys {
        static let selectedHostId = "iPadAppState.selectedHostId"
        static let sidebarWidth = "iPadAppState.sidebarWidth"
    }

    // Per-host `RemoteHostConnection`s live in `RemoteConnectionCoordinator`
    // (negotiate-on-demand, in-flight dedup, eviction), not here — `RootView`
    // owns the coordinator and provides it to both size classes through
    // `\.remoteConnectionCoordinator`. This type owns only sidebar/detail
    // selection and layout state.
}
#endif
