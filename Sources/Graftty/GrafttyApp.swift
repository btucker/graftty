import SwiftUI
import AppKit
import Combine
import GrafttyCommandUI
import GrafttyHostAgent
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient

/// Keeps handler installation and listener publication in one ordered call.
/// The listener closure must remain last because `SocketServer.start()`
/// resumes its accept source before returning.
enum SocketServerStartup {
    static func start(
        server: SocketServer,
        onMessage: @escaping (NotificationMessage) -> Void,
        onAsyncRequest: @escaping @MainActor @Sendable
            (NotificationMessage) async -> ResponseMessage?,
        startListener: (SocketServer) throws -> Void = { try $0.start() }
    ) rethrows {
        server.onMessage = onMessage
        server.onAsyncRequest = onAsyncRequest
        try startListener(server)
    }
}

func defaultBranchStatus(
    for repo: RepoEntry,
    stats: WorktreeStats?
) -> WebServer.RepoInfo.DefaultBranchStatus? {
    guard let stats, stats.behind > 0,
          let defaultRef = stats.upstreamRefs?.defaultRef,
          defaultRef.hasPrefix("origin/") else {
        return nil
    }
    let branchName = String(defaultRef.dropFirst("origin/".count))
    guard !branchName.isEmpty,
          repo.worktrees.first(where: { $0.path == repo.path })?.branch == branchName else {
        return nil
    }
    return WebServer.RepoInfo.DefaultBranchStatus(
        branchName: branchName,
        remoteRef: defaultRef,
        behindCount: stats.behind
    )
}

protocol CodexAppServerDeliveryTrigger: Sendable {
    func onMessageArrival(team: String, worktree: String) async
}

extension CodexAppServerDeliveryService: CodexAppServerDeliveryTrigger {}
extension ClaudePeerDeliveryService: CodexAppServerDeliveryTrigger {}
extension AntigravityDeliveryService: CodexAppServerDeliveryTrigger {}

struct AppTeamDeliveryLiveness: TeamDeliveryLivenessChecking {
    let livePaneSession: @Sendable (String) -> Bool
    let processStartTimeMicroseconds: @Sendable (Int32) -> Int64?

    func isLivePaneSession(_ sessionName: String) -> Bool {
        livePaneSession(sessionName)
    }

    func processStartTimeMicroseconds(ofPID pid: Int32) -> Int64? {
        processStartTimeMicroseconds(pid)
    }
}

/// Seam for the `.showPane` route so tests can inject a canned scrollback
/// without spawning a `zmx` subprocess.
protocol ZmxHistoryReader: Sendable {
    func history(sessionName: String) throws -> String
}

struct ZmxHistorySubprocessReader: ZmxHistoryReader {
    let launcher: ZmxLauncher

    func history(sessionName: String) throws -> String {
        let result = try ZmxRunner.captureAll(
            executable: launcher.executable,
            args: ["history", sessionName],
            env: launcher.subprocessEnv(from: ProcessInfo.processInfo.environment),
            timeout: 1.0
        )
        guard result.exitCode == 0 else {
            let trimmed = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            let message = trimmed.isEmpty
                ? "zmx history failed"
                : "zmx history failed: \(trimmed)"
            throw NSError(
                domain: "ZmxHistorySubprocessReader",
                code: Int(result.exitCode),
                userInfo: [NSLocalizedDescriptionKey: message]
            )
        }
        return result.stdout
    }
}

/// Seam for `handleSendPane`: production binds to the acknowledged
/// `SurfaceHandle.writeText` path. Tests inject a recording stub without
/// driving a libghostty surface.
protocol PaneInputSink: AnyObject {
    func send(text: String, pressEnter: Bool) -> Bool
}

final class SurfaceHandlePaneInputSink: PaneInputSink {
    let handle: SurfaceHandle
    init(handle: SurfaceHandle) { self.handle = handle }
    /// Send-pane IPC is programmatic input arriving from another
    /// process — leave the IOS-12.1 silent gate closed so the next
    /// human keystroke at the target pane is what engages.
    func send(text: String, pressEnter: Bool) -> Bool {
        handle.writeText(
            text + (pressEnter ? "\r" : ""),
            claimEngagement: false
        )
    }
}

/// Fallback for a pane whose persisted zmx daemon is live but whose
/// in-memory Ghostty surface is absent.
protocol ZmxPaneInputWriter: Sendable {
    func send(sessionName: String, text: String) throws
}

struct ZmxPaneInputSubprocessWriter: ZmxPaneInputWriter {
    let launcher: ZmxLauncher

    func send(sessionName: String, text: String) throws {
        try launcher.send(sessionName: sessionName, text: text, timeout: 1.0)
    }
}

/// Bind once at launch so passing the binding to a window or command doesn't
/// read state in the scene graph. Only consumers of the value observe it.
@MainActor
@propertyWrapper
struct PersistedAppState {
    @MainActor @Observable fileprivate final class Storage {
        @ObservationIgnored private var snapshot: AppState

        var value: AppState {
            get {
                access(keyPath: \.value)
                return snapshot
            }
            set {
                guard snapshot.persistenceRevision != newValue.persistenceRevision else { return }
                withMutation(keyPath: \.value) { snapshot = newValue }
                GrafttyApp.persistAppState(newValue)
            }
        }

        init(_ value: AppState) { snapshot = value }
    }

    private let storage: Storage
    let projectedValue: Binding<AppState>
    var wrappedValue: AppState {
        get { storage.value }
        nonmutating set { storage.value = newValue }
    }

    init(_ state: AppState) {
        let storage = Storage(state)
        self.storage = storage
        projectedValue = Bindable(storage).value
    }
}

@main
struct GrafttyApp: App {
    // Keep this in menu order: the first host action for a chord wins.
    static let macHostShortcutCommands =
        GhosttyCommandRegistry.macSplitActions
        + GhosttyCommandRegistry.macPaneFocusActions
        + GhosttyCommandRegistry.macUnlistedPaneActions
        + GhosttyCommandRegistry.macPaneLayoutActions
        + GhosttyCommandRegistry.macPaneLifecycleActions
        + GhosttyCommandRegistry.macWindowActions
        + GhosttyCommandRegistry.macZoomActions
        + GhosttyCommandRegistry.macSettingsActions

    @PersistedAppState var appState: AppState
    let workspaceWindows = WorkspaceWindows()
    private let sidebarAttention = SidebarNavigationState(prefix: "sidebar.mac")
    let terminalManager: TerminalManager
    private let webController: WebServerController
    @NSApplicationDelegateAdaptor(WebAccessTerminationDelegate.self)
    private var webTerminationDelegate
    private let updaterController: UpdaterController
    let services: AppServices
    private let worktreeManagement: WorktreeManagement
    private let localSetupChannel: OpenProjectSetupChannel
    private let agentWorkspaceRequest: @MainActor (AgentControlRequest) async -> ResponseMessage
    private let localAgentConversation: LocalAgentConversation
    private let localAttentionAnswer: @MainActor (AttentionAnswer) async -> WorktreeManagementResponse
    @StateObject private var menuShortcuts: MenuShortcuts

    @MainActor private final class MenuShortcuts: ObservableObject {
        @Published var byAction: [GhosttyAction: KeyboardShortcut] = [:]
        @Published var agentView: KeyboardShortcut?
        private var refresh: AnyCancellable?

        init(_ manager: TerminalManager) {
            manager.$keybindBridge
                .map { NavigationCommandShortcutPolicy.hostShortcutWinners(commands: GrafttyApp.macHostShortcutCommands, bridge: $0) }
                .removeDuplicates()
                .assign(to: &$byAction)
            manager.$keybindBridge
                .map(WorkspaceViewCommands.agentViewShortcut(besides:))
                .removeDuplicates()
                .assign(to: &$agentView)
            // TERM-8.16: SwiftUI must see the new value before its menus update.
            refresh = $byAction.dropFirst().map { _ in }.merge(with: $agentView.dropFirst().map { _ in }).sink {
                DispatchQueue.main.async { MenuShortcutRefresh.apply(to: NSApp?.mainMenu) }
            }
        }
    }
    /// Observable proxy for per-pane port bindings. Mutated by the
    /// `PortScanner` `onChange` callback; injected into the SwiftUI
    /// environment so `SidebarView` can render port chips on each row.
    private let portBindingsModel = PortBindingsModel()

    /// Scans each registered pane's process subtree in-process via Darwin
    /// `libproc` to detect listening TCP sockets. Wired into `TerminalManager`
    /// so pane add/close flows propagate registration; tick cadence is driven
    /// by `portsTicker`.
    private let portScanner = PortScanner()

    /// 2s cadence for `portScanner.tick()`. Pauses while the Mac app is
    /// inactive and no paired/remote observer is attached, and resumes
    /// immediately when the app activates or a remote observer connects.
    private let portsTicker: PollingTicker

    // SwiftUI re-fires `.onAppear` on dock-reopen and File → New Window
    // because the WindowGroup content closure reruns; `startup()` is
    // one-time-per-launch (ghostty_init, pollers, observers). LAYOUT-5.3.
    @State private var didStartup = false
    @State private var settingsSelection = SettingsSelection.shared
    private let launchContexts: Task<Void, Never>

