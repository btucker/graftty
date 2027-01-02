#if canImport(UIKit)
import GhosttyTerminal
import GrafttyCommandUI
import GrafttyProtocol
import GrafttyRemoteClient
import SwiftUI

@MainActor
public struct RootView: View {

    @State private var hostStore = HostStore()
    @State private var gate = BiometricGate()
    @State private var navigationPath = NavigationPath()
    @State private var notifications = MobileAgentNotifications.shared
    @State private var notificationError: String?
    @State private var activatingNotificationRoute: MobileStopNotificationRoute?
    @State private var activatingNotificationIntent: UInt64?
    @State private var navigationIntent = MobileNavigationIntent()
    @State private var recentPaneOpeningID: UUID?
    @State private var recentPaneError: String?
    @State private var contextWorktreeError: String?
    @State private var recreationError: String?
    @Environment(\.scenePhase) private var scenePhase
    @State private var iPadAppState = MobileAppModel()
    @State private var decisionStore = WorktreeDecisionStore()
    @State private var inputRequestDismissals = WorkspaceInputRequestDismissals()
    @State private var chatModels = MobileChatTab.makeStore()
    @State private var retainedPanes = RetainedPaneClientPool<RetainedMobilePane>()
    @State private var notificationPaneActivation = MobileNotificationPaneActivation()
    @State private var notificationActivationPath: NavigationPath?
    @AppStorage(SidebarLayoutPolicy.projectRailSettingKey) private var showsProjectRail = true
    /// Owned here (not per-screen) so a negotiated SSH connection survives
    /// navigation-stack pushes/pops on the compact path and layout
    /// transitions on the iPad path. `body` injects this one instance as
    /// `\.remoteConnectionCoordinator` for both size classes, so a host
    /// negotiated once from either surface is cached for the other.
    @State private var coordinator: RemoteConnectionCoordinator
    @State private var feed: MultiHostFeed
    @State private var foregroundConnectionConsumer = UUID()
    @State private var connectionAccessGeneration: UInt64 = 0
    @State private var suspendFlushTask: Task<Void, Never>?
    @State private var showsHosts = false
    @State private var projectIconCache = ProjectIconCache(diskCacheDirectory: DiskRevisionCache.defaultIconsDirectory)
    @State private var worktreeDrawingCache = WorktreeDrawingCache(diskCacheDirectory: DiskRevisionCache.defaultDrawingsDirectory)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    struct NotificationIO {
        let fetch: @MainActor (Host) async throws -> [WorktreePanes]
        let reopen: @MainActor (Host, String) async throws -> Void
    }
    private var notificationIO: NotificationIO?
    nonisolated private let notificationConnectionProvider: RemoteConnectionProvider?

    public init() {
        notificationConnectionProvider = nil
        let coordinator = MobileWatchCompanion.shared.coordinator
        _coordinator = State(initialValue: coordinator)
        _feed = State(initialValue: MultiHostFeed(coordinator: coordinator, onStateChange: { feed in
            MobileWatchCompanion.shared.update(from: feed)
        }))
    }

    // The isolated native interaction host supplies controlled remote I/O while
    // retaining this view's real lifecycle, notification delegate and navigation.
    init(hostStore: HostStore, gate: BiometricGate, notifications: MobileAgentNotifications,
        appState: MobileAppModel, notificationIO: NotificationIO,
        connectionProvider: RemoteConnectionProvider? = nil,
        retainedPanes: RetainedPaneClientPool<RetainedMobilePane>? = nil,
        hostsNeedPins: Bool = false,
        projectIconCache: ProjectIconCache? = nil) {
        _hostStore = State(initialValue: hostStore)
        _gate = State(initialValue: gate)
        _notifications = State(initialValue: notifications)
        _iPadAppState = State(initialValue: appState)
        let coordinator = RemoteConnectionCoordinator(connectionsAllowedInitially: false)
        _coordinator = State(initialValue: coordinator)
        // The interaction host supplies rows through its controlled I/O.
        _feed = State(initialValue: MultiHostFeed(coordinator: coordinator, updates: { host in
            AsyncStream { continuation in
                Task { @MainActor in
                    if let rows = try? await notificationIO.fetch(host) { continuation.yield(.frame(.snapshot(rows))) }
                    continuation.finish()
                }
            }
        }, isPaired: { hostsNeedPins ? coordinator.isPaired($0) : true }))
        self.notificationIO = notificationIO
        self.notificationConnectionProvider = connectionProvider
        if let retainedPanes { _retainedPanes = State(initialValue: retainedPanes) }
        if let projectIconCache { _projectIconCache = State(initialValue: projectIconCache) }
    }

    public var body: some View {
        rootContent
            // More specific presenters supply the originating row. An unscoped
            // link must not fall through to the phone's own browser.
            .mobileAgentLinks(host: nil, worktree: nil)
            .environment(\.multiHostFeed, feed)
            .modifier(HostApprovalSheetPresenter(approvals: feed.approvals))
            .onAppear { updateConnectionAccess() }
            .onDisappear {
                if notificationIO == nil {
                    MobileWatchCompanion.shared.setForegroundConnectionsAllowed(false, consumer: foregroundConnectionConsumer)
                }
            }
            .background {
                if notificationIO == nil {
                    WatchArtworkObserver(feed: feed, icons: projectIconCache, drawings: worktreeDrawingCache)
                }
            }
            .modifier(RootFeedObserver(feed: feed, hostStore: hostStore, appState: iPadAppState,
                isReady: scenePhase != .background && gate.state == .unlocked,
                isRegular: horizontalSizeClass == .regular))
    }

