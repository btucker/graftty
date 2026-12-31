import AppKit
import Combine
import GrafttyKit
import GrafttyProtocol
import GrafttyCommandUI
import GrafttyRemoteClient

/// Remote-host operations needed by the viewer.
@MainActor
protocol RemoteWorktreeViewerModel: AnyObject {
    func openAgentLink(_ url: URL, from identity: RemoteMacIdentity, worktreePath: String, session: String?)
    func pairedKind(for remote: RemoteMac) -> RemoteDeviceKind?
    /// Called when this Mac gains or loses control of a pane that `source` shows.
    func controlChanged(in source: any ControlledPaneSource)
    var savedRemoteMacs: [RemoteMac] { get }
    /// Emits the current list on subscription and the new list on every change.
    var savedRemoteMacsChanges: AnyPublisher<[RemoteMac], Never> { get }
    var worktreePanesByRemote: [RemoteMacIdentity: [WorktreePanes]] { get }
    func queuePaneControl(on remoteMac: RemoteMac, request: PaneControlRequest) -> Task<PaneControlResponse, Never>
    func connectViewer(to remoteMac: RemoteMac) async throws
    func openViewerTerminalSession(identity: RemoteMacIdentity, sessionName: String) async throws
        -> any WebSocketClient & Sendable
    func openViewerTerminalSession(identity: RemoteMacIdentity, sessionName: String, initialGrid: DisplayGrid?) async throws
        -> any WebSocketClient & Sendable
    func openViewerTerminalSession(
        identity: RemoteMacIdentity,
        sessionName: String,
        initialGrid: DisplayGrid?,
        hello: TerminalAttachHello?,
        visibility: TerminalVisibility?,
        resume: TerminalResumeCursor?
    ) async throws -> any WebSocketClient & Sendable
    func openWorktree(on remoteMac: RemoteMac, worktreePath: String) async -> WorktreeManagementResponse
    func acknowledgeViewedAttention(on remoteMac: RemoteMac, worktreePath: String, paneSessionName: String?) async
    func sendWorktreeManagement(identity: RemoteMacIdentity, request: WorktreeManagementRequest) async throws
        -> WorktreeManagementResponse
}

/// The terminal-surface operations the viewer needs. `TerminalManager` is
/// the production conformer.
@MainActor
protocol RemoteWorktreeViewerSurfaces: AnyObject {
    func terminalStartupGrid() -> DisplayGrid?
    func hasRemoteSurface(_ terminalID: PaneSlotID) -> Bool
    /// Creates the host-managed surface that proxies `client`. Returns false
    /// when no surface could be created.
    func createRemoteSurface(
        terminalID: PaneSlotID,
        worktreePath: String,
        client: any WebSocketClient & Sendable,
        onUnexpectedClose: @escaping () -> Void,
        agentCompletions: @escaping () async throws -> [AgentCompletionCandidate]
    ) -> Bool
    func createRemoteSurface(
        terminalID: PaneSlotID,
        worktreePath: String,
        client: any WebSocketClient & Sendable,
        displayClientID: DisplayClientID,
        initialVisibility: TerminalVisibility,
        onBackendCreated: @escaping (RemoteTerminalSurfaceBackend) -> Void,
        onUnexpectedClose: @escaping () -> Void,
        agentCompletions: @escaping () async throws -> [AgentCompletionCandidate]
    ) -> Bool
    func destroySurface(terminalID: PaneSlotID)
    /// Suspends the remote surface for fast-resume (calling `closeAfterPause()`
    /// and capturing its latest stream cursor) before destroying the surface.
    func pauseAndDestroySurface(terminalID: PaneSlotID) -> TerminalResumeCursor?
    func setVisible(_ visible: Bool, for terminalID: PaneSlotID)
    func setFocus(_ terminalID: PaneSlotID)
    func registerHostManagedPaneCommandHandler(
        for terminalID: PaneSlotID,
        handler: @escaping (HostManagedPaneCommand) -> Void
    )
    /// Names the tab that typing in this terminal belongs to.
    func registerAgentTab(_ tab: AgentTabKey, for terminalID: PaneSlotID)
    func promoteToFirstResponder(
        _ terminalID: PaneSlotID,
        when shouldFocus: (() -> Bool)?,
        onFocused: (() -> Void)?
    )
}

extension RemoteWorktreeViewerModel {
    func openAgentLink(_ url: URL, from identity: RemoteMacIdentity, worktreePath: String, session: String?) {
        AgentLinkAlert.show(AgentLink.Failure.unavailable)
    }

    func openViewerTerminalSession(identity: RemoteMacIdentity, sessionName: String, initialGrid: DisplayGrid?) async throws
        -> any WebSocketClient & Sendable {
        try await openViewerTerminalSession(identity: identity, sessionName: sessionName)
    }

    func openViewerTerminalSession(
        identity: RemoteMacIdentity,
        sessionName: String,
        initialGrid: DisplayGrid?,
        hello: TerminalAttachHello?,
        visibility: TerminalVisibility?,
        resume: TerminalResumeCursor?
    ) async throws -> any WebSocketClient & Sendable {
        try await openViewerTerminalSession(identity: identity, sessionName: sessionName, initialGrid: initialGrid)
    }
}

extension RemoteWorktreeViewerSurfaces {
    func terminalStartupGrid() -> DisplayGrid? { nil }
    func registerAgentTab(_ tab: AgentTabKey, for terminalID: PaneSlotID) {}

    func createRemoteSurface(
        terminalID: PaneSlotID,
        worktreePath: String,
        client: any WebSocketClient & Sendable,
        displayClientID: DisplayClientID,
        initialVisibility: TerminalVisibility,
        onBackendCreated: @escaping (RemoteTerminalSurfaceBackend) -> Void,
        onUnexpectedClose: @escaping () -> Void,
        agentCompletions: @escaping () async throws -> [AgentCompletionCandidate]
    ) -> Bool {
        createRemoteSurface(
            terminalID: terminalID,
            worktreePath: worktreePath,
            client: client,
            onUnexpectedClose: onUnexpectedClose,
            agentCompletions: agentCompletions
        )
    }

    func pauseAndDestroySurface(terminalID: PaneSlotID) -> TerminalResumeCursor? {
        destroySurface(terminalID: terminalID)
        return nil
    }
}

@MainActor
final class RemoteWorktreeViewerController: ObservableObject {
    struct WorktreeKey: Hashable {
        var identity: RemoteMacIdentity
        var worktreePath: String

        fileprivate var mutationKey: RemotePaneMutationQueue<RemoteMacIdentity>.Key {
            .init(hostID: identity, worktreePath: worktreePath)
        }
    }

    private var workspaceCommands: (key: WorktreeKey, handle: (HostManagedPaneCommand, PaneSlotID) -> Bool)?

    func setWorkspaceCommandHandler(for key: WorktreeKey, _ handler: @escaping (HostManagedPaneCommand, PaneSlotID) -> Bool) {
        guard isSelected(key) else { return }
        workspaceCommands = (key, handler)
    }

    func clearWorkspaceCommandHandler(for key: WorktreeKey) {
        if workspaceCommands?.key == key { workspaceCommands = nil }
    }

    func isSelected(_ key: WorktreeKey) -> Bool {
        selectedRemoteIdentity == key.identity && selectedRemoteWorktreePath == key.worktreePath
    }

    func focusWorkspaceContent(_ session: String, for key: WorktreeKey) {
        guard isSelected(key) else { return }
        routeSelector.cancelPaneSelection()
        paneMutations.invalidateFocus()
        pendingRemoteFocusTarget = nil
        selectedRemotePaneSessionName = session
    }

    private let workspaceDefaults: UserDefaults
    private let agentViews: AgentViewStore
    private var workspaceLayouts: [WorktreeKey: WorkspaceLayout<String>] = [:]

    private func workspaceKey(identity: RemoteMacIdentity, path: String) -> String {
        "remote.workspace.\(identity.storageKey).\(path)"
    }

    func workspaceLayout(identity: RemoteMacIdentity, worktree: WorktreePanes) -> WorkspaceLayout<String> {
        let key = WorktreeKey(identity: identity, worktreePath: worktree.path)
        var layout = storedWorkspaceLayout(key) ?? .initial(for: worktree)
        layout.reconcile(with: worktree, preservingSelection: true)
        layout = applyingDrawerSplits(to: layout, for: key)
        workspaceLayouts[key] = layout
        return layout
    }

    /// The cached or saved layout, not yet reconciled with a snapshot.
    /// Migrates a layout saved under the legacy key.
    private func storedWorkspaceLayout(_ key: WorktreeKey) -> WorkspaceLayout<String>? {
        if let cached = workspaceLayouts[key] { return cached }
        let storageKey = workspaceKey(identity: key.identity, path: key.worktreePath)
        let legacyKey = "remote.workspace.\(key.identity).\(key.worktreePath)"
        let stored = workspaceDefaults.data(forKey: storageKey)
        let legacy = stored == nil ? workspaceDefaults.data(forKey: legacyKey) : nil
        if let legacy {
            workspaceDefaults.set(legacy, forKey: storageKey)
            workspaceDefaults.removeObject(forKey: legacyKey)
        }
        return (stored ?? legacy).flatMap { try? JSONDecoder().decode(WorkspaceLayout<String>.self, from: $0) }
    }

