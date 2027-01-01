import SwiftUI
import AppKit
import GrafttyKit
import GrafttyProtocol
import GrafttyCommandUI
import GrafttyRemoteClient

extension WorktreeManagementResponse {
    var errorMessage: String? {
        guard case .error(_, let message, _, _) = self else { return nil }
        return message
    }
}

struct MainWindow: View {
    @EnvironmentObject private var portBindings: PortBindingsModel
    @Binding var appState: AppState
    @ObservedObject var terminalManager: TerminalManager
    let worktreeManagement: WorktreeManagement
    let workspaceWindows: WorkspaceWindows
    @State private var workspaceWindow: WorkspaceWindowSelection
    let statsStore: WorktreeStatsStore
    let prStatusStore: PRStatusStore
    let claudeSessionRegistry: ClaudeSessionRegistry
    let remoteBranchStore: RemoteBranchStore
    let worktreeMonitor: WorktreeMonitor
    let teamEventDispatcher: TeamEventDispatcher
    private let iconStore = SidebarHostController.shared
    @ObservedObject private var previewWindows = FilePreviewWindows.shared
    let remoteMacsModel: RemoteMacsModel

    @EnvironmentObject private var webController: WebServerController
    @EnvironmentObject private var updaterController: UpdaterController
    @Environment(\.agentWorkspaceRequest) private var agentWorkspaceRequest
    @Environment(\.agentChatService) private var chatService
    @Environment(\.localAttentionAnswer) private var localAttentionAnswer

    /// One right-hand column, the worktree's panel above its agents, for every worktree (LAYOUT-2.266).
    @AppStorage("workspaceSidebar.visible") private var showsWorktreeContext = true
    @State private var agentsColumn = AgentsColumnVisibility()
    @State private var detailWidth = DetailWidth()
    @State private var requestedRemoteAgent: String?
    @State private var cloudSelection = CloudAgentSelection()
    @State private var sidebarNavigation: SidebarNavigationState
    @State private var stepController = SidebarStepController()
    @State private var inputRequestDismissals = WorkspaceInputRequestDismissals()
    @State private var chatModels = WorkspaceChatTab.makeStore()

    /// Column visibility state — must be a real `@State` rather than a
    /// `.constant(...)` so the toolbar toggle button actually toggles.
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    /// Lifted from SidebarView so the ⌘T command handler (scoped to the
    /// SwiftUI scene commands block, which can't reach view-local state)
    /// can present the Add Worktree sheet pre-scoped to the current repo.
    @State private var pendingAddWorktree: AddWorktreeRequest?
    @State private var worktreeHistory = WorktreeNavigationHistory()
    @State private var remoteHistorySignature: [RemoteHistoryEntry] = []
    @State private var localBreadcrumbs = LocalBreadcrumbCache()

    private struct RemoteHistoryEntry: Equatable {
        let target: WorktreeNavigationTarget
        let repoName: String
        let worktreeName: String
        let branchName: String
        let macLabel: String
    }
    @State private var attentionOpenGeneration: UInt64 = 0
    @State private var retryingAgentLaunch = false
    @StateObject private var voiceDictation = VoiceDictationController()
    @AppStorage(SidebarLayoutPolicy.projectRailSettingKey) private var showsProjectRail = true
    @AppStorage("sidebar.mac.collapsed") private var projectRailCollapsed = false
    @AppStorage("sidebar.mac.railWidth") private var projectRailExpandedWidth = 196.0
    private var minimumSidebarWidth: Double {
        (showsProjectRail ? SidebarLayoutPolicy.railWidth(collapsed: projectRailCollapsed, expandedWidth: projectRailExpandedWidth) + 1 : 0) + 220
    }
    /// @spec NOTIF-1.30
    /// When the user navigates elsewhere or a connection for a remote notification fails, the Mac application shall discard that pending activation.
    @State private var pendingRemoteNotificationActivation:
        RemoteNotificationEvent?
    /// The remote worktree viewer: selection, projected split tree, and the
    /// pane-mutation queue. Created once per window, like the `@State` it
    /// replaced; it publishes only what this view draws (REMOTE-24.13).
    @StateObject private var remoteViewer: RemoteWorktreeViewerController
    @StateObject private var hostSheets: RemoteHostSheetController

    init(
        appState: Binding<AppState>,
        terminalManager: TerminalManager,
        worktreeManagement: WorktreeManagement,
        workspaceWindows: WorkspaceWindows,
        sidebarAttention: SidebarNavigationState,
        statsStore: WorktreeStatsStore,
        prStatusStore: PRStatusStore,
        claudeSessionRegistry: ClaudeSessionRegistry,
        remoteBranchStore: RemoteBranchStore,
        worktreeMonitor: WorktreeMonitor,
        teamEventDispatcher: TeamEventDispatcher,
        remoteMacsModel: RemoteMacsModel
    ) {
        _appState = appState
        self.terminalManager = terminalManager
        self.worktreeManagement = worktreeManagement
        self.workspaceWindows = workspaceWindows
        _sidebarNavigation = State(initialValue: SidebarNavigationState(
            prefix: "sidebar.mac", sharingAttentionWith: sidebarAttention
        ))
        self.statsStore = statsStore
        self.prStatusStore = prStatusStore
        self.claudeSessionRegistry = claudeSessionRegistry
        self.remoteBranchStore = remoteBranchStore
        self.worktreeMonitor = worktreeMonitor
        self.teamEventDispatcher = teamEventDispatcher
        self.remoteMacsModel = remoteMacsModel
        let workspaceWindow = WorkspaceWindowSelection()
        _workspaceWindow = State(initialValue: workspaceWindow)
        _hostSheets = StateObject(wrappedValue: RemoteHostSheetController(model: remoteMacsModel))
        _remoteViewer = StateObject(wrappedValue: RemoteWorktreeViewerController(
            model: remoteMacsModel,
            surfaces: terminalManager,
            allowsAppFocus: { workspaceWindows.active === workspaceWindow },
            ensureWorktree: { try await remoteMacsModel.ensureWorktree($1, on: $0) }
        ))
    }

    @ViewBuilder private func remoteWorkspaceContent(for remote: RemoteMac) -> some View {
        if let snapshot = selectedRemoteWorktreeSnapshot {
            let context = sidebarNavigation.worktreeContext(snapshot)
            RemoteWorkspaceContentView(viewer: remoteViewer, terminalManager: terminalManager,
                worktree: snapshot, identity: RemoteMacIdentity(remote), focused: focusedRemoteTerminalID,
                onFocus: { terminalID in
                    if let terminalID {
                        supersedePendingOpens(openingNothing: true)
                        remoteViewer.focusTerminal(terminalID)
                    } else if isActiveWorkspaceWindow {
                        terminalManager.clearFocus()
                    }
                }, onPaneCommandTargetChange: { pane in
                    workspaceWindow.remotePaneID = pane
                }, onTabCloseChange: { close in
                    workspaceWindow.closeRemoteTab = close
                }, onStageChange: { tabs in
                    workspaceWindow.remoteStage = tabs
                }, onFocusedChatChange: { offersChat in
                    workspaceWindow.remoteAgentHasChat = offersChat
                }, agentScrollbackMaps: agentScrollbackMaps(for: context), attentionContext: context,
                contextActions: contextActions, previewRequest: previewCatalogRequest(identity: RemoteMacIdentity(remote), snapshot: snapshot),
                showsSidebar: agentsColumn.isShown(preferred: showsWorktreeContext), requestedAgent: requestedRemoteAgent, consumeAgentRequest: { requestedRemoteAgent = nil },
                loadModels: AgentModelPicker.remote(target: snapshot.path) { request in
                    try await remoteMacsModel.sendWorktreeManagement(identity: RemoteMacIdentity(remote), request: request)
                }, launchAgent: { provider, model, operationID in
                    let response = try await remoteMacsModel.sendWorktreeManagement(identity: RemoteMacIdentity(remote),
                        request: .addAgent(worktreeID: snapshot.path, provider: provider, model: model, operationID: operationID))
                    switch response {
                    case .created(_, let session): return session
                    case .error(_, let message, _, _): throw AgentLaunchError(message)
                    default: throw AgentLaunchError("The host returned an unexpected response.")
                    }
                }, conversationRequest: { id, action in
                    try await remoteMacsModel.sendWorktreeManagement(identity: RemoteMacIdentity(remote),
                        request: .agentConversation(worktreeID: snapshot.path, agentID: id, action: action))
                }, openAgentLink: { url, session in
                    remoteMacsModel.openAgentLink(url, from: RemoteMacIdentity(remote), worktreePath: snapshot.path, session: session)
                }, chatConnection: { agentID in
                    remoteMacsModel.agentChatConnection(identity: RemoteMacIdentity(remote),
                        worktreePath: snapshot.path, agentID: agentID)
                })
                .agentLinks { url in
                    remoteMacsModel.openAgentLink(url, from: RemoteMacIdentity(remote), worktreePath: snapshot.path)
                }
                .id(RemoteWorktreeViewerController.WorktreeKey(identity: RemoteMacIdentity(remote), worktreePath: snapshot.path))
                .task(id: "\(remote.id.value)\u{0}\(snapshot.path)\u{0}\(snapshot.sidebar?.detailRevision ?? "")") {
                    await remoteMacsModel.ensureDetailLoaded(for: snapshot, identity: RemoteMacIdentity(remote))
                }
        }
    }

