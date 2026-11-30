import SwiftUI
import AppKit
import GrafttyKit
import GrafttyProtocol
import GrafttyCommandUI
import GrafttyRemoteClient

private extension WorktreeManagementResponse {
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
    @ObservedObject var hostPairingCoordinator: RemoteMacHostPairingCoordinator
    @ObservedObject private var iconStore = SidebarHostController.shared
    @ObservedObject private var previewWindows = FilePreviewWindows.shared
    @ObservedObject var remoteMacsModel: RemoteMacsModel
    let appStateChanges: AppStateChanges
    let makeRemoteMacPairingDriver: () throws -> AddRemoteMacPairingDriving

    @EnvironmentObject private var updaterController: UpdaterController
    @Environment(\.agentWorkspaceRequest) private var agentWorkspaceRequest
    @Environment(\.localAttentionAnswer) private var localAttentionAnswer

    /// One right-hand column, agents above Context, for every worktree (LAYOUT-2.266).
    @AppStorage("workspaceSidebar.visible") private var showsWorktreeContext = true
    @AppStorage(WorkspaceGalleryColumn.contextMinimizedKey) private var contextMinimized = false
    @State private var requestedRemoteAgent: String?
    @State private var sidebarNavigation: SidebarNavigationState

    /// Column visibility state — must be a real `@State` rather than a
    /// `.constant(...)` so the toolbar toggle button actually toggles.
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    /// Lifted from SidebarView so the ⌘T command handler (scoped to the
    /// SwiftUI scene commands block, which can't reach view-local state)
    /// can present the Add Worktree sheet pre-scoped to the current repo.
    @State private var pendingAddWorktree: AddWorktreeRequest?
    @State private var isShowingAddRemoteMacSheet = false
    @State private var isShowingLinuxHostSetupSheet = false
    @State private var pendingHostMaintenance: LinuxHostMaintenanceRequest?
    @State private var linuxHostSetupClient: LinuxHostTrustRequest?
    @State private var pendingAddRemoteWorktree: RemoteAddWorktreeRequest?
    @State private var worktreeHistory = WorktreeNavigationHistory()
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
        hostPairingCoordinator: RemoteMacHostPairingCoordinator,
        remoteMacsModel: RemoteMacsModel,
        appStateChanges: AppStateChanges,
        makeRemoteMacPairingDriver: @escaping () throws -> AddRemoteMacPairingDriving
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
        self.hostPairingCoordinator = hostPairingCoordinator
        self.remoteMacsModel = remoteMacsModel
        self.appStateChanges = appStateChanges
        self.makeRemoteMacPairingDriver = makeRemoteMacPairingDriver
        let workspaceWindow = WorkspaceWindowSelection()
        _workspaceWindow = State(initialValue: workspaceWindow)
        _remoteViewer = StateObject(wrappedValue: RemoteWorktreeViewerController(
            model: remoteMacsModel,
            surfaces: terminalManager,
            allowsAppFocus: { workspaceWindows.active === workspaceWindow },
            resolveWorktreeRoute: { try await remoteMacsModel.resolveWorktreeRoute($1, from: $0, excluding: $2) }
        ))
    }

    private struct RemoteAddWorktreeRequest: Identifiable {
        let id = UUID()
        let remoteMac: RemoteMac
        let repository: RemoteRepositoryInfo
        var hostContext: AddWorktreeHostContext? = nil
        var name = ""
        var branch: String? = nil
        var agent = WorktreeAgentConfiguration()
    }

    @ViewBuilder private func remoteWorkspaceContent(for remote: RemoteMac) -> some View {
        if let snapshot = selectedRemoteWorktreeSnapshot {
            RemoteWorkspaceContentView(viewer: remoteViewer, terminalManager: terminalManager,
                worktree: snapshot, identity: RemoteMacIdentity(remote), focused: focusedRemoteTerminalID,
                onFocus: { terminalID in
                    if let terminalID {
                        attentionOpenGeneration &+= 1
                        remoteViewer.focusTerminal(terminalID)
                    } else if isActiveWorkspaceWindow {
                        terminalManager.clearFocus()
                    }
                }, onPaneCommandTargetChange: { pane in
                    workspaceWindow.remotePaneID = pane
                }, agentScrollbackMaps: agentScrollbackMaps, attentionContext: selectedContext,
                contextPanel: hasContextInspector ? AnyView(contextInspector(inColumn: true)) : nil, contextActions: contextActions, showsSidebar: showsWorktreeContext, requestedAgent: requestedRemoteAgent, consumeAgentRequest: { requestedRemoteAgent = nil }, launchAgent: { provider, operationID in
                    let response = try await remoteMacsModel.sendWorktreeManagement(identity: RemoteMacIdentity(remote),
                        request: .addAgent(worktreeID: snapshot.path, provider: provider, operationID: operationID))
                    switch response {
                    case .created(_, let session): return session
                    case .error(_, let message, _, _): throw AgentLaunchError(message)
                    default: throw AgentLaunchError("The host returned an unexpected response.")
                    }
                }, conversationRequest: { id, action in
                    try await remoteMacsModel.sendWorktreeManagement(identity: RemoteMacIdentity(remote),
                        request: .agentConversation(worktreeID: snapshot.path, agentID: id, action: action))
                }, chatConnection: { agentID in
                    remoteMacsModel.agentChatConnection(identity: RemoteMacIdentity(remote),
                        worktreePath: snapshot.path, agentID: agentID)
                })
                .id(RemoteWorktreeViewerController.WorktreeKey(identity: RemoteMacIdentity(remote), worktreePath: snapshot.path))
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
                appStateChanges: appStateChanges,
                selectedLocalWorktreePath: selectedLocalWorktreePath,
                selectedRemoteIdentity: selectedRemoteIdentity,
                selectedRemoteWorktreePath: selectedRemoteWorktreePath,
                selectedRemotePaneSessionName: selectedRemotePaneSessionName,
                onSelect: selectWorktree,
                onOpenAttention: openAttentionTarget,
                onSelectAgent: selectAgent,
                onNavigationIntent: {
                    pendingRemoteNotificationActivation = nil
                    attentionOpenGeneration &+= 1
                    routeSelector.cancel()
                    remoteViewer.cancelRouteRecovery()
                },
                onSelectRemoteMac: selectRemoteMac,
                onSelectRemoteWorktree: selectRemoteWorktree,
                onWakeRemoteWorktree: selectRemoteWorktree,
                onAddRemoteWorktree: { beginAddRemoteWorktree($0, repository: $1) },
                onAddRemoteWorktreeWithHost: { mac, repository, context, name, branch, agent in
                    pendingAddRemoteWorktree = RemoteAddWorktreeRequest(remoteMac: mac, repository: repository,
                                                                        hostContext: context, name: name, branch: branch, agent: agent)
                },
                onDeleteRemoteWorktree: deleteRemoteWorktree,
                onAddRemoteMac: { isShowingAddRemoteMacSheet = true },
                onSetupLinuxHost: presentLinuxHostSetup,
                onUpdateHost: { remote in
                    if let pin = remoteMacsModel.maintenanceHost(for: remote) {
                        pendingHostMaintenance = .init(remote: remote, pinnedHost: pin)
                    }
                },
                onAddRepo: addRepository,
                onAddPath: addPath,
                onRemoveRepo: removeRepoWithConfirmation,
                onInitializeGit: initializeGitRepositoryInPlace,
                onStopWorktree: stopWorktreeWithConfirmation,
                onDeleteWorktree: deleteWorktreeWithConfirmation,
                onAddWorktree: addWorktree,
                pendingAddWorktree: $pendingAddWorktree,
                navigation: sidebarNavigation
            )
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
            MainWindowDetailLayout(headerWash: WorktreeHeaderWash(
                identity: selectedIdentity,
                project: selectedIdentityProject, iconData: selectedIdentityImageData,
                background: terminalManager.theme.background, isDark: terminalManager.theme.isDark),
                chromeBackground: terminalManager.theme.background) {
                breadcrumbBar
            } content: {
                if let wakeFlow = routeSelector.wakeFlow {
                    WakingWorktreeView(flow: wakeFlow, theme: terminalManager.theme, onTryAgain: {
                        selectRemoteWorktree(wakeFlow.remoteMac, worktreePath: wakeFlow.worktreePath)
                    })
                } else if let selectedRemoteMac {
                    if let row = selectedRemoteWorktreeSnapshot, row.showsCreationProgress,
                       let progress = row.creationProgress {
                        WorktreeCreationDetailView(progress: progress,
                            foreground: terminalManager.theme.foreground, background: terminalManager.theme.background,
                            onOpenTerminal: row.state == .closed ? {
                                remoteViewer.selectRemoteWorktree(selectedRemoteMac, worktreePath: row.path,
                                    acknowledging: false, inspectingCreation: false)
                            } : nil)
                    } else if selectedRemoteWorktreePath != nil, selectedRemoteWorktreeSnapshot != nil {
                        remoteWorkspaceContent(for: selectedRemoteMac)
                    } else if remoteViewer.isOpeningSelectedWorktree {
                        ProgressView("Starting remote worktree…")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ContentUnavailableView(
                            selectedRemoteMac.label,
                            systemImage: "laptopcomputer.and.arrow.down",
                            description: Text(selectedRemoteMac.lastKnownBaseURL?.absoluteString ?? "Remote Mac selected.")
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
                } else if let worktree = selectedWorktreeBinding {
                    let worktreeID = worktree.wrappedValue.id
                    WorkspaceContentView(
                        terminalManager: terminalManager,
                        worktree: worktree,
                        onFocusTerminal: { terminalID in
                            guard selectedWorktree?.id == worktreeID,
                                  worktree.wrappedValue.splitTree.containsLeaf(terminalID) else { return }
                            attentionOpenGeneration &+= 1
                            // A remote pane selection shows no connecting
                            // screen, so this terminal can be focused while
                            // one resolves; the focus supersedes it.
                            routeSelector.cancelPaneSelection()
                            // Persist the focus change on the model BEFORE
                            // routing to libghostty: `TERM-2.3`'s focus-
                            // restore after a worktree switch reads
                            // `focusedPaneSlotID`, so a mouse-click that
                            // only called `setFocus` (the libghostty side)
                            // used to let focus snap back to the first leaf
                            // on the next return visit.
                            if let wtPath = selectedLocalWorktreePath {
                                appState.setFocusedTerminal(terminalID, forWorktreePath: wtPath)
                                // STATE-2.4: viewing a pane clears notifications;
                                // agent requests remain until provider progress.
                                appState.viewPaneAttention(terminalID, forWorktreePath: wtPath)
                            }
                            terminalManager.setFocus(terminalID)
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
                            PaneCommands.closePane(appState: $appState, terminalManager: terminalManager,
                                targetID: slot, userInitiated: true)
                        },
                        agentLiveness: claudeSessionRegistry,
                        onActivateTerminal: { terminalID in
                            makePaneFirstResponder(terminalID, when: { terminalManager.focusedTerminalID == terminalID })
                        },
                        onClearFocus: {
                            if isActiveWorkspaceWindow { terminalManager.clearFocus() }
                        },
                        agentScrollbackMaps: agentScrollbackMaps, attentionContext: selectedContext,
                        contextPanel: hasContextInspector ? AnyView(contextInspector(inColumn: true)) : nil,
                        contextActions: contextActions, showsSidebar: showsWorktreeContext
                    ).id(worktreeID)
                } else {
                    ContentUnavailableView(
                        "No Worktree Selected",
                        systemImage: "terminal",
                        description: Text("Select a worktree from the sidebar or add a repository.")
                    )
                }
            } inspector: {
                // A local workspace shows Context beneath its gallery instead (LAYOUT-2.253).
                if !showsWorkspaceColumn { contextInspector(inColumn: false).frame(width: 360) }
            }
            .ignoresSafeArea(.container, edges: .top)
        }
        // Tint the NSWindow to match the terminal theme: background color,
        // transparent titlebar + full-size content view, and NSAppearance
        // matching the theme's dark/light-ness so system chrome (traffic
        // lights, context menus, alerts) renders with correct contrast.
        .windowBackgroundTint(theme: terminalManager.theme)
        .onChange(of: terminalManager.theme, initial: true) { _, theme in
            previewWindows.updateTheme(theme)
        }
        .installUpdateBadgeAccessory(controller: updaterController)
        .sheet(item: remotePairingRequestBinding) { request in
            RemotePairingRequestSheet(
                request: request,
                onAccept: {
                    Task {
                        // Surface a failed confirm (peer-store write error,
                        // nonce expired between display and tap). Otherwise
                        // `refreshPendingRequest` just clears `pendingRequest`
                        // and the sheet vanishes exactly as if it succeeded.
                        if case .failure(let error) = await hostPairingCoordinator.confirm() {
                            presentRemotePairingConfirmFailure(error)
                        }
                    }
                },
                onDeny: {
                    Task { await hostPairingCoordinator.deny() }
                }
            )
            .interactiveDismissDisabled(true)
        }
        .sheet(isPresented: $isShowingAddRemoteMacSheet) {
            AddRemoteMacSheet(
                model: remoteMacsModel,
                makePairingDriver: makeRemoteMacPairingDriver,
                onCancel: { isShowingAddRemoteMacSheet = false },
                onPaired: { isShowingAddRemoteMacSheet = false }
            )
        }
        .sheet(isPresented: $isShowingLinuxHostSetupSheet) {
            if let linuxHostSetupClient {
                LinuxHostSetupSheet(
                    client: linuxHostSetupClient,
                    initialProjects: appState.repos.filter(\.isGitTracked).map { repo in
                        LinuxHostProject(
                            localPath: repo.path,
                            branch: repo.worktrees.first { $0.path == repo.path }?.branch ?? repo.defaultBranchHint ?? "",
                            directoryName: URL(fileURLWithPath: repo.path).lastPathComponent
                        )
                    },
                    onConnect: completeLinuxHostSetup
                )
            }
        }
        .sheet(item: $pendingHostMaintenance) { request in
            LinuxHostMaintenanceSheet(remote: request.remote, pinnedHost: request.pinnedHost,
                onValidated: { destination in
                    try remoteMacsModel.saveMaintenanceDestination(destination, for: RemoteMacIdentity(request.remote))
                }, onReconnect: {
                    do { try await remoteMacsModel.reconnectAfterMaintenance(request.remote); return true }
                    catch { return false }
                })
        }
        .sheet(item: $pendingAddRemoteWorktree) { request in
            AddWorktreeSheet(
                repoDisplayName: "\(request.repository.displayName) on \(request.remoteMac.label)",
                initialWorktreeName: request.name,
                branchEntries: request.repository.branches.map {
                    BranchPickerEntry(
                        name: $0.name,
                        source: $0.source == .local ? .local : .remoteOnly,
                        lastCommitDate: $0.lastCommitDate,
                        mountedWorktreePath: $0.mountedWorktreeID,
                        pr: $0.pullRequest.map {
                            .init(number: $0.number, title: $0.title)
                        }
                    )
                },
                defaultBranchStatus: request.repository.defaultBranchStatus.map {
                    .init(
                        branchName: $0.branchName,
                        remoteRef: $0.remoteRef,
                        behindCount: $0.behindCount
                    )
                },
                onPullDefaultBranch: {
                    let response = await remoteMacsModel.pullDefaultBranch(
                        on: request.remoteMac,
                        repositoryID: request.repository.id
                    )
                    return response.errorMessage
                },
                onSubmit: { worktreeName, branch, agent in
                    let response = await remoteMacsModel.createWorktree(
                        on: request.remoteMac,
                        repositoryID: request.repository.id,
                        worktreeName: worktreeName,
                        branch: branch,
                        agent: agent
                    )
                    if case .created = response {
                        request.hostContext?.onCreated()
                        pendingAddRemoteWorktree = nil
                        return nil
                    }
                    return response.errorMessage
                        ?? "The remote Mac returned an unexpected response."
                },
                onCancel: { pendingAddRemoteWorktree = nil },
                existingBranch: request.branch,
                initialAgent: request.agent,
                hostContext: request.hostContext.map { context in
                    AddWorktreeHostContext(projectName: context.projectName, choices: context.choices, selectedID: context.selectedID, onSelect: { id, name, branch, agent in
                        pendingAddRemoteWorktree = nil
                        context.onSelect(id, name, branch, agent)
                    }, onCreated: context.onCreated)
                }
            )
        }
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
        .persistSidebarWidth(to: Binding(
            get: { appState.sidebarWidth },
            set: { if isActiveWorkspaceWindow { appState.sidebarWidth = $0 } }
        ), when: true)
        .onChange(of: selectedVoicePaneID) { _, _ in
            voiceDictation.cancel()
        }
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
            makePaneFirstResponder(target.pane, when: {
                workspaceWindows.active === owner && owner.worktreeID == worktree.id
                    && appState.worktree(forPath: target.worktreePath)?.focusedPaneSlotID == target.pane
            }, onFocused: {
                terminalManager.view(for: target.pane)?.window?.makeKeyAndOrderFront(nil)
            })
        }
        .onChange(of: currentNavigationTarget, initial: true) { _, target in
            worktreeHistory.record(target)
            if selectedRemoteWorktreePath == nil { workspaceWindow.remotePaneID = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeMainNotification)) { event in
            guard let window = event.object as? NSWindow, workspaceWindow.window === window else { return }
            activateWorkspaceWindow()
        }
        .onChange(of: appState.selectedWorktreePath) { _, path in
            guard isActiveWorkspaceWindow, path != selectedLocalWorktreePath else { return }
            if let path {
                guard let worktree = appState.worktree(forPath: path), showLocalWorktree(worktree) else { return }
                setWorktreeSurfacesVisible(true, worktreePath: path)
            } else {
                showLocalWorktree(nil)
            }
        }
        .onChange(of: selectedLocalWorktreePath, initial: true) { _, newPath in
            guard let newPath else {
                terminalManager.surfaceBudget.trim(using: appState.runningSplitTreesByPath())
                return
            }
            terminalManager.surfaceBudget.noteSelected(
                worktreePath: newPath,
                splitTreesByPath: appState.runningSplitTreesByPath()
            )
        }
        .onChange(of: remoteMacsModel.worktreePanesByRemote) { _, snapshots in
            remoteViewer.reconcile(worktreePanesByRemote: snapshots)
            retryPendingRemoteNotificationActivation()
        }
        .onChange(of: remoteMacsModel.notificationActivation) { _, _ in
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
    /// 1. Saved non-default frame, if it overlaps a connected screen → apply as-is.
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

    private var selectedIdentityProject: SidebarProject? {
        if let remote = selectedRemoteWorktreeSnapshot {
            let id = SidebarProjection.projectID(remote)
            return appState.sidebarNavigation?.cachedProjects.first { $0.id == id }
                ?? SidebarProjection.projects([remote]).first
        }
        return selectedRepo.map { iconStore.project(for: $0, owner: iconStore.owner) }
    }

    private var selectedIdentity: WorktreeIconIdentity {
        if let remote = selectedRemoteWorktreeSnapshot {
            return remote.iconIdentity
        }
        if let worktree = selectedWorktree, let repo = selectedRepo { return worktree.iconIdentity(in: repo) }
        return .resolve(isMainCheckout: isHomeCheckout, emoji: selectedWorktree?.emoji)
    }

    private var selectedIdentityImageData: Data? {
        guard case .drawing = selectedIdentity else { return selectedProjectIconData }
        if let remote = selectedRemoteWorktreeSnapshot { return iconStore.remoteDrawingData(for: remote) }
        return selectedWorktree.flatMap { iconStore.drawingData(for: $0) }
    }

    private var selectedProjectIconData: Data? {
        if selectedRemoteWorktreeSnapshot != nil {
            return selectedIdentityProject.flatMap { iconStore.remoteIcons[$0.id] }
        }
        return selectedRepo.flatMap { iconStore.iconData(for: $0) }
    }

    private var selectedRepo: RepoEntry? {
        guard let path = selectedLocalWorktreePath else { return nil }
        return appState.repo(forWorktreePath: path)
    }

    private var currentNavigationTarget: WorktreeNavigationTarget? {
        if let identity = selectedRemoteIdentity {
            return selectedRemoteWorktreePath.map { .remote(identity, $0) }
        }
        return selectedLocalWorktreePath.map { .local($0) }
    }

    private var agentTabOpener: ((String) -> Void)? {
        if selectedRemoteIdentity != nil { return { requestedRemoteAgent = $0 } }
        guard let worktree = selectedWorktreeBinding else { return nil }
        return { id in
            guard let slot = worktree.wrappedValue.showAgentTab(id), isActiveWorkspaceWindow else { return }
            if worktree.wrappedValue.showsNonTerminalContent(in: slot) { terminalManager.clearFocus() }
            else { terminalManager.setFocus(slot) }
        }
    }

    private var hasContextInspector: Bool { showsWorktreeContext && selectedContext != nil }

    /// Whether the detail shows a workspace, which hosts Context in its gallery column.
    private var showsWorkspaceColumn: Bool {
        guard routeSelector.wakeFlow == nil else { return false }
        if selectedRemoteMac != nil {
            guard let row = selectedRemoteWorktreeSnapshot, selectedRemoteWorktreePath != nil else { return false }
            return !(row.showsCreationProgress && row.creationProgress != nil)
        }
        guard selectedWorktreeBinding != nil else { return false }
        return !(selectedWorktree.map { $0.showsCreationProgress && $0.creationProgress != nil } ?? false)
    }

    /// In the workspace column Context takes the column's width and its close
    /// button minimizes it; alone it is a fixed inspector that closes (LAYOUT-2.267).
    @ViewBuilder private func contextInspector(inColumn: Bool) -> some View {
        if showsWorktreeContext, let context = selectedContext {
            WorktreeContextPanel(context: context, theme: terminalManager.theme.core, hostLabel: selectedHostLabel,
                minimizes: inColumn, readTranscript: transcriptReader, showAgent: agentTabOpener,
                onClose: { if inColumn { contextMinimized = true } else { showsWorktreeContext = false } })
                .environment(\.worktreeContextActions, contextActions)
        }
    }

    /// Shared by Context and by the requests on agent cards.
    private var contextActions: WorktreeContextActions {
        WorktreeContextActions(openWorktree: { [identity = selectedRemoteIdentity] path, _ in
            openContextWorktree(path, remoteIdentity: identity)
        }, revealInTerminal: { [identity = selectedRemoteIdentity] request in
            await revealInTerminal(request, remoteIdentity: identity)
        }, answerQuestion: contextAnswer, dismissNotice: contextNoticeDismissal)
    }

    /// Answers go to this Mac's own pane, or through the selected remote Mac.
    private var contextAnswer: (@MainActor (AttentionAnswer) async -> String?)? {
        if let identity = selectedRemoteIdentity {
            return { [remoteMacsModel] answer in
                do {
                    return AttentionAnswer.failureMessage(for: try await remoteMacsModel.sendWorktreeManagement(identity: identity,
                        request: answer.request))
                } catch {
                    return "Couldn't reach that Mac to answer."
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
                } catch { return "Couldn't reach that Mac to dismiss the notice." }
            }
        }
        return { worktree, occurrence in
            SidebarHostNavigation.acknowledge(in: &appState, worktreeID: worktree.path, paneID: nil, occurrence: occurrence)
                ? nil : "This notice has already cleared."
        }
    }

    private var transcriptReader: (@MainActor (String) async -> String?)? {
        guard selectedRemoteIdentity == nil else { return nil }
        return { id in await readAgentTranscript(id) }
    }

    private func readAgentTranscript(_ id: String) async -> String? {
        guard let agent = selectedWorktree?.agents.first(where: { $0.id == id }) else { return nil }
        do { return try await OffMainIO.run { try AgentArchiveStore().preview(agent) } }
        catch { return "Could not read transcript: " + error.localizedDescription }
    }

    private func historyItem(_ target: WorktreeNavigationTarget) -> BreadcrumbHistoryItem? {
        switch target {
        case .local(let path):
            guard let worktree = appState.worktree(forPath: path),
                  worktree.state.hasOnDiskWorktree,
                  let repo = appState.repo(forWorktreePath: path) else { return nil }
            let name = SidebarWorktreeLabel.text(
                for: worktree, inRepoAtPath: repo.path,
                siblingPaths: repo.worktrees.map(\.path),
                defaultBranch: remoteBranchStore.resolvedDefaultBranch(forRepoAt: repo.path, hint: repo.defaultBranchHint)
            )
            return BreadcrumbHistoryItem(target: target, repoName: repo.displayName,
                worktreeName: name, branchName: worktree.displayBranch, remoteMacName: nil)
        case .remote(let identity, let path):
            guard remoteMacsModel.connectionState(for: identity) == .connected,
                  let mac = remoteMacsModel.savedRemoteMacs.first(where: { RemoteMacIdentity($0) == identity }),
                  let worktree = remoteMacsModel.worktreePanesByRemote[identity]?.first(where: {
                      $0.path == path && ($0.origin?.relayDepth ?? 0) <= 1
                  }), worktree.state.hasOnDiskWorktree else { return nil }
            return BreadcrumbHistoryItem(target: target, repoName: worktree.repoDisplayName,
                worktreeName: worktree.displayName, branchName: worktree.displayBranch, remoteMacName: mac.label)
        }
    }

    private func isHistoryTargetAvailable(_ target: WorktreeNavigationTarget) -> Bool {
        historyItem(target) != nil
    }

    private func navigateWorktreeHistory(forward: Bool) {
        worktreeHistory.record(currentNavigationTarget)
        guard let target = worktreeHistory.navigate(forward: forward, isAvailable: isHistoryTargetAvailable) else { return }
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

    private var remotePairingRequestBinding: Binding<PendingRemotePairingRequest?> {
        Binding(
            get: { isActiveWorkspaceWindow ? hostPairingCoordinator.pendingRequest : nil },
            set: { _ in }
        )
    }

    /// The pairing consent sheet dismisses on any terminal outcome, so a
    /// failed Accept (peer-store write failure, or the nonce expiring before
    /// the user tapped) would otherwise be indistinguishable from success.
    @MainActor
    private func presentRemotePairingConfirmFailure(_ error: PairingErrorResponse) {
        let alert = NSAlert()
        alert.messageText = "Could not pair remote Mac"
        alert.informativeText = error.error
        alert.alertStyle = .warning
        alert.runModal()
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
    private var selectedHostLabel: String? {
        if let selectedRemoteMac {
            return WorktreeHostLabel.text(isLocal: false, hostLabel: selectedRemoteMac.label, projectIsOnSeveralHosts: true)
        }
        guard selectedWorktree != nil else { return nil }
        let isShared = selectedRepo?.originKey.map { SidebarHostController.shared.multiHostOriginKeys.contains($0) } ?? false
        return WorktreeHostLabel.text(isLocal: true, hostLabel: "", projectIsOnSeveralHosts: isShared)
    }
    private var selectedPortChips: HeaderPortChips {
        if selectedRemoteMac != nil {
            guard let row = selectedRemoteWorktreeSnapshot, (row.origin?.relayDepth ?? 0) == 0 else { return .init(entries: []) }
            return .init(entries: (row.portBindings ?? [:]).flatMap { session, bindings in
                bindings.map { .init(binding: $0, session: session) }
            })
        }
        guard let selectedWorktree else { return .init(entries: []) }
        return .init(entries: selectedWorktree.splitTree.allLeaves.flatMap { slot in
            (portBindings.bindings[slot] ?? []).map { .init(binding: $0, session: nil) }
        })
    }
    private var breadcrumbBar: BreadcrumbBar {
        BreadcrumbBar(
            repoName: selectedRemoteWorktreeSnapshot?.repoDisplayName
                ?? selectedRepo?.displayName,
            worktreeDisplayName:
                selectedRemoteWorktreeSnapshot?.displayName
                ?? worktreeDisplayName,
            worktreeEmoji: BreadcrumbBar.selectedWorktreeEmoji(
                localEmoji: selectedWorktree?.emoji,
                remoteWorktree: selectedRemoteWorktreeSnapshot
            ),
            worktreePath: selectedRemoteWorktreeSnapshot?.path
                ?? selectedWorktree?.path,
            branchName: selectedRemoteWorktreeSnapshot?.displayBranch
                ?? selectedWorktree?.displayBranch,
            isHomeCheckout:
                selectedRemoteWorktreeSnapshot?.isMainCheckout
                ?? isHomeCheckout,
            prInfo: selectedRemoteWorktreeSnapshot == nil
                ? prInfo
                : nil,
            theme: terminalManager.theme,
            sidebarHidden: columnVisibility == .detailOnly,
            canGoBack: worktreeHistory.target(forward: false, isAvailable: isHistoryTargetAvailable) != nil,
            canGoForward: worktreeHistory.target(forward: true, isAvailable: isHistoryTargetAvailable) != nil,
            historyItems: worktreeHistory.recentTargets.compactMap(historyItem),
            currentTarget: currentNavigationTarget,
            onGoBack: { navigateWorktreeHistory(forward: false) },
            onGoForward: { navigateWorktreeHistory(forward: true) },
            onSelectHistory: selectHistoryTarget,
            onRefreshPR: { if let path = selectedLocalWorktreePath { refreshPR(worktreePath: path) } },
            project: selectedIdentityProject, projectIconData: selectedIdentityImageData,
            worktreeIdentity: selectedIdentity,
            previewWorktreePath: selectedRemoteIdentity.map { "remote-preview:\($0):\(selectedRemoteWorktreeSnapshot?.path ?? "")" } ?? selectedWorktree?.path,
            previewInlinePane: selectedRemoteIdentity != nil ? nil : selectedWorktree.flatMap { worktree in
                worktree.presentationPane.flatMap { slot in
                    worktree.visiblePaneSlots.contains(slot) && !worktree.hasCompletedContent(in: slot) ? slot : nil
                }
            },
            previewWorktreeForPane: { [weak terminalManager] pane in terminalManager?.worktreePath(for: pane) },
            previewCatalogRequest: selectedPreviewCatalogRequest,
            onToggleContext: selectedWorktree != nil || selectedRemoteWorktreeSnapshot != nil ? { showsWorktreeContext.toggle() } : nil,
            showsContext: showsWorktreeContext,
            hostLabel: selectedHostLabel,
            portChips: selectedPortChips,
            onOpenPort: selectedRemotePortOpener
        )
    }
    private var selectedPreviewCatalogRequest: ((RemoteOpenRequest) async throws -> RemoteOpenResponse)? {
        guard let identity = selectedRemoteIdentity, let snapshot = selectedRemoteWorktreeSnapshot else { return nil }
        return { request in
            let response = try await remoteMacsModel.sendWorktreeManagement(identity: identity,
                request: .openResource(worktreeID: snapshot.path, request: request))
            guard case .openResource(let result) = response else { throw RemoteOpenStore.Failure.invalidFile }
            return result
        }
    }
    private var selectedRemotePortOpener: ((HeaderPortChips.Entry) -> Void)? {
        guard let mac = selectedRemoteMac, let row = selectedRemoteWorktreeSnapshot else { return nil }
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
                alert.informativeText = "\(error.localizedDescription)\nOn a Mac host, check Settings → Device Pairing → Port forwarding. For a Linux host, rerun setup to enable localhost forwarding unless it was explicitly disabled."
                alert.runModal()
            }
        }
    }
    private var selectedRemoteWorktreePath: String? { remoteViewer.selectedRemoteWorktreePath }
    private var selectedRemotePaneSessionName: String? { remoteViewer.selectedRemotePaneSessionName }
    private var selectedRemoteMac: RemoteMac? { remoteViewer.selectedRemoteMac }
    private var selectedRemoteWorktreeSnapshot: WorktreePanes? { remoteViewer.selectedWorktreeSnapshot }
    private var focusedRemoteTerminalID: PaneSlotID? { remoteViewer.focusedTerminalID }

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

    /// Scrolls the context worktree's agent pane, local or remote, to a timeline message.
    private func revealInTerminal(_ request: TerminalRevealRequest, remoteIdentity: RemoteMacIdentity?) async -> Bool {
        let handle: SurfaceHandle?
        if let remoteIdentity {
            handle = remoteViewer.existingTerminalID(identity: remoteIdentity, worktreePath: request.worktree.path,
                                                     sessionName: request.paneID).flatMap { terminalManager.handle(for: $0) }
        } else {
            handle = terminalManager.handle(forSessionName: request.paneID)
        }
        guard let handle else { return false }
        return await handle.reveal(eventID: request.eventID, messages: request.messages)
    }

    private var agentScrollbackMaps: [PaneSlotID: AgentScrollbackMap] {
        guard let context = selectedContext else { return [:] }
        let sessions = context.scrollbackPaneIDs
        guard !sessions.isEmpty else { return [:] }
        let worktree = context.worktree.path
        let timeline = WorktreeTimeline(context)
        let forge = context.worktree.sidebar?.history?.forgeEvents ?? []
        var maps: [PaneSlotID: AgentScrollbackMap] = [:]
        for session in sessions {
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
        if let remote = selectedRemoteWorktreeSnapshot { return sidebarNavigation.worktreeContext(remote) }
        guard selectedRemoteIdentity == nil, let path = selectedWorktree?.path else { return nil }
        return sidebarLocalWorktree(atPath: path, state: appState, owner: iconStore.owner, titles: terminalManager.displayTitles,
            liveness: claudeSessionRegistry.livenessBySession, prBadge: prStatusStore.infos[path].map { PRBadge(from: $0) },
            defaultBranch: { remoteBranchStore.resolvedDefaultBranch(forRepoAt: $0.path, hint: $0.defaultBranchHint) })
            .map { sidebarNavigation.worktreeContext($0) }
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
            pendingAddWorktree = AddWorktreeRequest(repo: repo, prefill: prefill)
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

    private var isHomeCheckout: Bool {
        guard let repo = selectedRepo, let wt = selectedWorktree else { return false }
        return wt.path == repo.path
    }

    private var worktreeDisplayName: String? {
        guard let repo = selectedRepo, let wt = selectedWorktree else { return nil }
        let defaultBranch = remoteBranchStore.resolvedDefaultBranch(
            forRepoAt: repo.path,
            hint: repo.defaultBranchHint
        )
        return SidebarWorktreeLabel.text(
            for: wt,
            inRepoAtPath: repo.path,
            siblingPaths: repo.worktrees.map(\.path),
            defaultBranch: defaultBranch
        )
    }

    private var prInfo: PRInfo? {
        guard let path = selectedWorktree?.path else { return nil }
        return prStatusStore.infos[path]
    }

    private func refreshPR(worktreePath path: String) {
        guard let worktree = appState.worktree(forPath: path),
              let repo = appState.repo(forWorktreePath: path) else { return }
        prStatusStore.refresh(worktreePath: path, repoPath: repo.path, branch: worktree.branch)
    }

    /// Selects a worktree *and* focuses a specific pane within it. Used by
    /// the sidebar's per-pane title rows so clicking "claude" under a
    /// worktree both activates that worktree and focuses Claude's pane.
    private func openAttentionTarget(_ item: SidebarActivityItem) async -> Bool {
        attentionOpenGeneration &+= 1
        let generation = attentionOpenGeneration
        routeSelector.cancel()
        let routeIntent = remoteViewer.beginRouteSelection()
        defer { remoteViewer.endRouteSelection(routeIntent) }
        if let route = remoteMacsModel.relayRouter.resolveWorktree(item.worktreeID),
           let mac = remoteMacsModel.savedRemoteMacs.first(where: { RemoteMacIdentity($0) == route.identity }) {
            guard let worktree = remoteMacsModel.worktreePanesByRemote[route.identity]?.first(where: { $0.path == route.path }),
                  worktree.state.hasOnDiskWorktree else { return false }
            guard let resolved = try? await remoteMacsModel.resolveWorktreeRoute(worktree, from: mac),
                  generation == attentionOpenGeneration else { return false }
            let mac = resolved.mac
            let identity = RemoteMacIdentity(mac)
            let path = resolved.worktree.path
            if resolved.worktree.state == .closed {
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
              workspaceWindows.windowShowing(active.id) != nil, active.state == .running,
              !active.splitTree.allLeaves.isEmpty else { return false }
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
        terminalManager.setFocus(terminalID)
        makePaneFirstResponder(
            terminalID,
            when: {
                guard let worktree = appState.worktree(forPath: worktreePath) else { return false }
                return workspaceWindows.windowShowing(worktree.id) != nil && worktree.firstPane == terminalID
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
        if appState.worktree(forPath: path)?.showsNonTerminalContent(in: slot) == true { terminalManager.clearFocus() }
        else { selectPane(path, slot) }
    }

    private func selectWorktree(_ path: String) {
        attentionOpenGeneration &+= 1
        selectWorktree(path, acknowledging: true)
    }

    /// Failed creation leaves the agent that was to start there; offer to start it once the checkout exists.
    private func retryFailedAgentLaunch(in worktree: WorktreeEntry) -> (() -> Void)? {
        guard worktree.state == .closed, let request = agentWorkspaceRequest,
              let agent = worktree.agents.first(where: \.canRetryLaunch) else { return nil }
        let path = worktree.path, agentID = agent.id
        return {
            // The button stays visible until the launch is reserved; a second click would only be refused.
            guard !retryingAgentLaunch else { return }
            retryingAgentLaunch = true
            Task { @MainActor in
                defer { retryingAgentLaunch = false }
                let response = await request(.init(action: .resume, callerWorktree: path, agentID: agentID, selectTab: true))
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
        pendingRemoteNotificationActivation = nil
        guard workspaceWindow.window != nil,
              let worktree = appState.worktree(forPath: path) else { return false }
        routeSelector.cancel()
        remoteViewer.cancelRouteRecovery()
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
                    let splitTree = appState.repos[repoIdx].worktrees[wtIdx].splitTree
                    let missingSurface = splitTree.allLeaves.contains { terminalManager.handle(for: $0) == nil }
                    if missingSurface {
                        for leafID in splitTree.allLeaves {
                            appState.repos[repoIdx].worktrees[wtIdx].ensurePaneSession(for: leafID)
                        }
                        _ = terminalManager.createSurfaces(
                            for: splitTree,
                            paneSessions: appState.repos[repoIdx].worktrees[wtIdx].paneSessions,
                            worktreePath: path
                        )
                    }
                }
            }
        }

        setWorktreeSurfacesVisible(true, worktreePath: path)

        // Route keyboard to the worktree's currently-focused pane (or the
        // first leaf if nothing was focused yet) so the user can start
        // typing immediately after a sidebar click without having to also
        // click into the terminal.
        if let wt = appState.worktree(forPath: path),
           let target = wt.presentationPane, wt.showsNonTerminalContent(in: target) {
            if let owner = workspaceWindows.windowShowing(wt.id), owner === workspaceWindows.active {
                terminalManager.clearFocus()
            }
        } else if let wt = appState.worktree(forPath: path), let target = wt.presentationPane {
            makePaneFirstResponder(
                target,
                when: {
                    guard let current = appState.worktree(forPath: path) else { return false }
                    return workspaceWindows.windowShowing(worktree.id) != nil
                        && current.presentationPane == target && !current.showsNonTerminalContent(in: target)
                }
            )
        }

        // PR-7.5: sidebar selection is an on-demand refresh trigger.
        // `prStatusStore.refresh` bypasses the cadence gate so a
        // user-visible click always gets fresh data even when the poll
        // is backed off (`PR-7.2` can push the next scheduled fetch out
        // to 30 minutes after a run of transient `gh` failures). Without
        // this, a merged PR can stay red in the breadcrumb until the
        // backoff expires, and the user's only escape hatch is
        // right-click "Refresh now" on the PR button.
        refreshPR(worktreePath: path)
        return true
    }

    private func activateLocalNotification(_ payload: AgentStopNotificationPayload) {
        attentionOpenGeneration &+= 1
        pendingRemoteNotificationActivation = nil
        AgentNotificationActivation.open(payload, worktree: appState.worktree(forPath: payload.worktreePath),
            selectWorktree: { selectWorktree($0, acknowledging: true) },
            selectPane: { selectPane($0, $1, acknowledging: true) })
    }

    @MainActor
    private func presentLinuxHostSetup() {
        do {
            let store = ClientIdentityStore(directory: ClientIdentityStore.defaultDirectory)
            let key = try store.loadOrGenerateAndPersist()
            linuxHostSetupClient = LinuxHostTrustRequest(
                deviceID: try AppServices.localRemoteDeviceID().value,
                displayName: AppServices.localHostDisplayName(),
                publicKey: key.publicKey.rawRepresentation.base64EncodedString()
            )
            isShowingLinuxHostSetupSheet = true
        } catch {
            let alert = NSAlert()
            alert.messageText = "Could not prepare remote runner setup"
            alert.informativeText = LinuxHostSetupError.message(for: error)
            alert.alertStyle = .warning
            alert.runModal()
        }
    }

    @MainActor
    private func completeLinuxHostSetup(_ result: LinuxHostSetupResult) async throws {
        try Task.checkCancellation()
        await remoteMacsModel.loadSavedRemotes()
        try Task.checkCancellation()
        let controller = LinuxHostSetupConnectionController(
            pinnedHostStore: PinnedHostStore(directory: PinnedHostStore.defaultDirectory)
        )
        let saved = try controller.save(result, model: remoteMacsModel)
        do {
            _ = try await remoteMacsModel.connect(to: saved)
        } catch is CancellationError { throw CancellationError() }
        catch {
            if saved.transport == .tailcat {
                throw LinuxHostSetupError.invalidPlan("The runner is installed and paired, but Graftty could not reach it over Tailcat. Check that the runner has outbound internet access, then retry.\n\(error.localizedDescription)")
            }
            throw LinuxHostSetupError.invalidPlan("The runner is installed and paired, but Graftty could not reach \(saved.directEndpoint?.host ?? result.openSSH.hostname):\(result.identity.port). This release predates Tailcat, so the runner needs that port reachable. Check the firewall, then retry.\n\(error.localizedDescription)")
        }
    }

    private func selectRemoteMac(_ remoteMac: RemoteMac) {
        pendingRemoteNotificationActivation = nil
        showRemoteMac(remoteMac)
    }

    private func showRemoteMac(_ remoteMac: RemoteMac, pendingNotificationID: UUID? = nil) {
        routeSelector.cancel()
        remoteViewer.cancelRouteRecovery()
        attentionOpenGeneration &+= 1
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
        pendingRemoteNotificationActivation = nil
        attentionOpenGeneration &+= 1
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
    }

    private func beginAddRemoteWorktree(
        _ remoteMac: RemoteMac,
        repository: RemoteRepositoryInfo
    ) {
        pendingAddRemoteWorktree = RemoteAddWorktreeRequest(
            remoteMac: remoteMac,
            repository: repository
        )
    }

    private func deleteRemoteWorktree(
        _ remoteMac: RemoteMac,
        worktree: WorktreePanes
    ) {
        if worktree.state != .stale {
            guard let host = workspaceWindow.window else { return }
            let config = SheetAlert.Configuration(
                messageText: "Delete Worktree?",
                informativeText:
                    "This will delete the remote worktree but not the branch.",
                style: .warning,
                primaryButton: "Delete Worktree",
                secondaryButton: "Cancel"
            )
            SheetAlert.present(config, on: host) { response in
                guard response == .primary else { return }
                performDeleteRemoteWorktree(remoteMac, worktree: worktree)
            }
            return
        }
        performDeleteRemoteWorktree(remoteMac, worktree: worktree)
    }

    private func performDeleteRemoteWorktree(
        _ remoteMac: RemoteMac,
        worktree: WorktreePanes
    ) {
        Task { @MainActor in
            let response = await remoteMacsModel.deleteWorktree(
                on: remoteMac,
                worktreePath: worktree.path,
                force: false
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
                    force: true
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
        pendingRemoteNotificationActivation = nil
        attentionOpenGeneration &+= 1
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

    private func setWorktreeSurfacesVisible(_ visible: Bool, worktreePath: String) {
        guard let wt = appState.worktree(forPath: worktreePath), wt.state == .running else { return }
        let visibleSlots = wt.visiblePaneSlots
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

    private func makePaneFirstResponder(
        _ terminalID: PaneSlotID,
        when shouldFocus: (() -> Bool)? = nil,
        onFocused: (() -> Void)? = nil
    ) {
        terminalManager.promoteToFirstResponder(terminalID, when: shouldFocus, onFocused: onFocused)
    }

    /// Dismiss after shared creation admission, then select the worktree
    /// once its first agent session can attach.
    private func addWorktree(
        repo: RepoEntry,
        worktreeName: String,
        branch: BranchSelection,
        agent: WorktreeAgentConfiguration
    ) async -> String? {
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
                selectWorktree(outcome.worktreePath)
                // Roster signal flows through the inbox: a
                // team_member_joined row addressed to the main worktree is appended
                // by TeamMembershipEvents on add, no live broadcast needed.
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
            alert.messageText = "Could not add repository"
            alert.informativeText = "\(path)\n\n\(String(describing: error))"
            alert.alertStyle = .warning
            alert.runModal()
            return
        }

        switch detection {
        case .repoRoot(let repoPath):
            addRepoFromPath(repoPath, selectWorktree: nil)
        case .worktree(let worktreePath, let repoPath):
            addRepoFromPath(repoPath, selectWorktree: worktreePath)
        case .notARepo:
            let alert = NSAlert()
            alert.messageText = "\(URL(fileURLWithPath: path).lastPathComponent) isn't a git repository"
            alert.informativeText = "Initialize git in this folder, or add it as a non-git project."
            alert.alertStyle = .informational
            for title in AddRepositoryAlert.buttons {
                alert.addButton(withTitle: title)
            }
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
        DeleteWorktreeConfirmation.present(worktreePath: worktreePath, on: host) { path, window in
            performDeleteWorktree(path, on: window)
        }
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
    private func performDeleteWorktree(_ worktreePath: String, on host: NSWindow, force: Bool = false) {
        Task { @MainActor [weak host] in
            let result = await DeleteWorktreeFlow.delete(
                worktreePath: worktreePath,
                force: force,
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
                    performDeleteWorktree(worktreePath, on: host, force: true)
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
        Self.stopWorktree(worktreePath, in: $appState, confirm: { repo, worktree in
            guard terminalManager.needsConfirmQuit(terminalIDs: worktree.splitTree.allLeaves) else { return true }
            // TERM-1.3: use the sidebar label, which also names detached worktrees.
            let defaultBranch = remoteBranchStore.resolvedDefaultBranch(forRepoAt: repo.path, hint: repo.defaultBranchHint)
            let label = SidebarWorktreeLabel.text(for: worktree, inRepoAtPath: repo.path,
                siblingPaths: repo.worktrees.map(\.path), defaultBranch: defaultBranch)
            let alert = NSAlert()
            alert.messageText = "Stop Worktree?"
            alert.informativeText = "There are running processes in \(label). Stop all terminals?"
            alert.addButton(withTitle: "Stop")
            alert.addButton(withTitle: "Cancel")
            return alert.runModal() == .alertFirstButtonReturn
        }, destroySurfaces: terminalManager.destroySurfaces)
    }

    static func stopWorktree(_ path: String, in state: Binding<AppState>,
                             confirm: (RepoEntry, WorktreeEntry) -> Bool,
                             destroySurfaces: ([PaneSlotID]) -> Void) {
        let isRunningTarget: (WorktreeEntry) -> Bool = { $0.path == path && $0.state == .running }
        guard let repo = state.wrappedValue.repos.first(where: { $0.worktrees.contains(where: isRunningTarget) }),
              let worktree = repo.worktrees.first(where: isRunningTarget),
              confirm(repo, worktree) else { return }

        func currentIndices() -> (repo: Int, worktree: Int)? {
            let repos = state.wrappedValue.repos
            guard let repoIndex = repos.firstIndex(where: { $0.id == repo.id }),
                  let worktreeIndex = repos[repoIndex].worktrees.firstIndex(where: {
                      $0.id == worktree.id && isRunningTarget($0)
                  }) else { return nil }
            return (repoIndex, worktreeIndex)
        }

        // Confirmation runs a modal event loop, so read the current leaf list.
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

    private func addRepoFromPath(_ repoPath: String, selectWorktree: String?) {
        guard !appState.repos.contains(where: { $0.path == repoPath }) else {
            if let wt = selectWorktree {
                self.selectWorktree(wt)
            }
            return
        }

        Task { @MainActor in
            let registration: ProjectRegistration
            do {
                registration = try await ProjectRegistration.prepare(path: selectWorktree ?? repoPath)
            } catch {
                NSLog("[Graftty] addRepoFromPath: discover failed for %@: %@", repoPath, String(describing: error))
                let alert = NSAlert()
                alert.messageText = "Could not add repository"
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