    private var rootContent: some View {
        ZStack {
            switch horizontalSizeClass {
            case .regular:
                IPadRootLayout(
                    hostStore: hostStore,
                    appState: iPadAppState
                )
            default:
                compactBody
            }
            if gate.state == .locked {
                if hostStore.contents == .loading {
                    // Matches the launch screen until storage says whether to lock.
                    Color(uiColor: .systemGroupedBackground).ignoresSafeArea()
                } else {
                    lockOverlay
                }
            }
        }
        // Sheets and alerts sit above this view, so the lock needs its own window.
        .background {
            CoveringWindow(isShown: gate.state == .locked && hostStore.contents != .loading, level: .appLock) { lockOverlay }
        }
        .environment(\.biometricGate, gate)
        .environment(inputRequestDismissals)
        .environment(decisionStore)
        .environment(\.retainedMobilePanes, retainedPanes)
        .environment(\.mobileChatModels, chatModels)
        .environment(\.remoteConnectionCoordinator, coordinator)
        .environment(\.projectIconCache, projectIconCache)
        .environment(\.worktreeDrawingCache, worktreeDrawingCache)
        .environment(\.worktreeContextActions, WorktreeContextActions(openWorktree: { [hostID = iPadAppState.selectedHostId] path, source in
            openContextWorktree(path, source: source, hostID: hostID)
        }, revealInTerminal: { [hostID = iPadAppState.selectedHostId] request in
            guard let hostID, let pane = MobileTerminalRegistry.shared.container(hostID: hostID, sessionName: request.paneID) else { return false }
            return await pane.reveal(eventID: request.eventID, messages: request.messages)
        }, answerQuestion: { [feed] answer in
            guard let host = feed.host(for: answer.worktree) else { return "This host isn't connected." }
            do {
                return AttentionAnswer.failureMessage(for: try await RelayedWorktreeManagementClient.send(
                    answer.request, using: feed.provider(for: host)))
            } catch {
                return "Couldn't reach the host to answer."
            }
        }, questionChat: { [feed, coordinator] worktree, agentID in
            guard let host = feed.host(for: worktree) else { return nil }
            return coordinator.agentChatConnection(worktreePath: worktree.path, agentID: agentID, on: host, features: .requestsOnly)
        }, dismissNotice: { [feed] worktree, occurrence in
            guard let host = feed.host(for: worktree) else { return "This host isn't connected." }
            do {
                let response = try await RelayedWorktreeManagementClient.send(
                    .acknowledgeOccurrence(worktreeID: worktree.path, paneID: nil, occurrence: occurrence), using: feed.provider(for: host))
                if case .error(_, let message, _, _) = response { return message }
                return response == .ok ? nil : "The host couldn't dismiss this notice."
            } catch { return "Couldn't reach the host to dismiss the notice." }
        }))
        .alert("Could not open worktree", isPresented: Binding(
            get: { contextWorktreeError != nil }, set: { if !$0 { contextWorktreeError = nil } }
        )) { Button("OK") { contextWorktreeError = nil } } message: { Text(contextWorktreeError ?? "") }
        .environment(\.reportRecreationFailure) { recreationError = $0 }
        .alert("Could not recreate worktree", isPresented: Binding(
            get: { recreationError != nil }, set: { if !$0 { recreationError = nil } }
        )) { Button("OK") { recreationError = nil } } message: { Text(recreationError ?? "") }
        .environment(\.mobileNotificationPaneActivation, notificationPaneActivation)
        .environment(\.recentPaneActions, MobileRecentPaneActions(history: iPadAppState.recentPanes, open: { entry in
            let id = UUID()
            beginNavigation()
            notificationPaneActivation.cancel()
            if let pending = notifications.pendingRoute { notifications.consume(pending) }
            notifications.discardPendingPush()
            recentPaneOpeningID = id
            Task { await openRecentPane(entry, openingID: id) }
        }))
        .onChange(of: navigationPath) { _, path in
            recentPaneOpeningID = nil
            // System Back can pop the stack without changing sidebar selection.
            if let expected = notificationActivationPath, path != expected {
                notificationPaneActivation.cancel()
                notificationActivationPath = nil
            }
        }
        .onChange(of: notificationSelection) { _, _ in
            recentPaneOpeningID = nil
            notificationPaneActivation.discard(unlessHostID: iPadAppState.selectedHostId,
                                               sessionName: iPadAppState.focusedPaneId)
            recordSelectedPane()
        }
        .onChange(of: iPadAppState.latestWorktrees) { _, _ in recordSelectedPane() }
        .onChange(of: horizontalSizeClass, initial: true) { previous, current in
            iPadAppState.sizeClass = current == .regular ? .regular : .compact
            guard previous == .regular, current != .regular else { return }
            syncCompactNavigationToSelection()
            // A session reports its own stage, however late it appears. No other screen does.
            if Self.compactSelection(appState: iPadAppState, hosts: hostStore.hosts)?.session == nil { iPadAppState.clearStage() }
        }
        .onChange(of: gate.state) { _, _ in
            updateConnectionAccess()
            Task {
                if gate.state == .unlocked, notificationIO == nil { await MobilePushNotifications.refresh() }
                await activateNotification()
            }
        }
        .onChange(of: hostStore.contents, initial: true) { _, contents in gate.savedHostsChanged(contents) }
        .onChange(of: mayAskForNotifications, initial: true) { _, mayAsk in
            guard mayAsk else { return }
            Task {
                await notifications.requestAuthorization()
                if notificationIO == nil { await MobilePushNotifications.refresh() }
            }
        }
        .task(id: notifications.pendingPush?.id) {
            guard let push = notifications.pendingPush else { return }
            let intent = navigationIntent.current
            await hostStore.loadIfNeeded()
            guard !Task.isCancelled, navigationIntent.isCurrent(intent), notifications.pendingPush == push else { return }
            let host = hostStore.hosts.first { $0.remoteDeviceID == push.origin.deviceID }
            notifications.restorePush(push, hostID: host?.id)
            if host == nil { notificationError = "The host for this notification is no longer paired." }
        }
        .onChange(of: notifications.pendingRoute) { _, route in
            if route != nil {
                notificationPaneActivation.cancel()
                beginNavigation()
                recentPaneOpeningID = nil
            }
            Task { await activateNotification() }
        }
        .onChange(of: notifications.pendingApproval) { _, _ in
            Task { await activateNotification() }
        }
        .task { await activateNotification() }
        .alert("Could not open notification", isPresented: Binding(
            get: { notificationError != nil }, set: { if !$0 { notificationError = nil } }
        )) { Button("OK") { notificationError = nil } } message: { Text(notificationError ?? "") }
        .alert("Could not open pane", isPresented: Binding(
            get: { recentPaneError != nil }, set: { if !$0 { recentPaneError = nil } }
        )) { Button("OK") { recentPaneError = nil } } message: { Text(recentPaneError ?? "") }
        .onChange(of: scenePhase, initial: true) { _, newPhase in
            switch newPhase {
            case .background:
                gate.applicationDidEnterBackground()
                feed.approvals.applicationDidEnterBackground()
                // Only `.background`, not `.inactive`: IPAD-5.1 is scoped to
                // "enters the background." `.inactive` also fires for
                // Control Center pulls / app-switcher / call banners, where
                // tearing down every negotiated connection would force a
                // needless full re-negotiation on the very next frame —
                // Per-view terminal channels also survive `.inactive` per
                // IOS-10.1, avoiding churn while the shared transport is
                // intentionally kept alive.
                updateConnectionAccess()
            case .active:
                gate.applicationWillEnterForeground()
                updateConnectionAccess()
                Task {
                    // Whether to prompt depends on whether any host is saved.
                    await hostStore.loadIfNeeded()
                    gate.savedHostsChanged(hostStore.contents)
                    await gate.authenticateOnActivation()
                    await activateNotification()
                    if notificationIO == nil, gate.state == .unlocked { await MobilePushNotifications.refresh() }
                }
            case .inactive:
                gate.applicationDidBecomeInactive()
            @unknown default:
                break
            }
        }
    }