    var body: some View {
        NavigationSplitView(
            columnVisibility: $columnVisibility
        ) {
            SidebarView(
                appState: $appState,
                terminalManager: terminalManager,
                paneTitleInvalidations: terminalManager.paneTitleInvalidations,
                voiceDictation: voiceDictation,
                selectedVoicePaneID: selectedVoicePaneID,
                theme: terminalManager.theme,
                statsStore: statsStore,
                prStatusStore: prStatusStore,
                claudeSessionRegistry: claudeSessionRegistry,
                remoteBranchStore: remoteBranchStore,
                remoteMacsModel: remoteMacsModel,
                teamEventDispatcher: teamEventDispatcher,
                selectedLocalWorktreePath: selectedLocalWorktreePath,
                selectedRemoteIdentity: selectedRemoteIdentity,
                selectedRemoteWorktreePath: selectedRemoteWorktreePath,
                selectedRemotePaneSessionName: selectedRemotePaneSessionName,
                onSelect: selectWorktree,
                selectedCloudAgentID: cloudSelection.rowID,
                onSelectCloudAgent: selectCloudAgent,
                onOpenAttention: openAttentionTarget,
                onSelectAgent: selectAgent,
                onNavigationIntent: {
                    supersedePendingOpens()
                    pendingRemoteNotificationActivation = nil
                    routeSelector.cancel()
                },
                onSelectRemoteMac: selectRemoteMac,
                onSelectRemoteWorktree: selectRemoteWorktree,
                onWakeRemoteWorktree: selectRemoteWorktree,
                onDeleteRemoteWorktree: deleteRemoteWorktree,
                onAddRemoteMac: hostSheets.presentAddRemoteMac,
                onUpdateHost: hostSheets.presentMaintenance(for:),
                onAddRepo: addRepository,
                onAddPath: addPath,
                onRemoveRepo: removeRepoWithConfirmation,
                onInitializeGit: initializeGitRepositoryInPlace,
                onStopWorktree: stopWorktreeWithConfirmation,
                onDeleteWorktree: deleteWorktreeWithConfirmation,
                onAddWorktree: addWorktree,
                pendingAddWorktree: $pendingAddWorktree,
                navigation: sidebarNavigation,
                stepController: stepController
            )
            .trackSidebarWidth(to: Binding(
                get: { appState.sidebarWidth },
                set: { if isActiveWorkspaceWindow { appState.sidebarWidth = $0 } }
            ), when: true)
            .navigationSplitViewColumnWidth(
                min: minimumSidebarWidth,
                ideal: max(minimumSidebarWidth, appState.sidebarWidth),
                max: 676
            )
            // SidebarView opts out of the title-bar safe area itself and
            // places its search row in that strip, inset past the traffic
            // lights and the sidebar toggle; the detail column does the
            // same for the breadcrumb.
        } detail: {
            let header = breadcrumbBar
            MainWindowDetailLayout(headerWash: WorktreeHeaderWash(
                identity: header.iconIdentity, project: header.project, iconData: header.projectIconData,
                background: terminalManager.theme.background, isDark: terminalManager.theme.isDark),
                notice: AnyView(WorkspaceAgentViewNotice(windows: workspaceWindows, window: workspaceWindow, theme: terminalManager.theme))) {
                header
            } content: {
                if let wakeFlow = routeSelector.wakeFlow {
                    WakingWorktreeView(flow: wakeFlow, theme: terminalManager.theme, onTryAgain: {
                        selectRemoteWorktree(wakeFlow.remoteMac, worktreePath: wakeFlow.worktreePath)
                    })
                } else if let rowID = cloudSelection.rowID {
                    CloudAgentView(rowID: rowID, theme: terminalManager.theme).id(rowID)
                } else if let selectedRemoteMac {
                    if let row = selectedRemoteWorktreeSnapshot, row.showsCreationProgress,
                       let progress = row.creationProgress {
                        WorktreeCreationDetailView(progress: progress,
                            foreground: terminalManager.theme.foreground, background: terminalManager.theme.background,
                            onOpenTerminal: row.state == .closed ? {
                                remoteViewer.selectRemoteWorktree(selectedRemoteMac, worktreePath: row.path,
                                    acknowledging: false, inspectingCreation: false)
                            } : nil)
                            .task(id: "\(selectedRemoteMac.id.value)\u{0}\(row.path)\u{0}\(row.sidebar?.detailRevision ?? "")") {
                                await remoteMacsModel.ensureDetailLoaded(for: row, identity: RemoteMacIdentity(selectedRemoteMac))
                            }
                    } else if selectedRemoteWorktreePath != nil, let row = selectedRemoteWorktreeSnapshot {
                        VStack(spacing: 0) {
                            if row.isDeletedOnDisk {
                                deletedWorktreeNotice(remoteDeletedWorktreeActions(row, on: selectedRemoteMac),
                                                      isBanner: row.keepsContentAfterDeletion)
                                    .id("\(selectedRemoteMac.id.value)\u{0}\(row.path)")
                            }
                            if !row.isDeletedOnDisk || row.keepsContentAfterDeletion {
                                remoteWorkspaceContent(for: selectedRemoteMac)
                            }
                        }
                    } else if remoteViewer.isOpeningSelectedWorktree {
                        ProgressView("Starting remote worktree…")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        let kind = remoteMacsModel.pairedKind(for: selectedRemoteMac)
                        ContentUnavailableView(
                            selectedRemoteMac.label,
                            systemImage: RemoteDeviceKind.hostSymbol(kind),
                            description: Text([kind?.displayLabel ?? "Remote host", selectedRemoteMac.lastKnownBaseURL?.host]
                                .compactMap { $0 }.joined(separator: " · "))
                        )
                    }
                } else if let row = selectedWorktree, row.showsCreationProgress,
                          let progress = row.creationProgress {
                    WorktreeCreationDetailView(progress: progress,
                        foreground: terminalManager.theme.foreground, background: terminalManager.theme.background,
                        onOpenTerminal: row.state == .closed ? {
                            _ = selectWorktree(row.path, acknowledging: false, inspectingCreation: false, openingTerminal: true)
                        } : nil,
                        onRetryAgent: retryFailedAgentLaunch(in: row))
                } else if let row = selectedWorktree, isDeletedOnDisk(row), !keepsContentAfterDeletion(row) {
                    deletedWorktreeNotice(deletedWorktreeActions(row), isBanner: false).id(row.id)
                } else if let worktree = selectedWorktreeBinding {
                    let worktreeID = worktree.wrappedValue.id
                    let context = selectedContext
                    // One container, so the terminals stay mounted when the notice appears.
                    VStack(spacing: 0) {
                    if isDeletedOnDisk(worktree.wrappedValue) {
                        deletedWorktreeNotice(deletedWorktreeActions(worktree.wrappedValue), isBanner: true).id(worktreeID)
                    }
                    WorkspaceContentView(
                        terminalManager: terminalManager,
                        worktree: worktree,
                        onFocusTerminal: { terminalID in
                            guard selectedWorktree?.id == worktreeID,
                                  worktree.wrappedValue.splitTree.containsLeaf(terminalID) else { return }
                            supersedePendingOpens(openingNothing: true)
                            // A remote pane selection shows no connecting
                            // screen, so this terminal can be focused while
                            // one resolves; the focus supersedes it.
                            routeSelector.cancelPaneSelection()
                            // STATE-2.4: viewing a pane clears notifications;
                            // agent requests remain until provider progress.
                            appState.viewPaneAttention(terminalID, forWorktreePath: worktree.wrappedValue.path)
                            moveKeyboard(to: terminalID, in: worktree.wrappedValue)
                        },
                        onNewTerminal: {
                            worktree.wrappedValue.ensureWorkspaceLayout()
                            if let target = worktree.wrappedValue.splitTree.allLeaves.first {
                                if let slot = PaneCommands.splitPane(appState: $appState, terminalManager: terminalManager,
                                    targetID: target, split: .down) {
                                    worktree.wrappedValue.workspaceLayout?.addTerminal(slot)
                                }
                            } else {
                                _ = PaneCommands.startWorktree(path: worktree.wrappedValue.path, appState: $appState,
                                    terminalManager: terminalManager)
                                if let slot = worktree.wrappedValue.splitTree.allLeaves.first {
                                    worktree.wrappedValue.workspaceLayout?.addTerminal(slot)
                                }
                            }
                        },
                        onCloseTerminal: { slot in
                            PaneCommands.requestClose(appState: $appState, terminalManager: terminalManager, targetID: slot)
                        },
                        agentLiveness: claudeSessionRegistry,
                        onActivateTerminal: { terminalID in
                            makePaneFirstResponder(terminalID, when: {
                                if isActiveWorkspaceWindow { return terminalManager.focusedTerminalID == terminalID }
                                return selectedWorktree.map {
                                    $0.id == worktreeID && $0.presentationPane == terminalID
                                        && !$0.showsNonTerminalContent(in: terminalID, views: AgentViewStore.shared.state)
                                } == true
                            })
                        },
                        onMoveKeyboard: { moveKeyboard(to: $0, in: worktree.wrappedValue) },
                        onClearFocus: {
                            if isActiveWorkspaceWindow { terminalManager.clearFocus() }
                        },
                        agentScrollbackMaps: agentScrollbackMaps(for: context), attentionContext: context,
                        contextActions: contextActions, showsSidebar: agentsColumn.isShown(preferred: showsWorktreeContext)
                    ).id(worktreeID)
                    }
                } else {
                    EmptyDetail(remoteMacsModel: remoteMacsModel, hasLocalProjects: !appState.repos.isEmpty,
                                onAddProject: addRepository, onAddPath: addPath)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                var column = agentsColumn
                let saved = UserDefaults.standard.double(forKey: WorkspaceGalleryColumn.galleryWidthKey)
                column.detailResized(from: detailWidth.last, to: width,
                                     columnWidth: saved > 0 ? saved : WorkspaceGalleryColumn.galleryWidth)
                detailWidth.last = width
                if column != agentsColumn { agentsColumn = column }
            }
            .ignoresSafeArea(.container, edges: .top)
            .environment(inputRequestDismissals)
            .environment(\.workspaceChatModels, chatModels)
            .environment(workspaceWindow.decisionStore)
            .environment(stepController)
        }
        // Tint the NSWindow to match the terminal theme: background color,
        // transparent titlebar + full-size content view, and NSAppearance
        // matching the theme's dark/light-ness so system chrome (traffic
        // lights, context menus, alerts) renders with correct contrast.
        .windowBackgroundTint(theme: terminalManager.theme)
        .onChange(of: terminalManager.theme, initial: true) { _, theme in
            previewWindows.remoteHosts = remoteMacsModel
            previewWindows.updateTheme(theme)
        }
        .installUpdateBadgeAccessory(controller: updaterController)
        .remoteHostSheets(hostSheets, model: remoteMacsModel, localRepos: { appState.repos })
        // Force the SwiftUI color scheme from the theme so SwiftUI-rendered
        // chrome — the NavigationSplitView sidebar toggle in particular —
        // picks the right icon shade. NSWindow.appearance covers AppKit
        // controls (traffic lights, alerts, context menus), but SwiftUI
        // toolbar items resolve through ColorScheme, not NSAppearance.
        .preferredColorScheme(terminalManager.theme.isDark ? .dark : .light)
        .trackWindowFrame(
            initialFrame: initialWindowRect,
            onAttach: attachWorkspaceWindow,
            onDetach: detachWorkspaceWindow
        ) { frame in
            guard isActiveWorkspaceWindow else { return }
            let newFrame = WindowFrame(
                x: frame.origin.x,
                y: frame.origin.y,
                width: frame.size.width,
                height: frame.size.height
            )
            if $appState.wrappedValue.windowFrame != newFrame {
                $appState.wrappedValue.windowFrame = newFrame
            }
        }
        .focusedSceneValue(\.addWorktreeAction, addWorktreeAction)
        .focusedSceneValue(\.addRepositoryAction, addRepository)
        .focusedSceneValue(\.worktreeNavAction, worktreeNavAction)
        .focusedSceneValue(\.worktreeArrowAction, WorktreeArrowAction(
            isStepping: { [stepController] in stepController.isStepping }, perform: performArrowCommand))
        .focusedSceneValue(\.sidebarToggle, WorkspacePartToggle(isShown: columnVisibility != .detailOnly) {
            withAnimation { columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly }
        })
        .focusedSceneValue(\.agentsColumnToggle, selectedWorktree != nil || selectedRemoteWorktreeSnapshot != nil
            ? .agentsColumn($agentsColumn, preferred: $showsWorktreeContext) : nil)
        .onChange(of: selectedVoicePaneID) { _, _ in
            voiceDictation.cancel()
        }
        .onChange(of: reachablePreviewWorktrees, initial: true) { _, paths in previewWindows.updateReachableWorktrees(paths) }
        .onChange(of: previewWindows.worktreeTarget) { _, target in
            if let target, workspaceWindows.front === workspaceWindow { goToPreviewedWorktree(target.previewPath) }
        }
        .onChange(of: previewedQuestions) { _, current in previewWindows.refreshQuestions { current[$0] } }
        .onChange(of: previewWindows.inlineTarget) { _, target in
            guard isActiveWorkspaceWindow, let target,
                  let indices = appState.indicesOfWorktreeContaining(terminalID: target.pane),
                  appState.repos[indices.repo].worktrees[indices.worktree].path == target.worktreePath else { return }
            let tree = appState.repos[indices.repo].worktrees[indices.worktree].splitTree
            if let zoomed = tree.zoomed, zoomed != target.pane {
                appState.repos[indices.repo].worktrees[indices.worktree].splitTree = tree.withZoom(nil)
            }
            attentionOpenGeneration &+= 1
            guard selectPane(target.worktreePath, target.pane, acknowledging: true),
                  let worktree = appState.worktree(forPath: target.worktreePath),
                  let owner = workspaceWindows.windowShowing(worktree.id) else { return }
            if worktree.showsNonTerminalContent(in: target.pane, views: AgentViewStore.shared.state) {
                owner.bringForward()
                return
            }
            makePaneFirstResponder(target.pane, when: {
                workspaceWindows.active === owner && owner.worktreeID == worktree.id
                    && appState.worktree(forPath: target.worktreePath)?.focusedPaneSlotID == target.pane
            }, onFocused: {
                terminalManager.view(for: target.pane)?.window?.makeKeyAndOrderFront(nil)
            })
        }
        .onChange(of: currentNavigationTarget, initial: true) { previous, target in
            worktreeHistory.record(target)
            if let previous, previous != target { WorktreeDepartureStore.shared.left(previous.departureKey) }
            if let target { WorktreeDepartureStore.shared.arrived(at: target.departureKey) }
            if selectedRemoteWorktreePath == nil {
                workspaceWindow.remotePaneID = nil
                workspaceWindow.closeRemoteTab = nil
            }
        }
        .onChange(of: coversPanes, initial: true) { _, covers in workspaceWindow.coversPanes = covers }
        .onChange(of: tabsOnStage, initial: true) { _, tabs in
            AgentViewStore.shared.setStage(tabs, owner: workspaceWindow.id)
        }
        // Leaving the app or closing its window leaves the worktree; the two-minute rule absorbs a quick switch (CONTEXT-113).
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            if let target = currentNavigationTarget { WorktreeDepartureStore.shared.left(target.departureKey) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if let target = currentNavigationTarget { WorktreeDepartureStore.shared.arrived(at: target.departureKey) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { event in
            guard let window = event.object as? NSWindow, workspaceWindow.window === window else { return }
            if let target = currentNavigationTarget { WorktreeDepartureStore.shared.left(target.departureKey) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeMainNotification)) { event in
            guard let window = event.object as? NSWindow, workspaceWindow.window === window else { return }
            activateWorkspaceWindow()
        }
        .onChange(of: appState.selectedWorktreePath) { _, path in
            guard isActiveWorkspaceWindow, path != selectedLocalWorktreePath else { return }
            stepController.cancel()
            if let path {
                guard let worktree = appState.worktree(forPath: path), showLocalWorktree(worktree) else { return }
                ensureVisibleSurfaces(for: path)
                setWorktreeSurfacesVisible(!NSApp.isHidden, worktreePath: path)
            } else {
                showLocalWorktree(nil)
            }
        }
        .onChange(of: selectedLocalWorktreePath, initial: true) { _, newPath in
            guard let newPath else {
                terminalManager.surfaceBudget.scheduleDeferredTrim(using: appState.runningSplitTreesByPath())
                return
            }
            terminalManager.surfaceBudget.noteSelected(
                worktreePath: newPath,
                splitTreesByPath: appState.runningSplitTreesByPath(),
                deferEviction: true
            )
        }
        .onChange(of: iconStore.headerState.cloudAgents) { _, rows in
            cloudSelection.reconcile(rowIDs: Set(rows.map(MergedWorktreeList.identity)))
        }
        .onChange(of: selectedWorktree?.visibleTerminalSlots(views: AgentViewStore.shared.state)) { _, _ in
            guard let path = selectedLocalWorktreePath else { return }
            ensureVisibleSurfaces(for: path)
            setWorktreeSurfacesVisible(!NSApp.isHidden, worktreePath: path)
        }
        .onReceive(remoteMacsModel.worktreePanesDidChange) { snapshots in
            remoteViewer.reconcile(worktreePanesByRemote: snapshots)
            refreshRemoteHistorySignatureIfNeeded()
            let questions = previewedQuestions
            previewWindows.refreshQuestions { questions[$0] }
            previewWindows.updateReachableWorktrees(reachablePreviewWorktrees)
            retryPendingRemoteNotificationActivation()
        }
        .onReceive(remoteMacsModel.notificationActivationDidChange) { _ in
            activatePendingRemoteNotification()
        }
        .modifier(AgentNotificationActivationHandler(
            activation: .shared, canActivate: isActiveWorkspaceWindow, onActivate: activateLocalNotification))
        .onDisappear {
            routeSelector.cancel()
            voiceDictation.cancel()
            remoteViewer.destroyAllRemoteSurfaces()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didHideNotification)) { _ in
            applyAppVisibility(isVisible: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didUnhideNotification)) { _ in
            applyAppVisibility(isVisible: true)
        }
    }

    private var tabsOnStage: Set<AgentTabKey> {
        let remote = selectedRemoteIdentity.flatMap { identity in
            selectedRemoteWorktreePath.map { (host: identity.storageKey, worktreePath: $0) }
        }
        return workspaceWindow.stage(local: selectedWorktree, remote: remote)
    }

    private var isActiveWorkspaceWindow: Bool { workspaceWindows.active === workspaceWindow }

    private func attachWorkspaceWindow(_ window: NSWindow) -> Bool {
        let isFirst = workspaceWindows.attach(workspaceWindow, to: window)
        let restoredWorktreeID = appState.selectedWorktreePath.flatMap { appState.worktree(forPath: $0)?.id }
        // AppKit can attach the background view while SwiftUI is rendering.
        DispatchQueue.main.async { [weak window] in
            guard let window, workspaceWindow.window === window else { return }
            if isFirst, workspaceWindow.worktreeID == nil {
                let worktreeID = workspaceWindows.active == nil
                    ? appState.selectedWorktreePath.flatMap { appState.worktree(forPath: $0)?.id }
                    : restoredWorktreeID
                workspaceWindows.select(worktreeID, in: workspaceWindow)
            }
            workspaceWindow.isReady = true
            if window.isMainWindow { activateWorkspaceWindow() }
        }
        return isFirst
    }

    private func detachWorkspaceWindow(_ window: NSWindow) {
        workspaceWindows.detach(workspaceWindow, from: window)
        // Without a workspace window, nothing can act on Go to worktree. The next one lists them again.
        if workspaceWindows.front == nil { previewWindows.updateReachableWorktrees([]) }
        terminalManager.surfaceBudget.trim(using: appState.runningSplitTreesByPath())
    }

    private func activateWorkspaceWindow() {
        guard workspaceWindow.isReady else { return }
        workspaceWindows.makeActive(workspaceWindow)
        appState.selectedWorktreePath = selectedLocalWorktreePath
        if let pane = (workspaceWindow.window?.firstResponder as? SurfaceNSView)?.terminalID {
            terminalManager.setFocus(pane)
        } else {
            terminalManager.clearFocus()
        }
        activatePendingRemoteNotification()
    }

    private func activatePendingRemoteNotification() {
        guard isActiveWorkspaceWindow, let event = remoteMacsModel.notificationActivation else { return }
        remoteMacsModel.consumeRemoteNotificationActivation()
        activateRemoteNotification(event)
    }

    @discardableResult
    private func showLocalWorktree(_ worktree: WorktreeEntry?) -> Bool {
        let previousPath = selectedLocalWorktreePath
        guard workspaceWindows.select(worktree?.id, in: workspaceWindow) else { return false }
        if worktree != nil {
            pendingRemoteNotificationActivation = nil
            remoteViewer.leaveForLocalSelection()
            cloudSelection.clear()
        }
        if let previousPath, previousPath != worktree?.path {
            setWorktreeSurfacesVisible(false, worktreePath: previousPath)
        }
        if isActiveWorkspaceWindow { appState.selectedWorktreePath = worktree?.path }
        return true
    }

    /// The initial window rect to apply on first attach.
    ///
    /// Always returns a non-nil value: SwiftUI's `.defaultSize(width:height:)`
    /// on the scene is ignored when NavigationSplitView's detail content has
    /// an intrinsic size (e.g. `ContentUnavailableView`), so the window comes
    /// up at the content's minimum — roughly 472×312 on macOS 14 — which is
    /// way too small to be usable. Forcing the frame via `NSWindow.setFrame`
    /// in `WindowFrameTracker` is the only reliable way.
    ///
    /// Priority:
    /// 1. Saved non-default frame with enough overlap for the tracker to
    ///    restore it. The tracker fits it to the visible screens at launch.
    /// 2. Otherwise → center the default size (from `WindowFrame()`) on the
    ///    primary screen's visible frame. This covers both first launch and
    ///    the "user unplugged the external monitor the window was parked on"
    ///    case.
    private var initialWindowRect: CGRect? {
        let savedFrame = appState.windowFrame
        let defaultFrame = WindowFrame()
        if savedFrame != defaultFrame {
            let rect = CGRect(x: savedFrame.x, y: savedFrame.y,
                              width: savedFrame.width, height: savedFrame.height)
            if WindowFrameTracker.Coordinator.frameIsVisibleOnAnyScreen(rect) {
                return rect
            }
        }
        let screen = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let originX = screen.minX + (screen.width - defaultFrame.width) / 2
        let originY = screen.minY + (screen.height - defaultFrame.height) / 2
        return CGRect(x: originX, y: originY,
                      width: defaultFrame.width, height: defaultFrame.height)
    }

    private func headerArtwork(for identity: WorktreeIconIdentity, remote: WorktreePanes?,
                               local: LocalBreadcrumbCache.Selection?) -> (project: SidebarProject?, image: Data?) {
        switch identity {
        case .drawing:
            if let remote { return (nil, iconStore.remoteDrawingData(for: remote)) }
            return (nil, local.flatMap { iconStore.drawingData(for: $0.worktree) })
        case .project:
            if let remote {
                let id = SidebarProjection.projectID(remote)
                let project = appState.sidebarNavigation?.cachedProjects.first { $0.id == id }
                    ?? SidebarProjection.projects([remote]).first
                return (project, project.flatMap { iconStore.remoteIcons[.init($0)] })
            }
            guard let local else { return (nil, nil) }
            return (iconStore.project(for: local.repo, owner: iconStore.owner), iconStore.iconData(for: local.repo))
        case .emoji, .none:
            return (nil, nil)
        }
    }

    private var selectedRepo: RepoEntry? {
        guard let path = selectedLocalWorktreePath else { return nil }
        return appState.repo(forWorktreePath: path)
    }

    private var currentNavigationTarget: WorktreeNavigationTarget? {
        navigationTarget(localPath: selectedLocalWorktreePath)
    }

    private func navigationTarget(localPath: @autoclosure () -> String?) -> WorktreeNavigationTarget? {
        if let identity = selectedRemoteIdentity {
            return selectedRemoteWorktreePath.map { .remote(identity, $0) }
        }
        return localPath().map { .local($0) }
    }

    /// The actions behind the requests on agent cards.
    private var contextActions: WorktreeContextActions {
        WorktreeContextActions(openWorktree: { [identity = selectedRemoteIdentity] path, _ in
            openContextWorktree(path, remoteIdentity: identity)
        }, revealInTerminal: { [identity = selectedRemoteIdentity] request in
            await revealInTerminal(request, remoteIdentity: identity)
        }, answerQuestion: contextAnswer.map { answer in
            { [key = currentNavigationTarget?.departureKey] request in
                // Answering counts the visit (CONTEXT-113).
                if let key { WorktreeDepartureStore.shared.acted(in: key) }
                return await answer(request)
            }
        }, questionChat: { [identity = selectedRemoteIdentity, remoteMacsModel, chatService] worktree, agentID in
            if let identity {
                return remoteMacsModel.agentChatConnection(identity: identity, worktreePath: worktree.path,
                                                           agentID: agentID, features: .requestsOnly)
            }
            return chatService?.connection(worktreePath: worktree.path, agentID: agentID, features: .requestsOnly)
        }, departureKey: currentNavigationTarget?.departureKey, dismissNotice: contextNoticeDismissal)
    }

    /// Answers go to this Mac's own pane, or through the selected remote Mac.
    private var contextAnswer: (@MainActor (AttentionAnswer) async -> String?)? {
        if let identity = selectedRemoteIdentity {
            return { [remoteMacsModel] answer in
                do {
                    return AttentionAnswer.failureMessage(for: try await remoteMacsModel.sendWorktreeManagement(identity: identity,
                        request: answer.request))
                } catch {
                    return "Couldn't reach that host to answer."
                }
            }
        }
        guard let localAttentionAnswer else { return nil }
        return { answer in AttentionAnswer.failureMessage(for: await localAttentionAnswer(answer)) }
    }

    private var contextNoticeDismissal: @MainActor (WorktreePanes, SidebarAttentionOccurrence) async -> String? {
        if let identity = selectedRemoteIdentity {
            return { [remoteMacsModel] worktree, occurrence in
                do {
                    return try await remoteMacsModel.sendWorktreeManagement(identity: identity,
                        request: .acknowledgeOccurrence(worktreeID: worktree.path, paneID: nil, occurrence: occurrence)).errorMessage
                } catch { return "Couldn't reach that host to dismiss the notice." }
            }
        }
        return { worktree, occurrence in
            SidebarHostNavigation.acknowledge(in: &appState, worktreeID: worktree.path, paneID: nil, occurrence: occurrence)
                ? nil : "This notice has already cleared."
        }
    }

    private func refreshRemoteHistorySignatureIfNeeded() {
        var entries: [RemoteHistoryEntry] = []
        for target in worktreeHistory.recentTargets {
            guard case let .remote(identity, path) = target else { continue }
            if let (mac, row) = remoteHistoryLocation(mac: identity, path: path) {
                entries.append(RemoteHistoryEntry(
                    target: target,
                    repoName: row.repoDisplayName,
                    worktreeName: row.displayName,
                    branchName: row.displayBranch,
                    macLabel: mac.label
                ))
            }
        }
        if remoteHistorySignature != entries {
            remoteHistorySignature = entries
        }
    }

    private func remoteHistoryLocation(mac identity: RemoteMacIdentity, path: String) -> (RemoteMac, WorktreePanes)? {
        guard remoteMacsModel.connectionState(for: identity) == .connected,
              let mac = remoteMacsModel.savedRemoteMacs.first(where: { RemoteMacIdentity($0) == identity }),
              let row = remoteMacsModel.worktreePanesByRemote[identity]?.first(where: {
                  $0.path == path && ($0.origin?.relayDepth ?? 0) <= 1
              }), row.state.hasOnDiskWorktree else { return nil }
        return (mac, row)
    }

    private func isHistoryTargetAvailable(_ target: WorktreeNavigationTarget) -> Bool {
        switch target {
        case .local(let path): return appState.worktree(forPath: path)?.state.hasOnDiskWorktree == true
        case .remote(let identity, let path): return remoteHistoryLocation(mac: identity, path: path) != nil
        }
    }

    private func performArrowCommand(_ command: WorktreeArrowCommand, isRepeat: Bool) {
        switch command {
        case .back: navigateWorktreeHistory(forward: false)
        case .forward: navigateWorktreeHistory(forward: true)
        case .previous: stepThroughWorktrees(forward: false, isRepeat: isRepeat)
        case .next: stepThroughWorktrees(forward: true, isRepeat: isRepeat)
        }
    }

    private func stepThroughWorktrees(forward: Bool, isRepeat: Bool) {
        // Search results are not the worktree list.
        if !sidebarNavigation.query.isEmpty { sidebarNavigation.query = "" }
        stepController.step(forward: forward, isRepeat: isRepeat)
    }

    /// The user opened something else, so neither a stepped-to row waiting to
    /// open nor a report still loading may take over later. With `openingNothing`,
    /// they only returned to the worktree already open.
    private func supersedePendingOpens(openingNothing: Bool = false) {
        stepController.cancel(openingNothing: openingNothing)
        attentionOpenGeneration &+= 1
    }

    private func navigateWorktreeHistory(forward: Bool) {
        worktreeHistory.record(currentNavigationTarget)
        guard let target = worktreeHistory.navigate(forward: forward, isAvailable: isHistoryTargetAvailable) else {
            return stepController.cancel(openingNothing: true)
        }
        stepController.cancel()
        selectHistoryTarget(target)
    }

    private func selectHistoryTarget(_ target: WorktreeNavigationTarget) {
        guard isHistoryTargetAvailable(target) else { return }
        switch target {
        case .local(let path):
            selectWorktree(path)
        case .remote(let identity, let path):
            guard let mac = remoteMacsModel.savedRemoteMacs.first(where: { RemoteMacIdentity($0) == identity }) else { return }
            selectRemoteWorktree(mac, worktreePath: path)
        }
    }

    private var selectedLocalWorktreePath: String? { selectedWorktree?.path }

    private var selectedWorktree: WorktreeEntry? {
        guard let id = workspaceWindow.worktreeID else { return nil }
        return appState.repos.lazy.flatMap(\.worktrees).first { $0.id == id }
    }

    /// The remote selection whose route is still resolving, and its
    /// connecting screen.
    private var routeSelector: RemoteRouteSelector { remoteViewer.routeSelector }
    private var selectedRemoteIdentity: RemoteMacIdentity? { remoteViewer.selectedRemoteIdentity }
    private func headerHostLabel(remote: RemoteMac?, local: LocalBreadcrumbCache.Selection?) -> String? {
        if let remote {
            return WorktreeHostLabel.text(isLocal: false, hostLabel: remote.label, projectIsOnSeveralHosts: true)
        }
        guard let local else { return nil }
        let isShared = local.repo.originKey.map { iconStore.headerState.multiHostOriginKeys.contains($0) } ?? false
        return WorktreeHostLabel.text(isLocal: true, hostLabel: "", projectIsOnSeveralHosts: isShared)
    }

    private static let emptyPortChips = HeaderPortChips(entries: [])

    private func headerPortChips(remote: RemoteMac?, row: WorktreePanes?, local: WorktreeEntry?) -> HeaderPortChips {
        if remote != nil {
            guard let row, (row.origin?.relayDepth ?? 0) == 0, let sessions = row.portBindings,
                  !sessions.isEmpty else { return Self.emptyPortChips }
            return .init(entries: sessions.flatMap { session, bindings in
                bindings.lazy.map { .init(binding: $0, session: session) }
            })
        }
        let bindings = portBindings.bindings
        guard let local, !bindings.isEmpty else { return Self.emptyPortChips }
        return .init(entries: local.splitTree.allLeaves.flatMap { slot in
            (bindings[slot] ?? []).lazy.map { .init(binding: $0, session: nil) }
        })
    }

    private var breadcrumbBar: BreadcrumbBar {
        _ = remoteHistorySignature
        let recent = worktreeHistory.recentTargets
        let state = appState
        let rows = localBreadcrumbs.rows(in: state, selectedID: workspaceWindow.worktreeID, recent: recent,
            defaultBranch: { remoteBranchStore.resolvedDefaultBranch(forRepoAt: $0.path, hint: $0.defaultBranchHint) },
            metadata: iconStore.localMetadata.metadata)
        let local = rows.selection(in: state)
        let worktree = local?.worktree
        let cloud = selectedCloudAgent
        let remote = cloud ?? selectedRemoteWorktreeSnapshot
        let mac = selectedRemoteMac
        let remoteID = selectedRemoteIdentity
        let identity = remote?.iconIdentity ?? local.map { $0.worktree.iconIdentity(in: $0.repo) }
            ?? .resolve(isMainCheckout: false, emoji: nil)
        let artwork = headerArtwork(for: identity, remote: remote, local: local)

        let historyItems = rows.history.items { identity, path in
            guard let (mac, row) = remoteHistoryLocation(mac: identity, path: path) else { return nil }
            return BreadcrumbHistoryItem(target: .remote(identity, path), repoName: row.repoDisplayName,
                worktreeName: row.displayName, branchName: row.displayBranch, remoteMacName: mac.label)
        }
        func available(_ target: WorktreeNavigationTarget) -> Bool {
            // Browser history can retain visits older than the recent menu.
            if recent.contains(target) { return historyItems.contains { $0.target == target } }
            return isHistoryTargetAvailable(target)
        }

        return BreadcrumbBar(
            repoName: remote?.repoDisplayName ?? local?.repo.displayName,
            worktreeDisplayName: remote?.displayName ?? rows.selectedName,
            worktreeEmoji: BreadcrumbBar.selectedWorktreeEmoji(localEmoji: worktree?.emoji, remoteWorktree: remote),
            // A cloud agent has no folder or branch to name.
            worktreePath: cloud == nil ? remote?.path ?? worktree?.path : nil,
            branchName: cloud == nil ? remote?.displayBranch ?? worktree?.displayBranch : nil,
            isHomeCheckout: remote?.isMainCheckout ?? (local.map { $0.worktree.path == $0.repo.path } ?? false),
            prInfo: remote == nil ? worktree.flatMap { prStatusStore.infos[$0.path] } : nil,
            theme: terminalManager.theme,
            sidebarHidden: columnVisibility == .detailOnly,
            canGoBack: worktreeHistory.target(forward: false, isAvailable: available) != nil,
            canGoForward: worktreeHistory.target(forward: true, isAvailable: available) != nil,
            historyItems: historyItems,
            currentTarget: navigationTarget(localPath: worktree?.path),
            onGoBack: { navigateWorktreeHistory(forward: false) },
            onGoForward: { navigateWorktreeHistory(forward: true) },
            onSelectHistory: selectHistoryTarget,
            onRefreshPR: { if let path = selectedLocalWorktreePath { refreshPR(worktreePath: path) } },
            project: artwork.project, projectIconData: artwork.image,
            worktreeIdentity: identity,
            previewWorktreePath: remoteID.map { $0.previewKey(remote?.path ?? "") } ?? worktree?.path,
            previewInlinePane: remoteID == nil ? rows.previewInlinePane : nil,
            previewWorktreeForPane: { [weak terminalManager] pane in terminalManager?.worktreePath(for: pane) },
            previewCatalogRequest: previewCatalogRequest(identity: remoteID, snapshot: remote),
            onToggleContext: cloud == nil && (worktree != nil || remote != nil) ? { agentsColumn.toggle(preferred: &showsWorktreeContext) } : nil,
            showsContext: agentsColumn.isShown(preferred: showsWorktreeContext),
            hostLabel: cloud?.origin?.deviceLabel ?? headerHostLabel(remote: mac, local: local),
            portChips: headerPortChips(remote: mac, row: remote, local: worktree),
            onOpenPort: remotePortOpener(mac: mac, row: remote),
            agentView: (AgentViewStore.shared.state.mode, {
                AgentViewStore.shared.flip(focusedAgentHasChat: workspaceWindow.focusedAgentHasChat(in: appState))
            }),
            webActivity: webController.activity
        )
    }
    private func previewCatalogRequest(identity: RemoteMacIdentity?, snapshot: WorktreePanes?) -> ((RemoteOpenRequest) async throws -> RemoteOpenResponse)? {
        guard let identity, let snapshot else { return nil }
        return { request in
            let response = try await remoteMacsModel.sendWorktreeManagement(identity: identity,
                request: .openResource(worktreeID: snapshot.path, request: request))
            guard case .openResource(let result) = response else { throw RemoteOpenStore.Failure.invalidFile }
            return result
        }
    }
    private func remotePortOpener(mac: RemoteMac?, row: WorktreePanes?) -> ((HeaderPortChips.Entry) -> Void)? {
        guard let mac, let row else { return nil }
        return { entry in openRemotePort(entry, worktree: row, on: mac) }
    }

    private func openRemotePort(_ entry: HeaderPortChips.Entry, worktree: WorktreePanes, on mac: RemoteMac) {
        guard let session = entry.session else { return }
        Task {
            do {
                let url = try await remoteMacsModel.forwardedPortURL(on: mac, worktreePath: worktree.path,
                    sessionName: session, binding: entry.binding)
                try Task.checkCancellation()
                NSWorkspace.shared.open(url)
            } catch is CancellationError {
            } catch {
                let alert = NSAlert()
                alert.messageText = "Could not open remote port"
                alert.informativeText = "\(error.localizedDescription)\nOn a Mac host, check Settings → Devices → Port forwarding. For a Linux host, rerun setup to enable localhost forwarding unless it was explicitly disabled."
                alert.runModal()
            }
        }
    }
    private var selectedRemoteWorktreePath: String? { remoteViewer.selectedRemoteWorktreePath }
    private var selectedRemotePaneSessionName: String? { remoteViewer.selectedRemotePaneSessionName }
    private var selectedRemoteMac: RemoteMac? { remoteViewer.selectedRemoteMac }
    private var selectedRemoteWorktreeSnapshot: WorktreePanes? {
        guard let raw = remoteViewer.selectedWorktreeSnapshot else { return nil }
        guard let remote = remoteViewer.selectedRemoteMac else { return raw }
        return remoteMacsModel.hydrated(raw, identity: RemoteMacIdentity(remote))
    }
    private var focusedRemoteTerminalID: PaneSlotID? { remoteViewer.focusedTerminalID }

    /// The detail area shows something in place of the selected worktree's panes.
    private var coversPanes: Bool {
        if routeSelector.wakeFlow != nil || cloudSelection.rowID != nil { return true }
        if selectedRemoteMac != nil {
            guard let row = selectedRemoteWorktreeSnapshot else { return true }
            return row.showsCreationProgress || (row.isDeletedOnDisk && !row.keepsContentAfterDeletion)
        }
        guard let row = selectedWorktree else { return true }
        return row.showsCreationProgress || (isDeletedOnDisk(row) && !keepsContentAfterDeletion(row))
    }

    private func openContextWorktree(_ path: String, remoteIdentity: RemoteMacIdentity?) -> Bool {
        if let remoteIdentity {
            guard let mac = remoteMacsModel.savedRemoteMacs.first(where: { RemoteMacIdentity($0) == remoteIdentity }),
                  remoteMacsModel.connectionState(for: remoteIdentity) == .connected,
                  let row = remoteMacsModel.worktreePanesByRemote[remoteIdentity]?.first(where: {
                      $0.path == path && ($0.origin?.relayDepth ?? 0) <= 1
                  }), row.state.hasOnDiskWorktree, !row.state.isInFlight else { return false }
            selectRemoteWorktree(mac, worktreePath: path)
            return true
        }
        guard let worktree = appState.worktree(forPath: path), worktree.state.hasOnDiskWorktree,
              !worktree.state.isInFlight else { return false }
        attentionOpenGeneration &+= 1
        return selectWorktree(path, acknowledging: true)
    }

    /// Shows a timeline message in the terminal of the context worktree's agent, local or remote.
    private func revealInTerminal(_ request: TerminalRevealRequest, remoteIdentity: RemoteMacIdentity?) async -> Bool {
        let agentID = request.worktree.agents?.first { $0.sessionName == request.paneID }?.id
        return await MacMessageReveal.reveal(request, chatTab: chatTab(agentID, for: request, remoteIdentity: remoteIdentity),
            views: .shared, window: workspaceWindow.id,
            openAgent: agentID.map { agentID in {
                let mac = remoteMacsModel.savedRemoteMacs.first { RemoteMacIdentity($0) == remoteIdentity }
                // Without its Mac, the same path could open a worktree here.
                guard mac != nil || remoteIdentity == nil else { return }
                selectAgent(.init(remoteMac: mac, worktreePath: request.worktree.path, agentID: agentID))
            } },
            terminal: {
                let handle = if let remoteIdentity {
                    remoteViewer.existingTerminalID(identity: remoteIdentity, worktreePath: request.worktree.path,
                                                    sessionName: request.paneID).flatMap { terminalManager.handle(for: $0) }
                } else {
                    terminalManager.handle(forSessionName: request.paneID)
                }
                return handle.map { ($0, $0.view.window != nil) }
            })
    }

    /// The agent's tab while it shows Chat in place of its terminal.
    private func chatTab(_ agentID: String?, for request: TerminalRevealRequest, remoteIdentity: RemoteMacIdentity?) -> AgentTabKey? {
        let views = AgentViewStore.shared.state
        if let remoteIdentity {
            let tab = remoteIdentity.agentTab(worktreePath: request.worktree.path, session: request.paneID)
            let layout = remoteViewer.workspaceLayout(identity: remoteIdentity, worktree: request.worktree)
            return request.worktree.showsChat(tab, views: views, in: layout) ? tab : nil
        }
        guard let worktree = appState.worktree(forPath: request.worktree.path),
              let slot = worktree.agents.first(where: { $0.id == agentID })?.presentationSlotID,
              worktree.showsChat(in: slot, views: views) else { return nil }
        return worktree.agentTab(slot)
    }

    private func agentScrollbackMaps(for context: SidebarWorktreeContext?) -> [PaneSlotID: AgentScrollbackMap] {
        guard let context else { return [:] }
        let sessions = context.scrollbackPaneIDs
        guard !sessions.isEmpty else { return [:] }
        let worktree = context.worktree.path
        let shared = WorktreeTimeline(context)
        let forge = context.worktree.sidebar?.history?.forgeEvents ?? []
        var maps: [PaneSlotID: AgentScrollbackMap] = [:]
        for session in sessions {
            let timeline = shared.inTerminal(session, of: context.worktree)
            if let remote = selectedRemoteIdentity {
                if let slot = remoteViewer.existingTerminalID(identity: remote, worktreePath: worktree, sessionName: session) {
                    let agent = context.worktree.agents?.first { $0.sessionName == session }
                    maps[slot] = AgentScrollbackMap(timeline: timeline, recovery: .pairedCodex(agent), forge: forge)
                }
            } else if let slot = terminalManager.handle(forSessionName: session)?.terminalID {
                let thread = selectedWorktree?.agents.first {
                    $0.paneSlotID == slot && $0.provider == .codex && ($0.status == .running || $0.status == .waiting)
                }?.providerSessionID
                let recovery = thread.map { thread in
                    let transcript = CodexScrollbackTranscript(sessionID: thread, worktree: worktree)
                    return ScrollbackMapRecovery(id: thread) { transcript.read() }
                }
                maps[slot] = AgentScrollbackMap(timeline: timeline, recovery: recovery, forge: forge)
            }
        }
        return maps
    }

    private var selectedContext: SidebarWorktreeContext? {
        guard selectedRemoteIdentity == nil, let path = selectedWorktree?.path else { return nil }
        return localRow(atPath: path).map { sidebarNavigation.worktreeContext($0) }
    }

    /// What each question open in a preview window is about now, in any worktree.
    private var previewedQuestions: [String: SidebarWorktreeContext] {
        var current: [String: SidebarWorktreeContext] = [:]
        for (key, followed) in previewWindows.followedQuestions {
            if let (mac, path) = previewedRemoteWorktree(key) {
                let identity = RemoteMacIdentity(mac)
                if let rows = remoteMacsModel.worktreePanesByRemote[identity] {
                    current[key] = rows.first { $0.path == path }
                        .map { sidebarNavigation.worktreeContext(remoteMacsModel.hydrated($0, identity: identity)) }
                } else {
                    // A disconnected host hasn't said that the question is over.
                    current[key] = followed
                }
            } else {
                current[key] = localRow(atPath: key).map { sidebarNavigation.worktreeContext($0) }
            }
        }
        return current
    }

    private var reachablePreviewWorktrees: Set<String> {
        Set(previewWindows.worktreePaths.filter { key in
            if let (mac, path) = previewedRemoteWorktree(key) {
                // A sleeping host lists nothing until it wakes, which selecting its worktree does.
                guard let rows = remoteMacsModel.worktreePanesByRemote[RemoteMacIdentity(mac)] else { return true }
                return rows.first { $0.path == path }?.state.hasOnDiskWorktree == true
            }
            return appState.worktree(forPath: key)?.state.hasOnDiskWorktree == true
        })
    }

    private func goToPreviewedWorktree(_ key: String) {
        var owner = workspaceWindow
        if let (mac, path) = previewedRemoteWorktree(key) {
            selectRemoteWorktree(mac, worktreePath: path)
        } else if let worktree = appState.worktree(forPath: key) {
            attentionOpenGeneration &+= 1
            guard selectWorktree(key, acknowledging: true) else { return }
            // Another Graftty window may already show it.
            owner = workspaceWindows.windowShowing(worktree.id) ?? owner
        } else { return }
        NSApp.activate()
        owner.bringForward()
    }

    private func previewedRemoteWorktree(_ key: String) -> (RemoteMac, String)? {
        for mac in remoteMacsModel.savedRemoteMacs {
            if let path = RemoteMacIdentity(mac).previewedPath(key) { return (mac, path) }
        }
        return nil
    }

    private func localRow(atPath path: String) -> WorktreePanes? {
        sidebarLocalWorktree(atPath: path, state: appState, owner: iconStore.owner, titles: terminalManager.displayTitles,
            liveness: claudeSessionRegistry.livenessBySession, prBadge: prStatusStore.infos[path].map { PRBadge(from: $0) },
            metadataCache: iconStore.localMetadata, rowCache: iconStore.localRowCache,
            defaultBranch: { remoteBranchStore.resolvedDefaultBranch(forRepoAt: $0.path, hint: $0.defaultBranchHint) })
    }

    /// Computed command handler surfaced to `GrafttyApp.commands` via
    /// `@FocusedValue`. `nil` means no worktree is selected → menu item
    /// disabled. Captures `appState` and `terminalManager` so the scene-
    /// level commands block doesn't need direct access to either.
    private var addWorktreeAction: (() -> Void)? {
        guard let repo = selectedRepo else { return nil }
        return {
            var prefill = ""
            if let termID = selectedWorktree?.focusedPaneSlotID,
               let selection = terminalManager.readSelection(for: termID) {
                prefill = WorktreeNameSanitizer.sanitizeForPrefill(selection)
            }
            // Kick off fresh branch + PR data so the BranchPicker
            // renders something current as the sheet appears, even if
            // the polling cadence is in a long-backoff.
            remoteBranchStore.pulse()
            prStatusStore.pulse()
            pendingAddWorktree.open(AddWorktreeRequest(target: .local(repo), prefill: prefill))
        }
    }

    /// Command handler surfaced to `GrafttyApp.commands` via `@FocusedValue`
    /// for fixed Option worktree navigation. `nil` when there is nothing
    /// to move to; the fixed menu chords remain registered as no-ops. Routes
    /// through the same `selectWorktree` sidebar clicks use, so surface show/hide and
    /// `acknowledgeAttention()` all fire identically.
    private var worktreeNavAction: ((Bool) -> Void)? {
        // Enablement is direction-agnostic: `nextWorktreePath` returns nil in
        // exactly one case — 0/1 selectable worktrees — for both directions,
        // so probing `forward: true` correctly gates Next and Previous alike.
        guard appState.nextWorktreePath(forward: true) != nil else { return nil }
        return { forward in
            if let target = appState.nextWorktreePath(forward: forward) {
                selectWorktree(target)
            }
        }
    }

    /// @spec LAYOUT-2.284
    /// When the user switches local worktrees, the application shall mount workspace controls and keyboard focus state for the newly selected worktree.
    private var selectedWorktreeBinding: Binding<WorktreeEntry>? {
        selectedWorktree.map { Self.worktreeBinding(for: $0, in: $appState) }
    }

    static func worktreeBinding(for worktree: WorktreeEntry, in state: Binding<AppState>) -> Binding<WorktreeEntry> {
        Binding {
            state.wrappedValue.repos.lazy.flatMap(\.worktrees).first { $0.id == worktree.id } ?? worktree
        } set: { updated in
            for repo in state.wrappedValue.repos.indices {
                guard let index = state.wrappedValue.repos[repo].worktrees.firstIndex(where: { $0.id == worktree.id })
                else { continue }
                state.wrappedValue.repos[repo].worktrees[index] = updated
                return
            }
        }
    }

    private func refreshPR(worktreePath path: String, onSelection: Bool = false) {
        guard let worktree = appState.worktree(forPath: path),
              let repo = appState.repo(forWorktreePath: path) else { return }
        prStatusStore.refresh(worktreePath: path, repoPath: repo.path, branch: worktree.branch, onSelection: onSelection)
    }

    /// Selects a worktree *and* focuses a specific pane within it. Used by
    /// the sidebar's per-pane title rows so clicking "claude" under a
    /// worktree both activates that worktree and focuses Claude's pane.
    private func openAttentionTarget(_ item: SidebarActivityItem) async -> Bool {
        supersedePendingOpens()
        let generation = attentionOpenGeneration
        routeSelector.cancel()
        if let route = remoteMacsModel.relayRouter.resolveWorktree(item.worktreeID),
           let mac = remoteMacsModel.savedRemoteMacs.first(where: { RemoteMacIdentity($0) == route.identity }) {
            guard let worktree = remoteMacsModel.worktreePanesByRemote[route.identity]?.first(where: { $0.path == route.path }),
                  worktree.state.hasOnDiskWorktree else { return false }
            guard let ensured = try? await remoteMacsModel.ensureWorktree(worktree, on: mac),
                  generation == attentionOpenGeneration else { return false }
            let identity = RemoteMacIdentity(mac)
            let path = ensured.path
            if ensured.state == .closed {
                guard await remoteMacsModel.openWorktree(on: mac, worktreePath: path) == .ok else { return false }
                for _ in 0..<20 {
                    guard !Task.isCancelled, generation == attentionOpenGeneration else { return false }
                    if remoteMacsModel.worktreePanesByRemote[identity]?.first(where: { $0.path == path })?.layout != nil { break }
                    try? await Task.sleep(for: .milliseconds(150))
                }
            }
            guard generation == attentionOpenGeneration,
                  remoteMacsModel.worktreePanesByRemote[identity]?.first(where: { $0.path == path })?.layout != nil else { return false }
            let promoted = remoteMacsModel.promotedWorktreesForRelay(includeRelayed: true, deduplicate: false)
            guard let current = promoted.first(where: {
                guard let target = remoteMacsModel.relayRouter.resolveWorktree($0.path) else { return false }
                return target.identity == identity && target.path == path
            }) else { return false }
            var resolvedItem = item
            resolvedItem.worktreeID = current.path
            if let paneID = SidebarProjection.attentionPaneRoute(for: item, in: current) {
                guard let pane = remoteMacsModel.relayRouter.resolvePane(paneID) else { return false }
                if item.paneID != nil { resolvedItem.paneID = paneID }
                selectRemotePane(mac, worktreePath: path, sessionName: pane.sessionName, acknowledging: false)
            } else {
                guard item.paneID == nil else { return false }
                applyRemoteWorktreeSelection(mac, path: path, acknowledging: false)
            }
            // The destination uses the host's path, while the sidebar routes through a relay alias.
            var destination = item
            destination.worktreeID = path
            workspaceWindow.decisionStore.openFromSidebar(destination)
            let supportsExact = await remoteMacsModel.sidebarSnapshot(for: mac)?.projects
                .first(where: { $0.id == item.projectID })?.supportsWorktreeEditing == true
            if let request = SidebarInteractionPolicy.acknowledgementOnOpen(for: resolvedItem, supportsExactAcknowledgement: supportsExact) {
                guard let response = await remoteMacsModel.sendRelayedWorktreeManagement(request) else { return false }
                if case .error(let code, _, _, _) = response, code != "occurrence-changed" { return false }
            }
            return true
        }
        guard let worktree = appState.worktree(forPath: item.worktreeID), worktree.state.hasOnDiskWorktree else { return false }
        var selectedSlot: PaneSlotID?
        let metadata = SidebarHostNavigation.metadata(for: worktree, projectID: item.projectID, folders: [])
        if item.paneID != nil {
            guard let slotID = SidebarProjection.paneSlotID(for: item, in: metadata),
                  let slot = worktree.splitTree.allLeaves.first(where: { $0.id.uuidString == slotID }) else { return false }
            selectedSlot = slot
        } else if let slotID = item.agentStop?.paneSlotID {
            selectedSlot = worktree.splitTree.allLeaves.first { $0.id.uuidString == slotID }
        } else if let title = item.agentStop?.paneTitle {
            let matches = worktree.splitTree.allLeaves.filter { terminalManager.displayTitles[$0] == title }
            if matches.count == 1 { selectedSlot = matches[0] }
        } else if worktree.splitTree.allLeaves.count == 1 { selectedSlot = worktree.splitTree.allLeaves.first }
        let opened = if let selectedSlot { selectPane(worktree.path, selectedSlot, acknowledging: false) }
        else { selectWorktree(worktree.path, acknowledging: false) }
        guard opened, let active = appState.worktree(forPath: item.worktreeID),
              let owner = workspaceWindows.windowShowing(active.id), active.state == .running,
              !active.splitTree.allLeaves.isEmpty else { return false }
        owner.decisionStore.openFromSidebar(item)
        if let occurrence = item.occurrence, occurrence.source != .agentStop {
            let paneID = item.paneID == nil ? nil : selectedSlot.flatMap { active.paneSessions[$0] }.map { ZmxLauncher.sessionName(for: $0) }
            SidebarHostNavigation.acknowledge(in: &appState, worktreeID: item.worktreeID, paneID: paneID, occurrence: occurrence)
        }
        return true
    }

    private func selectPane(_ worktreePath: String, _ terminalID: PaneSlotID) {
        attentionOpenGeneration &+= 1
        selectPane(worktreePath, terminalID, acknowledging: true)
    }

    @discardableResult
    private func selectPane(_ worktreePath: String, _ terminalID: PaneSlotID, acknowledging: Bool) -> Bool {
        guard selectWorktree(worktreePath, acknowledging: acknowledging) else { return false }
        appState.mutateWorktrees(atPath: worktreePath) { $0.focusedPaneSlotID = terminalID }
        ensureVisibleSurfaces(for: worktreePath)
        setWorktreeSurfacesVisible(!NSApp.isHidden, worktreePath: worktreePath)
        // Chat and finished pages replace the terminal, which must not take the keyboard.
        if appState.worktree(forPath: worktreePath)?
            .showsNonTerminalContent(in: terminalID, views: AgentViewStore.shared.state) == true {
            if isActiveWorkspaceWindow { terminalManager.clearFocus() }
            return true
        }
        terminalManager.setFocus(terminalID)
        makePaneFirstResponder(
            terminalID,
            when: {
                guard let worktree = appState.worktree(forPath: worktreePath) else { return false }
                return workspaceWindows.windowShowing(worktree.id) != nil && worktree.firstPane == terminalID
                    && !worktree.showsNonTerminalContent(in: terminalID, views: AgentViewStore.shared.state)
            }
        )
        return true
    }

    /// The sidebar's logo stack opens a worktree with that agent on stage.
    private func selectAgent(_ selection: SidebarAgentSelection) {
        let agentID = selection.agentID, path = selection.worktreePath
        if let remoteMac = selection.remoteMac {
            selectRemoteWorktree(remoteMac, worktreePath: path)
            requestedRemoteAgent = agentID
            return
        }
        selectWorktree(path)
        // This window's selection: the app's only follows the active window.
        guard selectedLocalWorktreePath == path else { return }
        var slot: PaneSlotID?
        appState.mutateWorktrees(atPath: path) { slot = $0.showAgentTab(agentID) }
        guard let slot else { return }
        // Chat, like completed content, replaces the terminal, which must not take the keyboard.
        if appState.worktree(forPath: path)?.showsNonTerminalContent(in: slot, views: AgentViewStore.shared.state) == true { terminalManager.clearFocus() }
        else { selectPane(path, slot) }
    }

    private func selectWorktree(_ path: String) {
        attentionOpenGeneration &+= 1
        selectWorktree(path, acknowledging: true)
    }

    /// Failed creation leaves the agent that was to start there; offer to start it once the checkout exists.
    private func retryFailedAgentLaunch(in worktree: WorktreeEntry) -> (() -> Void)? {
        guard worktree.state == .closed, let request = agentWorkspaceRequest,
              let agent = worktree.agents.first(where: { worktree.exitRecovery(for: $0) == .retryTask }) else { return nil }
        let path = worktree.path, agentID = agent.id
        return {
            // The button stays visible until the launch is reserved; a second click would only be refused.
            guard !retryingAgentLaunch else { return }
            retryingAgentLaunch = true
            Task { @MainActor in
                defer { retryingAgentLaunch = false }
                let response = await request(.init(action: .resume, callerWorktree: path, agentID: agentID, completionID: agent.completion?.id, selectTab: true))
                guard case .error(let message) = response else { return }
                let alert = NSAlert()
                alert.messageText = "Could not start the agent"
                alert.informativeText = message
                alert.alertStyle = .warning
                alert.runModal()
            }
        }
    }

    @discardableResult
    private func selectWorktree(_ path: String, acknowledging: Bool, inspectingCreation: Bool = true,
                                openingTerminal: Bool = false) -> Bool {
        stepController.cancel()
        pendingRemoteNotificationActivation = nil
        guard workspaceWindow.window != nil,
              let worktree = appState.worktree(forPath: path) else { return false }
        routeSelector.cancel()
        if inspectingCreation, worktree.showsCreationProgress {
            showLocalWorktree(worktree)
            return true
        }
        guard !worktree.state.isInFlight, terminalManager.wakeWorktree(path) else { return false }
        showLocalWorktree(worktree)

        // STATE-2.4: viewing clears notifications at both scopes while
        // preserving stopped-agent requests.
        if acknowledging {
            appState.mutateWorktrees(atPath: path) { $0.viewAttention() }
        }

        // Resurrect stale entries whose directory is actually still on
        // disk. Same rule as the background reconciler's `GIT-3.7`, but
        // applied eagerly on user click so the content area doesn't
        // sit on the `Color.black + ProgressView` fallback when the
        // user expected terminals. Cleared split tree too — a stale
        // entry's old leaf IDs reference surfaces that were destroyed,
        // so starting fresh is safer than trying to restore them.
        var resurrectedRepoPath: String?
        for repoIdx in appState.repos.indices {
            for wtIdx in appState.repos[repoIdx].worktrees.indices {
                let wt = appState.repos[repoIdx].worktrees[wtIdx]
                if wt.path == path && wt.state == .stale &&
                   FileManager.default.fileExists(atPath: path) {
                    let orphan = appState.repos[repoIdx].worktrees[wtIdx]
                        .prepareForResurrection()
                    if !orphan.isEmpty {
                        terminalManager.destroySurfaces(terminalIDs: orphan)
                    }
                    resurrectedRepoPath = appState.repos[repoIdx].path
                }
            }
        }
        // `GIT-3.15`: `stopWatchingWorktree` ran on the stale
        // transition, so the resurrected worktree has no path / head
        // watchers. Re-arm now so real-time stats and PR
        // refreshes work without waiting for the next `.git/worktrees/`
        // FSEvents tick (which a user-click resurrection never fires).
        if let repoPath = resurrectedRepoPath {
            worktreeMonitor.watchWorktreePath(path)
            worktreeMonitor.watchHeadRef(worktreePath: path, repoPath: repoPath)
        }

        for repoIdx in appState.repos.indices {
            for wtIdx in appState.repos[repoIdx].worktrees.indices {
                if appState.repos[repoIdx].worktrees[wtIdx].path != path {
                    continue
                }

                if appState.repos[repoIdx].worktrees[wtIdx].startsShellWhenSelected(openingTerminal: openingTerminal) {
                    _ = PaneCommands.startWorktree(
                        path: path,
                        appState: $appState,
                        terminalManager: terminalManager
                    )
                } else if appState.repos[repoIdx].worktrees[wtIdx].state == .running {
                    ensureVisibleSurfaces(repoIdx: repoIdx, wtIdx: wtIdx)
                }
            }
        }

        setWorktreeSurfacesVisible(!NSApp.isHidden, worktreePath: path)

        // Route keyboard to the worktree's currently-focused pane (or the
        // first leaf if nothing was focused yet) so the user can start
        // typing immediately after a sidebar click without having to also
        // click into the terminal.
        if let wt = appState.worktree(forPath: path),
           let target = wt.presentationPane, wt.showsNonTerminalContent(in: target, views: AgentViewStore.shared.state) {
            if let owner = workspaceWindows.windowShowing(wt.id), owner === workspaceWindows.active {
                terminalManager.clearFocus()
            }
        } else if let wt = appState.worktree(forPath: path), let target = wt.presentationPane {
            makePaneFirstResponder(
                target,
                when: {
                    guard let current = appState.worktree(forPath: path) else { return false }
                    return workspaceWindows.windowShowing(worktree.id) != nil
                        && current.presentationPane == target && !current.showsNonTerminalContent(in: target, views: AgentViewStore.shared.state)
                }
            )
        }

        refreshPR(worktreePath: path, onSelection: true)
        return true
    }

    private func activateLocalNotification(_ payload: AgentStopNotificationPayload) {
        attentionOpenGeneration &+= 1
        pendingRemoteNotificationActivation = nil
        AgentNotificationActivation.open(payload, worktree: appState.worktree(forPath: payload.worktreePath),
            selectWorktree: { selectWorktree($0, acknowledging: true) },
            selectPane: { selectPane($0, $1, acknowledging: true) })
    }

    private func selectRemoteMac(_ remoteMac: RemoteMac) {
        pendingRemoteNotificationActivation = nil
        showRemoteMac(remoteMac)
    }

    private func showRemoteMac(_ remoteMac: RemoteMac, pendingNotificationID: UUID? = nil) {
        supersedePendingOpens()
        routeSelector.cancel()
        leaveLocalSelectionForRemote()
        remoteViewer.selectRemoteMac(remoteMac)

        Task { @MainActor in
            do {
                _ = try await remoteMacsModel.connectFromUserSelection(
                    to: remoteMac
                )
                _ = try await remoteMacsModel.refreshRepositories(
                    on: remoteMac
                )
            } catch {
                if let pendingNotificationID, pendingRemoteNotificationActivation?.id == pendingNotificationID {
                    pendingRemoteNotificationActivation = nil
                }
                NSLog("[Graftty] failed to connect remote Mac %@: %@", remoteMac.label, String(describing: error))
            }
        }
    }

    /// Opens a remote worktree. A sleeping host takes a moment to wake and
    /// may not be on this network, so the wait and any failure show on screen.
    private func selectRemoteWorktree(_ remoteMac: RemoteMac, worktreePath: String) {
        supersedePendingOpens()
        pendingRemoteNotificationActivation = nil
        routeSelector.select(
            .init(remoteMac: remoteMac, worktreePath: worktreePath, target: .worktree),
            source: sourceWorktree(remoteMac, path: worktreePath),
            willApply: leaveLocalSelectionForRemote)
    }

    private func sourceWorktree(_ mac: RemoteMac, path: String) -> WorktreePanes? {
        remoteMacsModel.worktreePanesByRemote[RemoteMacIdentity(mac)]?.first { $0.path == path }
            ?? remoteMacsModel.sleepingSnapshot().rows.first { $0.path == path && $0.origin?.deviceID == mac.id }
    }

    private func applyRemoteWorktreeSelection(_ remoteMac: RemoteMac, path: String, acknowledging: Bool) {
        leaveLocalSelectionForRemote()
        remoteViewer.selectRemoteWorktree(remoteMac, worktreePath: path, acknowledging: acknowledging)
    }

    /// Selecting anything remote hides the local worktree's surfaces and
    /// clears the local half of the sidebar selection.
    private func leaveLocalSelectionForRemote() {
        showLocalWorktree(nil)
        cloudSelection.clear()
    }

    private func selectCloudAgent(_ rowID: String) {
        supersedePendingOpens()
        pendingRemoteNotificationActivation = nil
        routeSelector.cancel()
        cloudSelection.select(rowID) {
            showLocalWorktree(nil)
            remoteViewer.leaveForLocalSelection()
            terminalManager.clearFocus()
        }
    }

    private var selectedCloudAgent: WorktreePanes? {
        cloudSelection.rowID.flatMap { id in iconStore.headerState.cloudAgents.first { MergedWorktreeList.identity($0) == id } }
    }

    private func deleteRemoteWorktree(
        _ remoteMac: RemoteMac,
        worktree: WorktreePanes
    ) {
        if worktree.state != .stale {
            guard let host = workspaceWindow.window else { return }
            DeleteWorktreeConfirmation.present(worktreePath: worktree.path, on: host, prompt: {
                let preview = await WorktreeDeletionPreview.fetch(worktreeID: worktree.path) {
                    try await remoteMacsModel.sendWorktreeManagement(identity: RemoteMacIdentity(remoteMac), request: $0)
                }
                return WorktreeDeletionPrompt(row: worktree, preview: preview)
            }) { _, _, processes in
                performDeleteRemoteWorktree(remoteMac, worktree: worktree, endProcesses: processes)
            }
            return
        }
        performDeleteRemoteWorktree(remoteMac, worktree: worktree, endProcesses: [])
    }

    private func performDeleteRemoteWorktree(
        _ remoteMac: RemoteMac,
        worktree: WorktreePanes,
        endProcesses: [DetachedProcess]
    ) {
        Task { @MainActor in
            let response = await remoteMacsModel.deleteWorktree(
                on: remoteMac,
                worktreePath: worktree.path,
                force: false,
                endProcesses: endProcesses
            )
            guard case let .error(_, message, forceAllowed, shortStatus) = response
            else { return }
            if forceAllowed {
                let alert = NSAlert()
                alert.messageText = "Could not delete worktree"
                alert.informativeText = message
                    + (shortStatus.map { "\n\n\($0)" } ?? "")
                alert.addButton(withTitle: "Force Delete")
                alert.addButton(withTitle: "Cancel")
                guard alert.runModal() == .alertFirstButtonReturn else {
                    return
                }
                let forced = await remoteMacsModel.deleteWorktree(
                    on: remoteMac,
                    worktreePath: worktree.path,
                    force: true,
                    endProcesses: endProcesses
                )
                if let forcedMessage = forced.errorMessage {
                    presentRemoteWorktreeError(forcedMessage)
                }
            } else {
                presentRemoteWorktreeError(message)
            }
        }
    }

    private func presentRemoteWorktreeError(_ message: String) {
        RemoteWorktreeViewerController.presentAlert(message)
    }

    private func selectRemotePane(_ remoteMac: RemoteMac, worktreePath: String, sessionName: String) {
        supersedePendingOpens()
        pendingRemoteNotificationActivation = nil
        routeSelector.select(
            .init(remoteMac: remoteMac, worktreePath: worktreePath, target: .pane(sessionName: sessionName)),
            source: sourceWorktree(remoteMac, path: worktreePath),
            willApply: leaveLocalSelectionForRemote)
    }

    private func selectRemotePane(_ remoteMac: RemoteMac, worktreePath: String, sessionName: String, acknowledging: Bool) {
        leaveLocalSelectionForRemote()
        remoteViewer.selectRemotePane(
            remoteMac,
            worktreePath: worktreePath,
            sessionName: sessionName,
            acknowledging: acknowledging
        )
    }

    private func activateRemoteNotification(_ event: RemoteNotificationEvent) {
        guard let remoteMac = remoteMacsModel.savedRemoteMacs.first(where: {
            $0.id == event.origin.deviceID
                && (event.originFingerprint == nil
                    || $0.fingerprint == event.originFingerprint)
        }) else { return }
        if let known = sourceWorktree(remoteMac, path: event.worktreeID) {
            pendingRemoteNotificationActivation = nil
            if let pane = event.paneID, known.layout?.leaves.contains(where: { $0.sessionName == pane }) == true {
                selectRemotePane(remoteMac, worktreePath: known.path, sessionName: pane)
            } else { selectRemoteWorktree(remoteMac, worktreePath: known.path) }
            return
        }
        // A stepped-to row that opened while this connects would drop the notification.
        supersedePendingOpens()
        pendingRemoteNotificationActivation = event
        Task { @MainActor in
            do {
                _ = try await remoteMacsModel.connect(to: remoteMac, allowsWake: true)
                switch activateRemoteNotificationIfAvailable(
                    event,
                    remoteMac: remoteMac
                ) {
                case .activated, .superseded:
                    return
                case .waitingForSnapshot:
                    showRemoteMac(remoteMac, pendingNotificationID: event.id)
                case .targetMissing:
                    selectRemoteMac(remoteMac)
                }
            } catch {
                if pendingRemoteNotificationActivation?.id == event.id {
                    selectRemoteMac(remoteMac)
                }
            }
        }
    }

    private enum RemoteNotificationActivationResult: Equatable {
        case activated
        case waitingForSnapshot
        case targetMissing
        case superseded
    }

    private func activateRemoteNotificationIfAvailable(
        _ event: RemoteNotificationEvent,
        remoteMac: RemoteMac
    ) -> RemoteNotificationActivationResult {
        guard pendingRemoteNotificationActivation?.id == event.id else {
            return .superseded
        }
        let identity = RemoteMacIdentity(remoteMac)
        guard let worktrees = remoteMacsModel.worktreePanesByRemote[identity]
        else {
            return .waitingForSnapshot
        }
        guard let worktree = worktrees.first(where: {
            $0.path == event.worktreeID
        }) else {
            pendingRemoteNotificationActivation = nil
            return .targetMissing
        }
        pendingRemoteNotificationActivation = nil
        if let paneID = event.paneID,
           worktree.layout?.leaves.contains(where: {
               $0.sessionName == paneID
           }) == true {
            selectRemotePane(
                remoteMac,
                worktreePath: event.worktreeID,
                sessionName: paneID
            )
        } else {
            selectRemoteWorktree(
                remoteMac,
                worktreePath: event.worktreeID
            )
        }
        return .activated
    }

    private func retryPendingRemoteNotificationActivation() {
        guard let event = pendingRemoteNotificationActivation,
              let remoteMac = remoteMacsModel.savedRemoteMacs.first(where: {
                  $0.id == event.origin.deviceID
                      && (event.originFingerprint == nil
                          || $0.fingerprint == event.originFingerprint)
              }) else {
            return
        }
        if activateRemoteNotificationIfAvailable(
            event,
            remoteMac: remoteMac
        ) == .targetMissing {
            selectRemoteMac(remoteMac)
        }
    }

    private var selectedVoicePaneID: PaneSlotID? {
        selectedRemoteIdentity == nil ? selectedWorktree?.focusedPaneSlotID : focusedRemoteTerminalID
    }

    private func ensureVisibleSurfaces(for worktreePath: String) {
        for repoIdx in appState.repos.indices {
            for wtIdx in appState.repos[repoIdx].worktrees.indices {
                guard appState.repos[repoIdx].worktrees[wtIdx].path == worktreePath,
                      appState.repos[repoIdx].worktrees[wtIdx].state == .running else { continue }
                ensureVisibleSurfaces(repoIdx: repoIdx, wtIdx: wtIdx)
            }
        }
    }

    private func ensureVisibleSurfaces(repoIdx: Int, wtIdx: Int) {
        let wt = appState.repos[repoIdx].worktrees[wtIdx]
        let visibleSlots = wt.visibleTerminalSlots(views: AgentViewStore.shared.state)
        let targetLeaves = wt.splitTree.allLeaves.filter { visibleSlots.contains($0) }
        let missingSurface = targetLeaves.contains {
            terminalManager.handle(for: $0) == nil && terminalManager.pendingSurfaceRestore(for: $0) == nil
        }
        guard missingSurface else { return }
        for leafID in targetLeaves {
            appState.repos[repoIdx].worktrees[wtIdx].ensurePaneSession(for: leafID)
        }
        terminalManager.createSurfaces(
            for: wt.splitTree,
            slots: visibleSlots,
            paneSessions: appState.repos[repoIdx].worktrees[wtIdx].paneSessions,
            worktreePath: wt.path
        )
    }

    private func setWorktreeSurfacesVisible(_ visible: Bool, worktreePath: String) {
        guard let wt = appState.worktree(forPath: worktreePath), wt.state == .running else { return }
        let visibleSlots = wt.visibleTerminalSlots(views: AgentViewStore.shared.state)
        for terminalID in wt.splitTree.allLeaves {
            terminalManager.setVisible(visible && visibleSlots.contains(terminalID), for: terminalID)
        }
    }

    private func applyAppVisibility(isVisible: Bool) {
        if remoteViewer.setAppVisible(isVisible) { return }
        guard let action = AppVisibilitySurfacePolicy.action(
            selectedWorktreePath: selectedLocalWorktreePath,
            appIsVisible: isVisible
        ) else { return }
        switch action {
        case let .setSelectedWorktreeVisible(path, visible):
            setWorktreeSurfacesVisible(visible, worktreePath: path)
        }
    }

    /// Focuses a pane's terminal without counting it as viewed.
    private func moveKeyboard(to terminalID: PaneSlotID, in worktree: WorktreeEntry) {
        guard selectedWorktree?.id == worktree.id, worktree.splitTree.containsLeaf(terminalID) else { return }
        // Persist the focus change on the model BEFORE routing to libghostty:
        // `TERM-2.3`'s focus-restore after a worktree switch reads
        // `focusedPaneSlotID`, so a mouse-click that only called `setFocus`
        // (the libghostty side) used to let focus snap back to the first leaf
        // on the next return visit.
        appState.setFocusedTerminal(terminalID, forWorktreePath: worktree.path)
        ensureVisibleSurfaces(for: worktree.path)
        // Changing the mode refocuses every window. A background window's
        // unmounted terminal must not take focus from the active window.
        if isActiveWorkspaceWindow || terminalManager.view(for: terminalID)?.window != nil {
            terminalManager.setFocus(terminalID)
        }
    }

    private func makePaneFirstResponder(
        _ terminalID: PaneSlotID,
        when shouldFocus: (() -> Bool)? = nil,
        onFocused: (() -> Void)? = nil
    ) {
        terminalManager.promoteToFirstResponder(terminalID, when: shouldFocus, onFocused: onFocused)
    }

    private func deletedWorktreeNotice(_ actions: DeletedWorktreeActions, isBanner: Bool) -> some View {
        DeletedWorktreeNotice(actions: actions.reportingRecreationFailure(to: Self.showRecreationFailure), isBanner: isBanner, foreground: terminalManager.theme.foreground,
                              background: terminalManager.theme.background)
    }

    private func isDeletedOnDisk(_ worktree: WorktreeEntry) -> Bool {
        worktree.state == .stale && !appState.repos.contains { $0.path == worktree.path }
    }

    private static func showRecreationFailure(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Could not recreate worktree"
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.runModal()
    }

    /// GIT-3.4 keeps the terminals of a worktree that was deleted while it ran.
    private func keepsContentAfterDeletion(_ worktree: WorktreeEntry) -> Bool {
        worktree.agents.contains { $0.presentationSlotID != nil } || hasOpenTerminal(worktree)
    }

    private func hasOpenTerminal(_ worktree: WorktreeEntry) -> Bool {
        worktree.splitTree.allLeaves.contains { terminalManager.handle(for: $0) != nil }
    }

    private func remoteDeletedWorktreeActions(_ row: WorktreePanes, on remote: RemoteMac) -> DeletedWorktreeActions {
        .remote(row) { try await remoteMacsModel.sendWorktreeManagement(identity: RemoteMacIdentity(remote), request: $0) }
    }

    private func deletedWorktreeActions(_ worktree: WorktreeEntry) -> DeletedWorktreeActions {
        let repoPath = appState.repos.first { $0.worktrees.contains { $0.id == worktree.id } }?.path
        func dismiss() async {
            await StaleWorktreeDismissal.dismiss(
                worktreeID: worktree.id, appState: $appState,
                destroySurfaces: { terminalManager.destroySurfaces(terminalIDs: $0, endingProcesses: true) },
                clearPRStatus: { prStatusStore.clear(worktreePath: $0) },
                clearStats: {
                    statsStore.clear(worktreePath: $0)
                    terminalManager.displayOwnershipStore?.removeWorktree(atPath: $0)
                })
        }
        return DeletedWorktreeActions(branch: worktree.branch, removesContent: !worktree.agents.isEmpty || hasOpenTerminal(worktree), canRecreate: {
            guard let repoPath else { return false }
            return await GitWorktreeRecreation.isAvailable(branch: worktree.branch, repoPath: repoPath)
        }, dismiss: {
            await dismiss()
            return nil
        }, recreate: {
            guard let repo = appState.repos.first(where: { $0.path == repoPath }) else { return "This project is no longer listed." }
            // Git still has the deleted checkout registered.
            if let message = await GitWorktreeRecreation.forget(worktreePath: worktree.path, repoPath: repo.path) { return message }
            await dismiss()
            let occupied = Set(repo.worktrees.filter { $0.id != worktree.id }.compactMap {
                SidebarWorktreeLabel.managedRelativeName(forPath: $0.path, inRepoAtPath: repo.path)
            })
            var agent = WorktreeAgentConfiguration()
            agent.launchAgent = false
            return await addWorktree(repo: repo,
                worktreeName: DeletedWorktreeActions.recreatedName(path: worktree.path, branch: worktree.branch, occupied: occupied),
                branch: .useExisting(name: worktree.branch, source: .local), agent: agent)
        })
    }

    /// Dismiss after admission and let prompted agents start in the background.
    private func addWorktree(
        repo: RepoEntry,
        worktreeName: String,
        branch: BranchSelection,
        agent: WorktreeAgentConfiguration
    ) async -> String? {
        if !agent.launchAgent {
            switch await worktreeManagement.create(repoPath: repo.path, worktreeName: worktreeName, branch: branch,
                                                  entryPoint: .nativeSidebar, launchAgent: false) {
            case .success(let result): selectWorktree(result.worktreePath); return nil
            case .failure(let error): return error.userMessage
            }
        }
        let beginResult = await worktreeManagement.beginCreation(
            repoPath: repo.path,
            worktreeName: worktreeName,
            branch: branch,
            agent: agent
        )
        let accepted: WorktreeCreateStatus
        switch beginResult {
        case .failure(let err): return err.userMessage
        case .success(let status): accepted = status
        }

        let shouldSelect = agent.shouldSelectAfterCreation
        Task { @MainActor in
            let result = await worktreeManagement.waitForCreation(accepted)
            switch result {
            case .failure(let err):
                if let msg = err.userMessage {
                    let alert = NSAlert()
                    alert.messageText = "Could not create worktree"
                    alert.informativeText = msg
                    alert.alertStyle = .warning
                    alert.runModal()
                } else if case .discoveryFailed(let m) = err {
                    NSLog("[Graftty] addWorktree: post-success discover failed for %@: %@",
                          repo.path, m)
                }
            case .success(let outcome):
                if shouldSelect {
                    selectWorktree(outcome.worktreePath)
                }
            }
        }
        return nil
    }

    private func addRepository() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = "Select a git repository or worktree directory"

        guard panel.runModal() == .OK, let url = panel.url else { return }
        addPath(url.path)
    }

    func addPath(_ path: String) {
        let detection: GitPathType
        do {
            detection = try GitRepoDetector.detect(path: path)
        } catch {
            // `detect` throws when `.git` exists but can't be read
            // (permissions glitch, truncated file, FS error). Surface
            // it to the user — otherwise a dragged folder silently
            // fails to appear. Same policy as `GIT-1.3` on `discover`.
            NSLog("[Graftty] addPath: detect failed for %@: %@",
                  path, String(describing: error))
            let alert = NSAlert()
            alert.messageText = "Could not add project"
            alert.informativeText = "\(path)\n\n\(String(describing: error))"
            alert.alertStyle = .warning
            alert.runModal()
            return
        }

        switch detection {
        case .repoRoot(let repoPath):
            addRepoFromPath(repoPath, pickedPath: path, selectWorktree: nil)
        case .worktree(let worktreePath, let repoPath):
            addRepoFromPath(repoPath, pickedPath: path, selectWorktree: worktreePath)
        case .notARepo:
            guard !selectAlreadyAdded(pickedPath: path, projectPath: path) else { return }
            let alert = AddRepositoryAlert.makeNotARepositoryAlert(path: path)
            switch AddRepositoryAlert.choice(for: alert.runModal()) {
            case .cancel:
                return
            case .initializeGit:
                Task { @MainActor in
                    do {
                        try await GitInit.run(at: path)
                    } catch {
                        AddRepositoryAlert.presentGitInitFailure(path: path, error: error)
                        return
                    }
                    // Re-enter the standard add path so discovery, bookmark
                    // mint, and reconciler all run unchanged. GitInit ran in
                    // the folder so the next detect() returns .repoRoot.
                    self.addPath(path)
                }
            case .addWithoutGit:
                let displayName = URL(fileURLWithPath: path).lastPathComponent
                let bookmark = try? RepoBookmark.mint(atPath: path)
                if bookmark == nil {
                    NSLog("[Graftty] addPath: bookmark mint failed for %@; rename-recovery disabled for this entry", path)
                }
                let repo = AddRepositoryAlert.makeNonGitRepoEntry(
                    atPath: path,
                    displayName: displayName,
                    bookmark: bookmark
                )
                appState.addRepo(repo)
                if let first = repo.worktrees.first {
                    self.selectWorktree(first.path)
                }
            }
        }
    }

    /// Prompts for confirmation, tears down any running terminals, and
    /// shells to `git worktree remove`. The branch the worktree had
    /// checked out is left intact — that's the contract the confirmation
    /// dialog promises the user. On success, the entry is removed from
    /// `appState` synchronously; the FSEvents watcher will also fire
    /// `worktreeMonitorDidDetectDeletion` shortly after, but its update
    /// is idempotent so the eventual callback is harmless.
    private func deleteWorktreeWithConfirmation(_ worktreePath: String, on host: NSWindow) {
        DeleteWorktreeConfirmation.present(worktreePath: worktreePath, on: host, prompt: {
            let preview = await appState.deletionPreview(worktreePath: worktreePath)
            // Read the row after the lookup. It can change or go away meanwhile.
            guard let repo = appState.repos.first(where: { $0.worktrees.contains { $0.path == worktreePath } }),
                  let worktree = repo.worktrees.first(where: { $0.path == worktreePath }) else { return nil }
            return WorktreeDeletionPrompt(
                name: sidebarLabel(for: worktree, in: repo),
                localRow: localRow(atPath: worktreePath),
                terminalNeedsConfirmation: terminalManager.needsConfirmQuit(terminalIDs: worktree.splitTree.allLeaves),
                preview: preview)
        }) { path, window, processes in
            performDeleteWorktree(path, on: window, endProcesses: processes)
        }
    }

    private func sidebarLabel(for worktree: WorktreeEntry, in repo: RepoEntry) -> String {
        let defaultBranch = remoteBranchStore.resolvedDefaultBranch(forRepoAt: repo.path, hint: repo.defaultBranchHint)
        return SidebarWorktreeLabel.text(for: worktree, inRepoAtPath: repo.path,
            siblingPaths: repo.worktrees.map(\.path), defaultBranch: defaultBranch)
    }

    private func removeRepoWithConfirmation(_ repo: RepoEntry) {
        guard let host = workspaceWindow.window else { return }
        let config = SheetAlert.Configuration(
            messageText: "Remove \"\(repo.displayName)\"?",
            informativeText: "This removes the repository from Graftty but does not delete any files from disk.",
            style: .warning,
            primaryButton: "Remove",
            secondaryButton: "Cancel"
        )
        let repoPath = repo.path
        SheetAlert.present(config, on: host) { response in
            guard response == .primary else { return }
            performRemoveRepo(atPath: repoPath)
        }
    }

    /// Implements LAYOUT-4.3. Ordering of (a)–(d) before (e) matches the
    /// orphan-surfaces / orphan-caches contracts in GIT-3.10 / GIT-4.10 /
    /// GIT-3.13 / GIT-3.11. No git is invoked; no on-disk files are
    /// touched. Re-resolves the repo by path because the user-facing
    /// confirmation sheet is now async (GIT-4.19) — `appState.repos`
    /// can mutate during the wait, and a stale snapshot of
    /// `repo.worktrees` would leave any worktree added mid-dialog with
    /// an orphan surface after `appState.removeRepo` drops the entry.
    private func performRemoveRepo(atPath repoPath: String) {
        guard let repo = appState.repos.first(where: { $0.path == repoPath }) else { return }
        // (a) Tear down live surfaces for running worktrees. Covers
        // stale-while-running surfaces kept alive by GIT-3.4.
        for wt in repo.worktrees where wt.state == .running {
            terminalManager.destroySurfaces(terminalIDs: wt.splitTree.allLeaves)
        }
        // (b) + (c) Stop repo-level and per-worktree watchers and clear
        // per-path caches. Shared with the relocate cascade — see
        // `RepoTeardown` for the rationale on the per-worktree loop.
        RepoTeardown.stopWatchersAndClearCaches(
            repo: repo,
            worktreeMonitor: worktreeMonitor,
            statsStore: statsStore,
            prStatusStore: prStatusStore,
            remoteBranchStore: remoteBranchStore
        )
        // (d) + (e) `AppState.removeRepo` clears selection when victim.
        appState.removeRepo(atPath: repo.path)
    }

    /// Runs `git worktree remove` and tears down the worktree after
    /// the caller confirms deletion. Surfaces failures via an error
    /// alert. `force` is set internally on retry from
    /// the GIT-4.4 dialog; see GIT-4.12.
    private func performDeleteWorktree(_ worktreePath: String, on host: NSWindow, force: Bool = false, endProcesses: [DetachedProcess]) {
        Task { @MainActor [weak host] in
            let result = await DeleteWorktreeFlow.delete(
                worktreePath: worktreePath,
                force: force,
                endProcesses: endProcesses,
                appState: $appState,
                terminalManager: terminalManager,
                statsStore: statsStore,
                prStatusStore: prStatusStore,
                teamEventDispatcher: teamEventDispatcher
            )
            switch result {
            case .success:
                return
            case .failure(.notFound), .failure(.mainCheckoutRejected):
                // UI gating already prevents these; silently no-op
                // matches the pre-refactor behavior.
                return
            case .failure(.gitFailedForceable(let stderr, let status)):
                guard let host, host.isVisible else { return }
                let config = ForceDeleteAlert.gitFailedForceableConfiguration(stderr: stderr, status: status)
                SheetAlert.present(config, on: host) { response in
                    guard response == .secondary else { return }
                    performDeleteWorktree(worktreePath, on: host, force: true, endProcesses: endProcesses)
                }
            case .failure(.gitFailedFinal(let msg)):
                NSLog("[Graftty] performDeleteWorktree: %@", msg)
                guard let host, host.isVisible else { return }
                let config = ForceDeleteAlert.gitFailedFinalConfiguration(message: msg)
                SheetAlert.present(config, on: host)
            }
        }
    }


    private func stopWorktreeWithConfirmation(_ worktreePath: String) {
        // The sheet opens after the context menu's action has returned, as in Delete.
        Task { @MainActor in
            await Self.stopWorktree(worktreePath, in: $appState, confirm: { repo, worktree in
                let work = PaneCommands.runningWork(appState: appState, terminalManager: terminalManager, worktree: worktree)
                guard !work.isEmpty else { return true }
                // TERM-1.3: use the sidebar label, which also names detached worktrees.
                return await WorktreeStopConfirmation.ask(name: sidebarLabel(for: worktree, in: repo), work: work,
                                                          on: workspaceWindow.window)
            }, destroySurfaces: { terminalManager.destroySurfaces(terminalIDs: $0) })
        }
    }

    static func stopWorktree(_ path: String, in state: Binding<AppState>,
                             confirm: (RepoEntry, WorktreeEntry) async -> Bool,
                             destroySurfaces: ([PaneSlotID]) -> Void) async {
        let isRunningTarget: (WorktreeEntry) -> Bool = { $0.path == path && $0.state == .running }
        guard let repo = state.wrappedValue.repos.first(where: { $0.worktrees.contains(where: isRunningTarget) }),
              let worktree = repo.worktrees.first(where: isRunningTarget),
              await confirm(repo, worktree) else { return }

        func currentIndices() -> (repo: Int, worktree: Int)? {
            let repos = state.wrappedValue.repos
            guard let repoIndex = repos.firstIndex(where: { $0.id == repo.id }),
                  let worktreeIndex = repos[repoIndex].worktrees.firstIndex(where: {
                      $0.id == worktree.id && isRunningTarget($0)
                  }) else { return nil }
            return (repoIndex, worktreeIndex)
        }

        // The worktree can change while the question is open, so read the current leaf list.
        guard let indices = currentIndices() else { return }
        destroySurfaces(state.wrappedValue.repos[indices.repo].worktrees[indices.worktree].splitTree.allLeaves)
        // Teardown can also call back into app state.
        guard let indices = currentIndices() else { return }
        state.wrappedValue.repos[indices.repo].worktrees[indices.worktree].prepareForStop()
    }

    /// PROJECT-1.3. Runs `GitInit.run` in the repo folder, flips
    /// `isGitTracked` to true, then rediscovers worktrees so the
    /// synthetic single-worktree entry is replaced by the real
    /// `git worktree list --porcelain` result. Surfaces failures via
    /// the same alert style as `addPath`'s init branch.
    private func initializeGitRepositoryInPlace(_ repo: RepoEntry) {
        Task { @MainActor in
            do {
                try await GitInit.run(at: repo.path)
            } catch {
                AddRepositoryAlert.presentGitInitFailure(path: repo.path, error: error)
                return
            }
            // `appState.repos` can mutate during `await` (the user could
            // remove the repo, or a relocate cascade could rewrite paths),
            // so each post-await mutation re-resolves the index by id.
            guard let idx = appState.repos.firstIndex(where: { $0.id == repo.id }) else { return }
            appState.repos[idx].isGitTracked = true

            let updatedRepo = appState.repos[idx]
            let discovered: [DiscoveredWorktree]
            do {
                discovered = try await WorktreeDiscovery.discover(repo: updatedRepo)
            } catch {
                NSLog("[Graftty] initializeGitRepositoryInPlace: discover failed for %@: %@",
                      repo.path, String(describing: error))
                return
            }
            guard let idx2 = appState.repos.firstIndex(where: { $0.id == repo.id }) else { return }
            appState.repos[idx2].worktrees = WorktreeReconciler.reconcile(
                existing: appState.repos[idx2].worktrees, discovered: discovered
            ).merged
            remoteBranchStore.refresh(repoPath: repo.path)
        }
    }

    private func selectAlreadyAdded(pickedPath: String, projectPath: String, worktreePath: String? = nil) -> Bool {
        guard let found = AddRepositoryAlert.alreadyAdded(pickedPath: pickedPath, projectPath: projectPath,
                                                          worktreePath: worktreePath, in: appState.repos) else { return false }
        if let path = found.worktreePath { selectWorktree(path) }
        // Selecting brings forward another window that already shows the worktree.
        let shown = found.worktreePath.flatMap { appState.worktree(forPath: $0) }.flatMap { workspaceWindows.windowShowing($0.id) }
        // The folder panel, a drop, or the notice for another dropped folder can still be open.
        Task { await SheetAlert.presentWhenReady(found.notice, preferring: (shown ?? workspaceWindow).window) }
        return true
    }

    private func addRepoFromPath(_ repoPath: String, pickedPath: String, selectWorktree: String?) {
        guard !selectAlreadyAdded(pickedPath: pickedPath, projectPath: repoPath, worktreePath: selectWorktree) else { return }

        Task { @MainActor in
            let registration: ProjectRegistration
            do {
                registration = try await ProjectRegistration.prepare(path: selectWorktree ?? repoPath)
            } catch {
                NSLog("[Graftty] addRepoFromPath: discover failed for %@: %@", repoPath, String(describing: error))
                let alert = NSAlert()
                alert.messageText = "Could not add project"
                alert.informativeText = "\(repoPath)\n\n\(String(describing: error))"
                alert.alertStyle = .warning
                alert.runModal()
                return
            }
            registration.apply(to: &appState)
            if let repo = appState.repos.first(where: { $0.path == registration.repo.path }) {
                worktreeMonitor.installRepoWatchers(repo: repo)
            }
            remoteBranchStore.refresh(repoPath: registration.repo.path)
            self.selectWorktree(registration.selectedWorktreePath)

            // After the repo lands in `appState` so the user sees the
            // new sidebar row before the nudge explains why its PR
            // column will stay empty. `try?` because a transient detect
            // failure means "no nudge", which is the safe default.
            Task.detached {
                guard let origin = try? await GitOriginHost.detect(repoPath: repoPath) else { return }
                await HostCLIInstallNudge.presentIfNeeded(for: origin.provider)
            }
        }
    }
}

/// Observes the paired hosts, which `MainWindow` does not, so the copy changes when one is added.
private struct EmptyDetail: View {
    @ObservedObject var remoteMacsModel: RemoteMacsModel
    let hasLocalProjects: Bool
    let onAddProject: () -> Void
    let onAddPath: (String) -> Void