    func saveWorkspaceLayout(_ layout: WorkspaceLayout<String>, identity: RemoteMacIdentity, worktreePath: String) {
        let key = WorktreeKey(identity: identity, worktreePath: worktreePath)
        if workspaceLayouts[key] != layout {
            objectWillChange.send()
            workspaceLayouts[key] = layout
        }
        if let data = try? JSONEncoder().encode(layout) {
            let storageKey = workspaceKey(identity: identity, path: worktreePath)
            if workspaceDefaults.data(forKey: storageKey) != data {
                workspaceDefaults.set(data, forKey: storageKey)
            }
        }
    }

    /// A split of a drawer shell that this Mac asked for. The host sees only a new
    /// pane, so the viewer remembers where it goes until the pane arrives. Waiting
    /// changes nothing on screen, so it does not publish (REMOTE-24.13).
    struct DrawerSplit: Equatable {
        let key: WorktreeKey
        let session, target: String
        let edge: WorkspaceLayout<String>.Edge
    }
    private(set) var pendingDrawerSplits: [DrawerSplit] = []

    /// Places the panes that have arrived. The rest wait, whatever they split: the target can be
    /// a pane that has not arrived either. A split of a pane outside the drawer places nothing.
    func applyingDrawerSplits(to layout: WorkspaceLayout<String>, for key: WorktreeKey) -> WorkspaceLayout<String> {
        var layout = layout, waiting: [DrawerSplit] = []
        for split in pendingDrawerSplits {
            guard split.key == key, layout.sessions.contains(split.session) else { waiting.append(split); continue }
            if layout.terminals.contains(split.session) {
                layout.splitTerminal(split.target, adding: split.session, edge: split.edge)
            }
        }
        pendingDrawerSplits = waiting
        return layout
    }

    /// LAYOUT-2.375: a closed drawer shell hands over to one in its own tab. The first
    /// remaining pane may be in another.
    private func closeReplacement(for session: String, in worktree: WorktreeKey, remaining: [String]) -> String? {
        workspaceLayouts[worktree]?.drawerNeighbor(of: session, where: remaining.contains) ?? remaining.first
    }

    private var workspaceVisibility: (key: WorktreeKey, sessions: Set<String>)?

    func setWorkspaceVisibleSessions(_ sessions: Set<String>, identity: RemoteMacIdentity, worktreePath: String) {
        let key = WorktreeKey(identity: identity, worktreePath: worktreePath)
        guard isSelected(key) else { return }
        workspaceVisibility = (key, sessions)
        setRemoteSurfacesVisible(appIsVisible)
        let needsLazyAttach = sessions.contains { session in
            let terminalKey = RemoteTerminalKey(identity: identity, worktreePath: worktreePath, sessionName: session)
            guard let terminalID = remoteTerminalSlots[terminalKey] else { return true }
            return !surfaces.hasRemoteSurface(terminalID)
                && openingRemoteTerminals[terminalKey] == nil
                && scheduledRemoteTerminalRetries[terminalKey] == nil
        }
        if needsLazyAttach, let remoteMac = selectedRemoteMac {
            synchronizeRemoteWorktree(
                remoteMac: remoteMac,
                worktreePath: worktreePath,
                focusSelection: false
            )
        }
        if pendingRemoteFocusTarget == key, let terminalID = focusedTerminalID, surfaces.hasRemoteSurface(terminalID) {
            focusRemotePane(terminalID, target: key)
        }
    }

    func clearWorkspaceVisibility(identity: RemoteMacIdentity, worktreePath: String) {
        if workspaceVisibility?.key == WorktreeKey(identity: identity, worktreePath: worktreePath) {
            workspaceVisibility = nil
        }
    }

    private func workspaceShows(_ session: String, identity: RemoteMacIdentity, path: String) -> Bool {
        let key = WorktreeKey(identity: identity, worktreePath: path)
        if let visibility = workspaceVisibility, visibility.key == key {
            return visibility.sessions.contains(session)
        }
        if let worktree = Self.receivedWorktree(path, in: model.worktreePanesByRemote[identity]) {
            let removed = paneMutations.removedSessions(for: key.mutationKey)
            let available = Set((worktree.layout?.leaves ?? []).map(\.sessionName)).subtracting(removed)
            return attachableVisibleSessions(
                for: worktree,
                identity: identity,
                availableSessions: available,
                focusedSession: selectedRemotePaneSessionName
            ).contains(session)
        }
        return true
    }

    private func attachableVisibleSessions(
        for worktree: WorktreePanes,
        identity: RemoteMacIdentity,
        availableSessions: Set<String>,
        focusedSession: String?
    ) -> Set<String> {
        let key = WorktreeKey(identity: identity, worktreePath: worktree.path)
        if let visibility = workspaceVisibility, visibility.key == key {
            return visibility.sessions.intersection(availableSessions)
        }
        var layout = storedWorkspaceLayout(key) ?? .initial(for: worktree)
        layout.reconcile(with: worktree, preservingSelection: true)
        func showsChat(_ session: String) -> Bool {
            agentViews.state.showsChat(identity.agentTab(worktreePath: worktree.path, session: session),
                                       chatAvailable: worktree.chatAgent(session: session) != nil && !layout.terminals.contains(session))
        }
        let rootGroupIDs = Set(layout.root?.groupIDs ?? [])
        var visible = Set<String>()
        for group in layout.groups where rootGroupIDs.contains(group.id) {
            if availableSessions.contains(group.selected), !showsChat(group.selected) {
                visible.insert(group.selected)
            }
        }
        if layout.drawerVisible, let tab = layout.selectedDrawerTab {
            visible.formUnion(availableSessions.intersection(tab.sessions))
        }
        if let focusedSession,
           availableSessions.contains(focusedSession),
           !showsChat(focusedSession) {
            visible.insert(focusedSession)
        }
        return visible
    }

    // What the window draws. The queue reassigns these on every
    // synchronize pass, usually to the same value, so each setter
    // publishes only a real change (REMOTE-24.13).
    private(set) var selectedRemoteIdentity: RemoteMacIdentity? {
        get { state.selectedRemoteIdentity }
        set { publish(\.selectedRemoteIdentity, newValue) }
    }
    private(set) var selectedRemoteWorktreePath: String? {
        get { state.selectedRemoteWorktreePath }
        set { publish(\.selectedRemoteWorktreePath, newValue) }
    }
    private(set) var selectedRemotePaneSessionName: String? {
        get { state.selectedRemotePaneSessionName }
        set { publish(\.selectedRemotePaneSessionName, newValue) }
    }
    private(set) var openingRemoteWorktrees: Set<WorktreeKey> {
        get { state.openingRemoteWorktrees }
        set { publish(\.openingRemoteWorktrees, newValue) }
    }

    private struct ViewState {
        var selectedRemoteIdentity: RemoteMacIdentity?
        var selectedRemoteWorktreePath: String?
        var selectedRemotePaneSessionName: String?
        var openingRemoteWorktrees: Set<WorktreeKey> = []
        var selectedRemoteMac: RemoteMac?
        var selectedWorktreeSnapshot: WorktreePanes?
    }

    private var state = ViewState()

    private func publish<Value: Equatable>(_ field: WritableKeyPath<ViewState, Value>, _ value: Value) {
        guard state[keyPath: field] != value else { return }
        objectWillChange.send()
        state[keyPath: field] = value
    }

    private let model: RemoteWorktreeViewerModel
    private let surfaces: RemoteWorktreeViewerSurfaces
    private let presentError: @MainActor (String) -> Void
    /// Asks before a close ends work running on the host. Tests replace it.
    var confirmClose: @MainActor (String) async -> Bool = PaneCloseConfirmation.ask(message:)
    private let allowsAppFocus: @MainActor () -> Bool
    private let sleep: @MainActor (Duration) async -> Void
    var ensureWorktree: (@MainActor (RemoteMac, WorktreePanes) async throws -> WorktreePanes)?

    /// Explicit selections whose host is still connecting/waking. Its changes
    /// publish through this controller, which draws its connecting screen.
    private(set) lazy var routeSelector: RemoteRouteSelector = {
        let selector = RemoteRouteSelector(viewer: self, presentError: presentError)
        routeSelectorChanges = selector.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
        return selector
    }()
    private var routeSelectorChanges: AnyCancellable?
    private var savedHostChanges: AnyCancellable?
    private var sleepObserver: AnyCancellable?
    private var wakeObserver: AnyCancellable?
    private let warmWorktreeCapacity: Int
    private let warmPaneCapacity: Int
    /// Most-recently-used first, mirroring `WorktreeSurfaceBudget`.
    private var warmWorktreeLRU: [WorktreeKey] = []
    private final class WeakRemoteBackend {
        weak var backend: RemoteTerminalSurfaceBackend?
        /// Relays hide offers addressed to this Mac, and Linux hosts make none.
        let receivesOffers: Bool
        init(_ backend: RemoteTerminalSurfaceBackend, receivesOffers: Bool) {
            self.backend = backend
            self.receivesOffers = receivesOffers
        }
    }
    private var remoteBackends: [PaneSlotID: WeakRemoteBackend] = [:]
    private var savedResumeCursors: [RemoteTerminalKey: TerminalResumeCursor] = [:]
    private var resumeCursorOrder: [RemoteTerminalKey] = []
    private static let maxSavedResumeCursors = 64

