#if canImport(UIKit)
import Foundation
import GrafttyProtocol
import GrafttyCommandUI
import GrafttyRemoteClient
import SwiftUI

/// @spec IPAD-1.1
/// When `horizontalSizeClass == .regular`, the iPad application shall render `IPadRootLayout` (two-column tiled split view) in place of the compact-width `NavigationStack`.
public struct IPadRootLayout: View {
    private var railIsCollapsed: Bool {
        SidebarLayoutPolicy.railCollapsed(preference: appState.sidebarNavigation.railCollapsed, isMobile: true, windowWidth: appState.navigationWindowWidth)
    }

    @AppStorage(SidebarLayoutPolicy.projectRailSettingKey) private var showsProjectRail = true
    private var projectRailWidth: Double {
        showsProjectRail ? SidebarLayoutPolicy.railWidth(collapsed: railIsCollapsed, expandedWidth: appState.sidebarNavigation.railExpandedWidth, isMobile: true) + 1 : 0
    }

    @Bindable public var hostStore: HostStore
    @Bindable public var appState: MobileAppModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.biometricGate) private var gate
    @Environment(\.remoteConnectionCoordinator) private var coordinator
    @Environment(\.multiHostFeed) private var feed
    @State private var showsHosts = false
    @State private var arrowKeyWindow = WorktreeArrowKeys.Window()
    private var stepController: SidebarStepController { appState.stepController }
    /// The host whose theme and keybindings are showing.
    @State private var presentationHostID: UUID?
    @State private var paneEnvironment: PaneEnvironment = .empty
    @State private var mobilePaneCommandError: String?
    /// A pane the host kept open because something is running in it.
    @State private var closeConfirmation: CloseConfirmation?
    private struct CloseConfirmation {
        let session: String
        let worktreePath: String
        let message: String
    }
    @State private var paneMutations = RemotePaneMutationQueue<UUID>(replyTimeout: nil)
    @State private var pendingAgentSelection: (key: RemotePaneMutationQueue<UUID>.Key, session: String)?
    @State private var paneEnvironmentHostID: UUID?
    @State private var keybindingSet = MobileGhosttyKeybindingSet.loading

    private var selectedPaneEnvironment: PaneEnvironment {
        paneEnvironmentHostID == appState.selectedHostId ? paneEnvironment : .empty
    }

    public init(
        hostStore: HostStore,
        appState: MobileAppModel
    ) {
        self.hostStore = hostStore
        self.appState = appState
    }

    private var selectedHost: Host? {
        Self.resolveSelectedHost(from: hostStore.hosts, selectedHostId: appState.selectedHostId)
    }

    private var selectedHostIsLive: Bool {
        appState.selectedHostId.map { feed?.isLive($0) == true } ?? false
    }

    public var body: some View {
        let selectionGeneration = appState.worktreeList.selectionGeneration
        let displayedHostID = selectedHost?.id
        let displayedWorktreePath = appState.selectedWorktreePath
        // `RegularSplitView` configures `UISplitViewController` with `.tile`
        // split behavior (sidebar permanently beside detail) rather than letting
        // iPad heuristics pick an overlay presentation. `columnVisibility` is
        // bound to `appState` so the system's sidebar-toggle button can flip it
        // back to `.all` after a user collapse.
        //
        // @spec IPAD-1.20: While `IPadRootLayout` is presented, iPad shall paint the terminal theme background behind the sidebar while keeping terminal content bounded to the detail column.
        ZStack {
            appState.theme.background.ignoresSafeArea()
            RegularSplitView(
                columnVisibility: Binding(
                    get: { appState.columnVisibility },
                    set: { appState.columnVisibility = $0 }
                ),
                minSidebarWidth: projectRailWidth + 220,
                idealSidebarWidth: max(projectRailWidth + 280, appState.sidebarWidth),
                maxSidebarWidth: 676,
                isDarkTheme: appState.theme.isDark,
                arrowKeys: WorktreeArrowKeys(window: arrowKeyWindow, isStepping: { [stepController] in stepController.isStepping },
                                             perform: performArrowCommand)
            ) {
                Group {
                    if let feed, !feed.hosts.isEmpty {
                        WorktreeListContent(
                            feed: feed,
                            isSidebar: true,
                            theme: appState.theme,
                            selectedHostID: appState.selectedHostId,
                            selectedWorktreePath: appState.selectedWorktreePath,
                            onSelect: { host, wt in
                                adoptHost(host)
                                selectWorktree(wt)
                            },
                            onSelectPane: { host, worktree, leaf in
                                adoptHost(host)
                                selectWorktree(worktree)
                                selectPane(leaf)
                            },
                            navigation: appState.sidebarNavigation,
                            navigationWindowWidth: appState.navigationWindowWidth,
                            onShowTerminal: { host, worktree, leaf, reason in
                                adoptHost(host)
                                appState.visitTerminal(leaf.sessionName, hostID: host.id, worktree: worktree, reason: reason)
                                // The stage must hold the agent from its first report.
                                appState.workspaceStore.stage(leaf.sessionName, hostID: host.id, worktree: worktree)
                                selectWorktree(worktree)
                                selectPane(leaf)
                            },
                            onShowHosts: { showsHosts = true },
                            session: appState.worktreeList,
                            stepController: stepController
                        )
                    } else {
                        HostPickerView(store: hostStore)
                    }
                }
                .themedSidebarSurface(appState.theme)
                .sheet(isPresented: $showsHosts) {
                    NavigationStack { HostPickerView(store: hostStore) }
                }
                // IPAD-1.12: explicit 1pt trailing border separates the
                // sidebar from the detail column (Mac's NSSplitView draws
                // this automatically; iPad's split view does not).
                .overlay(alignment: .trailing) {
                    Rectangle()
                        .fill(appState.theme.foreground.opacity(0.15))
                        .frame(width: 1)
                        .ignoresSafeArea()
                }
            } detail: {
                IPadDetailColumn(
                    host: selectedHost,
                    hasSavedHosts: !hostStore.hosts.isEmpty,
                    appState: appState,
                    paneEnvironment: selectedPaneEnvironment,
                    previewTheme: presentationHostID == selectedHost?.id ? appState.theme : .fallback,
                    ghosttyCommandContext: ghosttyCommandContext,
                    onSelectPane: { sessionName in
                        guard selectionGeneration == appState.worktreeList.selectionGeneration,
                              appState.selectedHostId == displayedHostID,
                              appState.selectedWorktreePath == displayedWorktreePath else { return }
                        selectPane(sessionName: sessionName)
                    },
                    onFollowPane: { sessionName in
                        guard selectionGeneration == appState.worktreeList.selectionGeneration,
                              appState.selectedHostId == displayedHostID,
                              appState.selectedWorktreePath == displayedWorktreePath else { return }
                        showPane(sessionName: sessionName)
                    },
                    onBackToWorktrees: {
                        showWorktreeList()
                    },
                    onNewTerminal: createDrawerTerminal,
                    onNavigateHistory: navigateHistory,
                    onOpenNextPending: {
                        stepController.cancel()
                        Self.openNextPendingWorktree(appState: appState, liveRows: feed?.state.liveRows ?? [],
                                                     hostID: { feed?.state.hostID(for: $0) })
                    },
                    canSelectPane: { session in
                        selectionGeneration == appState.worktreeList.selectionGeneration
                            && appState.selectedHostId == displayedHostID
                            && appState.selectedWorktreePath == displayedWorktreePath
                            && canSelectWorkspacePane(session)
                    }
                )
                .background(appState.theme.background)
            }
        }
        .environment(stepController)
        // IPAD-1.8: route the host's ghostty theme through SwiftUI's
        // color scheme so the system-rendered sidebar-toggle button
        // (and other built-in chrome) picks contrast that matches the
        // sidebar text color rather than the OS-level appearance.
        .preferredColorScheme(appState.theme.isDark ? .dark : .light)
        .onGeometryChange(for: Double.self) { Double($0.size.width) } action: { width in
            if appState.navigationWindowWidth != width {
                appState.navigationWindowWidth = width
            }
        }
        .persistSidebarWidth(to: Binding(
            get: { appState.sidebarWidth },
            set: { width in
                guard width.isFinite, width > 0 else { return }
                appState.sidebarWidth = width
            }
        ), when: !hostStore.hosts.isEmpty && appState.columnVisibility == .all)
        .focusedSceneValue(\.mobileGhosttyCommandContext, ghosttyCommandContext)
        .background { MobileUnlistedCommandShortcuts(context: ghosttyCommandContext) }
        .modifier(AgentStage(window: appState, tabs: { appState.tabsOnStage }, sizeClass: .regular))
        .task(id: HostPresentationRefreshKey(
            hostID: selectedHost?.id,
            isReady: LiveSessionReadiness.isActive(
                scene: scenePhase,
                gateUnlocked: gate.isUnlocked
            ),
            isConnected: selectedHostIsLive
        )) {
            await refreshHostPresentationState()
        }
        // Outside the split view, so the shared rows stay current whether
        // or not the sidebar list is on screen (IPAD-1.24).
        .modifier(IPadWorktreeFeed(hostID: appState.selectedHostId, feed: feed, appState: appState) { list in
            guard let hostID = displayedHostID, hostID == appState.selectedHostId else { return }
            paneMutations.reconcile(hostID: hostID, worktrees: list)
            applySelectedMobileCloseProjection()
            applyPendingAgentSelection(in: list)
        })
        .task(id: PaneEnvironmentRefreshKey(
            hostID: selectedHost?.id,
            isReady: LiveSessionReadiness.isActive(
                scene: scenePhase,
                gateUnlocked: gate.isUnlocked
            ),
            isConnected: selectedHostIsLive
        )) {
            await refreshPaneEnvironment()
        }
        .alert("Could not create terminal", isPresented: Binding(
            get: { mobilePaneCommandError != nil }, set: { if !$0 { mobilePaneCommandError = nil } }
        )) { Button("OK") { mobilePaneCommandError = nil } } message: { Text(mobilePaneCommandError ?? "") }
        .alert("Close this pane?", isPresented: Binding(
            get: { closeConfirmation != nil }, set: { if !$0 { closeConfirmation = nil } }
        ), presenting: closeConfirmation) { confirmation in
            Button("Close Pane", role: .destructive) {
                guard confirmation.worktreePath == appState.selectedWorktreePath else { return }
                queuePaneMutation(.closeConfirmed, target: confirmation.session, followingFocus: false)
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text($0.message) }
        .onDisappear {
            stepController.cancel()
            // The source holds this view, which holds the controller.
            stepController.source = nil
            paneMutations.reset()
            let previous = detachPaneEnvironment()
            Task { await previous.close() }
        }
        .onChange(of: appState.selectedWorktreePath, initial: true) { _, path in
            appState.worktreeHistory.record(path)
        }
        .onChange(of: appState.selectedHostId) { previous, current in
            appState.worktreeHistory = .init()
            closeConfirmation = nil
            if let previous { paneMutations.reset(for: previous) }
            if pendingAgentSelection?.key.hostID != current { pendingAgentSelection = nil }
        }
    }

    // MARK: - Selection helpers (static for testability)

    static func resolveSelectedHost(from hosts: [Host], selectedHostId: UUID?) -> Host? {
        guard let id = selectedHostId else { return nil }
        return hosts.first { $0.id == id }
    }

    static func resolveSelectedWorktree(
        from worktrees: [WorktreePanes],
        selectedPath: String?
    ) -> WorktreePanes? {
        guard let selectedPath else { return nil }
        return worktrees.first { $0.path == selectedPath }
    }

    /// A row on another host moves the selection there, with that host's rows.
    private func adoptHost(_ host: Host) {
        guard appState.selectedHostId != host.id else { return }
        resetPaneMutations(for: appState.selectedHostId)
        appState.selectedHostId = host.id
        appState.latestWorktrees = feed?.state.presentedRows(of: host.id) ?? []
    }

    static func onWorktreeListChanged(appState: MobileAppModel, list: [WorktreePanes]) {
        // @Observable skips a write of an equal value, so a repeated frame
        // leaves views observing these rows alone (IPAD-1.26).
        let previous = appState.latestWorktrees.first { $0.path == appState.selectedWorktreePath }
        appState.latestWorktrees = list
        if previous?.showsCreationProgress == true,
           let current = list.first(where: { $0.path == appState.selectedWorktreePath }),
           !current.showsCreationProgress, current.state == .running,
           let pane = current.layout?.leaves.first?.sessionName {
            appState.select(hostID: appState.selectedHostId, worktreePath: current.path, paneID: pane,
                            requestsTerminalFocus: appState.showsTerminal(pane, hostID: appState.selectedHostId, worktree: current))
        }

        // Clear a stale selection whose path vanished server-side.
        if let path = appState.selectedWorktreePath,
           !list.contains(where: { $0.path == path }) {
            appState.select(hostID: appState.selectedHostId, worktreePath: nil, paneID: nil)
        }
        // IPAD-1.17: the selected worktree is still present, but its focused
        // pane was closed/renamed on the host — fall back to the first leaf
        // (or nil when the worktree has no panes) rather than leaving
        // focusedPaneId pointing at a dead sessionName.
        if let path = appState.selectedWorktreePath,
           let wt = list.first(where: { $0.path == path }),
           let pane = appState.focusedPaneId {
            let leaves = wt.layout?.leaves ?? []
            if !leaves.contains(where: { $0.sessionName == pane }),
               wt.agents?.contains(where: { $0.presentationSessionName == pane && $0.isCompleted }) != true {
                let fallback = leaves.first?.sessionName
                // Guard the write so unchanged values don't bump
                // `@Observable` invalidation on every pushed snapshot.
                if appState.focusedPaneId != fallback {
                    appState.focusedPaneId = fallback
                }
            }
        }
    }

    static func applyWorktreeSelection(appState: MobileAppModel, worktree: WorktreePanes) {
        guard !worktree.state.isInFlight || worktree.showsCreationProgress else { return }
        let leaves = worktree.layout?.leaves ?? []
        func presentable(_ session: String?) -> String? {
            session.flatMap { id in
                leaves.contains(where: { $0.sessionName == id }) || worktree.agents?.contains(where: { $0.presentationSessionName == id }) == true ? id : nil
            }
        }
        // IPAD-1.36: without a current pane here, restore the worktree's last
        // selected tab. A matching path can name another host's worktree,
        // whose focused pane then fails the presentable check.
        let current = appState.selectedWorktreePath == worktree.path ? presentable(appState.focusedPaneId) : nil
        let focused = current ?? presentable(appState.selectedHostId.flatMap {
            appState.workspaceStore.layout(hostID: $0, worktree: worktree).focusedSession
        })
        let session = focused ?? leaves.first?.sessionName
        appState.select(hostID: appState.selectedHostId, worktreePath: worktree.path, paneID: session,
                        requestsTerminalFocus: !worktree.showsCreationProgress
                            && appState.showsTerminal(session, hostID: appState.selectedHostId, worktree: worktree))
    }

    static func applyPaneSelection(appState: MobileAppModel, leaf: PaneLayoutNode.Leaf) {
        let worktree = appState.latestWorktrees.first { wt in
            wt.layout?.leaves.contains { $0.sessionName == leaf.sessionName } ?? false
        }
        appState.select(hostID: appState.selectedHostId,
                        worktreePath: worktree?.path ?? appState.selectedWorktreePath,
                        paneID: leaf.sessionName, requestsTerminalFocus: worktree.map {
                            appState.showsTerminal(leaf.sessionName, hostID: appState.selectedHostId, worktree: $0)
                        } ?? true)
    }

    /// The collapsed-sidebar dot (IPAD-1.11): shown while the sidebar is
    /// hidden and any live host's worktree needs attention. A sleeping host's
    /// last report says nothing about what needs attention now.
    static func showsAttentionDot(columnVisibility: NavigationSplitViewVisibility, liveRows: [WorktreePanes]) -> Bool {
        columnVisibility != .all && liveRows.contains(where: IPadWorktreeNavigation.hasAttention)
    }

    /// The dot reflects every live host, so its tap searches them all. The
    /// sidebar list stays alive while hidden and opens the route.
    @discardableResult
    static func openNextPendingWorktree(appState: MobileAppModel, liveRows: [WorktreePanes],
                                        hostID: (WorktreePanes) -> UUID?) -> SidebarActivityItem? {
        MobilePaneAttention.open(worktrees: liveRows,
            projects: SidebarProjection.projects(liveRows),
            navigation: appState.sidebarNavigation,
            session: appState.worktreeList,
            currentWorktree: appState.selectedWorktreePath,
            isCurrent: { hostID($0) == appState.selectedHostId })
    }

    static func applyBackToWorktrees(appState: MobileAppModel) {
        appState.select(hostID: appState.selectedHostId, worktreePath: nil, paneID: nil)
        appState.columnVisibility = .all
    }

    public static func availableSplitDirections(
        focusedPaneId: String?,
        paneControlAvailable: Bool = true
    ) -> [PaneControlRequest.SplitDirection] {
        guard focusedPaneId != nil, paneControlAvailable else { return [] }
        return [.right, .down, .left, .up]
    }

    public static func commandKind(for action: GhosttyAction) -> GhosttyCommandKind? {
        guard let entry = GhosttyCommandRegistry[action],
              entry.isSupportedOniPad,
              entry.kind != .unsupported else {
            return nil
        }
        return entry.kind
    }

    static func keybindingSetForStartingHostRefresh() -> MobileGhosttyKeybindingSet {
        .loading
    }

    static func keybindingSet(
        for presentation: RemoteHostPresentation?
    ) -> MobileGhosttyKeybindingSet {
        presentation.map {
            GhosttyKeybindingsFetcher.pairedPresentation($0.keybindings)
        } ?? .bundledFallback
    }

    // MARK: - Side-effecting selection (callbacks from WorktreeListContent)

    private func selectWorktree(_ wt: WorktreePanes) {
        recordExplicitSelection()
        Self.applyWorktreeSelection(appState: appState, worktree: wt)
        applySelectedMobileCloseProjection()
    }

    private func selectPane(_ leaf: PaneLayoutNode.Leaf) {
        recordExplicitSelection()
        Self.applyPaneSelection(appState: appState, leaf: leaf)
        applySelectedMobileCloseProjection()
    }

    private func selectPane(sessionName: String) {
        stepController.cancel(openingNothing: true)
        showPane(sessionName: sessionName)
    }

    /// Also runs without the user, as an opened worktree settles on a pane.
    private func showPane(sessionName: String) {
        guard let key = selectedMutationKey, let worktree = selectedWorktree,
              canSelectWorkspacePane(sessionName) else { return }
        recordExplicitSelection()
        if !Self.applyWorkspaceSelection(sessionName, hostID: key.hostID, worktree: worktree, appState: appState) {
            // Agent launch can return before its session appears in the feed.
            pendingAgentSelection = (key, sessionName)
        }
    }

    @discardableResult
    static func applyWorkspaceSelection(_ session: String, hostID: UUID, worktree: WorktreePanes, appState: MobileAppModel) -> Bool {
        guard let needsTerminal = appState.workspaceStore.select(session, hostID: hostID, worktree: worktree,
                                                                    views: appState.agentViews) else { return false }
        appState.select(hostID: hostID, worktreePath: worktree.path, paneID: session, requestsTerminalFocus: needsTerminal)
        return true
    }

    private func applyPendingAgentSelection(in worktrees: [WorktreePanes]) {
        guard let pending = pendingAgentSelection, pending.key == selectedMutationKey,
              let worktree = Self.resolveSelectedWorktree(from: worktrees, selectedPath: pending.key.worktreePath),
              Self.applyWorkspaceSelection(pending.session, hostID: pending.key.hostID, worktree: worktree, appState: appState) else { return }
        pendingAgentSelection = nil
    }

    private func recordExplicitSelection() {
        appState.worktreeList.selectionGeneration &+= 1
        pendingAgentSelection = nil
        paneMutations.invalidateFocus()
    }

    private func resetPaneMutations(for hostID: UUID?) {
        recordExplicitSelection()
        if let hostID { paneMutations.reset(for: hostID) }
    }

    private func showWorktreeList() {
        stepController.cancel()
        recordExplicitSelection()
        Self.applyBackToWorktrees(appState: appState)
    }

    private func selectWorktree(path: String) {
        guard let wt = appState.latestWorktrees.first(where: { $0.path == path }) else { return }
        selectWorktree(wt)
    }

    /// IPAD-1.32: steps through visited worktrees that still exist.
    private func navigateHistory(forward: Bool) {
        let worktrees = appState.latestWorktrees
        guard let path = appState.worktreeHistory.navigate(forward: forward, isAvailable: { path in
            worktrees.contains { $0.path == path }
        }) else { return stepController.cancel(openingNothing: true) }
        stepController.cancel()
        selectWorktree(path: path)
    }

    private func stepThroughWorktrees(forward: Bool) {
        // Search results are not the worktree list.
        if !appState.sidebarNavigation.query.isEmpty { appState.sidebarNavigation.query = "" }
        stepController.step(forward: forward)
    }

    private func performArrowCommand(_ command: WorktreeArrowCommand) {
        let isBehindSheet = arrowKeyWindow.isBehindSheet
        if command.isKept(byEmptyText: false, isStepping: stepController.isStepping && !isBehindSheet),
           WorktreeArrowKeys.scrollPage(command, focused: arrowKeyWindow.focusedResponder) { return }
        // Nothing a sheet has no use for may reach the worktrees behind it (KBD-6.10).
        if isBehindSheet { return }
        switch command {
        case .back: navigateHistory(forward: false)
        case .forward: navigateHistory(forward: true)
        case .previous: stepThroughWorktrees(forward: false)
        case .next: stepThroughWorktrees(forward: true)
        }
    }

    private func navigateWorktree(forward: Bool) {
        guard let path = IPadWorktreeNavigation.nextPath(
            in: appState.latestWorktrees,
            selectedPath: appState.selectedWorktreePath,
            forward: forward
        ) else {
            return stepController.cancel(openingNothing: true)
        }
        stepController.cancel()
        selectWorktree(path: path)
    }

    private var ghosttyCommandContext: MobileGhosttyCommandContext {
        MobileGhosttyCommandContext(
            keybindingSet: keybindingSet,
            perform: { semantic in
                performMobileCommand(semantic)
            },
            isEnabled: { action in
                isGhosttyCommandEnabled(action)
            }
        )
    }

    private func performMobileCommand(_ semantic: MobileGhosttyCommandSemantic) {
        switch semantic {
        case let .ghostty(action):
            performGhosttyCommand(action)
        case let .navigateWorktree(forward):
            navigateWorktree(forward: forward)
        case .switchAgentView:
            appState.flipAgentView()
        case let .worktreeArrow(command):
            performArrowCommand(command)
        }
    }

    private var selectedWorktree: WorktreePanes? {
        Self.resolveSelectedWorktree(from: appState.latestWorktrees, selectedPath: appState.selectedWorktreePath)
    }

    private var selectedMutationKey: RemotePaneMutationQueue<UUID>.Key? {
        guard let hostID = appState.selectedHostId, let path = appState.selectedWorktreePath else { return nil }
        return .init(hostID: hostID, worktreePath: path)
    }

    private var selectedWorkspaceNavigationLayout: PaneLayoutNode? {
        guard let key = selectedMutationKey, let worktree = selectedWorktree else { return nil }
        return appState.workspaceStore.navigationLayout(hostID: key.hostID, worktree: worktree)
    }

    private var selectedCompletedAgent: AgentSessionInfo? {
        guard let session = appState.focusedPaneId else { return nil }
        return selectedWorktree?.agents?.first { $0.presentationSessionName == session && $0.isCompleted }
    }

    private func canSelectWorkspacePane(_ session: String) -> Bool {
        !selectedMobileRemovedSessionNames.contains(session)
            || selectedWorktree?.agents?.contains { $0.presentationSessionName == session && $0.isCompleted } == true
    }

    private var selectedMobileRemovedSessionNames: Set<String> {
        selectedMutationKey.map { paneMutations.removedSessions(for: $0) } ?? []
    }

    private func applySelectedMobileCloseProjection() {
        guard let selected = appState.focusedPaneId, selectedMobileRemovedSessionNames.contains(selected) else { return }
        let remaining = selectedWorktree?.layout?.leaves.first { !selectedMobileRemovedSessionNames.contains($0.sessionName) }
        appState.focusedPaneId = remaining?.sessionName
    }

    private func performGhosttyCommand(_ action: GhosttyAction) {
        guard let kind = Self.commandKind(for: action) else { return }
        switch kind {
        case let .split(direction):
            queueSplitFocusedPane(
                Self.paneControlSplitDirection(for: direction)
            )
        case .closePane:
            queueCloseFocusedPane()
        case let .focusPane(direction):
            focusPane(Self.paneLayoutDirection(for: direction))
        case let .focusPaneByOrder(forward):
            focusPaneInOrder(forward: forward)
        case .unsupported:
            break
        }
    }

    private func isGhosttyCommandEnabled(_ action: GhosttyAction) -> Bool {
        guard let kind = Self.commandKind(for: action) else { return false }
        switch kind {
        case .split:
            return selectedCompletedAgent == nil && appState.focusedPaneId != nil && selectedPaneEnvironment.paneControlClient != nil
        case .closePane:
            return selectedCompletedAgent != nil || (appState.focusedPaneId != nil && selectedPaneEnvironment.paneControlClient != nil)
        case let .focusPane(direction):
            guard let layout = selectedWorkspaceNavigationLayout,
                  let pane = appState.focusedPaneId else {
                return false
            }
            return PaneLayoutNavigation.spatialNeighbor(
                in: layout,
                of: pane,
                direction: Self.paneLayoutDirection(for: direction),
                excluding: selectedMobileRemovedSessionNames
            ) != nil
        case let .focusPaneByOrder(forward):
            return nextWorkspacePane(forward: forward) != nil
        case .unsupported:
            return false
        }
    }

    private func focusPane(_ direction: PaneLayoutNavigation.Direction) {
        guard let layout = selectedWorkspaceNavigationLayout,
              let pane = appState.focusedPaneId,
              let next = PaneLayoutNavigation.spatialNeighbor(
                in: layout,
                of: pane,
                direction: direction,
                excluding: selectedMobileRemovedSessionNames
              ) else {
            return
        }
        selectPane(sessionName: next)
    }

    private func nextWorkspacePane(forward: Bool) -> String? {
        guard let key = selectedMutationKey, let worktree = selectedWorktree,
              let session = appState.focusedPaneId else { return nil }
        return appState.workspaceStore.nextPane(hostID: key.hostID, worktree: worktree,
                                                from: session, forward: forward, excluding: selectedMobileRemovedSessionNames)
    }

    private func focusPaneInOrder(forward: Bool) {
        if let next = nextWorkspacePane(forward: forward) { selectPane(sessionName: next) }
    }

    private func createDrawerTerminal() {
        if let target = selectedWorktree?.layout?.leaves.first(where: {
            !selectedMobileRemovedSessionNames.contains($0.sessionName)
        })?.sessionName {
            queueSplitFocusedPane(.down, target: target)
        } else if let host = selectedHost, let path = appState.selectedWorktreePath {
            stepController.cancel(openingNothing: true)
            guard let coordinator else { return }
            Task { @MainActor in
                do {
                    let response = try await coordinator.sendWorktreeManagement(.open(worktreeID: path), to: host)
                    if case .error(_, let message, _, _) = response { mobilePaneCommandError = message }
                } catch { mobilePaneCommandError = error.localizedDescription }
            }
        }
    }

    private func queueSplitFocusedPane(
        _ direction: PaneControlRequest.SplitDirection, target explicitTarget: String? = nil
    ) {
        guard let target = explicitTarget ?? appState.focusedPaneId else { return }
        stepController.cancel(openingNothing: true)
        queuePaneMutation(.split(direction), target: target, followingFocus: explicitTarget == nil)
    }

    private func queueCloseFocusedPane() {
        if let agent = selectedCompletedAgent, let session = agent.presentationSessionName,
           let key = selectedMutationKey, let worktree = selectedWorktree {
            recordExplicitSelection()
            appState.workspaceStore.update(hostID: key.hostID, worktree: worktree) { $0.remove(session) }
            appState.focusedPaneId = appState.workspaceStore.layout(hostID: key.hostID, worktree: worktree).focusedSession
        } else if let target = appState.focusedPaneId {
            queuePaneMutation(.close, target: target)
        }
    }

    private func queuePaneMutation(
        _ mutation: RemotePaneMutationQueue<UUID>.Mutation, target: String, followingFocus: Bool = true
    ) {
        guard let key = selectedMutationKey, let worktree = selectedWorktree,
              let client = selectedPaneEnvironment.paneControlClient else { return }
        var awaitsCloseReplacement = false
        paneMutations.enqueue(mutation, for: key, target: target,
                              sessions: worktree.layout?.leaves.map(\.sessionName) ?? [],
                              followingFocus: followingFocus) { request in
            do {
                switch request {
                case let .split(target, direction): return try await client.split(target: target, direction: direction)
                case let .close(target, confirmIfRunning):
                    return try await client.close(target: target, confirmIfRunning: confirmIfRunning)
                default: preconditionFailure("The pane mutation queue sends only split and close requests.")
                }
            } catch {
                return .error(code: error is CancellationError ? "cancelled" : "unavailable", message: error.localizedDescription)
            }
        } receive: { [weak appState] event in
            guard let appState, appState.selectedHostId == key.hostID, appState.selectedWorktreePath == key.worktreePath,
                  let row = Self.resolveSelectedWorktree(from: appState.latestWorktrees, selectedPath: key.worktreePath) else { return }
            switch event {
            case .focusCreatedPane(let session):
                Self.applyWorkspaceSelection(session, hostID: key.hostID, worktree: row, appState: appState)
            case .closed(let session, let remaining):
                guard appState.focusedPaneId == session else { return }
                let live = Set(row.layout?.leaves.map(\.sessionName) ?? [])
                if let replacement = remaining.first(where: { live.contains($0) }) {
                    Self.applyWorkspaceSelection(replacement, hostID: key.hostID, worktree: row, appState: appState)
                } else {
                    awaitsCloseReplacement = true
                    appState.focusedPaneId = nil
                }
            case .focusCloseReplacement(let session):
                if awaitsCloseReplacement, appState.focusedPaneId == nil {
                    Self.applyWorkspaceSelection(session, hostID: key.hostID, worktree: row, appState: appState)
                }
            case .confirmClose(let session, let message):
                closeConfirmation = CloseConfirmation(session: session, worktreePath: key.worktreePath, message: message)
            case .splitCreated, .error, .timedOut:
                break
            }
        }
    }

    private static func paneControlSplitDirection(
        for direction: GhosttySplitDirection
    ) -> PaneControlRequest.SplitDirection {
        switch direction {
        case .left:
            return .left
        case .right:
            return .right
        case .up:
            return .up
        case .down:
            return .down
        }
    }

    private static func paneLayoutDirection(
        for direction: GhosttyPaneFocusDirection
    ) -> PaneLayoutNavigation.Direction {
        switch direction {
        case .left:
            return .left
        case .right:
            return .right
        case .up:
            return .up
        case .down:
            return .down
        }
    }

    @MainActor
    private func refreshHostPresentationState() async {
        guard LiveSessionReadiness.isActive(
            scene: scenePhase,
            gateUnlocked: gate.isUnlocked
        ) else {
            return
        }
        guard let host = selectedHost else {
            presentationHostID = nil
            appState.theme = .fallback
            keybindingSet = Self.keybindingSetForStartingHostRefresh()
            return
        }
        let capturedHostID = host.id
        // This runs again whenever the host's connection changes, and a brief
        // disconnect shouldn't take away the theme and keys already showing.
        let alreadyResolved = presentationHostID == capturedHostID
        if !alreadyResolved { keybindingSet = Self.keybindingSetForStartingHostRefresh() }
        // A selection restored at launch or on foreground isn't a reason to wake it.
        let presentation = await coordinator?.presentation(for: host, wake: .never)
        let text = presentation?.ghosttyConfig
        guard !Task.isCancelled else { return }
        guard capturedHostID == appState.selectedHostId else { return }
        if presentation == nil, alreadyResolved { return }
        presentationHostID = presentation == nil ? nil : capturedHostID
        appState.theme = text.map(GhosttyThemeColors.init(parsingConfigText:)) ?? .fallback

        let resolvedKeybindingSet = Self.keybindingSet(for: presentation)
        guard !Task.isCancelled else { return }
        guard capturedHostID == appState.selectedHostId else { return }
        keybindingSet = resolvedKeybindingSet
    }

    @MainActor
    private func refreshPaneEnvironment() async {
        guard LiveSessionReadiness.isActive(scene: scenePhase, gateUnlocked: gate.isUnlocked) else {
            await closeAndClearPaneEnvironment()
            return
        }
        guard let host = selectedHost else {
            await closeAndClearPaneEnvironment()
            return
        }

        await closeAndClearPaneEnvironment()
        let capturedHostID = host.id
        let remoteHost = await coordinator?.connection(for: host, wake: .never)
        guard !Task.isCancelled else { return }
        guard capturedHostID == appState.selectedHostId else { return }
        let environment = await buildPaneEnvironment(remoteHost: remoteHost)
        // Every guard must sit between the last suspension and the state
        // write: `.task(id:)` cancels this task when the scene backgrounds
        // or the biometric gate locks, and a cancelled task resuming here
        // must not install a live environment over its successor's teardown
        // (nor leave SSH channels open behind the lock).
        guard !Task.isCancelled, capturedHostID == appState.selectedHostId else {
            await environment.close()
            return
        }
        let previous = paneEnvironment
        paneEnvironment = environment
        paneEnvironmentHostID = capturedHostID
        await previous.close()
    }

    private func closeAndClearPaneEnvironment() async {
        await detachPaneEnvironment().close()
    }

    /// Detach before any suspension so a close cannot clear a newer environment.
    private func detachPaneEnvironment() -> PaneEnvironment {
        let current = paneEnvironment
        paneEnvironment = .empty
        paneEnvironmentHostID = nil
        return current
    }
}