    /// Notifications only make sense once a host is paired.
    private var mayAskForNotifications: Bool {
        gate.state == .unlocked && hostStore.hosts.contains { $0.remoteDeviceID != nil }
    }

    private func recordSelectedPane() {
        // Compact worktree selection can display pane previews. Its terminal
        // records the visit only after SingleSessionView actually opens.
        guard horizontalSizeClass == .regular,
              let host = hostStore.hosts.first(where: { $0.id == iPadAppState.selectedHostId }),
              let worktree = iPadAppState.latestWorktrees.first(where: { $0.path == iPadAppState.selectedWorktreePath }),
              let pane = iPadAppState.focusedPaneId else { return }
        iPadAppState.recentPanes.record(hostID: host.id, hostLabel: host.label, worktree: worktree, sessionName: pane)
    }

    /// The user tapped something that opens a pane, perhaps after a fetch. A sidebar
    /// row waiting to open would count as newer navigation and drop the tap.
    @discardableResult
    private func beginNavigation() -> UInt64 {
        iPadAppState.stepController.cancel()
        return navigationIntent.begin()
    }

    private func openContextWorktree(_ path: String, source: WorktreePanes, hostID: UUID?) -> Bool {
        guard scenePhase == .active, gate.state == .unlocked,
              let hostID, hostID == iPadAppState.selectedHostId,
              let host = hostStore.hosts.first(where: { $0.id == hostID }),
              source.path == iPadAppState.selectedWorktreePath
        else { return false }
        let intent = beginNavigation()
        let openingID = UUID()
        notificationPaneActivation.cancel()
        recentPaneOpeningID = openingID
        if let pending = notifications.pendingRoute { notifications.consume(pending) }
        let initialPath = navigationPath
        let initialSelection = notificationSelection
        Task { @MainActor in
            @MainActor func isCurrent() -> Bool {
                navigationIntent.isCurrent(intent) && recentPaneOpeningID == openingID
                    && scenePhase == .active && gate.state == .unlocked
                    && navigationPath == initialPath && notificationSelection == initialSelection
            }
            defer { if recentPaneOpeningID == openingID { recentPaneOpeningID = nil } }
            do {
                let target = try await WorktreeContextActions.resolve(path, source: source, fetch: {
                    try await fetchWorktrees(on: host)
                }, reopen: { path in
                    try await reopenWorktree(path, on: host, notReady: WorktreeContextActions.Failure.notReady)
                }, isCurrent: isCurrent)
                guard isCurrent() else { return }
                if let path = Self.applyContextWorktree(target, host: host, feed: feed, appState: iPadAppState,
                        compact: horizontalSizeClass != .regular, showsProjectRail: showsProjectRail) {
                    navigationPath = path
                }
            } catch is CancellationError {
            } catch {
                guard isCurrent() else { return }
                contextWorktreeError = "The worktree couldn't be opened on \(host.label). It may be unavailable or the host may be offline."
            }
        }
        return true
    }