    init(
        model: RemoteWorktreeViewerModel,
        surfaces: RemoteWorktreeViewerSurfaces,
        workspaceDefaults: UserDefaults = .standard,
        agentViews: AgentViewStore? = nil,
        presentError: @escaping @MainActor (String) -> Void = RemoteWorktreeViewerController.presentAlert,
        allowsAppFocus: @escaping @MainActor () -> Bool = { true },
        sleep: @escaping @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        ensureWorktree: (@MainActor (RemoteMac, WorktreePanes) async throws -> WorktreePanes)? = nil,
        warmWorktreeCapacity: Int = 4,
        warmPaneCapacity: Int = 8
    ) {
        self.model = model
        self.surfaces = surfaces
        self.workspaceDefaults = workspaceDefaults
        self.agentViews = agentViews ?? .shared
        self.presentError = presentError
        self.allowsAppFocus = allowsAppFocus
        self.paneMutations = RemotePaneMutationQueue(sleep: sleep)
        self.sleep = sleep
        self.ensureWorktree = ensureWorktree
        self.warmWorktreeCapacity = max(1, warmWorktreeCapacity)
        self.warmPaneCapacity = max(1, warmPaneCapacity)
        // Not published: a list change that leaves the selected host saved
        // must not re-evaluate the window (REMOTE-24.13).
        savedHostChanges = model.savedRemoteMacsChanges.sink { [weak self] saved in
            self?.leaveSelectionIfHostRemoved(savedHosts: saved)
        }
        sleepObserver = NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.willSleepNotification)
            .sink { [weak self] _ in
                self?.suspendForSleep()
            }
        wakeObserver = NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in
                self?.resumeAfterWake()
            }
    }

    /// A removed host can no longer back the selection; return to local content
    /// as a user-initiated deselect does (REMOTE-33.47).
    private func leaveSelectionIfHostRemoved(savedHosts: [RemoteMac]) {
        routeSelector.cancelIfHostRemoved(savedHosts: savedHosts)
        let savedIdentities = Set(savedHosts.map(RemoteMacIdentity.init))
        let removedIdentities = Set(remoteTerminalKeys.map(\.identity))
            .union(warmWorktreeLRU.map(\.identity))
            .union(savedResumeCursors.keys.map(\.identity))
            .subtracting(savedIdentities)
        for removed in removedIdentities {
            destroyRemoteSurfaces(identity: removed)
        }
        guard let identity = selectedRemoteIdentity else { return }
        guard let updated = savedHosts.first(where: { RemoteMacIdentity($0) == identity }) else {
            pendingRemoteFocusTarget = nil
            paneMutations.invalidateFocus()
            apply(RemoteMacSidebarSelectionState())
            return
        }
        publish(\.selectedRemoteMac, updated)
    }

    static func presentAlert(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Remote worktree operation failed"
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.runModal()
    }

    // Queue and surface bookkeeping. None of it is read by a view, so it is
    // not published: changing it does not re-evaluate the window body.
    private var remoteTerminalSlots: [RemoteTerminalKey: PaneSlotID] = [:]
    private var openingRemoteTerminals: [RemoteTerminalKey: PaneSlotID] = [:]
    private var scheduledRemoteTerminalRetries: [RemoteTerminalKey: UUID] = [:]
    private var remoteTerminalRetryAttempts: [RemoteTerminalKey: Int] = [:]
    private var appIsVisible = true
    private var pendingRemoteFocusTarget: WorktreeKey?
    private let paneMutations: RemotePaneMutationQueue<RemoteMacIdentity>

    var selectedRemoteMac: RemoteMac? { state.selectedRemoteMac }

    var selectedWorktreeSnapshot: WorktreePanes? { state.selectedWorktreeSnapshot }

    /// Paths and session names are scoped to the peer that delivered the row.
    /// A depth-one row carries that peer's aliases for its downstream host.
    private static func receivedWorktree(
        _ worktreePath: String,
        in worktrees: [WorktreePanes]?
    ) -> WorktreePanes? {
        worktrees?.first {
            $0.path == worktreePath && ($0.origin?.relayDepth ?? 0) <= 1
        }
    }

    var isOpeningSelectedWorktree: Bool {
        guard let identity = selectedRemoteIdentity,
              let worktreePath = selectedRemoteWorktreePath else { return false }
        return openingRemoteWorktrees.contains(
            WorktreeKey(identity: identity, worktreePath: worktreePath)
        )
    }

    // MARK: - Selection intents

    func selectRemoteMac(_ remoteMac: RemoteMac) {
        let previousIdentity = selectedRemoteIdentity
        let previousWorktreePath = selectedRemoteWorktreePath
        setRemoteSurfacesVisible(false)
        var selection = currentSelection
        RemoteMacSidebarSelectionReducer.selectRemote(RemoteMacIdentity(remoteMac), state: &selection)
        pendingRemoteFocusTarget = nil
        paneMutations.invalidateFocus()
        apply(selection)
        if let previousIdentity, let previousWorktreePath {
            retainOrCleanBackgroundWorktree(WorktreeKey(
                identity: previousIdentity,
                worktreePath: previousWorktreePath
            ))
        }
        trimWarmRemoteWorktrees()
    }

    /// In-flight rows (creating, deleting) cannot be selected.
    func canSelectRemoteWorktree(_ remoteMac: RemoteMac, worktreePath: String) -> Bool {
        guard let row = Self.receivedWorktree(worktreePath,
            in: model.worktreePanesByRemote[RemoteMacIdentity(remoteMac)]) else { return true }
        return !row.state.isInFlight || row.showsCreationProgress
    }

    func createDrawerTerminal() {
        guard let mac = selectedRemoteMac, let row = selectedWorktreeSnapshot else { return }
        let key = WorktreeKey(identity: RemoteMacIdentity(mac), worktreePath: row.path)
        let removed = paneMutations.removedSessions(for: key.mutationKey)
        if let source = row.layout?.leaves.first(where: { !removed.contains($0.sessionName) }) {
            queuePaneMutation(.split(.down), target: source.sessionName, on: mac, worktree: key, followingFocus: false)
        } else {
            Task { [model, presentError] in
                let response = await model.openWorktree(on: mac, worktreePath: row.path)
                if case .error(_, let message, _, _) = response { presentError(message) }
            }
        }
    }

    func selectRemoteWorktree(_ remoteMac: RemoteMac, worktreePath: String, acknowledging: Bool, inspectingCreation: Bool = true, opensClosedWorktree: Bool = true) {
        guard canSelectRemoteWorktree(remoteMac, worktreePath: worktreePath) else { return }
        let identity = RemoteMacIdentity(remoteMac)
        let previousIdentity = selectedRemoteIdentity
        let previousWorktreePath = selectedRemoteWorktreePath
        setRemoteSurfacesVisible(false)
        var selection = currentSelection
        let target = WorktreeKey(
            identity: identity,
            worktreePath: worktreePath
        )
        paneMutations.invalidateFocus()
        RemoteMacSidebarSelectionReducer.selectRemoteWorktree(
            identity,
            worktreePath: worktreePath,
            state: &selection
        )
        apply(selection)
        pendingRemoteFocusTarget = target
        if let previousIdentity,
           let previousWorktreePath,
           previousIdentity != identity
            || previousWorktreePath != worktreePath {
            retainOrCleanBackgroundWorktree(WorktreeKey(
                identity: previousIdentity,
                worktreePath: previousWorktreePath
            ))
        }
        touchWarmWorktree(target)
        synchronizeRemoteWorktree(remoteMac: remoteMac, worktreePath: worktreePath)
        if opensClosedWorktree, selectedWorktreeSnapshot?.state == .closed,
           selectedWorktreeSnapshot?.agents?.contains(where: \.isCompleted) != true,
           (!inspectingCreation || selectedWorktreeSnapshot?.showsCreationProgress != true),
           !openingRemoteWorktrees.contains(target) {
            openingRemoteWorktrees.insert(target)
            Task { [weak self, model] in
                let response = await model.openWorktree(
                    on: remoteMac,
                    worktreePath: worktreePath
                )
                guard let self, openingRemoteWorktrees.contains(target) else { return }
                if case let .error(_, message, _, _) = response {
                    openingRemoteWorktrees.remove(target)
                    if pendingRemoteFocusTarget == target {
                        pendingRemoteFocusTarget = nil
                    }
                    presentError(message)
                } else if response != .ok {
                    openingRemoteWorktrees.remove(target)
                    presentError(
                        "The remote host returned an unexpected response."
                    )
                }
            }
        }
        if acknowledging, selectedWorktreeSnapshot?.showsCreationProgress != true { Task { [model] in
            await model.acknowledgeViewedAttention(
                on: remoteMac,
                worktreePath: worktreePath,
                paneSessionName: nil
            )
        } }
    }

    func selectRemotePane(_ remoteMac: RemoteMac, worktreePath: String, sessionName: String, acknowledging: Bool) {
        let previousIdentity = selectedRemoteIdentity
        let previousWorktreePath = selectedRemoteWorktreePath
        setRemoteSurfacesVisible(false)
        var selection = currentSelection
        let identity = RemoteMacIdentity(remoteMac)
        let target = WorktreeKey(
            identity: identity,
            worktreePath: worktreePath
        )
        paneMutations.invalidateFocus()
        RemoteMacSidebarSelectionReducer.selectRemotePane(
            identity,
            worktreePath: worktreePath,
            sessionName: sessionName,
            state: &selection
        )
        apply(selection)
        pendingRemoteFocusTarget = target
        if let previousIdentity,
           let previousWorktreePath,
           previousIdentity != identity
            || previousWorktreePath != worktreePath {
            retainOrCleanBackgroundWorktree(WorktreeKey(
                identity: previousIdentity,
                worktreePath: previousWorktreePath
            ))
        }
        touchWarmWorktree(target)

        synchronizeRemoteWorktree(
            remoteMac: remoteMac,
            worktreePath: worktreePath,
            preferredSessionName: sessionName
        )
        if acknowledging { Task { [model] in
            await model.acknowledgeViewedAttention(
                on: remoteMac,
                worktreePath: worktreePath,
                paneSessionName: sessionName
            )
        } }
    }

    /// The user picked a local worktree: drop the remote selection and hide
    /// warm remote surfaces within budget instead of destroying them immediately.
    func leaveForLocalSelection() {
        let previousIdentity = selectedRemoteIdentity
        let previousWorktreePath = selectedRemoteWorktreePath
        pendingRemoteFocusTarget = nil
        paneMutations.invalidateFocus()
        setRemoteSurfacesVisible(false)
        if let previousIdentity, let previousWorktreePath {
            retainOrCleanBackgroundWorktree(WorktreeKey(
                identity: previousIdentity,
                worktreePath: previousWorktreePath
            ))
        }
        cancelPendingRemoteOpens { _ in true }
        apply(RemoteMacSidebarSelectionState())
        trimWarmRemoteWorktrees()
    }

    /// Pauses and evicts all remote surfaces on system sleep while keeping the
    /// remote selection, mounted workspace command handler, and resume cursors.
    func suspendForSleep() {
        evictAllRemoteSurfaces(preserveResumeCursors: true, resetWorkspaceState: false)
    }

    /// Re-attaches the selected remote worktree after system wake using any
    /// retained fast-resume cursors.
    func resumeAfterWake() {
        guard appIsVisible,
              let remoteMac = selectedRemoteMac,
              let worktreePath = selectedRemoteWorktreePath else { return }
        synchronizeRemoteWorktree(
            remoteMac: remoteMac,
            worktreePath: worktreePath,
            focusSelection: true
        )
    }

    /// Runs whenever `worktreePanesByRemote` publishes a new snapshot.
    func reconcile(worktreePanesByRemote: [RemoteMacIdentity: [WorktreePanes]]) {
        reconcileRemoteSelection(worktreePanesByRemote: worktreePanesByRemote)
    }

    /// A click (or other explicit focus) on a projected remote pane. It
    /// supersedes a pane selection whose route is still resolving.
    func focusTerminal(_ terminalID: PaneSlotID) {
        guard let key = remoteTerminalSlots.first(where: { $0.value == terminalID })?.key else { return }
        let target = WorktreeKey(identity: key.identity, worktreePath: key.worktreePath)
        guard isSelected(target) else { return }
        routeSelector.cancelPaneSelection()
        paneMutations.invalidateFocus()
        selectedRemotePaneSessionName = key.sessionName
        pendingRemoteFocusTarget = target
        if let selectedRemoteMac {
            Task { [model] in
                await model.acknowledgeViewedAttention(on: selectedRemoteMac, worktreePath: key.worktreePath,
                                                       paneSessionName: key.sessionName)
            }
        }
        focusRemotePane(terminalID, target: target)
    }

    /// Follows a pane whose view changed between Chat and its terminal, which
    /// is nil while Chat shows. The user has not clicked it, so the host hears
    /// nothing and a pane selection that is still connecting goes on.
    func moveKeyboard(to session: String, for key: WorktreeKey, terminal: PaneSlotID?) {
        guard isSelected(key) else { return }
        selectedRemotePaneSessionName = session
        pendingRemoteFocusTarget = terminal == nil ? nil : key
        if let terminal { focusRemotePane(terminal, target: key) }
    }

    /// Records app hide/unhide. Returns true when a remote worktree is
    /// selected, in which case the remote surfaces have been updated and the
    /// caller has no local surfaces to change.
    @discardableResult
    func setAppVisible(_ isVisible: Bool) -> Bool {
        appIsVisible = isVisible
        guard selectedRemoteWorktreePath != nil else { return false }
        setRemoteSurfacesVisible(isVisible)
        if isVisible,
           let remoteMac = selectedRemoteMac,
           let worktreePath = selectedRemoteWorktreePath {
            synchronizeRemoteWorktree(
                remoteMac: remoteMac,
                worktreePath: worktreePath,
                focusSelection: false
            )
        }
        return true
    }

    private var currentSelection: RemoteMacSidebarSelectionState {
        RemoteMacSidebarSelectionState(
            selectedRemoteIdentity: selectedRemoteIdentity,
            selectedRemoteWorktreePath: selectedRemoteWorktreePath,
            selectedRemotePaneSessionName: selectedRemotePaneSessionName
        )
    }

    /// The local half of the selection belongs to `AppState`; only the
    /// remote half is applied here.
    private func apply(
        _ selection: RemoteMacSidebarSelectionState,
        worktreePanesByRemote: [RemoteMacIdentity: [WorktreePanes]]? = nil
    ) {
        selectedRemoteIdentity = selection.selectedRemoteIdentity
        selectedRemoteWorktreePath = selection.selectedRemoteWorktreePath
        if let registered = workspaceCommands?.key, !isSelected(registered) { workspaceCommands = nil }
        selectedRemotePaneSessionName = selection.selectedRemotePaneSessionName
        let remoteMac = selection.selectedRemoteIdentity.flatMap { identity in
            model.savedRemoteMacs.first { RemoteMacIdentity($0) == identity }
        }
        publish(\.selectedRemoteMac, remoteMac)
        let panes = worktreePanesByRemote ?? model.worktreePanesByRemote
        let snapshot: WorktreePanes? = if let identity = selection.selectedRemoteIdentity,
                                          let path = selection.selectedRemoteWorktreePath {
            Self.receivedWorktree(path, in: panes[identity])
        } else {
            nil
        }
        publish(\.selectedWorktreeSnapshot, snapshot)
    }

    // MARK: - Moved from MainWindow

    private struct RemoteTerminalKey: Hashable {
        var identity: RemoteMacIdentity
        var worktreePath: String
        var sessionName: String
    }

    private var remoteTerminalKeys: Set<RemoteTerminalKey> {
        Set(remoteTerminalSlots.keys)
            .union(openingRemoteTerminals.keys)
            .union(scheduledRemoteTerminalRetries.keys)
            .union(remoteTerminalRetryAttempts.keys)
    }

    private func reconcileRemoteSelection(
        worktreePanesByRemote: [RemoteMacIdentity: [WorktreePanes]]
    ) {
        for (identity, rows) in worktreePanesByRemote {
            paneMutations.reconcile(hostID: identity, worktrees: rows.filter { ($0.origin?.relayDepth ?? 0) <= 1 })
        }
        openingRemoteWorktrees = openingRemoteWorktrees.filter { target in
            Self.receivedWorktree(
                target.worktreePath,
                in: worktreePanesByRemote[target.identity]
            )?.state == .closed
        }
        let currentIdentities = Set(worktreePanesByRemote.keys)
        let staleIdentities = Set(remoteTerminalKeys.map(\.identity))
            .union(warmWorktreeLRU.map(\.identity))
            .subtracting(currentIdentities)
        for identity in staleIdentities {
            destroyRemoteSurfaces(identity: identity)
        }
        pruneStaleWarmSurfaces(worktreePanesByRemote: worktreePanesByRemote)
        let previousIdentity = selectedRemoteIdentity
        let previousWorktreePath = selectedRemoteWorktreePath
        let previousPaneSessionName = selectedRemotePaneSessionName
        var selection = currentSelection
        RemoteMacSidebarSelectionReducer.reconcileRemoteSelection(
            worktreePanesByRemote: worktreePanesByRemote,
            state: &selection
        )
        if selection.selectedRemoteIdentity == previousIdentity,
           selection.selectedRemoteWorktreePath == previousWorktreePath,
           let previousIdentity, let previousWorktreePath, let previousPaneSessionName,
           Self.receivedWorktree(previousWorktreePath, in: worktreePanesByRemote[previousIdentity])?
                .agents?.contains(where: { $0.isCompleted && $0.presentationSessionName == previousPaneSessionName }) == true {
            selection.selectedRemotePaneSessionName = previousPaneSessionName
        }
        apply(selection, worktreePanesByRemote: worktreePanesByRemote)

        if selection.selectedRemoteWorktreePath == nil {
            pendingRemoteFocusTarget = nil
            paneMutations.invalidateFocus()
            if let previousIdentity, let previousWorktreePath {
                destroyRemoteSurfaces(
                    identity: previousIdentity,
                    worktreePath: previousWorktreePath
                )
            }
        } else if let remoteMac = selectedRemoteMac,
                  let worktreePath = selection.selectedRemoteWorktreePath {
            let shouldFocusReplacement = previousIdentity
                == selection.selectedRemoteIdentity
                && previousWorktreePath == worktreePath
                && previousPaneSessionName != nil
                && selection.selectedRemotePaneSessionName == nil
            let target = WorktreeKey(
                identity: RemoteMacIdentity(remoteMac),
                worktreePath: worktreePath
            )
            if shouldFocusReplacement {
                pendingRemoteFocusTarget = target
            }
            synchronizeRemoteWorktree(
                remoteMac: remoteMac,
                worktreePath: worktreePath,
                preferredSessionName: selection.selectedRemotePaneSessionName,
                focusSelection: false
            )
        }
    }

    private func synchronizeRemoteWorktree(
        remoteMac: RemoteMac,
        worktreePath: String,
        preferredSessionName: String? = nil,
        focusSelection: Bool = true
    ) {
        let identity = RemoteMacIdentity(remoteMac)
        let focusTarget = WorktreeKey(
            identity: identity,
            worktreePath: worktreePath
        )
        guard let worktree = Self.receivedWorktree(worktreePath, in: model.worktreePanesByRemote[identity]) else {
            if selectedRemoteIdentity == identity,
               selectedRemoteWorktreePath == worktreePath {
                selectedRemotePaneSessionName = nil
            }
            destroyRemoteSurfaces(identity: identity, worktreePath: worktreePath)
            return
        }

        let removed = paneMutations.removedSessions(for: focusTarget.mutationKey)
        let leaves = worktree.layout?.leaves ?? []
        let visibleSessionNames = Set(leaves.map(\.sessionName)).subtracting(removed)
        let completed = Set(worktree.agents?.filter(\.isCompleted).compactMap(\.presentationSessionName) ?? [])
        let presentableSessions = visibleSessionNames.union(completed)
        let staleKeys = remoteTerminalKeys.filter {
            $0.identity == identity
                && $0.worktreePath == worktreePath
                && !visibleSessionNames.contains($0.sessionName)
        }
        func presentable(_ session: String?) -> String? {
            session.flatMap { presentableSessions.contains($0) ? $0 : nil }
        }
        // REMOTE-24.16: returning to a worktree without a named pane restores
        // its last selected tab. LAYOUT-2.375: a drawer shell that exited, which
        // the host reports only by leaving it out, hands over to its neighbor.
        func remembered() -> String? {
            guard let layout = storedWorkspaceLayout(focusTarget), let session = layout.focusedSession else { return nil }
            return presentable(session) ?? layout.drawerNeighbor(of: session, where: presentableSessions.contains)
        }
        // `??` reads the saved layout only when needed.
        let focusedSession = presentable(preferredSessionName)
            ?? presentable(selectedRemotePaneSessionName)
            ?? remembered()
            ?? leaves.lazy.map(\.sessionName).first { visibleSessionNames.contains($0) }
        selectedRemotePaneSessionName = focusedSession

        let attachableSessions = attachableVisibleSessions(
            for: worktree,
            identity: identity,
            availableSessions: visibleSessionNames,
            focusedSession: focusedSession
        )
        let newSessions = leaves.filter { leaf in
            attachableSessions.contains(leaf.sessionName)
                && remoteTerminalSlots[RemoteTerminalKey(identity: identity, worktreePath: worktreePath, sessionName: leaf.sessionName)] == nil
        }
        if !newSessions.isEmpty || !staleKeys.isEmpty { objectWillChange.send() }
        for key in staleKeys {
            destroyStaleKey(key)
        }

        for leaf in newSessions {
            _ = remoteTerminalSlot(identity: identity, worktreePath: worktreePath, sessionName: leaf.sessionName)
        }
        for leaf in leaves where attachableSessions.contains(leaf.sessionName) {
            let key = RemoteTerminalKey(
                identity: identity,
                worktreePath: worktreePath,
                sessionName: leaf.sessionName
            )
            guard let terminalID = remoteTerminalSlots[key],
                  !surfaces.hasRemoteSurface(terminalID),
                  openingRemoteTerminals[key] == nil,
                  scheduledRemoteTerminalRetries[key] == nil else {
                continue
            }
            openingRemoteTerminals[key] = terminalID
            let displayClientID = DisplayClientID(UUID().uuidString)
            let startupGrid = surfaces.terminalStartupGrid()
            let helloGrid = startupGrid ?? .daemonFallback
            let initiallyVisible = selectedRemoteIdentity == identity
                && selectedRemoteWorktreePath == worktreePath
                && appIsVisible
            let initialVisibility: TerminalVisibility = initiallyVisible ? .visible : .hidden
            let hello = TerminalAttachHello(
                clientID: displayClientID,
                kind: .mac,
                role: .interactive,
                visible: initiallyVisible,
                cols: helloGrid.cols,
                rows: helloGrid.rows,
                opensLinks: true
            )
            let resumeCursor = consumeResumeCursor(for: key)
            Task { [weak self, model, surfaces] in
                defer {
                    if self?.openingRemoteTerminals[key] == terminalID {
                        self?.openingRemoteTerminals[key] = nil
                    }
                }
                do {
                    try await model.connectViewer(to: remoteMac)
                    guard self?.remoteTerminalSlots[key] == terminalID else { return }
                    let client = try await model.openViewerTerminalSession(
                        identity: identity,
                        sessionName: leaf.sessionName,
                        initialGrid: startupGrid,
                        hello: hello,
                        visibility: initialVisibility,
                        resume: resumeCursor
                    )
                    guard let self,
                          remoteTerminalSlots[key] == terminalID,
                          selectedRemoteIdentity == identity,
                          selectedRemoteWorktreePath == worktreePath,
                          workspaceShows(leaf.sessionName, identity: identity, path: worktreePath) else {
                        client.close()
                        if let self,
                           remoteTerminalSlots[key] == terminalID,
                           !surfaces.hasRemoteSurface(terminalID) {
                            remoteTerminalSlots[key] = nil
                            remoteBackends[terminalID] = nil
                            surfaces.destroySurface(terminalID: terminalID)
                        }
                        return
                    }
                    guard surfaces.createRemoteSurface(
                        terminalID: terminalID,
                        worktreePath: worktreePath,
                        client: client,
                        displayClientID: displayClientID,
                        initialVisibility: initialVisibility,
                        onBackendCreated: { [weak controller = self] backend in
                            backend.hostDeviceID = identity.id
                            let relayed = (worktree.origin?.relayDepth ?? 0) > 0
                            let route = AgentLinkRoute(source: worktree, session: key.sessionName)
                            backend.openAgentLink = { [weak controller] url in
                                guard let controller, controller.remoteTerminalSlots[key] == terminalID else {
                                    AgentLinkAlert.show(AgentLink.Failure.unavailable)
                                    return
                                }
                                if relayed {
                                    guard let row = Self.receivedWorktree(worktreePath, in: controller.model.worktreePanesByRemote[identity]),
                                          AgentLinkRoute(source: row, session: key.sessionName) == route else {
                                        AgentLinkAlert.show(AgentLink.Failure.unavailable)
                                        return
                                    }
                                }
                                controller.model.openAgentLink(url, from: identity, worktreePath: worktreePath, session: key.sessionName)
                            }
                            backend.isLinuxHost = controller?.model.pairedKind(for: remoteMac) == .linux
                            let receivesOffers = !backend.isLinuxHost && AgentLink.isDirect(worktree, deviceID: identity.id)
                            controller?.remoteBackends[terminalID] = WeakRemoteBackend(backend, receivesOffers: receivesOffers)
                            backend.onControlChange = { [weak controller] in
                                guard let controller else { return }
                                controller.model.controlChanged(in: controller)
                            }
                        },
                        onUnexpectedClose: { [weak controller = self] in
                            Task { @MainActor in
                                controller?.handleRemoteSurfaceClosed(
                                    source: key,
                                    terminalID: terminalID
                                )
                            }
                        },
                        agentCompletions: { [model] in
                            let response = try await model.sendWorktreeManagement(identity: identity,
                                request: .worktreeAgentCompletions(worktreeID: worktreePath))
                            guard case .agentCompletions(let candidates) = response else {
                                throw RemoteWorktreeError("Agent completion is unavailable on this host")
                            }
                            return candidates
                        }
                    ) else {
                        client.close()
                        scheduleRemoteTerminalRetry(
                            source: key,
                            remoteMac: remoteMac
                        )
                        return
                    }
                    resetRemoteTerminalBackoffAfterStableStream(source: key, terminalID: terminalID)
                    let isSelected = selectedRemoteIdentity == identity
                        && selectedRemoteWorktreePath == worktreePath
                    surfaces.setVisible(
                        isSelected && appIsVisible && workspaceShows(leaf.sessionName, identity: identity, path: worktreePath),
                        for: terminalID
                    )
                    touchWarmWorktree(focusTarget)
                    let shouldFocus = focusSelection
                        || pendingRemoteFocusTarget == focusTarget
                    if isSelected
                        && appIsVisible
                        && shouldFocus
                        && selectedRemotePaneSessionName == leaf.sessionName {
                        focusRemotePane(terminalID, target: focusTarget)
                    }
                } catch {
                    guard let self, remoteTerminalSlots[key] == terminalID else { return }
                    NSLog(
                        "[Graftty] failed to open remote terminal %@ on %@: %@",
                        leaf.sessionName,
                        remoteMac.label,
                        String(describing: error)
                    )
                    scheduleRemoteTerminalRetry(source: key, remoteMac: remoteMac)
                }
            }
        }
        setRemoteSurfacesVisible(appIsVisible)
        let shouldFocus = focusSelection
            || pendingRemoteFocusTarget == focusTarget
        if appIsVisible,
           shouldFocus,
           let focusedTerminalID,
           surfaces.hasRemoteSurface(focusedTerminalID) {
            focusRemotePane(
                focusedTerminalID,
                target: focusTarget
            )
        }
    }

    private func remoteTerminalSlot(
        identity: RemoteMacIdentity,
        worktreePath: String,
        sessionName: String
    ) -> PaneSlotID {
        let key = RemoteTerminalKey(
            identity: identity,
            worktreePath: worktreePath,
            sessionName: sessionName
        )
        if let existing = remoteTerminalSlots[key] {
            return existing
        }
        let terminalID = PaneSlotID()
        remoteTerminalSlots[key] = terminalID
        surfaces.registerAgentTab(identity.agentTab(worktreePath: worktreePath, session: sessionName), for: terminalID)
        surfaces.registerHostManagedPaneCommandHandler(
            for: terminalID
        ) { [weak self] in
            self?.handleRemotePaneCommand(
                $0,
                source: key,
                sourceTerminalID: terminalID
            )
        }
        return terminalID
    }

    var focusedTerminalID: PaneSlotID? {
        guard let identity = selectedRemoteIdentity,
              let worktreePath = selectedRemoteWorktreePath,
              let sessionName = selectedRemotePaneSessionName else {
            return nil
        }
        return remoteTerminalSlots[RemoteTerminalKey(
            identity: identity,
            worktreePath: worktreePath,
            sessionName: sessionName
        )]
    }

    /// The surface slot already showing a remote pane, without creating one.
    func existingTerminalID(identity: RemoteMacIdentity, worktreePath: String, sessionName: String) -> PaneSlotID? {
        remoteTerminalSlots[RemoteTerminalKey(identity: identity, worktreePath: worktreePath, sessionName: sessionName)]
    }

    func performWorkspaceCommand(_ command: HostManagedPaneCommand, on slot: PaneSlotID) {
        guard let source = remoteTerminalSlots.first(where: { $0.value == slot })?.key else { return }
        handleRemotePaneCommand(command, source: source, sourceTerminalID: slot)
    }

    /// Closes a pane by its session, whether or not its terminal is connected.
    func closePane(_ session: String, in worktree: WorktreeKey) {
        guard isSelected(worktree), let mac = selectedRemoteMac else { return }
        queuePaneMutation(.close, target: session, on: mac, worktree: worktree)
    }

    private func handleRemotePaneCommand(
        _ command: HostManagedPaneCommand,
        source: RemoteTerminalKey,
        sourceTerminalID: PaneSlotID
    ) {
        guard remoteTerminalSlots[source] == sourceTerminalID else {
            if case .surfaceClosed = command {
                surfaces.destroySurface(
                    terminalID: sourceTerminalID
                )
            }
            return
        }
        if case .surfaceClosed = command {
            handleRemoteSurfaceClosed(
                source: source,
                terminalID: sourceTerminalID
            )
            return
        }
        guard selectedRemoteIdentity == source.identity,
              selectedRemoteWorktreePath == source.worktreePath,
              let remoteMac = selectedRemoteMac else { return }
        let key = WorktreeKey(identity: source.identity, worktreePath: source.worktreePath)
        if workspaceCommands?.key == key, workspaceCommands?.handle(command, sourceTerminalID) == true { return }
        switch command {
        case .split(let direction): queuePaneMutation(.split(direction), target: source.sessionName, on: remoteMac, worktree: key)
        case .close: queuePaneMutation(.close, target: source.sessionName, on: remoteMac, worktree: key)
        default: break
        }
    }

    private func queuePaneMutation(
        _ mutation: RemotePaneMutationQueue<RemoteMacIdentity>.Mutation,
        target: String, on mac: RemoteMac, worktree: WorktreeKey, followingFocus: Bool = true
    ) {
        let sessions = Self.receivedWorktree(worktree.worktreePath, in: model.worktreePanesByRemote[worktree.identity])?
            .layout?.leaves.map(\.sessionName) ?? []
        paneMutations.enqueue(mutation, for: worktree.mutationKey, target: target,
                              sessions: sessions, followingFocus: followingFocus,
                              replacement: { [weak self] in self?.closeReplacement(for: $0, in: worktree, remaining: $1) }) { [model] request in
            let operation = model.queuePaneControl(on: mac, request: request)
            return await withTaskCancellationHandler {
                await operation.value
            } onCancel: {
                operation.cancel()
            }
        } receive: { [weak self] event in
            guard let self else { return }
            switch event {
            case .confirmClose(let session, let message):
                Task { [weak self] in
                    guard let self, await confirmClose(message) else { return }
                    queuePaneMutation(.closeConfirmed, target: session, on: mac, worktree: worktree, followingFocus: false)
                }
            case .error(let message):
                presentError(message)
            case .timedOut:
                presentError("The remote pane operation on \(mac.label) timed out. Queued commands for this worktree were cancelled.")
            case .splitCreated(let session, let target, let direction):
                // A pane that is already shown moves now; any other moves with the snapshot that adds it.
                let shown = Self.receivedWorktree(worktree.worktreePath, in: model.worktreePanesByRemote[worktree.identity])?
                    .layout?.leaves.contains { $0.sessionName == session } == true
                if shown { objectWillChange.send() }
                pendingDrawerSplits.append(.init(key: worktree, session: session, target: target, edge: .init(direction)))
            case .focusCreatedPane(let session):
                guard isSelected(worktree) else { return }
                pendingRemoteFocusTarget = worktree
                synchronizeRemoteWorktree(remoteMac: mac, worktreePath: worktree.worktreePath, preferredSessionName: session)
            case .focusCloseReplacement(let session):
                guard isSelected(worktree), selectedRemotePaneSessionName == nil else { return }
                pendingRemoteFocusTarget = worktree
                synchronizeRemoteWorktree(remoteMac: mac, worktreePath: worktree.worktreePath, preferredSessionName: session)
            case .closed(let session, let remaining):
                // A pane that closes before a snapshot lists it never arrives.
                pendingDrawerSplits.removeAll { $0.key == worktree && $0.session == session }
                guard isSelected(worktree) else { return }
                let needsReplacement = selectedRemotePaneSessionName == session
                let replacement = needsReplacement ? closeReplacement(for: session, in: worktree, remaining: remaining) : nil
                if needsReplacement { pendingRemoteFocusTarget = worktree }
                synchronizeRemoteWorktree(remoteMac: mac, worktreePath: worktree.worktreePath,
                                          preferredSessionName: replacement,
                                          focusSelection: needsReplacement)
            }
        }
    }

    private func handleRemoteSurfaceClosed(
        source: RemoteTerminalKey,
        terminalID: PaneSlotID
    ) {
        guard remoteTerminalSlots[source] == terminalID else {
            remoteBackends[terminalID] = nil
            surfaces.destroySurface(terminalID: terminalID)
            return
        }
        let shouldRestoreFocus = focusedTerminalID == terminalID
        openingRemoteTerminals[source] = nil
        remoteTerminalSlots[source] = nil
        remoteBackends[terminalID] = nil
        clearResumeCursor(for: source)
        surfaces.destroySurface(terminalID: terminalID)
        let worktreeKey = WorktreeKey(identity: source.identity, worktreePath: source.worktreePath)
        if !hasLiveSurface(for: worktreeKey) {
            warmWorktreeLRU.removeAll { $0 == worktreeKey }
        }
        guard selectedRemoteIdentity == source.identity,
              selectedRemoteWorktreePath == source.worktreePath,
              let remoteMac = selectedRemoteMac else { return }
        if shouldRestoreFocus {
            pendingRemoteFocusTarget = WorktreeKey(
                identity: source.identity,
                worktreePath: source.worktreePath
            )
        }
        // Install the retry gate before rebuilding the layout. Snapshots
        // may update its slots during backoff, but must not reopen a stream.
        scheduleRemoteTerminalRetry(source: source, remoteMac: remoteMac)
        synchronizeRemoteWorktree(
            remoteMac: remoteMac,
            worktreePath: source.worktreePath,
            focusSelection: shouldRestoreFocus
        )
    }

    private func scheduleRemoteTerminalRetry(
        source: RemoteTerminalKey,
        remoteMac: RemoteMac
    ) {
        guard scheduledRemoteTerminalRetries[source] == nil else { return }
        let generation = UUID()
        scheduledRemoteTerminalRetries[source] = generation
        let attempt = remoteTerminalRetryAttempts[source, default: 0]
        let delay = Duration.milliseconds(min(30_000, 750 * (1 << attempt)))
        remoteTerminalRetryAttempts[source] = min(attempt + 1, 6)
        Task { @MainActor [weak self, sleep] in
            await sleep(delay)
            guard let self,
                  scheduledRemoteTerminalRetries[source] == generation else { return }
            scheduledRemoteTerminalRetries[source] = nil
            guard selectedRemoteIdentity == source.identity,
                  selectedRemoteWorktreePath == source.worktreePath,
                  Self.receivedWorktree(
                    source.worktreePath,
                    in: model.worktreePanesByRemote[source.identity]
                  )?.layout?.leaves.contains(where: {
                      $0.sessionName == source.sessionName
                  }) == true,
                  let terminalID = remoteTerminalSlots[source],
                  !surfaces.hasRemoteSurface(terminalID) else { return }
            synchronizeRemoteWorktree(
                remoteMac: remoteMac,
                worktreePath: source.worktreePath,
                focusSelection: false
            )
        }
    }

    private func resetRemoteTerminalBackoffAfterStableStream(
        source: RemoteTerminalKey,
        terminalID: PaneSlotID
    ) {
        guard remoteTerminalRetryAttempts[source] != nil else { return }
        Task { @MainActor [weak self, sleep] in
            await sleep(.seconds(30))
            guard let self,
                  remoteTerminalSlots[source] == terminalID,
                  surfaces.hasRemoteSurface(terminalID) else { return }
            remoteTerminalRetryAttempts[source] = nil
        }
    }

    private func setRemoteSurfacesVisible(_ visible: Bool) {
        guard let identity = selectedRemoteIdentity,
              let worktreePath = selectedRemoteWorktreePath else { return }
        let visibleSessions: Set<String>?
        if visible {
            let key = WorktreeKey(identity: identity, worktreePath: worktreePath)
            if let explicit = workspaceVisibility, explicit.key == key {
                visibleSessions = explicit.sessions
            } else if let worktree = Self.receivedWorktree(worktreePath, in: model.worktreePanesByRemote[identity]) {
                let removed = paneMutations.removedSessions(for: key.mutationKey)
                let available = Set((worktree.layout?.leaves ?? []).map(\.sessionName)).subtracting(removed)
                visibleSessions = attachableVisibleSessions(
                    for: worktree,
                    identity: identity,
                    availableSessions: available,
                    focusedSession: selectedRemotePaneSessionName
                )
            } else {
                visibleSessions = nil
            }
        } else {
            visibleSessions = nil
        }
        for (key, terminalID) in remoteTerminalSlots
        where key.identity == identity && key.worktreePath == worktreePath {
            let isVisible = visible && (visibleSessions?.contains(key.sessionName) ?? true)
            surfaces.setVisible(isVisible, for: terminalID)
        }
    }

    private func hasLiveSurface(for worktree: WorktreeKey) -> Bool {
        remoteTerminalSlots.contains { key, terminalID in
            key.identity == worktree.identity
                && key.worktreePath == worktree.worktreePath
                && surfaces.hasRemoteSurface(terminalID)
        }
    }

    private func liveSurfaceCount(for worktree: WorktreeKey) -> Int {
        remoteTerminalSlots.reduce(into: 0) { count, entry in
            if entry.key.identity == worktree.identity,
               entry.key.worktreePath == worktree.worktreePath,
               surfaces.hasRemoteSurface(entry.value) {
                count += 1
            }
        }
    }

    private func recordResumeCursor(_ cursor: TerminalResumeCursor?, for key: RemoteTerminalKey) {
        guard let cursor else { return }
        resumeCursorOrder.removeAll { $0 == key }
        savedResumeCursors[key] = cursor
        resumeCursorOrder.append(key)
        while resumeCursorOrder.count > Self.maxSavedResumeCursors {
            let oldest = resumeCursorOrder.removeFirst()
            savedResumeCursors[oldest] = nil
        }
    }

    private func consumeResumeCursor(for key: RemoteTerminalKey) -> TerminalResumeCursor? {
        resumeCursorOrder.removeAll { $0 == key }
        return savedResumeCursors.removeValue(forKey: key)
    }

    private func clearResumeCursor(for key: RemoteTerminalKey) {
        resumeCursorOrder.removeAll { $0 == key }
        savedResumeCursors[key] = nil
    }

    private func clearResumeCursors(where predicate: (RemoteTerminalKey) -> Bool) {
        let matching = savedResumeCursors.keys.filter(predicate)
        for key in matching {
            savedResumeCursors[key] = nil
        }
        resumeCursorOrder.removeAll(where: predicate)
    }

    private func retainOrCleanBackgroundWorktree(_ key: WorktreeKey) {
        cancelPendingRemoteOpens { $0.identity == key.identity && $0.worktreePath == key.worktreePath }
        if hasLiveSurface(for: key) {
            warmWorktreeLRU.removeAll { $0 == key }
            warmWorktreeLRU.insert(key, at: 0)
        } else {
            warmWorktreeLRU.removeAll { $0 == key }
        }
    }

    private func cancelPendingRemoteOpens(matching predicate: (RemoteTerminalKey) -> Bool) {
        for key in remoteTerminalKeys where predicate(key) {
            scheduledRemoteTerminalRetries[key] = nil
            remoteTerminalRetryAttempts[key] = nil
            openingRemoteTerminals[key] = nil
            if let terminalID = remoteTerminalSlots[key], !surfaces.hasRemoteSurface(terminalID) {
                remoteTerminalSlots[key] = nil
                remoteBackends[terminalID] = nil
                surfaces.destroySurface(terminalID: terminalID)
            }
        }
    }

    private func destroyStaleKey(_ key: RemoteTerminalKey) {
        scheduledRemoteTerminalRetries[key] = nil
        remoteTerminalRetryAttempts[key] = nil
        openingRemoteTerminals[key] = nil
        clearResumeCursor(for: key)
        if let terminalID = remoteTerminalSlots.removeValue(forKey: key) {
            remoteBackends[terminalID] = nil
            surfaces.destroySurface(terminalID: terminalID)
        }
    }

    private func touchWarmWorktree(_ key: WorktreeKey) {
        warmWorktreeLRU.removeAll { $0 == key }
        warmWorktreeLRU.insert(key, at: 0)
        trimWarmRemoteWorktrees()
    }

    private func trimWarmRemoteWorktrees() {
        warmWorktreeLRU.removeAll { key in
            !isSelected(key) && !hasLiveSurface(for: key)
        }
        var totalLivePanes = warmWorktreeLRU.reduce(0) { $0 + liveSurfaceCount(for: $1) }
        let background = warmWorktreeLRU.filter { !isSelected($0) }
        for victim in background.reversed() {
            guard warmWorktreeLRU.count > warmWorktreeCapacity || totalLivePanes > warmPaneCapacity else {
                break
            }
            let panes = liveSurfaceCount(for: victim)
            warmWorktreeLRU.removeAll { $0 == victim }
            totalLivePanes -= panes
            evictRemoteSurfaces(identity: victim.identity, worktreePath: victim.worktreePath)
        }
    }

    private func pruneStaleWarmSurfaces(
        worktreePanesByRemote: [RemoteMacIdentity: [WorktreePanes]]
    ) {
        let trackedWorktrees = Set(remoteTerminalKeys.map {
            WorktreeKey(identity: $0.identity, worktreePath: $0.worktreePath)
        })
        for worktreeKey in trackedWorktrees where !isSelected(worktreeKey) {
            guard let row = Self.receivedWorktree(
                worktreeKey.worktreePath,
                in: worktreePanesByRemote[worktreeKey.identity]
            ) else {
                destroyRemoteSurfaces(identity: worktreeKey.identity, worktreePath: worktreeKey.worktreePath)
                continue
            }
            let removed = paneMutations.removedSessions(for: worktreeKey.mutationKey)
            let liveSessions = Set((row.layout?.leaves ?? []).map(\.sessionName)).subtracting(removed)
            let staleKeys = remoteTerminalKeys.filter {
                $0.identity == worktreeKey.identity
                    && $0.worktreePath == worktreeKey.worktreePath
                    && !liveSessions.contains($0.sessionName)
            }
            for key in staleKeys {
                destroyStaleKey(key)
            }
            if !hasLiveSurface(for: worktreeKey) {
                warmWorktreeLRU.removeAll { $0 == worktreeKey }
            }
        }
    }

    private func evictRemoteSurface(key: RemoteTerminalKey, terminalID: PaneSlotID) {
        let cursor: TerminalResumeCursor?
        if let backend = remoteBackends.removeValue(forKey: terminalID)?.backend {
            cursor = backend.closeForFastResume()
            surfaces.destroySurface(terminalID: terminalID)
        } else {
            cursor = surfaces.pauseAndDestroySurface(terminalID: terminalID)
        }
        recordResumeCursor(cursor, for: key)
    }

    private func evictRemoteSurfaces(
        identity: RemoteMacIdentity,
        worktreePath: String
    ) {
        teardownRemoteSurfaces(
            identity: identity,
            worktreePath: worktreePath,
            preserveResumeCursors: true
        )
    }

    private func destroyRemoteSurfaces(
        identity: RemoteMacIdentity,
        worktreePath: String
    ) {
        teardownRemoteSurfaces(
            identity: identity,
            worktreePath: worktreePath,
            preserveResumeCursors: false
        )
    }

    private func teardownRemoteSurfaces(
        identity: RemoteMacIdentity,
        worktreePath: String,
        preserveResumeCursors: Bool
    ) {
        let keys = remoteTerminalKeys.filter {
            $0.identity == identity && $0.worktreePath == worktreePath
        }
        for key in keys {
            scheduledRemoteTerminalRetries[key] = nil
            remoteTerminalRetryAttempts[key] = nil
            openingRemoteTerminals[key] = nil
            if let terminalID = remoteTerminalSlots.removeValue(forKey: key) {
                if preserveResumeCursors,
                   surfaces.hasRemoteSurface(terminalID) || remoteBackends[terminalID] != nil {
                    evictRemoteSurface(key: key, terminalID: terminalID)
                } else {
                    remoteBackends[terminalID] = nil
                    surfaces.destroySurface(terminalID: terminalID)
                }
            }
        }
        if !preserveResumeCursors {
            clearResumeCursors { $0.identity == identity && $0.worktreePath == worktreePath }
        }
        warmWorktreeLRU.removeAll { $0.identity == identity && $0.worktreePath == worktreePath }
    }

    private func destroyRemoteSurfaces(identity: RemoteMacIdentity) {
        let worktreePaths = Set(remoteTerminalKeys.compactMap {
            $0.identity == identity ? $0.worktreePath : nil
        })
        for worktreePath in worktreePaths {
            destroyRemoteSurfaces(
                identity: identity,
                worktreePath: worktreePath
            )
        }
        clearResumeCursors { $0.identity == identity }
        warmWorktreeLRU.removeAll { $0.identity == identity }
    }

    func destroyAllRemoteSurfaces() {
        evictAllRemoteSurfaces(preserveResumeCursors: false, resetWorkspaceState: true)
    }

    private func evictAllRemoteSurfaces(
        preserveResumeCursors: Bool,
        resetWorkspaceState: Bool
    ) {
        if resetWorkspaceState {
            paneMutations.reset()
            workspaceCommands = nil
        }
        if !remoteTerminalSlots.isEmpty { objectWillChange.send() }
        for (key, terminalID) in remoteTerminalSlots {
            if preserveResumeCursors,
               surfaces.hasRemoteSurface(terminalID) || remoteBackends[terminalID] != nil {
                evictRemoteSurface(key: key, terminalID: terminalID)
            } else {
                remoteBackends[terminalID] = nil
                surfaces.destroySurface(terminalID: terminalID)
            }
        }
        remoteTerminalSlots.removeAll()
        remoteBackends.removeAll()
        openingRemoteTerminals.removeAll()
        scheduledRemoteTerminalRetries.removeAll()
        remoteTerminalRetryAttempts.removeAll()
        warmWorktreeLRU.removeAll()
        if !preserveResumeCursors {
            savedResumeCursors.removeAll()
            resumeCursorOrder.removeAll()
        }
    }

    private func focusRemotePane(
        _ terminalID: PaneSlotID,
        target: WorktreeKey
    ) {
        guard isSelected(target), appIsVisible,
              let session = selectedRemotePaneSessionName, focusedTerminalID == terminalID,
              workspaceShows(session, identity: target.identity, path: target.worktreePath) else { return }
        if allowsAppFocus() { surfaces.setFocus(terminalID) }
        surfaces.promoteToFirstResponder(
            terminalID,
            when: { [weak self] in
                guard let self else { return false }
                return isSelected(target) && appIsVisible
                    && focusedTerminalID == terminalID
                    && workspaceShows(session, identity: target.identity, path: target.worktreePath)
            }
        ) { [weak self] in
            guard let self, selectedRemoteIdentity == target.identity,
                  selectedRemoteWorktreePath == target.worktreePath,
                  pendingRemoteFocusTarget == target else { return }
            pendingRemoteFocusTarget = nil
        }
    }
}

