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
/// width, the application shall set `MobileAppModel.focusedPaneId` to
/// that leaf's `sessionName` without pushing a new navigation stack
/// frame.
@Observable
@MainActor
public final class MobileAppModel {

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
    /// The Chat or Terminal mode and its terminal visits, shared by every window.
    let agentViews: AgentViewStore
    /// Names this window in `AgentViewStore.setStage`.
    private let agentStageOwner = UUID()
    /// The screen whose agents are on this window's stage.
    @ObservationIgnored private var stageScreen: UUID?
    /// The width whose layout the window shows, or nil without a root view.
    @ObservationIgnored var sizeClass: UserInterfaceSizeClass?
    /// The notice this window's own change of mode published. Other windows leave it out.
    private(set) var agentViewNoticeID: UUID?
    public var navigationWindowWidth: Double = 1100
    public var selectedWorktreePath: String?
    public var focusedPaneId: String?
    /// IPAD-1.32: toolbar back/forward through visited worktrees.
    var worktreeHistory = NavigationHistory<String>()
    public var latestWorktrees: [WorktreePanes] = []
    /// Shared by the iPhone Projects list and each pushed project list.
    let worktreeList = MobileWorktreeListSession()
    /// Command+Up and Command+Down in this window's iPad sidebar. Here rather than
    /// in the layout so notifications and links can cancel a row waiting to open.
    var stepController = SidebarStepController()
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

    /// Sidebar/detail visibility for the iPad split view.
    /// In-memory only — a fresh launch always lands on both columns
    /// visible; user-driven hide/show during a session lives here so the
    /// binding survives view-tree rebuilds.
    public var columnVisibility: NavigationSplitViewVisibility = .all

    public var sidebarWidth: Double {
        didSet {
            guard oldValue != sidebarWidth else { return }
            defaults.set(sidebarWidth, forKey: Keys.sidebarWidth)
        }
    }

    public var theme: GhosttyThemeColors

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard, agentViews: AgentViewStore? = nil) {
        self.defaults = defaults
        self.agentViews = agentViews ?? .shared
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

    /// The selected worktree while its stage is on screen, rather than its
    /// creation progress or the notice that its folder is gone.
    private var stagedWorktree: (hostID: UUID, worktree: WorktreePanes)? {
        guard let hostID = selectedHostId, let path = selectedWorktreePath,
              let worktree = latestWorktrees.first(where: { $0.path == path }), worktree.showsStage else { return nil }
        return (hostID, worktree)
    }

    /// The agents and shells this window's stage shows.
    var tabsOnStage: Set<AgentTabKey> {
        guard let (hostID, worktree) = stagedWorktree else { return [] }
        let layout = workspaceStore.layout(hostID: hostID, worktree: worktree)
        return Set(layout.sessions.filter(layout.isOnStage).map {
            AgentTabKey(hostID: hostID, worktreePath: worktree.path, session: $0)
        })
    }

    func putOnStage(_ tabs: Set<AgentTabKey>, by screen: UUID) {
        stageScreen = screen
        agentViews.setStage(tabs, owner: agentStageOwner)
    }

    /// Does nothing once another screen has put its agents on stage, or while the
    /// layout for the window's new width has yet to: a screen's removal can be
    /// reported before or after the next one appears.
    func leaveStage(_ screen: UUID, of layout: UserInterfaceSizeClass) {
        if stageScreen == screen, sizeClass == nil || sizeClass == layout { clearStage() }
    }

    func clearStage() {
        stageScreen = nil
        agentViews.setStage([], owner: agentStageOwner)
    }

    func closeStage() {
        stageScreen = nil
        agentViews.setStage(nil, owner: agentStageOwner)
    }

    /// Starts a visit to the terminal of an agent this window is about to open,
    /// so that the agent never shows its Chat first.
    func visitTerminal(_ session: String, hostID: UUID, worktree: WorktreePanes, reason: AgentTerminalVisit.Reason) {
        agentViews.visit(.init(hostID: hostID, worktreePath: worktree.path, session: session),
                         reason: reason, needsInput: reason == .prompt, opening: agentStageOwner)
    }

    /// Changes the mode for every agent. Selecting a pane would also clear its
    /// notifications, so this selects nothing.
    func flipAgentView() {
        agentViews.flip(focusedAgentHasChat: focusedAgentHasChat)
        agentViewNoticeID = agentViews.notice?.id
    }

    /// A page with nothing in focus counts as having Chat, so the notice does
    /// not speak of an agent that is not there.
    private var focusedAgentHasChat: Bool {
        guard let (hostID, worktree) = stagedWorktree, let session = focusedPaneId else { return true }
        return worktree.offersChat(session, in: workspaceStore.layout(hostID: hostID, worktree: worktree))
    }

    /// Every window shares the mode, but only the one that changed it says so.
    /// True with no notice, so the next one can fade in.
    var showsAgentViewNotice: Bool { agentViews.notice.map { $0.id == agentViewNoticeID } ?? true }

    /// Whether choosing the pane should give its terminal the keyboard. An
    /// agent showing Chat has no terminal on screen.
    func showsTerminal(_ session: String?, hostID: UUID?, worktree: WorktreePanes) -> Bool {
        guard let session, let hostID else { return true }
        return !worktree.showsChat(.init(hostID: hostID, worktreePath: worktree.path, session: session),
                                   views: agentViews.state, in: workspaceStore.layout(hostID: hostID, worktree: worktree))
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
        if let worktreePath, let row = latestWorktrees.first(where: { $0.path == worktreePath }) {
            sidebarNavigation.recordOpened(MergedWorktreeList.identity(row))
        }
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