    /// Selects a worktree opened from a context link. Regular width selects
    /// it as the sidebar does, requesting terminal focus; compact width
    /// selects it as a picker tap does, without a focus request (IPAD-8.10),
    /// and returns the rebuilt navigation stack.
    static func applyContextWorktree(_ target: (worktree: WorktreePanes, rows: [WorktreePanes]),
                                     host: Host, feed: MultiHostFeed, appState: MobileAppModel,
                                     compact: Bool, showsProjectRail: Bool) -> NavigationPath? {
        appState.stepController.cancel()
        applyActivationRows(target.rows, worktree: target.worktree, host: host, feed: feed, to: appState)
        let row = target.worktree
        appState.selectedHostId = host.id
        let project = SidebarProjection.projects([row]).first
        if let project { appState.sidebarNavigation.showProject(project.id) }
        guard compact else {
            IPadRootLayout.applyWorktreeSelection(appState: appState, worktree: row)
            return nil
        }
        var path = NavigationPath()
        if showsProjectRail, let project { path.append(ProjectStep(project: project)) }
        applyCompactWorktreeSelection(row, host: host, project: project, appState: appState, navigationPath: &path)
        return path
    }

    /// A fresh authenticated snapshot for `host`: the interaction host's
    /// injected I/O when present, otherwise the shared coordinator.
    private func fetchWorktrees(on host: Host) async throws -> [WorktreePanes] {
        if let notificationIO { return try await notificationIO.fetch(host) }
        return try await coordinator.worktreePanes(for: host, wake: .now)
    }

    /// Reopens a closed worktree on `host`; a refused open throws `notReady`.
    private func reopenWorktree(_ path: String, on host: Host, notReady: Error) async throws {
        if let notificationIO { return try await notificationIO.reopen(host, path) }
        guard try await coordinator.sendWorktreeManagement(.open(worktreeID: path), to: host) == .ok
        else { throw notReady }
    }

    /// Rebuilds the compact navigation stack from the shared selection; the
    /// regular-width layout reads the selection directly.
    private func syncCompactNavigationToSelection() {
        guard horizontalSizeClass != .regular else { return }
        navigationPath = Self.compactSelection(appState: iPadAppState, hosts: hostStore.hosts,
            showsProjectRail: showsProjectRail)?.path ?? NavigationPath()
    }

    private func openRecentPane(_ entry: MobileRecentPanes.Entry, openingID: UUID) async {
        let requestIntent = navigationIntent.current
        let initialPath = navigationPath
        let initialSelection = notificationSelection
        let initialNotification = notifications.pendingRoute
        func isCurrent() -> Bool {
            navigationIntent.isCurrent(requestIntent) && recentPaneOpeningID == openingID
                && scenePhase == .active && gate.state == .unlocked
                && navigationPath == initialPath && notificationSelection == initialSelection
                && notifications.pendingRoute == initialNotification
        }
        defer { if recentPaneOpeningID == openingID { recentPaneOpeningID = nil } }
        guard isCurrent() else { return }
        guard let host = hostStore.hosts.first(where: { $0.id == entry.hostID }) else {
            iPadAppState.recentPanes.forget(entry)
            recentPaneError = "The host for this pane is no longer paired."
            return
        }
        do {
            let target = try await MobileRecentPanes.resolve(entry, fetch: {
                try await fetchWorktrees(on: host)
            }, reopen: { path in
                try await reopenWorktree(path, on: host, notReady: MobileNotificationActivation.Failure.notReady)
            }, isCurrent: isCurrent)
            guard isCurrent() else { return }
            Self.applyActivationTarget(target, host: host, feed: feed, to: iPadAppState)
            syncCompactNavigationToSelection()
            recordSelectedPane()
        } catch is CancellationError {
        } catch let error as MobileNotificationActivation.Failure {
            guard isCurrent() else { return }
            switch error {
            case .worktreeUnavailable, .paneUnavailable:
                iPadAppState.recentPanes.forget(entry)
                recentPaneError = "This pane is no longer available on \(host.label)."
            case .notReady: recentPaneError = "The worktree hasn't started yet. Try again from the worktree list."
            }
        } catch {
            guard isCurrent() else { return }
            recentPaneError = "Couldn't reconnect to \(host.label). Try again when the host is online."
        }
    }

    private static func applyActivationRows(_ fetched: [WorktreePanes], worktree: WorktreePanes, paneID: String? = nil,
                                            host: Host, feed: MultiHostFeed, to appState: MobileAppModel) {
        let rows = feed.rowsForActivation(of: worktree, paneID: paneID, fetched: fetched, on: host.id)
        if appState.latestWorktrees != rows { appState.latestWorktrees = rows }
    }

    /// Selects the worktree, pane and project resolved by a notification or recent pane.
    static func applyActivationTarget(_ target: MobileNotificationActivation.Target, host: Host, feed: MultiHostFeed,
                                      to appState: MobileAppModel) {
        appState.stepController.cancel()
        applyActivationRows(target.rows, worktree: target.worktree, paneID: target.pane.sessionName,
                            host: host, feed: feed, to: appState)
        let project = SidebarProjection.projects([target.worktree]).first
        applyCompactSession(.init(host: host, worktreePath: target.worktree.path,
            sessionName: target.pane.sessionName, title: target.pane.displayTitle, worktreeProject: project), to: appState)
        if let project { appState.sidebarNavigation.showProject(project.id) }
    }