    init() {
        // Graftty is single-instance: the state.json, the graftty.sock
        // listener, and (most visibly) the per-pane zmx session names are
        // shared-global resources keyed off paths that don't vary between
        // app instances. Two Grafttys both attached to the same zmx
        // session will both echo the shell's output and both forward
        // keystrokes into the same PTY. Rather than isolate those three
        // resources per-instance (large refactor), we enforce one-at-a-time
        // here. Launch Services already dedupes normal Dock/Spotlight
        // opens; this guard catches `open -n` and same-bundle-id dev
        // relaunches.
        Self.terminateIfAnotherInstanceIsRunning()
        NSWindow.allowsAutomaticWindowTabbing = false
        WindowRestorationPolicy.registerDefaults()

        // ZMX-7.4: If Graftty.app was launched from a terminal that
        // was itself inside a zmx session, `ZMX_SESSION=<parent-name>`
        // is in the app's env. Host-managed native panes now route zmx
        // attach through `ZmxSpawnConfiguration`, which strips this per
        // spawn, but the app also launches other subprocesses. Strip the
        // leaky key globally before any surface or helper process spawns.
        ZmxLauncher.sanitizeProcessEnvironment()

        // Must run before any @AppStorage binding reads `teamEventRoutingPreferences`
        // (specifically the matrix in AgentsSettingsPane) so SwiftUI binds
        // to the migrated value, not the default. TEAM-1.10.
        SettingsKeyMigration.run()

        // Must run before any UserDefaults read so non-binding readers see
        // the same defaults as @AppStorage. TEAM-1.6.
        UserDefaults.standard.register(defaults: DefaultPrompts.registrations)

        let loaded = AppState.loadOrFreshBackingUpCorruption(from: AppState.defaultDirectory, didLoad: {
            WorktreeAgentLaunchCommand.pruneUnreferencedImages(state: $0)
        })
        let persisted = PersistedAppState(loaded)
        _appState = persisted
        launchContexts = Task.detached(priority: .userInitiated) {
            loaded.publishContextSnapshots(initializing: true)
        }

        let socketPath = AppState.defaultDirectory.appendingPathComponent("graftty.sock").path
        let terminalManager = TerminalManager(socketPath: socketPath)
        self.terminalManager = terminalManager
        _menuShortcuts = StateObject(wrappedValue: MenuShortcuts(terminalManager))
        let appServices = AppServices(socketPath: socketPath)
        services = appServices
        let portScanObservers = appServices.portScanObservers
        let portsTicker = PollingTicker(
            interval: .seconds(2),
            initialIsActive: { NSApp?.isActive ?? true },
            pauseWhenInactive: { !portScanObservers.hasRemoteObservers }
        )
        portScanObservers.onChange = { [weak portsTicker] _ in
            portsTicker?.reevaluatePauseState()
        }
        self.portsTicker = portsTicker
        let binding = persisted.projectedValue
        worktreeManagement = WorktreeManagement(appState: binding, terminalManager: terminalManager, services: appServices)
        let openLocalSetup: OpenProjectSetupChannel = {
            let sessions = ProjectSetupSessions(signingKey: try HostIdentityStore(directory: HostIdentityStore.defaultDirectory)
                .loadOrGenerateAndPersist())
            let router = SocketRequestRouter(appState: binding, terminalManager: terminalManager, services: appServices)
            return { request in
                switch request {
                case .projectSetup(let action):
                    return await sessions.handle(action, setup: .shared, repositories: router.state.repos, platform: router, pluginDirectory: ProjectSetupSessions.macPluginDirectory,
                                                 backupClientIdentity: AppServices.conversationBackupClientKey,
                                                 register: router.registerPairedProject)
                case .listRepositories:
                    return .repositories(router.worktreeManagement.repositories(includingBranches: true))
                case .create(let repository, let name, let branch, .local, false, _):
                    return await WorktreeManagementResponse(creation: router.worktreeManagement.create(
                        repoPath: repository, worktreeName: name, branch: .useExisting(name: branch, source: .local),
                        entryPoint: .pairedClient, launchAgent: false))
                default:
                    throw WorktreeConversationMigration.Failure("This request is unavailable during local project setup.")
                }
            }
        }
        localSetupChannel = openLocalSetup
        appServices.remoteTeamRouter.setUpProject = { [remoteMacsModel = appServices.remoteMacsModel] device, source, agents in
            // Setup needs a connection this Mac opened. A Mac that only views this one has none.
            let hosts = remoteMacsModel.savedRemoteMacs.map { RemoteMacIdentity($0) }
                .filter { $0.id == device && remoteMacsModel.connectionState(for: $0) == .connected }
            guard hosts.count == 1 else {
                throw RemoteWorktreeError("Connect to it from Remote Hosts on this Mac, then retry.")
            }
            return try await RemoteProjectAutoSetup.run(sourcePath: source, agents: agents, openSource: openLocalSetup,
                destination: remoteMacsModel.openProjectSetupChannel(identity: hosts[0]))
        }
        agentWorkspaceRequest = { request in
            let router = SocketRequestRouter(appState: binding, terminalManager: terminalManager, services: appServices)
            return await router.handleRequest(.agent(request)) ?? .error("Agent operation returned no response")
        }
        localAgentConversation = { path, id, action in
            let router = SocketRequestRouter(appState: binding, terminalManager: terminalManager, services: appServices)
            return await AgentControl.conversation(path: path, agentID: id, action: action, platform: router)
        }
        localAttentionAnswer = { answer in
            let router = SocketRequestRouter(appState: binding, terminalManager: terminalManager, services: appServices)
            return await AttentionAnswerDelivery.deliver(worktreeID: answer.worktree.path, paneID: answer.paneID,
                occurrence: answer.occurrence, text: answer.text, platform: router)
        }

        // Web access server. It uses the same `ZmxPaths` as `startup()` so its
        // child `zmx attach` invocations hit the same ZMX_DIR as panes spawned
        // from the app UI. Every Settings window uses the same controller.
        let webController = WebServerController(
            settings: WebAccessSettings.shared,
            zmxExecutable: ZmxPaths.executable,
            zmxDir: ZmxPaths.directory,
            displayOwnershipStore: appServices.displayOwnershipStore
        )
        self.webController = webController
        self.updaterController = UpdaterController()
        webTerminationDelegate.shutdown = { [weak webController] in
            await webController?.shutdown()
        }
    }