private struct PaneEnvironmentRefreshKey: Hashable {
    let hostID: UUID?
    let isReady: Bool
    /// These dials never wake a host, so they run again once it answers.
    let isConnected: Bool
}

private struct HostPresentationRefreshKey: Hashable {
    let hostID: UUID?
    let isReady: Bool
    /// These dials never wake a host, so they run again once it answers.
    let isConnected: Bool
}

/// @spec IPAD-2.8: While the regular-width iPad detail is visible, the application shall keep workspace tabs and terminals below navigation chrome, extend the terminal tree to the bottom detail-column edge, and respect the sidebar boundary.
struct IPadTerminalDetailChrome: ViewModifier {
    func body(content: Content) -> some View {
        content
            .ignoresSafeArea(.container, edges: .bottom)
    }
}

// MARK: - IPadDetailColumn

struct IPadDetailColumn: View {
    @Environment(\.projectIconCache) private var projectIconCache
    @Environment(\.worktreeDrawingCache) private var worktreeDrawingCache
    let host: Host?
    var hasSavedHosts = true
    @Bindable var appState: MobileAppModel
    /// Still needed after the toolbar splits moved onto
    /// `ghosttyCommandContext`: `shouldShowSplitControls` gates the toolbar
    /// group on `paneControlClient` availability.
    let paneEnvironment: PaneEnvironment
    let previewTheme: GhosttyThemeColors
    let ghosttyCommandContext: MobileGhosttyCommandContext
    let onSelectPane: (String) -> Void
    var onFollowPane: ((String) -> Void)? = nil
    let onBackToWorktrees: () -> Void
    var onNewTerminal: () -> Void = {}
    var onNavigateHistory: (Bool) -> Void = { _ in }
    var onOpenNextPending: () -> Void = {}
    var canSelectPane: (String) -> Bool = { _ in true }
    /// How tests list the worktree's previews.
    var previewManagementTransport: ((WorktreeManagementRequest, Host) async throws -> WorktreeManagementResponse)? = nil
    /// Narrower than this, Preview, Browser and the drawer move into the More menu.
    static let resourceButtonsMinimumWidth: CGFloat = 600
    @State private var previews = WorktreePreviewLibrary()
    @State private var identityHeight: CGFloat = 0
    /// Mirrors the feed, so only a flip re-evaluates this column.
    @State private var shouldShowAttentionDot = false
    @State private var detailWidth: CGFloat = 0
    @State private var drawerToggleRequests = 0
    @State private var sidebarToggleRequests = 0
    /// Browser and preview actions reported by each embedded pane.
    @State private var paneControls: [String: PaneResourceControls] = [:]
    /// Whether those buttons are in More. The width is zero until the first layout.
    private var isNarrow: Bool { detailWidth > 0 && detailWidth < Self.resourceButtonsMinimumWidth }
    private var focusedPaneControls: PaneResourceControls? { appState.focusedPaneId.flatMap { paneControls[$0] } }