    private func openPendingApproval() async {
        guard scenePhase == .active, gate.state == .unlocked, let route = notifications.pendingApproval else { return }
        await hostStore.loadIfNeeded()
        guard !Task.isCancelled, scenePhase == .active, gate.state == .unlocked,
              notifications.pendingApproval == route else { return }
        notifications.consume(route)
        guard let host = hostStore.hosts.first(where: { $0.id == route.hostID }),
              Self.isPushOriginTrusted(route.originDeviceID, fingerprint: route.originFingerprint) else {
            notificationError = "The host for this notification is no longer paired."
            return
        }
        feed.approvals.open(cardID: route.cardID, on: host)
    }

    private func activateNotification() async {
        await openPendingApproval()
        guard scenePhase == .active, gate.state == .unlocked,
              let route = notifications.pendingRoute else { return }
        let requestIntent = navigationIntent.current
        guard activatingNotificationRoute != route || activatingNotificationIntent != requestIntent else { return }
        activatingNotificationRoute = route
        activatingNotificationIntent = requestIntent
        let initialPath = navigationPath
        let initialSelection = notificationSelection
        func isCurrent() -> Bool {
            navigationIntent.isCurrent(requestIntent) && scenePhase == .active
                && gate.state == .unlocked && notifications.pendingRoute == route
                && navigationPath == initialPath && notificationSelection == initialSelection
        }
        defer {
            if activatingNotificationIntent == requestIntent {
                activatingNotificationRoute = nil
                activatingNotificationIntent = nil
            }
            // Newer navigation supersedes the tap even if reconnecting throws.
            if navigationIntent.isCurrent(requestIntent),
               navigationPath != initialPath || notificationSelection != initialSelection { notifications.consume(route) }
        }
        await hostStore.loadIfNeeded()
        guard !Task.isCancelled, isCurrent() else { return }
        guard let host = hostStore.hosts.first(where: { $0.id == route.hostID }), Self.isPushRouteTrusted(route) else {
            notifications.consume(route)
            notificationError = "The host for this notification is no longer paired."
            return
        }
        do {
            let target = try await MobileNotificationActivation.resolve(route, fetch: {
                try await fetchWorktrees(on: host)
            }, reopen: { path in
                try await reopenWorktree(path, on: host, notReady: MobileNotificationActivation.Failure.notReady)
            }, isCurrent: isCurrent, retryFetchFailure: { error in
                switch error {
                case RemoteConnectionCoordinator.ConnectionError.unavailable,
                     RemoteConnectionCoordinator.ConnectionError.paneChannelClosed:
                    true
                default:
                    false
                }
            })
            guard isCurrent() else { return }
            guard Self.isPushRouteTrusted(route) else {
                notifications.consume(route)
                notificationError = "The host for this notification is no longer paired."
                return
            }
            Self.applyActivationTarget(target, host: host, feed: feed, to: iPadAppState)
            syncCompactNavigationToSelection()
            notificationActivationPath = horizontalSizeClass == .regular ? nil : navigationPath
            notificationPaneActivation.activate(hostID: host.id, sessionName: target.pane.sessionName)
            notifications.consume(route)
        } catch is CancellationError {
            // Lifecycle cancellation retains the tap for the next activation.
        } catch let error as MobileNotificationActivation.Failure {
            guard isCurrent() else { return }
            notifications.consume(route)
            switch error {
            case .worktreeUnavailable: notificationError = "This worktree is no longer available on \(host.label)."
            case .paneUnavailable: notificationError = "The pane for this notification is no longer available."
            case .notReady: notificationError = "The worktree hasn't started yet. Open it from \(host.label) and try again."
            }
        } catch {
            guard !Task.isCancelled, isCurrent() else { return }
            // A reported failure completes this attempt. A later response for
            // the same target must change pendingRoute and start a fresh fetch.
            notifications.consume(route)
            notificationError = "Couldn't reconnect to \(host.label). Open the host and try again."
        }
    }

    private static func isPushRouteTrusted(_ route: MobileStopNotificationRoute) -> Bool {
        isPushOriginTrusted(route.originDeviceID, fingerprint: route.originFingerprint)
    }

    private static func isPushOriginTrusted(_ origin: RemoteDeviceID?, fingerprint: RemoteIdentityFingerprint?) -> Bool {
        guard let fingerprint else { return true }
        guard let origin, let hosts = try? MobilePushNotifications.pinnedHosts()
        else { return false }
        return hosts.contains { host in
            guard host.deviceID == origin, let key = try? RemoteIdentityPublicKey(rawRepresentation: host.publicKey)
            else { return false }
            return fingerprint == RemoteIdentityFingerprint(of: key)
        }
    }

    private var notificationSelection: [String?] {
        [iPadAppState.selectedHostId?.uuidString, iPadAppState.selectedWorktreePath,
         iPadAppState.focusedPaneId, iPadAppState.sidebarNavigation.selectedProjectID]
    }

