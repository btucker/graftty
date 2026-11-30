import AppKit
import Combine
import GrafttyKit
import GrafttyProtocol
import GrafttyCommandUI
import GrafttyRemoteClient

/// Remote-host operations needed by the viewer.
@MainActor
protocol RemoteWorktreeViewerModel: AnyObject {
    var savedRemoteMacs: [RemoteMac] { get }
    var worktreePanesByRemote: [RemoteMacIdentity: [WorktreePanes]] { get }
    func queuePaneControl(on remoteMac: RemoteMac, request: PaneControlRequest) -> Task<PaneControlResponse, Never>
    func connectViewer(to remoteMac: RemoteMac) async throws
    func openViewerTerminalSession(identity: RemoteMacIdentity, sessionName: String) async throws
        -> any WebSocketClient & Sendable
    func openViewerTerminalSession(identity: RemoteMacIdentity, sessionName: String, initialGrid: DisplayGrid?) async throws
        -> any WebSocketClient & Sendable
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
    func destroySurface(terminalID: PaneSlotID)
    func setVisible(_ visible: Bool, for terminalID: PaneSlotID)
    func setFocus(_ terminalID: PaneSlotID)
    func registerHostManagedPaneCommandHandler(
        for terminalID: PaneSlotID,
        handler: @escaping (HostManagedPaneCommand) -> Void
    )
    func promoteToFirstResponder(
        _ terminalID: PaneSlotID,
        when shouldFocus: (() -> Bool)?,
        onFocused: (() -> Void)?
    )
}

extension RemoteWorktreeViewerModel {
    func openViewerTerminalSession(identity: RemoteMacIdentity, sessionName: String, initialGrid: DisplayGrid?) async throws
        -> any WebSocketClient & Sendable {
        try await openViewerTerminalSession(identity: identity, sessionName: sessionName)
    }
}

extension RemoteWorktreeViewerSurfaces {
    func terminalStartupGrid() -> DisplayGrid? { nil }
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
    private var workspaceLayouts: [WorktreeKey: WorkspaceLayout<String>] = [:]

    private func workspaceKey(identity: RemoteMacIdentity, path: String) -> String {
        "remote.workspace.\(identity.id.value).\(identity.fingerprint.rawBytes.base64EncodedString()).\(path)"
    }