extension RemoteMacsModel: RemoteWorktreeViewerModel {
    var savedRemoteMacsChanges: AnyPublisher<[RemoteMac], Never> { $savedRemoteMacs.eraseToAnyPublisher() }

    func connectViewer(to remoteMac: RemoteMac) async throws {
        _ = try await connectFromUserSelection(to: remoteMac)
    }

    func openViewerTerminalSession(identity: RemoteMacIdentity, sessionName: String) async throws
        -> any WebSocketClient & Sendable {
        try await openViewerTerminalSession(
            identity: identity,
            sessionName: sessionName,
            initialGrid: nil,
            hello: nil,
            visibility: nil,
            resume: nil
        )
    }

    func openViewerTerminalSession(identity: RemoteMacIdentity, sessionName: String, initialGrid: DisplayGrid?) async throws
        -> any WebSocketClient & Sendable {
        try await openViewerTerminalSession(
            identity: identity,
            sessionName: sessionName,
            initialGrid: initialGrid,
            hello: nil,
            visibility: nil,
            resume: nil
        )
    }

    func openViewerTerminalSession(
        identity: RemoteMacIdentity,
        sessionName: String,
        initialGrid: DisplayGrid?,
        hello: TerminalAttachHello?,
        visibility: TerminalVisibility?,
        resume: TerminalResumeCursor?
    ) async throws -> any WebSocketClient & Sendable {
        try await openTerminalSession(
            identity: identity,
            sessionName: sessionName,
            initialGrid: initialGrid,
            hello: hello,
            visibility: visibility,
            resume: resume,
            adaptiveOutputWindow: MacPagedTerminalRenderer.isSupported
        )
    }
}