    var body: some View {
        EmptyWorkspaceView(hasProjects: hasLocalProjects || !remoteMacsModel.savedRemoteMacs.isEmpty,
                           onAddProject: onAddProject, onAddPath: onAddPath)
    }
}

/// A window's selected local row and recent menu entries share the sidebar's labels.
/// Branch discovery can change the main-checkout label independently of AppState.
@MainActor
final class LocalBreadcrumbCache {
    typealias Selection = (repo: RepoEntry, worktree: WorktreeEntry)

    enum History {
        case local([BreadcrumbHistoryItem])
        case mixed([WorktreeNavigationTarget], local: [String: BreadcrumbHistoryItem])

        func items(remote: (RemoteMacIdentity, String) -> BreadcrumbHistoryItem?) -> [BreadcrumbHistoryItem] {
            switch self {
            case .local(let items): return items
            case .mixed(let targets, let local):
                return targets.compactMap { target in
                    switch target {
                    case .local(let path): return local[path]
                    case .remote(let identity, let path): return remote(identity, path)
                    }
                }
            }
        }
    }

    struct Rows {
        fileprivate var indices: (repo: Int, worktree: Int)?
        var selectedName: String?
        var previewInlinePane: PaneSlotID?
        var history = History.local([])

        func selection(in state: AppState) -> Selection? {
            guard let indices else { return nil }
            let repo = state.repos[indices.repo]
            return (repo, repo.worktrees[indices.worktree])
        }
    }