    /// If another Graftty process with our `CFBundleIdentifier` is
    /// already running, bring it to the front and exit our own process
    /// before any state, sockets, or zmx clients are created. Uses
    /// `exit(0)` instead of `NSApp.terminate` because we run before
    /// NSApplication has an app delegate, and because we have no
    /// allocated resources that need graceful teardown yet.
    private static func terminateIfAnotherInstanceIsRunning() {
        let myBundleID = Bundle.main.bundleIdentifier ?? "com.graftty.app"
        let myPID = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: myBundleID)
            .filter { $0.processIdentifier != myPID }
        guard let existing = others.first else { return }
        existing.activate()
        exit(0)
    }

    var body: some Scene {
        WindowGroup {
            MainWindow(
                appState: $appState,
                terminalManager: terminalManager,
                worktreeManagement: worktreeManagement,
                workspaceWindows: workspaceWindows,
                sidebarAttention: sidebarAttention,
                statsStore: services.statsStore,
                prStatusStore: services.prStatusStore,
                claudeSessionRegistry: services.claudeSessionRegistry,
                remoteBranchStore: services.remoteBranchStore,
                worktreeMonitor: services.worktreeMonitor,
                teamEventDispatcher: services.teamEventDispatcher,
                remoteMacsModel: services.remoteMacsModel
            )
                .background {
                    UnlistedPaneShortcuts(shortcuts: menuShortcuts.byAction, perform: handleGhosttyCommand)
                    PanelessCloseShortcut(app: self)
                }
                .environment(\.localSetupChannel, localSetupChannel)
                .environment(\.agentWorkspaceRequest, agentWorkspaceRequest)
                .environment(\.agentChatService, services.agentChatService)
                .environment(\.cloudRole, { path in
                    guard let repo = appState.repos.first(where: { $0.worktrees.contains { $0.path == path } }) else { return nil }
                    let branch = services.remoteBranchStore.resolvedDefaultBranch(forRepoAt: repo.path, hint: repo.defaultBranchHint)
                    let key = InstructionKey.key(worktreePath: path, repoPath: repo.path, defaultBranch: branch)
                    let paths = InstructionChain.paths(forKey: key ?? "")
                    guard let set = await InstructionStore.load(repoPath: repo.path, worktreePath: path,
                                                              preferredPaths: paths) else { return nil }
                    return CloudLaunch.sharedRole(in: set, key: key)
                })
                .environment(\.localAgentConversation, localAgentConversation)
                .environment(\.localAttentionAnswer, localAttentionAnswer)
                .environmentObject(webController)
                .environmentObject(updaterController)
                .environmentObject(portBindingsModel)
                .onAppear {
                    guard !didStartup else { return }
                    didStartup = true
                    Task { await startup() }
                }
                .onOpenURL { url in
                    handleDeepLink(url)
                }
        }
        // Hide the macOS title bar so the breadcrumb row sits directly
        // under the traffic lights — Andy wanted a terminal-multiplexer
        // look, not a generic Cocoa app frame. Content can flow under
        // the title bar area; MainWindow leaves ~72pt of leading space
        // on the breadcrumb for the traffic lights.
        .windowStyle(.hiddenTitleBar)
        // Default size only. WindowFrameTracker (see MainWindow) fits the
        // saved frame to the available screens after creation. We cannot use
        // SwiftUI's `.defaultPosition(_:)` for this because on macOS 14 it
        // takes a UnitPoint (normalized 0..1), not pixel coordinates — passing
        // pixel values is silently a no-op.
        .defaultSize(width: 1400, height: 900)
        .commands {
            let hostShortcutsByAction = menuShortcuts.byAction

            CommandGroup(after: .newItem) {
                // "Add Project..." keeps its hardcoded Cmd+Shift+O —
                // it's a Graftty-specific action with no Ghostty equivalent.
                AddRepositoryCommandButton()

                AddWorktreeCommandButton()

                Divider()

                ForEach(GhosttyCommandRegistry.macSplitActions, id: \.action) { command in
                    bridgedButton(command, shortcutsByAction: hostShortcutsByAction) {
                        handleGhosttyCommand(command)
                    }
                }

                Divider()

                ForEach(NavigationCommandShortcutPolicy.fixedPaneCommands, id: \.label) { command in
                    if let shortcut = KeyboardShortcutFromChord.shortcut(from: command.chord) {
                        Button(command.label) {
                            handleNavigateTreeOrder(forward: command.forward)
                        }
                        .keyboardShortcut(shortcut)
                    } else {
                        Button(command.label) {
                            handleNavigateTreeOrder(forward: command.forward)
                        }
                    }
                }

                ForEach(GhosttyCommandRegistry.macPaneFocusActions, id: \.action) { command in
                    bridgedButton(command, shortcutsByAction: hostShortcutsByAction) {
                        handleGhosttyCommand(command)
                    }
                }

                Divider()

                WorktreeNavCommandButtons()

                Divider()

                ForEach(GhosttyCommandRegistry.macPaneLayoutActions, id: \.action) { command in
                    bridgedButton(command, shortcutsByAction: hostShortcutsByAction) {
                        handleGhosttyCommand(command)
                    }
                }

                Divider()

                ForEach(GhosttyCommandRegistry.macPaneLifecycleActions, id: \.action) { command in
                    bridgedButton(command, shortcutsByAction: hostShortcutsByAction) {
                        handleGhosttyCommand(command)
                    }
                }
            }

            // SwiftUI's own Close item takes Command-W before Ghostty's shortcuts
            // load, and AppKit then drops the shortcut from Close Pane.
            CommandGroup(replacing: .saveItem) {
                ForEach(GhosttyCommandRegistry.macWindowActions, id: \.action) { command in
                    bridgedButton(command, shortcutsByAction: hostShortcutsByAction) {
                        handleGhosttyCommand(command)
                    }
                }
                CloseAllButton(hostShortcuts: hostShortcutsByAction)
            }

            CommandGroup(after: .pasteboard) {
                WorktreeCompletionCommandButton()
            }

            CommandGroup(after: .toolbar) {
                WorkspaceViewCommands(agentViewShortcut: menuShortcuts.agentView) {
                    workspaceWindows.front?.focusedAgentHasChat(in: appState) ?? true
                }

                Divider()

                ZoomButtons(app: self, shortcuts: hostShortcutsByAction)
            }

            // TEAM-7.1: *Window → Team Activity Log* opens the activity
            // window for the focused worktree's team. Disabled when no
            // tracked worktree is focused. The button is hosted inside a tiny View
            // wrapper so it can read the `\.openWindow` environment
            // value, which is unavailable directly inside `.commands`.
            CommandGroup(after: .windowList) {
                TeamActivityLogMenuButton(appState: $appState)
            }

            CommandGroup(after: .appInfo) {
                UpdateButtons(updaterController: updaterController)

                Divider()

                Button("Install CLI Tool...") {
                    installCLI()
                }
                ForEach(GhosttyCommandRegistry.macSettingsActions, id: \.action) { command in
                    bridgedButton(command, shortcutsByAction: hostShortcutsByAction) {
                        handleGhosttyCommand(command)
                    }
                }
            }
        }

        // Settings scene — General, Devices, Agents and Advanced tabs
        // (`SettingsTab`). WebServerController is injected so the Advanced
        // pane's WebAccessSection can read `.status` / `.currentURL`, and so
        // toggling `WebAccessSettings.isEnabled` triggers the controller's
        // `reconcile()` via its Combine subscription.
        Settings {
            TabView(selection: $settingsSelection.tab) {
                // `SettingsTab` owns the tab order (REMOTE-33.48).
                ForEach(SettingsTab.allCases, id: \.self) { tab in
                    settingsPane(tab)
                        .tabItem { Label(tab.title, systemImage: tab.systemImage) }
                        .tag(tab)
                }
            }
            .background { CloseWindowShortcut() }
            .disableWindowRestoration()
        }

        // TEAM-7.1: Team Activity Log window. Opened via the *Window*
        // menu command (TEAM-7.1) and the sidebar's worktree-row
        // context menu (TEAM-7.2). The window's `for:` value is a
        // `TeamActivityLogWindowID` (Hashable+Codable) so SwiftUI can
        // route `openWindow(id:value:)` invocations and so each team
        // gets its own window instance keyed by team ID.
        WindowGroup(
            "Team Activity Log",
            id: TeamActivityLogWindowID.windowGroupID,
            for: TeamActivityLogWindowID.self
        ) { $boundID in
            if let boundID {
                TeamActivityLogWindow(
                    rootDirectory: AppState.defaultDirectory
                        .appendingPathComponent("team-inbox", isDirectory: true),
                    teamID: boundID.teamID,
                    teamName: boundID.teamName
                )
                .background { CloseWindowShortcut() }
            } else {
                Text("No team selected.")
                    .foregroundStyle(.secondary)
                    .padding()
                    .frame(minWidth: 480, minHeight: 360)
                    .background { CloseWindowShortcut() }
                    .disableWindowRestoration()
            }
        }
        // With its default commands, SwiftUI restores its own Close item and
        // drops the main window's Close Pane shortcut and Close Window item.
        .commandsRemoved()
    }

    /// Its own view, so only it re-renders when the focused pane changes.
    private struct PanelessCloseShortcut: View {
        let app: GrafttyApp
        var body: some View { CloseWindowShortcut(isEnabled: !app.hasCloseablePane) }
    }

    private struct ZoomButtons: View {
        let app: GrafttyApp
        let shortcuts: [GhosttyAction: KeyboardShortcut]
        var body: some View {
            ForEach(GhosttyCommandRegistry.macZoomActions, id: \.action) { command in
                app.bridgedButton(command, shortcutsByAction: shortcuts) {
                    app.handleGhosttyCommand(command)
                }
                .disabled(app.paneCommandTargetID == nil)
            }
        }
    }

    private struct UpdateButtons: View {
        let updaterController: UpdaterController
        @State private var canCheck: Bool
        @State private var automaticChecks: Bool

        init(updaterController: UpdaterController) {
            self.updaterController = updaterController
            _canCheck = State(initialValue: updaterController.canCheckForUpdates)
            _automaticChecks = State(initialValue: updaterController.automaticallyChecksForUpdates)
        }

        var body: some View {
            Group {
                Button("Check for Updates...") { updaterController.checkForUpdatesWithUI() }
                    .disabled(!canCheck)
                Toggle("Automatically Check for Updates", isOn: Binding(
                    get: { automaticChecks },
                    set: {
                        updaterController.automaticallyChecksForUpdates = $0
                        automaticChecks = updaterController.automaticallyChecksForUpdates
                    }
                ))
            }
            // Sparkle can change availability between visits to the app menu.
            .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in
                canCheck = updaterController.canCheckForUpdates
                automaticChecks = updaterController.automaticallyChecksForUpdates
            }
        }
    }

    @ViewBuilder private func settingsPane(_ tab: SettingsTab) -> some View {
        switch tab {
        case .general:
            GeneralSettingsPane(
                updaterController: updaterController,
                editorPreference: terminalManager.editorPreference
            )
        case .devices:
            DevicesSettingsPane(
                trustedPeerStore: services.trustedPeerStore,
                sshConnectionRegistry: services.sshConnectionRegistry,
                makeInvite: {
                    if let failure = services.tailcatHost.startupFailure { throw failure }
                    return services.tailcatHost.makeInvite()?.encoded()
                },
                idleSleepController: services.idleSleepController,
                remoteMacsModel: services.remoteMacsModel,
                localRepos: { appState.repos },
                pairingRequests: services.pairingRequests,
                pairingVisibility: services.pairingVisibility,
                nearbyGate: services.nearbyGate,
                nearbyListener: services.nearbyListener,
                isSelected: settingsSelection.tab == .devices
            )
        case .agents:
            AgentsSettingsPane()
        case .advanced:
            AdvancedSettingsPane(onRestartZMX: { restartZMXWithConfirmation() })
                .environmentObject(webController)
        }
    }

    /// @spec URL-2.1: When the macOS app opens a `graftty://open` URL
    /// that resolves to a tracked worktree, the application shall select
    /// that worktree, focus the resolved pane when one is present and the
    /// worktree is running, and bring the app to the foreground.
    private func handleDeepLink(_ url: URL) {
        guard Self.applyDeepLink(
            url,
            appState: $appState,
            admitWorktree: { terminalManager.wakeWorktree($0.path) },
            prepareRunningWorktree: { worktree in
                terminalManager.createSurfaces(
                    for: worktree.splitTree,
                    slots: worktree.visibleTerminalSlots(views: AgentViewStore.shared.state),
                    paneSessions: worktree.paneSessions,
                    worktreePath: worktree.path
                )
            }
        ) else { return }
        guard let path = appState.selectedWorktreePath, let worktree = appState.worktree(forPath: path) else { return }
        if worktree.splitTree.allLeaves.contains(where: { terminalManager.pendingSurfaceRestore(for: $0) != nil }) {
            Task { @MainActor in
                await terminalManager.waitForSurfaceRestores(in: worktree.splitTree)
                guard appState.selectedWorktreePath == path, let current = appState.worktree(forPath: path),
                      current.id == worktree.id else { return }
                activateDeepLink(to: current)
            }
        } else {
            activateDeepLink(to: worktree)
        }
    }

    private func activateDeepLink(to worktree: WorktreeEntry) {
        NSApp.activate(ignoringOtherApps: true)
        workspaceWindows.windowShowing(worktree.id)?.bringForward()
        // Window activation mirrors that window's selection into AppState.
        appState.selectedWorktreePath = worktree.path
        if worktree.state == .running, let pane = worktree.focusedPaneSlotID,
           !worktree.showsNonTerminalContent(in: pane, views: AgentViewStore.shared.state) {
            terminalManager.promoteToFirstResponder(pane, when: {
                guard let current = appState.worktree(forPath: worktree.path) else { return false }
                return appState.selectedWorktreePath == worktree.path
                    && current.focusedPaneSlotID == pane && !current.showsNonTerminalContent(in: pane, views: AgentViewStore.shared.state)
            }, onFocused: { terminalManager.setFocus(pane) })
        }
    }

    @MainActor
    static func applyDeepLink(
        _ url: URL,
        appState: Binding<AppState>,
        admitWorktree: (WorktreeEntry) -> Bool = { _ in true },
        prepareRunningWorktree: (WorktreeEntry) -> Void
    ) -> Bool {
        guard let target = GrafttyDeepLink.parse(url),
              case let .resolved(path, paneSlot) = DeepLinkResolver.resolve(
                  target,
                  inRepos: appState.wrappedValue.repos
              ), let resolved = appState.wrappedValue.worktree(forPath: path),
              admitWorktree(resolved) else { return false }
        appState.wrappedValue.selectedWorktreePath = path
        if let worktree = appState.wrappedValue.worktree(forPath: path),
           worktree.state == .running {
            if let paneSlot, worktree.paneSessions[paneSlot] != nil {
                appState.wrappedValue.setFocusedTerminal(paneSlot, forWorktreePath: path)
            }
            if let updated = appState.wrappedValue.worktree(forPath: path) {
                prepareRunningWorktree(updated)
            }
        }
        return true
    }

    private func startup() async {
        let zmxBinary = ZmxPaths.executable
        let zmxDir = ZmxPaths.directory
        try? FileManager.default.createDirectory(at: zmxDir, withIntermediateDirectories: true)
        let zmxLauncher = ZmxLauncher(executable: zmxBinary, zmxDir: zmxDir)
        terminalManager.zmxLauncher = zmxLauncher
        Task { @MainActor in
            await services.remoteMacsModel.connectSavedHostsAtLaunch()
        }
        Task.detached(priority: .utility) { OpenedOfferFiles.removeLeftovers() }

        // TERM-11.5: pane backends consult the registry to decide whether
        // the IOS-12.1 silent gate applies (remote client attached to the
        // same zmx session).
        terminalManager.remoteAttachmentRegistry = services.remoteAttachmentRegistry
        terminalManager.displayOwnershipStore = services.displayOwnershipStore
        services.remoteAttachmentRegistry.onLastDetach = { [weak terminalManager] sessionName in
            // TERM-11.4: fires on the detaching connection's thread; hop to
            // the main actor where TerminalManager lives.
            Task { @MainActor in
                terminalManager?.remoteClientsDetached(fromSession: sessionName)
            }
        }
        services.remoteAttachmentRegistry.onAnyAttachmentChanged = { [weak observers = services.portScanObservers, weak registry = services.remoteAttachmentRegistry, remoteActivity = services.remoteTerminalActivity] in
            remoteActivity.syncRegistryAttachments { registry?.hasAnyRemoteAttachment ?? false }
            Task { @MainActor in
                observers?.setHasRemoteAttachments(registry?.hasAnyRemoteAttachment ?? false)
            }
        }

        // Hand the scanner to TerminalManager so pane add/close flows
        // propagate registration, then wire the scanner's onChange into
        // PortBindingsModel so SidebarView re-renders chips when a
        // pane's listening sockets change.
        terminalManager.portScanner = portScanner
        let tmRef = terminalManager
        Task { [portBindingsModel, tmRef] in
            await portScanner.setOnChange { [weak portBindingsModel] id, list in
                portBindingsModel?.set(id, list)
            }
            // PORTS-4.5 / PORTS-1.9: batch pending pane PID lookups into one
            // main-actor pass and one shared `zmx list` per tick.
            // `[weak]` breaks the cycle through TerminalManager.portScanner.
            await portScanner.setBatchPIDResolver { [weak tmRef = tmRef] ids in
                await tmRef?.lookupShellPIDsForPortScan(for: ids) ?? [:]
            }
        }

        // PERF-1.18: every input folded into sidebar and panes-state
        // snapshots. AppState publishes on each persister mark (PERF-1.22).
        let changes = services.appStateChanges
        changes.publish(onMarkDirtyOf: Self.appStatePersister)
        changes.publish(on: terminalManager.paneTitleInvalidations.$generation.dropFirst())
        changes.publish(on: portBindingsModel.objectWillChange)
        changes.publish(on: services.remoteMacsModel.objectWillChange)
        changes.publish(on: CloudLibrary.shared.objectWillChange)
        // Host reconciliation publishes its own completion for window navigation.
        // Only its source data should trigger another snapshot.
        let host = SidebarHostController.shared
        changes.publish(on: host.$icons.dropFirst())
        changes.publish(onChangeOf: { [services] in
            _ = services.prStatusStore.infos
            _ = services.statsStore.stats
            _ = services.claudeSessionRegistry.livenessBySession
            _ = services.remoteBranchStore.branchesByRepo
            _ = services.remoteMacsModel.socketApprovals.requests.revision
        })
        // The sidebar's host-derived data (other hosts' projects and rows, the
        // saved order, remote icons) refreshes once for the app, so each window
        // doesn't run its own copy and a collapsed sidebar doesn't stop it.
        let sidebarState = $appState
        Task { [services, terminalManager] in
            await changes.observe {
                await host.refreshHostData(state: sidebarState, remoteMacsModel: services.remoteMacsModel) {
                    host.localRows(state: sidebarState.wrappedValue, titles: terminalManager.displayTitles,
                        liveness: services.claudeSessionRegistry.livenessBySession, prs: services.prStatusStore.infos,
                        branches: services.remoteBranchStore.branchesByRepo)
                }
            }
        }

        // 2s cadence for port-binding scans while the Mac app is active or a
        // remote/paired observer is attached (PORTS-1.1).
        portsTicker.start { [portScanner] in
            await portScanner.tick()
        }

        // Wrappers always go on PATH.
        Self.installAgentHookAssets()

        // Refresh previously installed plugins after app updates, then present
        // launch-time setup sheets sequentially so independent prompts never
        // collide on the main window (AGENT-6.15 / LAYOUT-5.4). Without an
        // agent there is nothing to connect yet, so that offer waits for one.
        Task { @MainActor in
            await AgentPluginAutomaticUpdate.shared.runAtLaunch()
            let agents = InstalledAgents.shared
            await agents.refresh()
            let offered = await AgentPluginInstallOfferPresenter.presentWhenWindowIsReady(installed: agents.found)
            await FullDiskAccessPromptPresenter.presentWhenWindowIsReady()
            // The search also makes the New agent menu available again (AGENT-6.450).
            guard !offered, let found = await agents.waitForAny(of: Set(AgentPluginInstallOfferPresenter.offered)) else { return }
            await AgentPluginInstallOfferPresenter.presentWhenWindowIsReady(installed: found, whileWorking: true)
        }

        // The user may be back from installing a first agent, or the default one,
        // into a directory that only a new shell has on its PATH.
        Task { @MainActor in
            let activations = NotificationCenter.default.notifications(named: NSApplication.didBecomeActiveNotification)
            for await _ in activations.map({ _ in }) {
                await InstalledAgents.shared.refreshForLaunch(of: AgentPreference.provider())
            }
        }

        // One-shot cleanup of the retired graftty-channel MCP integration
        // (TEAM-8.1 / TEAM-8.2 / TEAM-8.3). Runs idempotently every launch
        // until we drop it in a few releases.
        Task { await LegacyChannelCleanup.run() }

        // Strip the legacy `--dangerously-load-development-channels
        // server:graftty-channel` substring from `defaultCommand` and
        // disclose the change once via NSAlert. Runs on the main actor
        // so the modal alert can sit on the run loop after `startup()`
        // returns (TEAM-8.4).
        Task { @MainActor in
            if LegacyChannelCleanup.scrubDefaultCommandLaunchFlag() {
                let alert = NSAlert()
                alert.messageText = "Legacy launch flag removed"
                alert.informativeText = "Removed --dangerously-load-development-channels server:graftty-channel from your default command. Agent teams now run via the unified hook adapter."
                alert.addButton(withTitle: "OK")
                alert.runModal()
            }
        }

        if !zmxLauncher.isAvailable {
            DispatchQueue.main.async {
                ZmxFallbackBanner.presentIfNeeded()
            }
        }

        terminalManager.initialize()
        AgentNotificationRouter.shared.install()
        AgentNotificationRouter.shared.onActivate = { payload in
            NSApp.activate(ignoringOtherApps: true)
            AgentNotificationActivation.shared.enqueue(payload)
        }
        services.remoteMacsModel.onRemoteNotification = { [remoteMacsModel = services.remoteMacsModel] event, isCurrent in
            AgentNotificationRouter.shared.post(event, resolvingIdentity: {
                let identity = await remoteMacsModel.notificationProjectIdentity(for: event)
                return identity.flatMap { ProjectNotificationIdentity.image(project: $0.0, data: $0.1) }
            }, isCurrent: isCurrent)
        }
        AgentNotificationRouter.shared.onActivateRemote = {
            [remoteMacsModel = services.remoteMacsModel] event in
            NSApp.activate(ignoringOtherApps: true)
            remoteMacsModel.activateRemoteNotification(event)
        }

        terminalManager.editorPreference = EditorPreference(
            defaults: .standard,
            shellEnvProbe: LoginShellEnvProbe()
        )

        TerminalPaneActions.install(
            on: terminalManager,
            appState: $appState,
            remoteBranchStore: services.remoteBranchStore,
            sessionRegistry: services.claudeSessionRegistry
        )

        // Wire the AppState provider for the team PR-merged dispatch hook
        // (TEAM-5.4).
        let channelAppStateBinding = $appState
        services.appStateProvider = { channelAppStateBinding.wrappedValue }

        // SocketServer already dispatches onMessage to the main queue.
        let binding = $appState
        let tm = terminalManager
        tm.surfaceBudget.isPresented = { [weak workspaceWindows] path in
            guard let worktree = binding.wrappedValue.worktree(forPath: path) else { return false }
            return workspaceWindows?.windowShowing(worktree.id) != nil
        }
        tm.surfaceBudget.observeMemoryPressure { binding.wrappedValue.runningSplitTreesByPath() }
        tm.autoSleep.start(isPresented: { [weak workspaceWindows] worktreeID in
            workspaceWindows?.windowShowing(worktreeID) != nil
        }) { binding.wrappedValue }
        let sleepCoordinator = tm.autoSleep.coordinator
        let remoteActivity = services.remoteTerminalActivity
        services.remoteAttachmentRegistry.wakeBeforeAttach = { session in
            guard sleepCoordinator.wake(session: session) else { return false }
            remoteActivity.recordInput()
            return true
        }
        services.remoteAttachmentRegistry.wakeBeforeInput = { session in
            guard sleepCoordinator.wakeForInput(session: session) else { return false }
            remoteActivity.recordInput()
            return true
        }
        let teamInbox = services.teamInbox
        let remoteTeamRouter = services.remoteTeamRouter
        let localWorktreeOrigin = SidebarHostController.shared.owner
        let worktreeManagement = WorktreeManagement(
            appState: binding, terminalManager: tm, services: services, localOrigin: localWorktreeOrigin
        )
        tm.agentCompletionLoader = { currentWorktreePath, update in
            let repos = binding.wrappedValue.repos
            let reviews = services.prStatusStore.infos
            let branches = services.remoteBranchStore.branchesByRepo
            async let remote = remoteTeamRouter.members()
            let local = await OffMainIO.run {
                AgentCompletionCatalog.local(repos: repos,
                    records: AppServices.presenceRecords(),
                    isReachable: TeamAgentReachability.isReachable, reviews: reviews, branches: branches)
            }
            update?(AgentCompletionCatalog.contextualized(local, worktreePath: currentWorktreePath, repos: repos))
            return AgentCompletionCatalog.contextualized(local + AgentCompletionCatalog.remote(members: await remote),
                worktreePath: currentWorktreePath, repos: repos)
        }
        webController.setAgentCompletionsProvider { worktreeID in
            if let worktreeID, worktreeID.hasPrefix("relay-worktree-") {
                if case .agentCompletions(let candidates) = await services.remoteMacsModel
                    .sendPairedClientWorktreeManagement(.worktreeAgentCompletions(worktreeID: worktreeID)) {
                    return candidates
                }
                return []
            }
            return await tm.agentCompletionLoader?(worktreeID, nil) ?? []
        }
        remoteTeamRouter.handler = { deviceID, data in
            do {
                let request = try JSONDecoder().decode(RemoteTeamRequest.self, from: data)
                if case .worktree(let operation) = request {
                    guard PairedHostRequest.canManageWorktrees(from: deviceID, in: services.trustedPeerStore) else {
                        return try JSONEncoder().encode(RemoteTeamResponse.error("Worktree management requires a currently authorized computer."))
                    }
                    let response = await RemoteCLIWorktreeService.handle(
                        operation, from: deviceID, repos: binding.wrappedValue.repos,
                        platform: worktreeManagement)
                    return try JSONEncoder().encode(response)
                }
                if case .offerGitRelay(let origin) = request {
                    guard PairedHostRequest.canManageWorktrees(from: deviceID, in: services.trustedPeerStore) else {
                        return try JSONEncoder().encode(RemoteTeamResponse.error("Worktree management requires a currently authorized computer."))
                    }
                    return try JSONEncoder().encode(GitRelayCheckout.accept(origin, repos: binding.wrappedValue.repos, parent: deviceID,
                        cliPath: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/graftty").path))
                }
                let repos = binding.wrappedValue.repos
                let reviews = services.prStatusStore.infos
                let branches = services.remoteBranchStore.branchesByRepo
                let handler = RemoteTeamService(
                    inbox: teamInbox,
                    agentRecords: {
                        AppServices.presenceRecords()
                    },
                    agentReachability: { TeamAgentReachability.isReachable($0) }
                )
                let response = await OffMainIO.run {
                    handler.handle(request, from: deviceID, repos: repos, reviews: reviews, branches: branches)
                }
                return try JSONEncoder().encode(response)
            } catch {
                return (try? JSONEncoder().encode(RemoteTeamResponse.error("Invalid remote team request: \(error)"))) ?? Data()
            }
        }
        // CLI requests can launch managed agents. Their versioned context
        // handoff must exist before the listener or restored panes can start.
        await launchContexts.value
        do {
            let socketRouter = SocketRequestRouter(
                appState: binding,
                terminalManager: tm,
                services: services
            )
            socketRouter.installManagedPaneClose()
            await services.remoteMacsModel.compute.restore(router: socketRouter)
            try SocketPathResolver.prepareMacDefaultDirectory()
            try SocketServerStartup.start(
                server: services.socketServer,
                onMessage: { message in
                    MainActor.assumeIsolated {
                        socketRouter.handleMessage(message)
                    }
                },
                onAsyncRequest: { message in
                    await socketRouter.handleRequest(message)
                }
            )
        } catch let error as SocketServerError {
            // Surface the failure in Console.app AND present a one-time
            // banner so the user sees it immediately rather than learning
            // about it later via a "not listening" CLI error (ATTN-3.4).
            NSLog("[Graftty] SocketServer.start() failed: %@", String(describing: error))
            DispatchQueue.main.async {
                NotifySocketBanner.presentIfNeeded(error: error)
            }
        } catch {
            NSLog("[Graftty] SocketServer.start() failed: %@", String(describing: error))
        }

        let attentionHandoff = AttentionFileHandoff()
        let attentionObserver = AttentionFileHandoffObserver(handoff: attentionHandoff)
        let attentionDrain = AttentionHandoffDrain(
            handoff: attentionHandoff,
            applyBatch: { events in
                var state = binding.wrappedValue
                let revisionBefore = state.persistenceRevision
                var contextPaths = Set<String>()
                var pendingNotifications: [(AgentStopNotificationContent, String)] = []
                var questions: [(QuestionPreview.Request, SidebarAttentionOccurrence)] = []
                for activity in events {
                    services.claudeSessionRegistry.recordFileActivity(activity, in: state)
                    switch activity {
                    case .prompt(let event):
                        if let pending = state.applyPromptHook(event.request, at: event.occurredAt) {
                            pendingNotifications.append(pending)
                        }
                    case .recap(let event):
                        let churn = services.statsStore.stats[event.worktree]?.toWire().measuredCodeChurn
                        state.recordAgentRecap(event.recap, callerPath: event.worktree, reportedAt: event.reportedAt,
                                               callerAgentID: event.agentID, codeChurn: churn)
                    case .response(let event):
                        guard state.indices(forWorktreePath: event.worktree) != nil else { continue }
                        state.updateWorktree(atPath: event.worktree) { $0.recordAgentResponse(event.response) }
                    case .progress(let event):
                        guard state.indices(forWorktreePath: event.worktree) != nil else { continue }
                        state.updateWorktree(atPath: event.worktree) { worktree in
                            var worktreeMutated = false
                            let userPrompted = worktree.recordTurnProgress(
                                input: event.userInput, agentID: event.agentID, sessionID: event.sessionID,
                                hookEvent: event.hookEvent,
                                paneSessionName: event.paneSessionName ?? event.inputPaneSessionName,
                                didMutate: &worktreeMutated
                            )
                            if event.clearsAttention {
                                let key = AgentHookAttentionIdentity.key(
                                    runtime: event.runtime, sessionID: event.sessionID, callerAgentID: event.agentID
                                )
                                if worktree.clearAgentStopAttention(providerSessionKey: key, ended: event.endedPrompts,
                                                                    progressedAt: event.progressedAt) {
                                    worktreeMutated = true
                                }
                                if userPrompted, worktree.dismissNotices(promptedSessionKey: key, at: event.progressedAt) {
                                    worktreeMutated = true
                                }
                            }
                            return worktreeMutated
                        }
                        if event.clearsAttention {
                            state.endPrompts(event.endedPrompts, callerAgentID: event.agentID, runtime: event.runtime,
                                             sessionID: event.sessionID, at: event.progressedAt)
                            state.observePromptWaiting(callerAgentID: event.agentID, runtime: event.runtime,
                                sessionID: event.sessionID, paneSessionName: event.paneSessionName)
                        }
                        // The socket hook does the same, but it is lost while the app restarts or is busy.
                        if event.hookEvent == .sessionStart, event.runtime == .claude {
                            state.clearSupersededSubagentAttention(callerAgentID: event.agentID, runtime: event.runtime,
                                sessionID: event.sessionID, paneSessionName: event.paneSessionName ?? event.inputPaneSessionName,
                                progressedAt: event.progressedAt)
                        }
                    case .stop(let event):
                        guard state.indices(forWorktreePath: event.worktree) != nil else { continue }
                        state.updateWorktree(atPath: event.worktree) { $0.recordTurnStop(agentID: event.agentID) }
                        state.endStoppedTurnPrompts(callerAgentID: event.agentID, runtime: event.runtime, sessionID: event.sessionID,
                            paneSessionName: event.paneSessionName, subagentsRunning: event.subagentsRunning == true,
                            agentsInFlight: event.agentsInFlight, at: event.stoppedAt)
                        if let notification = state.recordStoppedTurn(
                            callerPath: event.worktree, runtime: event.runtime,
                            callerAgentID: event.agentID, sessionID: event.sessionID,
                            paneSessionName: event.paneSessionName, recap: event.recap,
                            stoppedAt: event.stoppedAt, recapReportedAt: event.recapReportedAt,
                            turnID: event.turnID,
                            paneTitle: { slot, _ in Self.paneTitle(for: slot, terminalManager: tm) }
                        ) {
                            pendingNotifications.append((notification, event.worktree))
                        }
                        if let worktree = state.worktree(forPath: event.worktree), let stop = worktree.unseenAgentStop,
                           let request = QuestionPreview.request(in: worktree, stoppedAt: event.stoppedAt,
                                                                 paneSessionName: event.paneSessionName, agentID: event.agentID,
                                                                 sessionID: event.sessionID, finalMessage: event.finalMessage) {
                            questions.append((request, stop.occurrence))
                        }
                    }
                    if activity.publishesContextSnapshot { contextPaths.insert(activity.worktreePath) }
                }
                let didMutate = state.persistenceRevision != revisionBefore
                if didMutate {
                    binding.wrappedValue = state
                }
                for (notification, worktreePath) in pendingNotifications {
                    Self.postAgentNotification(notification, worktreePath: worktreePath, appState: binding)
                }
                for (request, occurrence) in questions {
                    Self.publishQuestionPreview(request, for: occurrence, appState: binding)
                }
                var enqueuedContext = false
                for path in contextPaths where state.worktree(forPath: path) != nil {
                    state.enqueueContextSnapshot(worktree: path, handoff: attentionHandoff)
                    enqueuedContext = true
                }
                return AttentionHandoffDrain.BatchOutcome(
                    didMutateState: didMutate,
                    enqueuedContextWrites: enqueuedContext
                )
            },
            // Wait for the next coalesced save on background drains rather than
            // cancelling the debounce timer; flush promptly for explicit
            // `drainAndWait()` callers (CONTEXT-107). Files are deleted only
            // after the save lands on disk (REMOTE-23.10, PERSIST-2.15).
            persist: { urgent in
                let persister = Self.appStatePersister
                persister.markDirty(binding.wrappedValue)
                if urgent {
                    try await persister.flushNow()
                } else {
                    try await persister.waitForNextSave()
                }
            },
            flushInFlightPersist: {
                let persister = Self.appStatePersister
                Task { @MainActor in try? await persister.flushNow() }
            },
            finishContextWrites: {
                await AttentionFileHandoff.finishContextWrites()
            }
        )
        services.attentionDrain = attentionDrain
        do {
            try attentionObserver.start {
                Task { @MainActor in await attentionDrain.drain() }
            }
            services.attentionFileObserver = attentionObserver
        } catch {
            NSLog("[Graftty] Attention file observer failed: %@", String(describing: error))
        }

        let nativeTeamDelivery = NativeTeamDelivery(
            services: services,
            terminalManager: tm,
            appState: binding
        )
        nativeTeamDelivery.install()

        tm.restorePaneTitleMetadata(appState.savedPaneTitleMetadata)
        Self.paneTitleSource = { [weak tm] in tm?.paneTitleMetadata ?? [:] }
        restoreRunningWorktrees()

        // Restoring running worktrees installs the durable pane-to-session
        // mappings used by automatic delivery liveness. Refresh only after
        // those mappings exist, then retry unread rows from while the app was
        // down; otherwise a background owner can be skipped until the
        // 30-second presence ticker runs.
        nativeTeamDelivery.refreshAndRetryRestoredDelivery()

        let bridge = WorktreeMonitorBridge(
            appState: $appState,
            statsStore: services.statsStore,
            prStatusStore: services.prStatusStore,
            remoteBranchStore: services.remoteBranchStore,
            terminalManager: tm
        )
        services.worktreeMonitorBridge = bridge
        services.worktreeMonitor.delegate = bridge
        for repo in appState.repos {
            services.worktreeMonitor.installRepoWatchers(repo: repo)
        }

        // Deleted worktrees remain visible for a one-hour recovery window:
        // transient filesystem events and same-path re-adds can resurrect
        // them during that time. The persisted `staleSince` timestamp makes
        // the deadline survive relaunches. Keep ticking in the background
        // because the deletion may occur while the user is working in a
        // different app; the next tick after wake handles system sleep. Do
        // not start its immediate first tick until launch reconciliation has
        // had a chance to resurrect or relocate recoverable stale entries.
        let staleWorktreeAutoDismissTicker = PollingTicker(
            interval: .seconds(30),
            pauseWhenInactive: { false }
        )
        let autoDismissPRStatusStore = services.prStatusStore
        let autoDismissStatsStore = services.statsStore
        services.staleWorktreeAutoDismissTicker = staleWorktreeAutoDismissTicker
        // Start the stats safety-net poller: HEAD and origin-ref events
        // provide the prompt path, while this 5s ticker catches
        // coalesced or missed filesystem events. Per-repo, it gates the
        // 30-second `git fetch` cadence (DIVERGE-4.3); otherwise it rotates
        // through four running worktrees per tick (DIVERGE-4.6 / PERF-1.11).
        // Keeps polling while Graftty is backgrounded (DIVERGE-4.8) —
        // backing off from 5s to 15s when the Mac is inactive and no paired
        // device / remote viewer is actively observing, while staying at 5s
        // whenever a paired device is viewing or the Mac is active.
        let portScanObservers = services.portScanObservers
        let statsTicker = PollingTicker(
            interval: .seconds(5),
            inactiveInterval: .seconds(15),
            initialIsActive: { NSApp?.isActive ?? true },
            pauseWhenInactive: { false },
            keepActiveCadence: { portScanObservers.hasRemoteObservers }
        )
        portScanObservers.addObserver { [weak statsTicker] _ in
            statsTicker?.reevaluatePauseState()
        }
        services.statsStore.start(
            ticker: statsTicker,
            getRepos: { binding.wrappedValue.repos },
            recordAutoTrackingAttempt: { path, target in
                guard let indices = binding.wrappedValue.indices(forWorktreePath: path) else { return }
                guard binding.wrappedValue.repos[indices.repo].worktrees[indices.worktree].autoTrackLastAttempt != target else { return }
                binding.wrappedValue.repos[indices.repo].worktrees[indices.worktree].autoTrackLastAttempt = target
                Self.persistAppState(binding.wrappedValue)
            },
            onAutoTrackingHandoff: { [teamEventDispatcher = services.teamEventDispatcher] handoff in
                GitAutoTracking.deliver(handoff, via: teamEventDispatcher, in: &binding.wrappedValue.repos, at: Date())
                Self.persistAppState(binding.wrappedValue)
            }
        )

        // Local remote-ref scans seed PR polling's pushed-branch gate. Each
        // scan is one `git for-each-ref`, and the ticker rotates through four
        // repos per tick. PollingTicker fires immediately, so `start` seeds
        // the first batch without a second explicit refresh pass; onChange
        // pulses PR polling as results land.
        let remoteBranchTicker = PollingTicker(
            interval: .seconds(10),
            pauseWhenInactive: { false }
        )
        services.remoteBranchStore.start(
            ticker: remoteBranchTicker,
            getRepos: { binding.wrappedValue.repos }
        )

        // The PR poller uses GitHub GraphQL, which is metered
        // against a separate 5,000-point/hour budget. Unlike the stats
        // poller's local `git fetch`, every tick here costs API quota,
        // so the per-repo cadence gate is 60s (see
        // `PRStatusStore.cadenceFor`) — a 5s cadence exhausted the
        // entire GraphQL budget on a single repo. The ticker keeps
        // firing while Graftty is backgrounded (PR-7.6). Polling
        // detects an open→merged transition that
        // happens on GitHub without a local `git fetch`, and at 60s the
        // background cost is genuinely negligible. The 60s cadence is a
        // per-repo eligibility floor; ordinary ticks rotate through four
        // repos at a time, so larger workspaces trade additional safety-net
        // latency for bounded query volume. Explicit pulses still cover every
        // repo, while remote-ref changes pulse only their affected repo.
        let prTicker = PollingTicker(
            interval: .seconds(30),
            pauseWhenInactive: { false }
        )
        services.prStatusStore.onObservation = { path, info in
            guard let index = binding.wrappedValue.indices(forWorktreePath: path) else { return }
            var worktree = binding.wrappedValue.repos[index.repo].worktrees[index.worktree]
            // Most polls change nothing; write state only when the history did.
            if worktree.observeForge(info, at: Date()) {
                binding.wrappedValue.repos[index.repo].worktrees[index.worktree] = worktree
            }
        }
        services.prStatusStore.start(
            ticker: prTicker,
            getRepos: { binding.wrappedValue.repos }
        )

        let codexPromptRouter = SocketRequestRouter(appState: binding, terminalManager: tm, services: services)
        services.codexPrompts.onSweep = { ControlRequestCore.applyCodexPrompts($0, platform: codexPromptRouter) }
        // Keep provider activity current for Mobile while the Mac is inactive.
        // The registry retains this ticker for AppServices' lifetime.
        let claudeAgentsTicker = PollingTicker.agentLiveness()
        services.claudeSessionRegistry.start(ticker: claudeAgentsTicker)
        let openPrompts = OpenPromptMonitor(presence: TeamPresenceStorage(rootDirectory: TeamPresenceStorage.defaultRoot()))
        let openPromptTicker = PollingTicker(interval: .seconds(1), pauseWhenInactive: { false })
        services.openPromptTicker = openPromptTicker
        openPromptTicker.start {
            let observed = await openPrompts.observations(in: binding.wrappedValue)
            var state = binding.wrappedValue
            guard state.endPrompts(observed: observed) else { return }
            binding.wrappedValue = state
            Self.persistAppState(state)
        }
        SidebarHostController.shared.followCloudAgents(.shared)
        CloudAgentStore.shared.start(ticker: PollingTicker.cloudAgents(),
                                     connections: CloudLibrary.shared.$connections.eraseToAnyPublisher())

        reconcileOnLaunch {
            staleWorktreeAutoDismissTicker.start {
                _ = await StaleWorktreeDismissal.dismissExpired(
                    appState: binding,
                    now: Date(),
                    discoverWorktrees: { repo in
                        if !repo.isGitTracked,
                           !FileManager.default.fileExists(atPath: repo.path) {
                            return []
                        }
                        return try await WorktreeDiscovery.discover(repo: repo)
                    },
                    destroySurfaces: {
                        tm.destroySurfaces(terminalIDs: $0, endingProcesses: true)
                    },
                    clearPRStatus: {
                        autoDismissPRStatusStore.clear(worktreePath: $0)
                    },
                    clearStats: {
                        autoDismissStatsStore.clear(worktreePath: $0)
                        tm.displayOwnershipStore?.removeWorktree(atPath: $0)
                    },
                    onDismiss: {
                        Self.persistAppState($0)
                    }
                )
            }
            nativeTeamDelivery.refreshAndRetryRestoredDelivery()
        }

        // TERM-11.5: WebSocket `/ws` sessions report attach/detach into the
        // shared registry so Mac pane backends can see web-client attaches.
        webController.setRemoteAttachmentRegistry(services.remoteAttachmentRegistry)

        webController.setGhosttyKeybindingsProvider { [tm = terminalManager] in
            await MainActor.run { tm.keybindBridge.allChords }
        }

        // WEB-5.4: feed the web server a snapshot of running sessions on
        // each GET /sessions request. Binding snapshot is read on the
        // main actor; worktree names are routed through
        // `SidebarWorktreeLabel.text` so the iOS session picker matches
        // every other sidebar-adjacent surface — most notably, the main
        // checkout renders as the resolved default branch, not the
        // directory basename.
        let appStateBinding = $appState
        let panesRemoteBranchStore = services.remoteBranchStore
        webController.setSessionsProvider {
            await MainActor.run { () -> [SessionInfo] in
                var sessions: [SessionInfo] = []
                for repo in appStateBinding.wrappedValue.repos {
                    let siblingPaths = repo.worktrees.map(\.path)
                    let defaultBranch = panesRemoteBranchStore.resolvedDefaultBranch(
                        forRepoAt: repo.path,
                        hint: repo.defaultBranchHint
                    )
                    for wt in repo.worktrees where wt.state == .running {
                        let worktreeDisplayName = SidebarWorktreeLabel.text(
                            for: wt,
                            inRepoAtPath: repo.path,
                            siblingPaths: siblingPaths,
                            defaultBranch: defaultBranch
                        )
                        for leafID in wt.splitTree.allLeaves {
                            guard let sessionID = wt.paneSessions[leafID] else { continue }
                            let sessionName = ZmxLauncher.sessionName(for: sessionID)
                            sessions.append(SessionInfo(
                                name: sessionName,
                                worktreePath: wt.path,
                                repoDisplayName: repo.displayName,
                                worktreeDisplayName: worktreeDisplayName
                            ))
                        }
                    }
                }
                return sessions
            }
        }

        // Web/iOS attaches spawn their own `zmx attach` process. If that
        // attach wins the race to create a new zmx daemon, its cwd becomes
        // the daemon's shell cwd, so resolve the pane back to its worktree.
        webController.setSessionSpawnProvider { [terminalManager = tm] sessionName in
            try await terminalManager.remoteSpawnConfiguration(forSessionName: sessionName)
        }
        webController.setRegisteredSessionProvider { sessionName in
            await MainActor.run { worktreeManagement.registeredWebSession(named: sessionName) }
        }

        // IOS-4.10: per-worktree pane trees + titles for the mobile
        // client's sidebar mirror. Includes non-running worktrees so
        // closed/stale/creating rows render their state via icon +
        // color, same as on macOS.
        //
        // Hoisted out of `setWorktreePanesProvider` so the R5 SSH
        // `panes-state@graftty.dev` channel can re-use the same snapshot
        // shape. The two consumers (`/worktrees/panes` HTTP poll and
        // `panes-state` SSH channel) MUST produce identical envelopes
        // so the iPad's sidebar renders the same regardless of transport.
        let terminalManager = tm
        let panesPortBindings = portBindingsModel
        let panesStatsStore = services.statsStore
        let panesPRStore = services.prStatusStore
        let panesClaudeRegistry = services.claudeSessionRegistry
        let buildWorktreePanesSnapshot: @Sendable @MainActor (Bool) -> [WorktreePanes] = { includePairedChats in
            var out: [WorktreePanes] = []
            let installedAgents = InstalledAgents.shared.current()
            let origin = WorktreeOrigin(deviceID: localWorktreeOrigin.deviceID, deviceLabel: localWorktreeOrigin.deviceLabel,
                relayDepth: 0, pushDelivery: MacPushNotifications.service.macDeliveryScope)
            for repo in appStateBinding.wrappedValue.repos {
                let projectID = "\(localWorktreeOrigin.deviceID.value):\(repo.id.uuidString)"
                let ancestry = SidebarHostNavigation.folderAncestry(in: repo)
                let defaultBranch = panesRemoteBranchStore.resolvedDefaultBranch(
                    forRepoAt: repo.path,
                    hint: repo.defaultBranchHint
                )
                let labels = SidebarWorktreeLabel.texts(
                    for: repo.worktrees,
                    inRepoAtPath: repo.path,
                    defaultBranch: defaultBranch
                )
                for wt in SidebarHostNavigation.displayedWorktrees(in: repo) {
                    let running = wt.state == .running
                    var row = WorktreePanes(entry: wt, repo: repo, inputs: WorktreeRowInputs(
                        origin: origin,
                        projectID: projectID,
                        displayName: labels[wt.id] ?? "",
                        folders: ancestry[wt.id],
                        prBadge: panesPRStore.infos[wt.path].map(PRBadge.init(from:)),
                        stats: panesStatsStore.stats[wt.path]?.toWire(),
                        paneTitles: terminalManager.displayTitles,
                        liveness: panesClaudeRegistry.livenessBySession,
                        ports: running ? panesPortBindings.ports(for: wt.splitTree.allLeaves) : [],
                        portBindings: running ? Dictionary(uniqueKeysWithValues: wt.splitTree.allLeaves.compactMap { slot in
                            guard let session = wt.paneSessions[slot], let bindings = panesPortBindings.bindings[slot], !bindings.isEmpty else { return nil }
                            return (ZmxLauncher.sessionName(for: session), bindings)
                        }) : nil,
                        offersChat: true,
                        offersAutoTracking: true,
                        installedAgents: installedAgents
                    ))
                    if includePairedChats {
                        row.cloudSessions = CloudLibrary.shared.sharedSessions(path: wt.path)
                    }
                    out.append(row)
                }
            }
            return out
        }
        webController.setWorktreePanesProvider { [portScanner, observers = services.portScanObservers] in
            let needsImmediateRefresh = await MainActor.run {
                !(NSApp?.isActive ?? true) && !observers.hasRemoteObservers
            }
            if needsImmediateRefresh {
                // Run and deliver one fresh scan before waking `portsTicker` so
                // the first inactive web poll never races into a duplicate tick
                // or reads stale `PortBindingsModel` state.
                await portScanner.refreshAll()
            }
            return await MainActor.run {
                observers.recordWebPanesPoll()
                return buildWorktreePanesSnapshot(false)
            }
        }
        webController.setRelayedWorktreePanesProvider {
            await services.remoteMacsModel.promotedWorktreesForRelay()
        }

        // Paired viewers read the result from the first snapshot they receive.
        _ = InstalledAgents.shared.current()

        // WEB-7.1: feed the web server the repo list for the "Add
        // Worktree" picker. Mirrors the native sidebar's top-level
        // repos.
        webController.setReposProvider {
            await MainActor.run {
                worktreeManagement.repositories(includingBranches: false).map { WebServer.RepoInfo($0, includingBranches: false) }
            }
        }
        webController.setRelayedReposProvider {
            await services.remoteMacsModel
                .promotedRepositoriesForRelay()
                .map { WebServer.RepoInfo($0, includingBranches: true) }
        }
        webController.setDefaultBranchPuller { req in
            await .init(worktreeManagement.pullDefaultBranch(repoPath: req.repoPath))
        }

        // WEB-7.2: drive `POST /worktrees` into the shared
        // `AddWorktreeFlow` through `WorktreeManagement`, which is
        // `@MainActor`: every write to appState and every terminal-surface
        // creation happens on the main actor, as from the sidebar's "+".
        webController.setWorktreeCreator { req in
            let repository = await worktreeManagement.repositories(includingBranches: true, path: req.repoPath).first
            guard let req = try? await req.named(in: repository) else { return .internalFailure("The request was cancelled.") }
            let branch: BranchSelection
            if req.existing {
                let source = try? await GitExistingBranchSource.resolve(repoPath: req.repoPath, branchName: req.branchName)
                branch = .useExisting(name: req.branchName, source: source ?? .local)
            } else {
                branch = .createNew(name: req.branchName)
            }
            return await .init(worktreeManagement.create(
                repoPath: req.repoPath, worktreeName: req.worktreeName, branch: branch, entryPoint: .web,
                agent: req.agent, launchAgent: req.agent.launchAgent
            ))
        }

        // WEB-7.8: drive `POST /worktrees/delete` into the shared
        // `DeleteWorktreeFlow` through `WorktreeManagement`.
        webController.setWorktreeRemover { req in
            await .init(worktreeManagement.delete(worktreePath: req.worktreePath, force: req.force))
        }

        // WEB-10.2 to WEB-10.4: browsers use the paired-device handlers, after
        // the ones for worktrees elsewhere (WEB-12.1 to WEB-12.11).
        let browserRemotes = BrowserRemoteWorktrees(
            model: services.remoteMacsModel,
            localDeviceID: localWorktreeOrigin.deviceID,
            onTerminalActivity: { [remoteActivity = services.remoteTerminalActivity] event in
                remoteActivity.record(event)
            }
        )
        webController.setRemoteWorktrees(browserRemotes.webServer)
        webController.setProjectsProvider { await browserRemotes.projects() }
        webController.setThemeProvider { [terminalManager] in await MainActor.run { WebTheme(terminalManager.theme.core) } }
        let chatService = services.agentChatService
        let commandServices = services
        let manageLocal = Self.makeWorktreeManagementMutator(
            appState: appStateBinding, workspaceWindows: workspaceWindows, terminalManager: terminalManager,
            services: { commandServices }, worktreeManagement: worktreeManagement, portScanner: portScanner,
            localWorktreeOrigin: localWorktreeOrigin)
        let controlLocal = Self.makePaneControlMutator(
            appState: appStateBinding, terminalManager: terminalManager, services: services)
        webController.setHostCommands(
            worktreeManager: { request in
                if let response = await browserRemotes.manage(request) { return response }
                return await manageLocal(request)
            },
            paneController: { request in
                if let response = await browserRemotes.control(request) { return response }
                return await controlLocal(request)
            },
            agentChatOpener: { _, worktreePath, agentID, features in
                await MainActor.run {
                    browserRemotes.chat(worktreePath: worktreePath, agentID: agentID, features: features)
                        ?? chatService.connection(worktreePath: worktreePath, agentID: agentID, features: features)
                }
            })

        let makeTailcatStreamServer: (@Sendable () async -> DirectSSHHostServer)?
        if let hostKey = services.hostKey() {
            let watchPlatform = SocketRequestRouter(appState: appStateBinding, terminalManager: terminalManager, services: services)
            services.watchService = await WatchService.configured(
                address: ProcessInfo.processInfo.environment["GRAFTTY_WATCH_URL"], peers: services.trustedPeerStore,
                rows: { buildWorktreePanesSnapshot(false) },
                identity: { row in
                    let repos = appStateBinding.wrappedValue.repos
                    let store = SidebarHostController.shared
                    let repo = repos.first { $0.path == row.repositoryID || $0.path == row.path }
                    let project = repo.map { store.project(for: $0, owner: store.owner) }
                    switch row.iconIdentity {
                    case .drawing(let revision, _):
                        return (project, WorktreeDrawingRenderer.iconResponse(for: repos, worktreeID: row.path, revision: revision))
                    case .project: return (project, repo.flatMap { store.iconData(for: $0) })
                    case .emoji, .none: return (project, nil)
                    }
                }, platform: watchPlatform)
            makeTailcatStreamServer = Self.makeHostStreamServerFactory(
                hostKey: hostKey,
                appState: appStateBinding,
                workspaceWindows: workspaceWindows,
                terminalManager: terminalManager,
                services: services,
                worktreeManagement: worktreeManagement,
                buildWorktreePanesSnapshot: { buildWorktreePanesSnapshot(true) },
                localWorktreeOrigin: localWorktreeOrigin,
                portScanner: portScanner,
                zmxBinary: zmxBinary,
                zmxDir: zmxDir
            )
        } else {
            makeTailcatStreamServer = nil
        }
        do { try services.parentMCPConnections.restore() }
        catch { NSLog("[Graftty] saved parent MCP connections could not be restored") }
        Task { @MainActor in
            do {
                try await services.startRemoteMacAccessServices(
                    makeTailcatStreamServer: makeTailcatStreamServer
                )
            } catch {
                services.tailcatHost.recordStartupFailure(Self.remoteAccessStartupMessage(for: error))
                NSLog(
                    "[Graftty] failed to start Tailcat remote access service: %@",
                    String(describing: error)
                )
            }
        }

        // WEB-4.3: the application delegate defers normal termination until
        // asynchronous Web Access listener/session cleanup finishes. Remaining
        // synchronous persistence and service teardown still run here.
        let controller = webController
        let appServices = services
        let stateBinding = binding
        // PERSIST-3.9: a title change alone does not save, so catch up here.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { Self.persistAppState(stateBinding.wrappedValue) }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                // PERSIST-2.1: save process-lifetime mutations even when the
                // main window is closed.
                stateBinding.wrappedValue.capturePaneTitleMetadata(tm.paneTitleMetadata)
                tm.autoSleep.shutdown()
                try? Self.persistAppStateSynchronously(stateBinding.wrappedValue)
                appServices.parentMCPConnections.cancel()
                appServices.parentMCPProcesses.close()
                appServices.stopRemoteMacAccessServices()
                appServices.remoteBranchStore.stop()
                appServices.prStatusStore.stop()
                appServices.statsStore.stop()
                controller.stop()
            }
        }
    }

    static func remoteAccessStartupMessage(for error: Error) -> String {
        switch error as? AppServices.RemoteMacAccessServiceError {
        case .disabled:
            return "Paired-device access is disabled in this Graftty configuration."
        case .hostAgentUnavailable:
            // Thrown only when the host signing key did not load at launch.
            return "Paired-device access is unavailable because Graftty could not load this Mac's host identity key. Restart Graftty to try again."
        case .deviceIDUnavailable(let underlying):
            return """
            Paired-device access is unavailable because Graftty could not \
            read this Mac's device ID. Restart Graftty to try again. \
            (\(underlying))
            """
        case nil:
            return "Paired-device access could not start. Restart Graftty to try again. (\(error))"
        }
    }
}