    var body: some View {
        content
            .modifier(FollowsFeed(read: { [visibility = appState.columnVisibility] in
                IPadRootLayout.showsAttentionDot(columnVisibility: visibility, liveRows: $0.state.liveRows)
            }, apply: { shouldShowAttentionDot = $0 ?? false }))
            .toolbar {
                if selectedWorktree != nil, appState.columnVisibility == .detailOnly {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(action: onBackToWorktrees) { Image(systemName: "chevron.left") }
                            .accessibilityLabel("Back to worktrees")
                            .accessibilityIdentifier("terminal.back")
                    }
                }

                // IPAD-1.11: the conditional wraps the whole
                // `ToolbarItem` (not just its body) so iOS doesn't
                // reserve a dead leading slot when no attention is set.
                if shouldShowAttentionDot {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(action: onOpenNextPending) {
                            Circle().fill(Color.red).frame(width: 8, height: 8)
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .accessibilityLabel("Next pending worktree")
                    }
                }
                // IPAD-1.32: history back and forward, left of the name.
                if host != nil, selectedWorktree != nil {
                    ToolbarItemGroup(placement: .topBarLeading) {
                        Button { onNavigateHistory(false) } label: { Label("Back", systemImage: "chevron.backward") }
                            .disabled(!canNavigateHistory(forward: false))
                            .accessibilityIdentifier("worktree.history.back")
                        Button { onNavigateHistory(true) } label: { Label("Forward", systemImage: "chevron.forward") }
                            .disabled(!canNavigateHistory(forward: true))
                            .accessibilityIdentifier("worktree.history.forward")
                    }
                }
                // A group of its own, so the switch reads as a mode and not as
                // another button. It stays for a shell and a finished agent.
                if host != nil, selectedWorktree != nil {
                    ToolbarItem(placement: .topBarTrailing) {
                        AgentViewSwitch(mode: appState.agentViews.state.mode, size: AgentViewSwitch.touchSize,
                                        foreground: appState.theme.foreground, onFlip: appState.flipAgentView)
                    }
                    if #available(iOS 26, *) { ToolbarSpacer(.fixed, placement: .topBarTrailing) }
                }
                // IPAD-1.31: the actions. Splits dispatch through the
                // same command context as the keyboard shortcuts; the focused
                // pane's browser and preview join it instead of a second capsule.
                // More is the system's own menu. One of ours would sit beside
                // it, or inside it, as soon as a button did not fit.
                if let host, let worktree = selectedWorktree {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        sidebarButton(for: worktree)
                        if !isNarrow { resourceButtons(for: worktree, host: host) }
                    }
                    ToolbarItemGroup(placement: .secondaryAction) {
                        if isNarrow {
                            resourceButtons(for: worktree, host: host)
                            Divider()
                        }
                        splitButtons
                    }
                }
            }
            .modifier(IPadTerminalDetailChrome())
    }

    @ViewBuilder
    private var content: some View {
        if host == nil, !hasSavedHosts {
            ContentUnavailableView("No hosts yet", systemImage: "laptopcomputer.and.iphone",
                                   description: Text("Pair your Mac from the sidebar."))
        } else if host == nil {
            ContentUnavailableView(
                "Pick a host",
                systemImage: "server.rack",
                description: Text("Tap the chevron at the top of the sidebar.")
            )
        } else if let host, let worktree = selectedWorktree {
            VStack(spacing: 0) {
                // IPAD-1.31: on iPadOS 26 the summary is the title's subtitle;
                // this row then only anchors the wash under the toolbar.
                IPadWorktreePurposeLine(worktree: worktree,
                    context: appState.sidebarNavigation.worktreeContext(worktree), theme: appState.theme,
                    usesNavigationSubtitle: IPadWorktreeSubtitle.isAvailable)
                    .frame(maxWidth: .infinity)
                    .background { Color.clear.worktreeHeaderWash().ignoresSafeArea(edges: .top) }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { identityHeight = $0 }
            MultiPaneDetailView(
                host: host,
                worktree: worktree,
                theme: appState.theme,
                focusedPaneId: appState.focusedPaneId,
                pendingFocusRequests: appState.pendingFocusRequests,
                onFocusRequestsConsumed: {
                    appState.consumeFocusRequests()
                },
                ghosttyCommandContext: ghosttyCommandContext,
                onSelectPane: onSelectPane,
                onFollowPane: onFollowPane,
                onBackToWorktrees: onBackToWorktrees,
                workspaceStore: appState.workspaceStore,
                agentViews: appState.agentViews,
                onFocusTerminal: appState.requestActiveTerminal,
                onNewTerminal: onNewTerminal, attentionContext: appState.sidebarNavigation.worktreeContext(worktree),
                drawerToggleRequests: drawerToggleRequests,
                sidebarToggleRequests: sidebarToggleRequests
            )
            }
            // IPAD-1.31: the system title carries the worktree's name; its
            // menu jumps to the worktree's agents and shells.
            // Inline and centered: a large title would open a scroll-linked
            // gap above the tabs. The watermark already shows the emoji.
            .navigationTitle(worktree.displayName)
            .modifier(IPadWorktreeSubtitle(text: IPadWorktreeSubtitle.text(for: worktree,
                context: appState.sidebarNavigation.worktreeContext(worktree))))
            .navigationBarTitleDisplayMode(.inline)
            .toolbarTitleMenu {
                let overview = MobileWorktreeOverview(worktree: worktree, context: appState.sidebarNavigation.worktreeContext(worktree))
                ForEach(overview.agents.filter { canSelectPane($0.session) }) { agent in
                    Button {
                        guard canSelectPane(agent.session) else { return }
                        appState.workspaceStore.stage(agent.session, hostID: host.id, worktree: worktree)
                        onSelectPane(agent.session)
                    } label: { Label(agent.title, systemImage: "sparkles") }
                }
                let terminals = overview.terminals.filter { canSelectPane($0.session) }
                if !terminals.isEmpty { Divider() }
                ForEach(terminals) { terminal in
                    Button { onSelectPane(terminal.session) } label: { Label(terminal.title, systemImage: "apple.terminal") }
                }
            }
            .environment(\.workspacePaneControlsSink) { session, controls in
                if paneControls[session] != controls { paneControls[session] = controls }
            }
            // IPAD-1.31: one emoji wash band from under the toolbar through
            // the top row of tabs; each surface draws its slice.
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { detailWidth = $0 }
            .worktreeHeaderWashBand(washBand(for: worktree, host: host))
            .id("\(host.id)-\(worktree.path)")
            // Outside the identity above, which a change of worktree replaces.
            .modifier(WorktreePreviewPresenter(library: previews, host: host, worktree: worktree.path, theme: previewTheme,
                                               managementTransport: previewManagementTransport))
            .overlay(alignment: .top) {
                if appState.showsAgentViewNotice {
                    AgentViewNotice(store: appState.agentViews).foregroundStyle(appState.theme.foreground)
                }
            }
        } else {
            ContentUnavailableView(
                "Pick a worktree",
                systemImage: "list.bullet.indent"
            )
        }
    }

    private func canNavigateHistory(forward: Bool) -> Bool {
        let worktrees = appState.latestWorktrees
        return appState.worktreeHistory.target(forward: forward, isAvailable: { path in
            worktrees.contains { $0.path == path }
        }) != nil
    }

    @ViewBuilder private func sidebarButton(for worktree: WorktreePanes) -> some View {
        // IPAD-1.41: the sidebar holds the agents, the purpose and
        // the new-agent tile, so the toolbar only shows and hides it.
        if !worktree.showsCreationProgress {
            Button { sidebarToggleRequests += 1 } label: {
                Label("Agents and context", systemImage: "sidebar.trailing")
            }
            .accessibilityIdentifier("workspace.sidebar.toggle")
        }
    }

    /// What the worktree has to open, as toolbar buttons or as items of More.
    @ViewBuilder private func resourceButtons(for worktree: WorktreePanes, host: Host) -> some View {
        // One preview control: the worktree menu. Panes still
        // auto-open new previews. The content keeps polling
        // while there is nothing for the button to open.
        if !previews.collections(for: host, worktree: worktree.path).isEmpty {
            WorktreePreviewButton(library: previews, host: host, worktree: worktree.path, isMenuItem: isNarrow,
                                  managementTransport: previewManagementTransport)
        }
        if let controls = focusedPaneControls, controls.browserAvailable {
            Group {
                if isNarrow {
                    // Inside a menu, a menu has no tap of its own.
                    Button(action: controls.openBrowser) { Label("Browser", systemImage: "globe") }
                    Menu("Browser Options") { controls.menu }
                } else {
                    // Tapping opens the page; holding lists every place it can open.
                    Menu { controls.menu } label: {
                        Label("Browser", systemImage: "globe")
                    } primaryAction: { controls.openBrowser() }
                    .accessibilityValue("\(controls.menu.offers.count) available resources")
                    .accessibilityIdentifier("workspace.pane.browser")
                }
            }
            .disabled(controls.isDownloading)
        }
        let isDrawerOpen = appState.workspaceStore.layout(hostID: host.id, worktree: worktree).drawerVisible
        Button { drawerToggleRequests += 1 } label: {
            Label("Terminal", systemImage: TerminalDrawerIcon.symbol(isOpen: isDrawerOpen))
        }
        .accessibilityValue(isDrawerOpen ? "Open" : "Closed")
        .accessibilityIdentifier("workspace.drawer.toggle")
    }

    private var splitButtons: some View {
        Group {
            Button { ghosttyCommandContext.perform(.ghostty(.newSplitRight)) } label: {
                Label("Split Right", systemImage: GhosttySplitDirection.right.filledPaneSystemImageName)
            }
            Button { ghosttyCommandContext.perform(.ghostty(.newSplitDown)) } label: {
                Label("Split Down", systemImage: GhosttySplitDirection.down.filledPaneSystemImageName)
            }
            Button { ghosttyCommandContext.perform(.ghostty(.newSplitLeft)) } label: {
                Label("Split Left", systemImage: GhosttySplitDirection.left.filledPaneSystemImageName)
            }
            Button { ghosttyCommandContext.perform(.ghostty(.newSplitUp)) } label: {
                Label("Split Up", systemImage: GhosttySplitDirection.up.filledPaneSystemImageName)
            }
        }
        .disabled(!shouldShowSplitControls)
    }

    private func washBand(for worktree: WorktreePanes, host: Host) -> WorktreeHeaderWashBand? {
        guard let wash = MobileWorktreeIdentity.wash(for: worktree, icons: projectIconCache?.icons, drawings: worktreeDrawingCache?.images,
                                                     background: appState.theme.background, isDark: appState.theme.isDark)
        else { return nil }
        // The toolbar and status bar sit above the identity bar.
        let toolbar: CGFloat = 96
        let workspace = appState.workspaceStore.layout(hostID: host.id, worktree: worktree)
        let hasTabs = !worktree.showsCreationProgress
            && workspace.groups.count > 1
            && workspace.visiblePaneLayout(in: worktree.layout, retainedAgents: worktree.agents ?? []) != nil
        return WorktreeHeaderWashBand(wash: wash, size: CGSize(width: detailWidth, height: toolbar + identityHeight + (hasTabs ? 36 : 0)),
                                      topExtension: toolbar)
    }

    private var selectedWorktree: WorktreePanes? {
        IPadRootLayout.resolveSelectedWorktree(
            from: appState.latestWorktrees,
            selectedPath: appState.selectedWorktreePath
        )
    }


    private var shouldShowSplitControls: Bool {
        host != nil
            && appState.selectedWorktreePath != nil
            && !IPadRootLayout.availableSplitDirections(
                focusedPaneId: appState.focusedPaneId,
                paneControlAvailable: paneEnvironment.paneControlClient != nil
            ).isEmpty
    }
}

#endif