    private struct Key: Equatable {
        let revision: UUID
        let selectedID: UUID?
        let recent: [WorktreeNavigationTarget]
    }
    private var key: Key?
    private var branches: [(repoIndex: Int, name: String?)] = []
    private var cached = Rows()

    func rows(in state: AppState, selectedID: UUID?, recent: [WorktreeNavigationTarget],
              defaultBranch: (RepoEntry) -> String?,
              metadata: (RepoEntry, String?) -> SidebarLocalWorktreeMetadata) -> Rows {
        let nextKey = Key(revision: state.persistenceRevision, selectedID: selectedID, recent: recent)
        if key == nextKey, branches.allSatisfy({ defaultBranch(state.repos[$0.repoIndex]) == $0.name }) { return cached }

        var rows = Rows()
        var paths = Set<String>()
        var hasRemoteHistory = false
        var items: [String: BreadcrumbHistoryItem] = [:]
        for target in recent {
            switch target {
            case .local(let path): paths.insert(path)
            case .remote: hasRemoteHistory = true
            }
        }
        branches.removeAll(keepingCapacity: true)
        for (repoIndex, repo) in state.repos.enumerated() {
            if paths.isEmpty && (selectedID == nil || rows.indices != nil) { break }
            var labels: [UUID: String]?
            for (worktreeIndex, worktree) in repo.worktrees.enumerated() {
                let selected = worktree.id == selectedID
                let visited = paths.remove(worktree.path) != nil && worktree.state.hasOnDiskWorktree
                guard selected || visited else { continue }
                if labels == nil {
                    let branch = defaultBranch(repo)
                    branches.append((repoIndex, branch))
                    labels = metadata(repo, branch).labels
                }
                let name = labels?[worktree.id]
                if selected {
                    rows.indices = (repoIndex, worktreeIndex)
                    rows.selectedName = name
                    if let slot = worktree.presentationPane, worktree.visiblePaneSlots.contains(slot),
                       !worktree.hasCompletedContent(in: slot) {
                        rows.previewInlinePane = slot
                    }
                }
                if visited, let name {
                    items[worktree.path] = BreadcrumbHistoryItem(target: .local(worktree.path),
                        repoName: repo.displayName, worktreeName: name, branchName: worktree.displayBranch, remoteMacName: nil)
                }
            }
        }
        rows.history = hasRemoteHistory ? .mixed(recent, local: items) : .local(recent.compactMap { items[$0.path] })
        key = nextKey
        cached = rows
        return rows
    }
}