extension TerminalManager: RemoteWorktreeViewerSurfaces {
    func terminalStartupGrid() -> DisplayGrid? {
        initialWindowSizeForNewSession(inheritingFrom: focusedTerminalID).flatMap {
            try? DisplayGrid(cols: $0.cols, rows: $0.rows)
        }
    }
    func hasRemoteSurface(_ terminalID: PaneSlotID) -> Bool {
        view(for: terminalID) != nil
    }

    func createRemoteSurface(
        terminalID: PaneSlotID,
        worktreePath: String,
        client: any WebSocketClient & Sendable,
        onUnexpectedClose: @escaping () -> Void,
        agentCompletions: @escaping () async throws -> [AgentCompletionCandidate]
    ) -> Bool {
        createRemoteSurface(
            terminalID: terminalID,
            worktreePath: worktreePath,
            client: client,
            displayClientID: DisplayClientID(UUID().uuidString),
            initialVisibility: .visible,
            onBackendCreated: { _ in },
            onUnexpectedClose: onUnexpectedClose,
            agentCompletions: agentCompletions
        )
    }

    func createRemoteSurface(
        terminalID: PaneSlotID,
        worktreePath: String,
        client: any WebSocketClient & Sendable,
        displayClientID: DisplayClientID,
        initialVisibility: TerminalVisibility,
        onBackendCreated: @escaping (RemoteTerminalSurfaceBackend) -> Void,
        onUnexpectedClose: @escaping () -> Void,
        agentCompletions: @escaping () async throws -> [AgentCompletionCandidate]
    ) -> Bool {
        let backend = RemoteTerminalSurfaceBackend(
            client: client,
            displayClientID: displayClientID,
            initialVisibility: initialVisibility,
            onUnexpectedClose: onUnexpectedClose
        )
        guard createSurface(
            terminalID: terminalID,
            paneSessionID: PaneSessionID(id: terminalID.id),
            worktreePath: worktreePath,
            hostManagedBackend: backend
        ) != nil else {
            return false
        }
        onBackendCreated(backend)
        handle(for: terminalID)?.openRemoteAgentLink = backend.openAgentLink
        if let view = handle(for: terminalID)?.view as? SurfaceNSView {
            view.terminalHostID = backend.hostDeviceID
            view.remoteImagePaste = { [weak backend, weak view] in
                backend?.pasteClipboardImage(from: .general, canPaste: { [weak view] in
                    view?.surface != nil && view?.isReadonly == false
                }) { [weak view] message in
                    guard let window = view?.window else { return }
                    let alert = NSAlert()
                    alert.messageText = "Image paste failed"
                    alert.informativeText = message
                    alert.beginSheetModal(for: window)
                } ?? false
            }
            view.configureAgentCompletion(currentWorktreePath: worktreePath, loader: agentCompletions)
        }
        return true
    }
}

extension RemoteWorktreeViewerController: ControlledPaneSource {
    var controlledPanes: [RemoteMacIdentity: Set<ControlledPane>] {
        remoteTerminalSlots.reduce(into: [:]) { panes, entry in
            guard let remote = remoteBackends[entry.value], remote.receivesOffers, let epoch = remote.backend?.controlEpoch else { return }
            panes[entry.key.identity, default: []].insert(
                ControlledPane(worktree: entry.key.worktreePath, session: entry.key.sessionName, epoch: epoch)
            )
        }
    }
}