    private func updateConnectionAccess() {
        let allowed = scenePhase != .background && gate.state == .unlocked
        if !allowed {
            retainedPanes.suspendAll()
            // Keep any in-flight `.pause` flush running rather than cancelling
            // it and tearing down parent SSH transports early when a second
            // `!allowed` transition arrives (e.g. lock followed by background).
            if suspendFlushTask != nil { return }
            if retainedPanes.hasPendingPauseFlushes {
                connectionAccessGeneration &+= 1
                let generation = connectionAccessGeneration
                // Flush `.pause` frames onto the wire within a bounded window
                // before tearing down parent SSH transports so the host parks
                // warm streams instead of racing into unparked teardown.
                let backgroundTask = MobileBackgroundTask(name: "Flush terminal pause")
                suspendFlushTask = Task { @MainActor in
                    defer { backgroundTask.end() }
                    await retainedPanes.flushPendingPauses()
                    guard !Task.isCancelled, connectionAccessGeneration == generation else { return }
                    suspendFlushTask = nil
                    applyConnectionAccess(false)
                }
                return
            }
        } else {
            connectionAccessGeneration &+= 1
            suspendFlushTask?.cancel()
            suspendFlushTask = nil
        }
        applyConnectionAccess(allowed)
    }

    private func applyConnectionAccess(_ allowed: Bool) {
        if notificationIO == nil {
            MobileWatchCompanion.shared.setForegroundConnectionsAllowed(allowed, consumer: foregroundConnectionConsumer)
        }
        else { coordinator.setConnectionsAllowed(allowed) }
    }