    func workspaceLayout(identity: RemoteMacIdentity, worktree: WorktreePanes) -> WorkspaceLayout<String> {
        let key = WorktreeKey(identity: identity, worktreePath: worktree.path)
        var layout = storedWorkspaceLayout(key) ?? .initial(for: worktree)
        layout.reconcile(with: worktree, preservingSelection: true)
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

    private var workspaceVisibility: (key: WorktreeKey, sessions: Set<String>)?

    func setWorkspaceVisibleSessions(_ sessions: Set<String>, identity: RemoteMacIdentity, worktreePath: String) {
        let key = WorktreeKey(identity: identity, worktreePath: worktreePath)
        guard isSelected(key) else { return }
        workspaceVisibility = (key, sessions)
        setRemoteSurfacesVisible(appIsVisible)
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
        guard let visibility = workspaceVisibility,
              visibility.key == WorktreeKey(identity: identity, worktreePath: path) else { return true }
        return visibility.sessions.contains(session)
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
    private let allowsAppFocus: @MainActor () -> Bool
    private let sleep: @MainActor (Duration) async -> Void
    var resolveWorktreeRoute: (@MainActor (RemoteMac, WorktreePanes, Set<RemoteMacIdentity>) async throws -> (mac: RemoteMac, worktree: WorktreePanes))?
    private var lastSelectedRoute: (mac: RemoteMac, worktree: WorktreePanes)?
    private var routeRecoveryTask: Task<Void, Never>?
    private var routeRecoveryID: UUID?
    private var pendingRouteSelection: UUID?
    private var failedTerminalRouteHosts: Set<RemoteMacIdentity> = []

    /// Explicit selections whose route is still resolving. Its changes
    /// publish through this controller, which draws its connecting screen.
    private(set) lazy var routeSelector: RemoteRouteSelector = {
        let selector = RemoteRouteSelector(viewer: self, presentError: presentError)
        routeSelectorChanges = selector.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
        return selector
    }()
    private var routeSelectorChanges: AnyCancellable?

    func beginRouteSelection() -> UUID {
        let token = UUID()
        pendingRouteSelection = token
        failedTerminalRouteHosts.removeAll()
        cancelRouteRecovery()
        return token
    }

    func endRouteSelection(_ token: UUID) {
        guard pendingRouteSelection == token else { return }
        pendingRouteSelection = nil
    }

    func cancelRouteRecovery() {
        routeRecoveryTask?.cancel()
        routeRecoveryTask = nil
        routeRecoveryID = nil
    }

    init(
        model: RemoteWorktreeViewerModel,
        surfaces: RemoteWorktreeViewerSurfaces,
        workspaceDefaults: UserDefaults = .standard,
        presentError: @escaping @MainActor (String) -> Void = RemoteWorktreeViewerController.presentAlert,
        allowsAppFocus: @escaping @MainActor () -> Bool = { true },
        sleep: @escaping @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        resolveWorktreeRoute: (@MainActor (RemoteMac, WorktreePanes, Set<RemoteMacIdentity>) async throws -> (mac: RemoteMac, worktree: WorktreePanes))? = nil
    ) {
        self.model = model
        self.surfaces = surfaces
        self.workspaceDefaults = workspaceDefaults
        self.presentError = presentError
        self.allowsAppFocus = allowsAppFocus
        self.paneMutations = RemotePaneMutationQueue(sleep: sleep)
        self.sleep = sleep
        self.resolveWorktreeRoute = resolveWorktreeRoute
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

    var selectedRemoteMac: RemoteMac? {
        guard let selectedRemoteIdentity else { return nil }
        return model.savedRemoteMacs.first {
            RemoteMacIdentity($0) == selectedRemoteIdentity
        }
    }

    var selectedWorktreeSnapshot: WorktreePanes? {
        guard let identity = selectedRemoteIdentity,
              let path = selectedRemoteWorktreePath else { return nil }
        return Self.receivedWorktree(path, in: model.worktreePanesByRemote[identity])
    }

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
        cancelRouteRecovery(); lastSelectedRoute = nil
        let previousIdentity = selectedRemoteIdentity
        let previousWorktreePath = selectedRemoteWorktreePath
        setRemoteSurfacesVisible(false)
        var selection = currentSelection
        RemoteMacSidebarSelectionReducer.selectRemote(RemoteMacIdentity(remoteMac), state: &selection)
        pendingRemoteFocusTarget = nil
        paneMutations.invalidateFocus()
        apply(selection)
        if let previousIdentity, let previousWorktreePath {
            destroyRemoteSurfaces(
                identity: previousIdentity,
                worktreePath: previousWorktreePath
            )
        }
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
        cancelRouteRecovery()
        lastSelectedRoute = Self.receivedWorktree(worktreePath, in: model.worktreePanesByRemote[RemoteMacIdentity(remoteMac)]).map { (remoteMac, $0) }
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
            destroyRemoteSurfaces(
                identity: previousIdentity,
                worktreePath: previousWorktreePath
            )
        }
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
                        "The remote Mac returned an unexpected response."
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
        cancelRouteRecovery()
        lastSelectedRoute = Self.receivedWorktree(worktreePath, in: model.worktreePanesByRemote[RemoteMacIdentity(remoteMac)]).map { (remoteMac, $0) }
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
            destroyRemoteSurfaces(
                identity: previousIdentity,
                worktreePath: previousWorktreePath
            )
        }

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

    /// The user picked a local worktree: drop the remote selection and every
    /// remote surface.
    func leaveForLocalSelection() {
        pendingRemoteFocusTarget = nil
        paneMutations.invalidateFocus()
        setRemoteSurfacesVisible(false)
        destroyAllRemoteSurfaces()
        apply(RemoteMacSidebarSelectionState())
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
        let wasRecovering = routeRecoveryTask != nil
        cancelRouteRecovery()
        defer { if wasRecovering { scheduleRouteRecovery() } }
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

    /// Records app hide/unhide. Returns true when a remote worktree is
    /// selected, in which case the remote surfaces have been updated and the
    /// caller has no local surfaces to change.
    @discardableResult
    func setAppVisible(_ isVisible: Bool) -> Bool {
        appIsVisible = isVisible
        if !isVisible { cancelRouteRecovery() }
        guard selectedRemoteWorktreePath != nil else { return false }
        setRemoteSurfacesVisible(isVisible)
        if isVisible,
           let remoteMac = selectedRemoteMac,
           let worktreePath = selectedRemoteWorktreePath {
            if Self.receivedWorktree(worktreePath, in: model.worktreePanesByRemote[RemoteMacIdentity(remoteMac)]) == nil {
                scheduleRouteRecovery()
            }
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
    private func apply(_ selection: RemoteMacSidebarSelectionState) {
        selectedRemoteIdentity = selection.selectedRemoteIdentity
        selectedRemoteWorktreePath = selection.selectedRemoteWorktreePath
        if let registered = workspaceCommands?.key, !isSelected(registered) { workspaceCommands = nil }
        selectedRemotePaneSessionName = selection.selectedRemotePaneSessionName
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
        if let mac = selectedRemoteMac, let path = selectedRemoteWorktreePath {
            if let row = Self.receivedWorktree(path, in: worktreePanesByRemote[RemoteMacIdentity(mac)]) {
                lastSelectedRoute = (mac, row)
            } else if resolveWorktreeRoute != nil, lastSelectedRoute != nil {
                destroyRemoteSurfaces(identity: RemoteMacIdentity(mac), worktreePath: path)
                scheduleRouteRecovery()
                return
            }
        }
        openingRemoteWorktrees = openingRemoteWorktrees.filter { target in
            Self.receivedWorktree(
                target.worktreePath,
                in: worktreePanesByRemote[target.identity]
            )?.state == .closed
        }
        let currentIdentities = Set(worktreePanesByRemote.keys)
        let staleIdentities = Set(remoteTerminalKeys.map(\.identity))
            .subtracting(currentIdentities)
        for identity in staleIdentities {
            destroyRemoteSurfaces(identity: identity)
        }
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
        apply(selection)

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
        let newSessions = leaves.filter { leaf in
            visibleSessionNames.contains(leaf.sessionName)
                && remoteTerminalSlots[RemoteTerminalKey(identity: identity, worktreePath: worktreePath, sessionName: leaf.sessionName)] == nil
        }
        if !newSessions.isEmpty || !staleKeys.isEmpty { objectWillChange.send() }
        for key in staleKeys {
            openingRemoteTerminals[key] = nil
            scheduledRemoteTerminalRetries[key] = nil
            remoteTerminalRetryAttempts[key] = nil
            if let terminalID = remoteTerminalSlots.removeValue(forKey: key) {
                surfaces.destroySurface(terminalID: terminalID)
            }
        }

        func presentable(_ session: String?) -> String? {
            session.flatMap { presentableSessions.contains($0) ? $0 : nil }
        }
        // REMOTE-24.16: returning to a worktree without a named pane restores
        // its last selected tab. `??` reads the saved layout only when needed.
        let focusedSession = presentable(preferredSessionName)
            ?? presentable(selectedRemotePaneSessionName)
            ?? presentable(storedWorkspaceLayout(focusTarget)?.focusedSession)
            ?? leaves.lazy.map(\.sessionName).first { visibleSessionNames.contains($0) }
        selectedRemotePaneSessionName = focusedSession

        for leaf in newSessions {
            _ = remoteTerminalSlot(identity: identity, worktreePath: worktreePath, sessionName: leaf.sessionName)
        }
        for leaf in leaves where visibleSessionNames.contains(leaf.sessionName) {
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
                        initialGrid: surfaces.terminalStartupGrid()
                    )
                    guard let self, remoteTerminalSlots[key] == terminalID else {
                        client.close()
                        return
                    }
                    guard surfaces.createRemoteSurface(
                        terminalID: terminalID,
                        worktreePath: worktreePath,
                        client: client,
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
                    if resolveWorktreeRoute != nil {
                        failedTerminalRouteHosts.insert(identity)
                        scheduleRouteRecovery()
                    } else {
                        scheduleRemoteTerminalRetry(source: key, remoteMac: remoteMac)
                    }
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
                              sessions: sessions, followingFocus: followingFocus) { [model] request in
            let operation = model.queuePaneControl(on: mac, request: request)
            return await withTaskCancellationHandler {
                await operation.value
            } onCancel: {
                operation.cancel()
            }
        } receive: { [weak self] event in
            guard let self else { return }
            switch event {
            case .error(let message):
                presentError(message)
            case .timedOut:
                presentError("The remote pane operation on \(mac.label) timed out. Queued commands for this worktree were cancelled.")
            case .focusCreatedPane(let session):
                guard isSelected(worktree) else { return }
                pendingRemoteFocusTarget = worktree
                synchronizeRemoteWorktree(remoteMac: mac, worktreePath: worktree.worktreePath, preferredSessionName: session)
            case .focusCloseReplacement(let session):
                guard isSelected(worktree), selectedRemotePaneSessionName == nil else { return }
                pendingRemoteFocusTarget = worktree
                synchronizeRemoteWorktree(remoteMac: mac, worktreePath: worktree.worktreePath, preferredSessionName: session)
            case .closed(let session, let remaining):
                guard isSelected(worktree) else { return }
                let needsReplacement = selectedRemotePaneSessionName == session
                if needsReplacement { pendingRemoteFocusTarget = worktree }
                synchronizeRemoteWorktree(remoteMac: mac, worktreePath: worktree.worktreePath,
                                          preferredSessionName: needsReplacement ? remaining.first : nil,
                                          focusSelection: needsReplacement)
            }
        }
    }

    private func handleRemoteSurfaceClosed(
        source: RemoteTerminalKey,
        terminalID: PaneSlotID
    ) {
        guard remoteTerminalSlots[source] == terminalID else {
            surfaces.destroySurface(terminalID: terminalID)
            return
        }
        let shouldRestoreFocus = focusedTerminalID == terminalID
        openingRemoteTerminals[source] = nil
        remoteTerminalSlots[source] = nil
        surfaces.destroySurface(terminalID: terminalID)
        guard selectedRemoteIdentity == source.identity,
              selectedRemoteWorktreePath == source.worktreePath,
              let remoteMac = selectedRemoteMac else { return }
        if shouldRestoreFocus {
            pendingRemoteFocusTarget = WorktreeKey(
                identity: source.identity,
                worktreePath: source.worktreePath
            )
        }
        if resolveWorktreeRoute != nil {
            scheduleRouteRecovery()
            return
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

    private func scheduleRouteRecovery() {
        guard routeRecoveryTask == nil, pendingRouteSelection == nil, appIsVisible, let resolveWorktreeRoute,
              let previous = lastSelectedRoute, let identity = selectedRemoteIdentity,
              let path = selectedRemoteWorktreePath else { return }
        let recoveryID = UUID()
        routeRecoveryID = recoveryID
        routeRecoveryTask = Task { [weak self, sleep] in
            defer {
                if self?.routeRecoveryID == recoveryID {
                    self?.routeRecoveryTask = nil
                    self?.routeRecoveryID = nil
                }
            }
            var attempt = 0
            while !Task.isCancelled {
                await sleep(.milliseconds(min(30_000, 750 * (1 << attempt))))
                guard !Task.isCancelled, self?.routeRecoveryID == recoveryID,
                      self?.appIsVisible == true, self?.selectedRemoteIdentity == identity,
                      self?.selectedRemoteWorktreePath == path,
                      let excluded = self?.failedTerminalRouteHosts else { return }
                do {
                    let resolved = try await resolveWorktreeRoute(previous.mac, previous.worktree, excluded)
                    guard !Task.isCancelled, let self, routeRecoveryID == recoveryID,
                          selectedRemoteIdentity == identity, selectedRemoteWorktreePath == path else { return }
                    routeRecoveryTask = nil
                    routeRecoveryID = nil
                    if let pane = selectedRemotePaneSessionName,
                       let replacement = WorktreeRouteIdentity.paneSession(pane, from: previous.worktree, to: resolved.worktree) {
                        selectRemotePane(resolved.mac, worktreePath: resolved.worktree.path, sessionName: replacement, acknowledging: false)
                    } else {
                        selectRemoteWorktree(resolved.mac, worktreePath: resolved.worktree.path, acknowledging: false, opensClosedWorktree: false)
                    }
                    return
                } catch HostRouteResolver<RemoteMacIdentity>.Failure.worktreeUnavailable {
                    guard !Task.isCancelled, let self, routeRecoveryID == recoveryID,
                          selectedRemoteIdentity == identity, selectedRemoteWorktreePath == path else { return }
                    apply(RemoteMacSidebarSelectionState())
                    return
                } catch {
                    attempt = min(attempt + 1, 6)
                }
            }
        }
    }

    private func resetRemoteTerminalBackoffAfterStableStream(
        source: RemoteTerminalKey,
        terminalID: PaneSlotID
    ) {
        guard remoteTerminalRetryAttempts[source] != nil || !failedTerminalRouteHosts.isEmpty else { return }
        Task { @MainActor [weak self, sleep] in
            await sleep(.seconds(30))
            guard let self,
                  remoteTerminalSlots[source] == terminalID,
                  surfaces.hasRemoteSurface(terminalID) else { return }
            remoteTerminalRetryAttempts[source] = nil
            failedTerminalRouteHosts.removeAll()
        }
    }

    private func setRemoteSurfacesVisible(_ visible: Bool) {
        guard let identity = selectedRemoteIdentity,
              let worktreePath = selectedRemoteWorktreePath else { return }
        for (key, terminalID) in remoteTerminalSlots
        where key.identity == identity && key.worktreePath == worktreePath {
            surfaces.setVisible(visible && workspaceShows(key.sessionName, identity: identity, path: worktreePath), for: terminalID)
        }
    }

    private func destroyRemoteSurfaces(
        identity: RemoteMacIdentity,
        worktreePath: String
    ) {
        let keys = remoteTerminalKeys.filter {
            $0.identity == identity && $0.worktreePath == worktreePath
        }
        for key in keys {
            scheduledRemoteTerminalRetries[key] = nil
            remoteTerminalRetryAttempts[key] = nil
            openingRemoteTerminals[key] = nil
            if let terminalID = remoteTerminalSlots.removeValue(forKey: key) {
                surfaces.destroySurface(terminalID: terminalID)
            }
        }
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
    }

    func destroyAllRemoteSurfaces() {
        cancelRouteRecovery()
        paneMutations.reset()
        workspaceCommands = nil
        if !remoteTerminalSlots.isEmpty { objectWillChange.send() }
        for terminalID in remoteTerminalSlots.values {
            surfaces.destroySurface(terminalID: terminalID)
        }
        remoteTerminalSlots.removeAll()
        openingRemoteTerminals.removeAll()
        scheduledRemoteTerminalRetries.removeAll()
        remoteTerminalRetryAttempts.removeAll()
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
    func connectViewer(to remoteMac: RemoteMac) async throws {
        _ = try await connectFromUserSelection(to: remoteMac)
    }

    func openViewerTerminalSession(identity: RemoteMacIdentity, sessionName: String) async throws
        -> any WebSocketClient & Sendable {
        try await openTerminalSession(identity: identity, sessionName: sessionName)
    }

    func openViewerTerminalSession(identity: RemoteMacIdentity, sessionName: String, initialGrid: DisplayGrid?) async throws
        -> any WebSocketClient & Sendable {
        try await openTerminalSession(identity: identity, sessionName: sessionName, initialGrid: initialGrid)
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
        let backend = RemoteTerminalSurfaceBackend(
            client: client,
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
        if let view = handle(for: terminalID)?.view as? SurfaceNSView {
            view.configureAgentCompletion(currentWorktreePath: worktreePath, loader: agentCompletions)
        }
        return true
    }
}