    /// With nothing paired, the root is where pairing happens.
    @ViewBuilder
    private var compactRoot: some View {
        if hostStore.contents == .loading {
            Color.clear
        } else if feed.hosts.isEmpty {
            HostPickerView(store: hostStore)
        } else {
            compactPicker()
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { showsHosts = true } label: { Image(systemName: "server.rack") }
                            .accessibilityLabel("Hosts")
                    }
                }
                .sheet(isPresented: $showsHosts) {
                    NavigationStack { HostPickerView(store: hostStore) }
                }
        }
    }

    @ViewBuilder
    private var compactBody: some View {
        NavigationStack(path: $navigationPath) {
            compactRoot
                .navigationDestination(for: ProjectStep.self) { step in
                    compactPicker(project: step.project)
                }
                .navigationDestination(for: WorktreeStep.self) { step in
                    WorktreeDetailView(
                        host: step.host,
                        worktree: step.worktree,
                        sidebarNavigation: iPadAppState.sidebarNavigation
                    ) { sessionName in
                        guard iPadAppState.selectedHostId == step.host.id,
                              iPadAppState.selectedWorktreePath == step.worktree.path else { return }
                        let session = SessionStep(
                            host: step.host,
                            worktreePath: step.worktree.path,
                            sessionName: sessionName,
                            title: step.worktree.layout?.title(for: sessionName) ?? sessionName,
                            worktreeProject: step.project ?? SidebarProjection.projects([step.worktree]).first,
                            returnsToHome: step.project == nil
                        )
                        Self.applyCompactSession(session, to: iPadAppState)
                        navigationPath.append(session)
                    }
                }
                .navigationDestination(for: SessionStep.self) { step in
                    SingleSessionView(step: step, navigationPath: $navigationPath,
                                      showsProjectRail: showsProjectRail,
                                      onBackToWorktrees: {
                                          Self.applyCompactBack(step: step, appState: iPadAppState,
                                                                navigationPath: &navigationPath,
                                                                showsProjectRail: showsProjectRail)
                                      },
                                      sidebarNavigation: iPadAppState.sidebarNavigation, retainedPanes: retainedPanes,
                                      attentionWorktrees: Self.sessionRows(for: step, appState: iPadAppState),
                                      appState: iPadAppState,
                                      remoteConnectionProvider: notificationConnectionProvider)
                        .id(step.paneIdentity)
                        .onAppear {
                            guard horizontalSizeClass != .regular else { return }
                            Self.applyCompactSession(step, to: iPadAppState)
                        }
                }
        }
    }

    /// A row on another host moves the selection there, with that host's rows.
    private func adoptHost(_ host: Host) {
        guard iPadAppState.selectedHostId != host.id else { return }
        iPadAppState.selectedHostId = host.id
        iPadAppState.latestWorktrees = feed.state.presentedRows(of: host.id)
    }

    private func compactPicker(project: SidebarProject? = nil) -> some View {
        func selectPane(_ host: Host, _ worktree: WorktreePanes, _ leaf: PaneLayoutNode.Leaf, takesControl: Bool) {
            adoptHost(host)
            Self.applyCompactPaneSelection(leaf, in: worktree, host: host, project: project,
                                           appState: iPadAppState, navigationPath: &navigationPath,
                                           takesControl: takesControl)
        }
        return WorktreePickerView(
            feed: feed,
            onSelect: { host, wt in
                adoptHost(host)
                Self.applyCompactWorktreeSelection(wt, host: host, project: project, appState: iPadAppState,
                                                   navigationPath: &navigationPath)
            },
            onSelectPane: { selectPane($0, $1, $2, takesControl: false) },
            navigation: iPadAppState.sidebarNavigation,
            project: project,
            onSelectWorktreeDetail: { host, worktree in
                adoptHost(host)
                iPadAppState.select(hostID: host.id, worktreePath: worktree.path, paneID: iPadAppState.focusedPaneId)
                navigationPath.append(WorktreeStep(host: host, worktree: worktree, project: project))
            },
            onSelectPaneTakingControl: { selectPane($0, $1, $2, takesControl: true) },
            onShowTerminal: { host, worktree, leaf, reason in
                iPadAppState.visitTerminal(leaf.sessionName, hostID: host.id, worktree: worktree, reason: reason)
                selectPane(host, worktree, leaf, takesControl: false)
            },
            session: iPadAppState.worktreeList
        )
        .task {
            if let project,
               iPadAppState.sidebarNavigation.selectedProjectID != project.id {
                iPadAppState.sidebarNavigation.showProject(project.id)
            }
        }
    }

    struct CompactSelection: Equatable {
        let host: Host
        let project: SidebarProject?
        let worktree: WorktreePanes?
        let session: SessionStep?
        var path: NavigationPath {
            var result = NavigationPath()
            if let project { result.append(ProjectStep(project: project)) }
            if let session { result.append(session) }
            else if let worktree { result.append(WorktreeStep(host: host, worktree: worktree, project: project)) }
            return result
        }
    }

    static func compactSelection(appState: MobileAppModel, hosts: [Host], showsProjectRail: Bool = true) -> CompactSelection? {
        guard let host = hosts.first(where: { $0.id == appState.selectedHostId }) else { return nil }
        let worktree = appState.latestWorktrees.first { $0.path == appState.selectedWorktreePath }
        let selectedProjectID = appState.sidebarNavigation.selectedProjectID
        let pickerProject = SidebarProjection.projects(appState.latestWorktrees).first {
                $0.id == selectedProjectID
            }
            ?? appState.worktreePickerProject.flatMap { $0.id == selectedProjectID ? $0 : nil }
            ?? worktree.flatMap { SidebarProjection.projects([$0]).first }
        let project = showsProjectRail ? pickerProject : nil
        let leaf = worktree?.layout?.leaves.first { $0.sessionName == appState.focusedPaneId }
            ?? worktree?.layout?.leaves.first
        let session = worktree?.showsCreationProgress == true ? nil : leaf.map { SessionStep(host: host, worktreePath: worktree?.path,
            sessionName: $0.sessionName, title: $0.displayTitle,
            worktreeProject: pickerProject) }
        return CompactSelection(host: host, project: project, worktree: worktree, session: session)
    }

    /// Compact picker row tap: select the worktree's first pane and push its
    /// terminal, or the worktree detail when it has no single session.
    static func applyCompactWorktreeSelection(_ wt: WorktreePanes, host: Host, project: SidebarProject?,
                                              appState: MobileAppModel, navigationPath: inout NavigationPath) {
        if wt.showsCreationProgress {
            appState.select(hostID: host.id, worktreePath: wt.path, paneID: nil)
            navigationPath.append(WorktreeStep(host: host, worktree: wt, project: project))
            return
        }
        let decision = MobileNavigationDecision.decide(worktree: wt, context: appState.sidebarNavigation.worktreeContext(wt))
        if case let .session(sessionName, _) = decision {
            appState.select(hostID: host.id, worktreePath: wt.path, paneID: sessionName)
        } else {
            appState.select(hostID: host.id, worktreePath: wt.path, paneID: wt.layout?.leaves.first?.sessionName)
        }
        switch decision {
        case let .session(sessionName, title):
            navigationPath.append(SessionStep(host: host, worktreePath: wt.path, sessionName: sessionName, title: title,
                worktreeProject: project ?? SidebarProjection.projects([wt]).first,
                returnsToHome: project == nil))
        case .worktreeDetail:
            navigationPath.append(WorktreeStep(host: host, worktree: wt, project: project))
        }
    }

    /// Compact picker pane-row tap: select the pane and push its terminal.
    static func applyCompactPaneSelection(_ leaf: PaneLayoutNode.Leaf, in worktree: WorktreePanes, host: Host,
                                          project: SidebarProject?, appState: MobileAppModel,
                                          navigationPath: inout NavigationPath, takesControl: Bool = false) {
        appState.select(hostID: host.id, worktreePath: worktree.path, paneID: leaf.sessionName)
        if case let .session(sessionName, title) = MobileNavigationDecision.decide(paneRow: leaf) {
            navigationPath.append(SessionStep(host: host, worktreePath: worktree.path, sessionName: sessionName,
                title: title, worktreeProject: project ?? SidebarProjection.projects([worktree]).first,
                takesControl: takesControl, returnsToHome: project == nil))
        }
    }

    /// @spec IOS-4.67
    /// The rows a terminal screen starts with, so it knows its agents on its
    /// first layout instead of rebuilding the terminal when they arrive.
    static func sessionRows(for step: SessionStep, appState: MobileAppModel) -> [WorktreePanes] {
        appState.selectedHostId == step.host.id ? appState.latestWorktrees : []
    }

    static func applyCompactSession(_ step: SessionStep, to appState: MobileAppModel) {
        // A notification or pane switch may reopen the selected worktree,
        // which changes no list selection, so supersede a creation here.
        appState.worktreeList.supersedeOpens(keepingCreations: false)
        appState.select(hostID: step.host.id, worktreePath: step.worktreePath, paneID: step.sessionName)
        appState.worktreePickerProject = step.worktreeProject
        if let project = step.worktreeProject {
            // Search can open another project's terminal without losing the picker.
            appState.sidebarNavigation.selectedProjectID = project.id
        }
    }

    static func applyCompactBack(step: SessionStep, appState: MobileAppModel,
                                 navigationPath: inout NavigationPath, showsProjectRail: Bool) {
        IPadRootLayout.applyBackToWorktrees(appState: appState)
        appState.worktreePickerProject = step.worktreeProject
        if let project = step.worktreeProject {
            appState.sidebarNavigation.selectedProjectID = project.id
            appState.sidebarNavigation.compactShowsProjects = step.returnsToHome
        }
        navigationPath = step.worktreePickerPath(showsProjectRail: showsProjectRail)
    }

    private var lockOverlay: some View {
        VStack(spacing: 16) {
            Image("GrafttyLogo")
                .resizable()
                .scaledToFit()
                .frame(width: 96, height: 96)
                .clipShape(RoundedRectangle(cornerRadius: 22))
                .accessibilityHidden(true)
            Text("Graftty is locked").font(.title2)
            if gate.needsPasscode {
                Text("Set a passcode in the Settings app to unlock Graftty. It protects your paired hosts.")
                    .font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }
            Button("Unlock") { Task { await gate.authenticate() } }
                .buttonStyle(.borderedProminent)
                .disabled(gate.isAuthenticating || scenePhase != .active)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial)
    }
}

/// @spec IOS-4.38: When a compact mobile project is selected, the application shall push its worktrees as a separate native navigation destination so the system Back button and edge swipe return to the project list.
struct ProjectStep: Hashable {
    let project: SidebarProject
}

/// Runs the feed while the app can hold connections, and keeps the selected
/// host's rows current on the compact path.
private struct RootFeedObserver: ViewModifier {
    let feed: MultiHostFeed
    let hostStore: HostStore
    let appState: MobileAppModel
    let isReady: Bool
    let isRegular: Bool

    func body(content: Content) -> some View {
        let compactHostID = isRegular ? nil : appState.selectedHostId
        content
            // Before the first frame's layout settles, so the root isn't briefly
            // the pairing screen for someone who has hosts.
            .onChange(of: hostStore.hosts, initial: true) { _, hosts in
                feed.setHosts(hosts)
                // Forgetting a host from the Hosts screen ends its selection.
                if hostStore.hasLoaded, let id = appState.selectedHostId, !hosts.contains(where: { $0.id == id }) {
                    appState.select(hostID: nil, worktreePath: nil, paneID: nil)
                    appState.latestWorktrees = []
                }
            }
            // Host changes reach the feed through setHosts above, which
            // leaves unchanged hosts' streams open (IOS-10.13).
            .task(id: isReady) {
                await hostStore.loadIfNeeded()
                feed.setHosts(hostStore.hosts)
                guard isReady else { return }
                await feed.observe()
            }
            .onChange(of: feed.selectionFrame(for: compactHostID), initial: true) {
                guard compactHostID == appState.selectedHostId, let frame = feed.selectionFrame(for: compactHostID) else { return }
                if appState.latestWorktrees != frame.rows { appState.latestWorktrees = frame.rows }
            }
    }
}

/// Picked a worktree, now show its pane tree.
struct WorktreeStep: Hashable {
    let host: Host
    let worktree: WorktreePanes
    var project: SidebarProject? = nil
}

/// Third-level nav: picked a pane, now show its terminal fullscreen.
struct SessionStep: Hashable {
    let host: Host
    let worktreePath: String?
    let sessionName: String
    let title: String
    /// Retain the originating picker even when a search opens another project.
    let worktreeProject: SidebarProject?
    let takesControl: Bool
    /// Switching agents replaces the destination but continues the current worktree visit.
    let continuesWorktreeVisit: Bool
    /// Opened directly from the compact Home hub: Back returns to Home instead of the project list (IOS-13.49).
    let returnsToHome: Bool

    // Replacing a NavigationPath destination can reuse its SwiftUI state.
    // Keep the mounted client scoped to the same identity as retained panes.
    var paneIdentity: String { host.id.uuidString + ":" + sessionName }

    init(
        host: Host,
        worktreePath: String? = nil,
        sessionName: String,
        title: String,
        worktreeProject: SidebarProject? = nil,
        takesControl: Bool = false,
        continuesWorktreeVisit: Bool = false,
        returnsToHome: Bool = false
    ) {
        self.host = host
        self.worktreePath = worktreePath
        self.sessionName = sessionName
        self.title = title
        self.worktreeProject = worktreeProject
        self.takesControl = takesControl
        self.continuesWorktreeVisit = continuesWorktreeVisit
        self.returnsToHome = returnsToHome
    }

    func worktreePickerPath(showsProjectRail: Bool) -> NavigationPath {
        var path = NavigationPath()
        if !returnsToHome, showsProjectRail, let project = worktreeProject {
            path.append(ProjectStep(project: project))
        }
        return path
    }
}

extension PaneLayoutNode {
    func title(for sessionName: String) -> String? {
        leaves.first { $0.sessionName == sessionName }?.title
    }
}

/// The first feed frame can precede its drawings. Refresh the Watch from the
/// same in-memory images as the phone without issuing any extra host requests.
private struct WatchArtworkObserver: View {
    let feed: MultiHostFeed
    let icons: ProjectIconCache
    let drawings: WorktreeDrawingCache

    var body: some View {
        Color.clear
            .onAppear { update() }
            .onChange(of: icons.icons) { _, _ in update() }
            .onChange(of: drawings.images) { _, _ in update() }
    }

    private func update() {
        MobileWatchCompanion.shared.updateArtwork(from: feed, icons: icons, drawings: drawings)
    }
}
#endif
