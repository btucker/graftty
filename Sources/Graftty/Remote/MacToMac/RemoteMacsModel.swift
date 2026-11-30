import Combine
import Foundation
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient

enum RemoteMacPairingSaveResult: Sendable {
    case paired(PinnedHost)
    case denied
    case failed(String)
}

@MainActor
final class RemoteMacsModel: ObservableObject {
    enum RelayError: Error, Equatable {
        case unknownPaneAlias(String)
        case unexpectedManagementResponse
    }
    enum ProjectControlError: LocalizedError {
        case unavailable, unsupportedOrder, missingRepository, host(String), unexpectedResponse
        var errorDescription: String? {
            switch self {
            case .unavailable: return "The owning host or repository is unavailable. Reconnect and try again."
            case .unsupportedOrder: return "Update Graftty on the owning host to change worktree order."
            case .missingRepository: return "The repository is no longer available on the owning host."
            case .host(let message): return message
            case .unexpectedResponse: return "The owning host returned an unexpected response."
            }
        }
    }

    @Published private(set) var savedRemoteMacs: [RemoteMac] = []
    let downstreamConnections = DownstreamHostConnections<RemoteMacIdentity>()
    private let hostRouteResolver = HostRouteResolver<RemoteMacIdentity>()
    @Published private(set) var trustedLinuxHosts: [RemoteDeviceID: PinnedHost] = [:]
    private let maintenancePins: PinnedHostStore
    private let hostSnapshotCache: HostSnapshotCache
    private let wakeableHostIDsProvider: @Sendable () -> Set<RemoteDeviceID>
    @Published private var wakeableHostIDs: Set<RemoteDeviceID> = []
    @Published private var hostSnapshots: [RemoteDeviceID: HostSnapshotCache.Snapshot] = [:]
    private var hostSnapshotSavedAt: [RemoteDeviceID: Date] = [:]
    private var linuxPinGeneration: UInt64 = 0
    @Published private(set) var discoveryCandidates: [GrafttyBonjourCandidate] = []
    @Published private(set) var worktreePanesByRemote: [RemoteMacIdentity: [WorktreePanes]] = [:]
    @Published private(set) var repositoriesByRemote:
        [RemoteMacIdentity: [RemoteRepositoryInfo]] = [:]
    @Published private(set) var notificationActivation:
        RemoteNotificationEvent?

    private let store: RemoteMacStore
    private let connectionRegistry: RemoteMacConnectionRegistry
    let relayRouter: RemoteWorktreeRelayRouter
    var onRemoteNotification: ((RemoteNotificationEvent, @escaping () -> Bool) -> Void)?
    @Published private var connectionStates: [RemoteMacIdentity: RemoteMacConnectionState] = [:]
    @Published private var paneFeedFailures: [RemoteMacIdentity: String] = [:]
    private struct PaneFeedRecovery {
        let id: UUID
        let task: Task<Void, Never>
    }
    private var paneFeedRecoveries: [RemoteMacIdentity: PaneFeedRecovery] = [:]
    private let paneFeedRetryDelay: @Sendable () async throws -> Void
    private enum ConnectionIntent: Int {
        case ordinary
        /// Something the user did needs this host, so it may wake.
        case interaction
        case selectionRecovery
        case forcedReconnect

        /// Background connections never wake a host.
        var allowsWake: Bool { self != .ordinary }

        var replacesExistingHostConnection: Bool {
            self == .selectionRecovery || self == .forcedReconnect
        }

        var disconnectsLocalConnection: Bool {
            self == .forcedReconnect
        }
    }
    private struct ConnectAttempt {
        let id: UUID
        let intent: ConnectionIntent
        let task: Task<RemoteMacConnectionRegistry.Entry, Error>
    }
    private struct PaneControlOperation {
        let id: UUID
        let task: Task<PaneControlResponse, Never>
    }
    private var connectAttemptIDs: [RemoteMacIdentity: UUID] = [:]
    private var connectAttempts: [RemoteMacIdentity: ConnectAttempt] = [:]
    private var paneControlOperations:
        [RemoteMacIdentity: PaneControlOperation] = [:]
    private var paneControlEpochs: [RemoteMacIdentity: UInt64] = [:]
    private var candidatesByIdentity: [RemoteMacIdentity: GrafttyBonjourCandidate] = [:]
    private var discoveryBrowser: RemoteMacDiscoveryBrowsing?
    private var discoveryLeaseCount = 0
    private var notificationSnapshotsPrimed: Set<RemoteMacIdentity> = []
    private var activeAttentionByRemote:
        [RemoteMacIdentity: Set<RemoteAttentionKey>] = [:]

    private struct RemoteAttentionKey: Hashable {
        let worktreeID: String
        let paneID: String?
        let text: String
        let kind: RemoteNotificationEvent.Kind
        let attentionTimestamp: Date?
    }

    init(
        store: RemoteMacStore? = nil,
        connectionRegistry: RemoteMacConnectionRegistry? = nil,
        relayRouter: RemoteWorktreeRelayRouter? = nil,
        paneFeedRetryDelay: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(1)) },
        maintenancePins: PinnedHostStore = PinnedHostStore(directory: PinnedHostStore.defaultDirectory),
        hostSnapshotCache: HostSnapshotCache = HostSnapshotCache(),
        wakeableHostIDs: (@Sendable () -> Set<RemoteDeviceID>)? = nil
    ) {
        self.store = store ?? RemoteMacStore()
        self.maintenancePins = maintenancePins
        self.hostSnapshotCache = hostSnapshotCache
        self.wakeableHostIDsProvider = wakeableHostIDs ?? {
            Set(((try? maintenancePins.list()) ?? []).filter { $0.wakeOnLAN != nil }.map(\.id))
        }
        self.paneFeedRetryDelay = paneFeedRetryDelay
        let registry = connectionRegistry ?? RemoteMacConnectionRegistry()
        self.connectionRegistry = registry
        self.relayRouter = relayRouter ?? RemoteWorktreeRelayRouter()
        registry.canReconnectFromHost = { [weak self] identity in
            guard let self else { return false }
            return self.connectionState(for: identity) == .connected
                && self.savedRemoteMacs.contains { RemoteMacIdentity($0) == identity }
        }
        registry.onReconnectFromHost = { [weak self] entry in
            guard let self else { return }
            let identity = entry.identity
            // Ordinary pane actions also enter .connecting while checking
            // a live entry. Let those checks finish without losing the
            // accepted request, but stop if the user replaces or disconnects it.
            while let pending = self.connectAttempts[identity] {
                _ = try? await pending.task.value
                guard self.connectionRegistry.isCurrentConnection(entry) else { return }
            }
            guard self.connectionRegistry.isCurrentConnection(entry),
                  self.connectionState(for: identity) == .connected,
                  let remoteMac = self.savedRemoteMacs.first(where: { RemoteMacIdentity($0) == identity }) else { return }
            _ = self.beginReconnect(to: remoteMac)
        }
        registry.onTailcatEndpointLearned = { [weak self] identity in
            self?.useTailcat(for: identity)
        }
        registry.onPaneSnapshot = { [weak self] identity, snapshot in
            self?.applyPaneSnapshot(snapshot, from: identity)
        }
        registry.onPaneFeedFailure = { [weak self] identity, reason in
            self?.recoverPaneFeed(identity: identity, reason: reason)
        }
        registry.onConnectionStateChange = { [weak self] identity, state in
            guard let self else { return }
            // A host-key mismatch is classified from the typed SSH error in
            // `connect(to:)`. Its transport also publishes a generic terminal
            // state, sometimes before and sometimes after that error arrives.
            // Once classified, no generic callback may erase the actionable
            // trust state.
            guard self.connectionStates[identity] != .needsPairing else {
                self.stopPaneFeedRecovery(identity: identity)
                self.invalidatePaneControlQueue(for: identity)
                self.worktreePanesByRemote[identity] = nil
                self.repositoriesByRemote[identity] = nil
                self.resetNotificationSnapshot(for: identity)
                self.refreshRelayRoutes()
                return
            }
            switch state {
            case .failed:
                self.connectionStates[identity] = .failed
            case .closed:
                self.connectionStates[identity] = .offline
            case .idle, .connecting, .connected:
                return
            }
            self.stopPaneFeedRecovery(identity: identity)
            self.invalidatePaneControlQueue(for: identity)
            self.worktreePanesByRemote[identity] = nil
            self.repositoriesByRemote[identity] = nil
            self.resetNotificationSnapshot(for: identity)
            self.refreshRelayRoutes()
        }
    }

    func setTeamRouter(_ router: RemoteTeamRouter) {
        connectionRegistry.teamRouter = router
    }

    func loadSavedRemotes() async {
        await store.loadIfNeeded()
        let pins = maintenancePins
        let pinGeneration = linuxPinGeneration
        let hosts = await Task.detached { (try? pins.list()) ?? [] }.value
        if linuxPinGeneration == pinGeneration {
            trustedLinuxHosts = Dictionary(hosts.filter { $0.kind == .linux }.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            linuxPinGeneration &+= 1
        }
        savedRemoteMacs = store.remoteMacs
        await refreshWakeableHostIDs()
        let savedIDs = Set(savedRemoteMacs.map(\.id))
        for id in hostSnapshots.keys where !savedIDs.contains(id) {
            hostSnapshots[id] = nil
            hostSnapshotSavedAt[id] = nil
            hostSnapshotCache.remove(hostID: id)
        }
        for remoteMac in savedRemoteMacs where hostSnapshots[remoteMac.id] == nil && wakeableHostIDs.contains(remoteMac.id) {
            hostSnapshots[remoteMac.id] = hostSnapshotCache.load(hostID: remoteMac.id)
        }
        for remoteMac in savedRemoteMacs {
            let identity = RemoteMacIdentity(remoteMac)
            if let candidate = candidatesByIdentity[identity] {
                let refreshed = GrafttyBonjourBrowser.remoteMac(
                    from: candidate,
                    existing: remoteMac
                )
                if refreshed != remoteMac {
                    do {
                        try store.add(refreshed)
                    } catch {
                        NSLog(
                            "[Graftty] failed to reconcile discovered remote Mac after load: %@",
                            String(describing: error)
                        )
                    }
                }
                markDiscoveredIfIdle(identity)
            } else {
                connectionStates[identity] = connectionStates[identity] ?? .offline
            }
        }
        savedRemoteMacs = store.remoteMacs
    }

    func mcpConnection(for peer: RemoteMacConnectionSummary.ID) async throws -> (any MCPHostLink)? {
        try await connectionRegistry.mcpConnection(for: .init(id: peer.deviceID, fingerprint: peer.fingerprint))
    }

    func paneFeedFailure(for identity: RemoteMacIdentity) -> String? { paneFeedFailures[identity] }

    private func recoverPaneFeed(identity: RemoteMacIdentity, reason: String) {
        paneFeedFailures[identity] = reason
        refreshRelayRoutes()
        guard paneFeedRecoveries[identity] == nil else { return }
        let id = UUID()
        let registry = connectionRegistry
        let retryDelay = paneFeedRetryDelay
        let task = Task { @MainActor [weak self] in
            defer {
                if self?.paneFeedRecoveries[identity]?.id == id { self?.paneFeedRecoveries[identity] = nil }
            }
            while !Task.isCancelled {
                do { try await retryDelay() } catch { return }
                guard self?.paneFeedRecoveries[identity]?.id == id,
                      self?.paneFeedFailures[identity] != nil else { return }
                do {
                    try await registry.renewPaneFeed(identity: identity)
                    if self?.paneFeedFailures[identity] == nil { return }
                } catch {
                    guard !Task.isCancelled, self?.paneFeedRecoveries[identity]?.id == id else { return }
                    self?.paneFeedFailures[identity] = String(describing: error)
                }
            }
        }
        paneFeedRecoveries[identity] = PaneFeedRecovery(id: id, task: task)
    }

    private func stopPaneFeedRecovery(identity: RemoteMacIdentity) {
        paneFeedRecoveries.removeValue(forKey: identity)?.task.cancel()
        paneFeedFailures[identity] = nil
    }

    deinit { for recovery in paneFeedRecoveries.values { recovery.task.cancel() } }

    func connectionState(for identity: RemoteMacIdentity) -> RemoteMacConnectionState {
        connectionStates[identity] ?? .offline
    }

    func transferSkills(on host: RemoteMacConnectionSummary.ID, request: RemoteSkillTransferRequest) async -> ResponseMessage {
        await loadSavedRemotes()
        let identity = RemoteMacIdentity(id: host.deviceID, fingerprint: host.fingerprint)
        guard savedRemoteMacs.contains(where: { RemoteMacIdentity($0) == identity }), connectionState(for: identity) == .connected else {
            return .error("Skill destination identity is unavailable or disconnected.")
        }
        do {
            switch try await sendWorktreeManagement(identity: identity, request: .agentSkills(request)) {
            case .agentSkills(let status): return .agentSkills(status)
            case .error(_, let message, _, _): return .error(message)
            default: return .error("Host returned an unexpected skill transfer response; update both hosts.")
            }
        } catch { return .error("Skill transfer reply unavailable; retry with the same snapshot and operation UUID. \(error)") }
    }

    func place(on host: RemoteMacConnectionSummary.ID, request: HostPlacementRequest) async -> ResponseMessage {
        await loadSavedRemotes()
        let identity = RemoteMacIdentity(id: host.deviceID, fingerprint: host.fingerprint)
        guard savedRemoteMacs.contains(where: { RemoteMacIdentity($0) == identity }), connectionState(for: identity) == .connected else {
            return .error("Placement host identity is unavailable or disconnected.")
        }
        do {
            switch try await sendWorktreeManagement(identity: identity, request: .placement(request)) {
            case .placement(let record): return .placement(record)
            case .error(_, let message, _, _): return .error(message)
            default: return .error("Host returned an unexpected placement response.")
            }
        } catch { return .error("Placement reply unavailable; query the same operation UUID before retrying. \(error)") }
    }

    func remoteMacConnectionSummaries() async
        -> [RemoteMacConnectionSummary] {
        await loadSavedRemotes()
        var summaries: [RemoteMacConnectionSummary] = []
        for remoteMac in savedRemoteMacs {
            let identity = RemoteMacIdentity(remoteMac)
            let observation = await connectionRegistry.resourceObservation(for: identity)
            let state = connectionState(for: identity)
            summaries.append(RemoteMacConnectionSummary(
                deviceID: remoteMac.id, fingerprint: remoteMac.fingerprint, label: remoteMac.label,
                lastKnownHost: remoteMac.lastKnownBaseURL?.host,
                state: RemoteMacConnectionSummary.State(state), resourceObservation: observation))
        }
        return summaries
    }

    func reconnectRemoteMac(target: String) async -> ResponseMessage {
        await loadSavedRemotes()
        let idMatches = savedRemoteMacs.filter { $0.id.value == target }
        let matches = idMatches.isEmpty
            ? savedRemoteMacs.filter { $0.label == target }
            : idMatches
        guard !matches.isEmpty else {
            return .error(
                "Unknown Remote Host '\(target)'. Use a saved name or device ID from the Remote Hosts sidebar."
            )
        }
        guard matches.count == 1 else {
            let choices = matches.map { "\($0.label): \($0.id.value)" }.joined(separator: ", ")
            return .error("Ambiguous Remote Mac '\(target)'; use a unique device ID or name: \(choices)")
        }
        let remoteMac = matches[0]
        switch await reconnectRemoteMac(deviceID: remoteMac.id, fingerprint: remoteMac.fingerprint) {
        case .ok:
            return .ok
        case .error(_, let message, _, _):
            return .error(message)
        default:
            return .error("Unexpected response to Remote Mac reconnect")
        }
    }

    func reconnectRemoteMac(
        deviceID: RemoteDeviceID,
        fingerprint: RemoteIdentityFingerprint
    ) async -> WorktreeManagementResponse {
        await loadSavedRemotes()
        guard let remoteMac = savedRemoteMacs.first(where: {
            $0.id == deviceID && $0.fingerprint == fingerprint
        }) else {
            return .error(
                code: "not-found",
                message: "This Remote Mac is no longer saved on the connected Mac.",
                forceAllowed: false,
                shortStatus: nil
            )
        }

        return beginReconnect(to: remoteMac)
    }

    private func beginReconnect(to remoteMac: RemoteMac) -> WorktreeManagementResponse {
        let identity = RemoteMacIdentity(remoteMac)
        switch connectionState(for: identity) {
        case .needsPairing:
            return .error(
                code: "pairing-required",
                message: "Pair \(remoteMac.label) again on the connected Mac.",
                forceAllowed: false,
                shortStatus: nil
            )
        case .offline, .discovered, .connecting, .connected, .failed:
            prepareForExplicitReconnect(identity: identity)
        }

        let attempt = connectionTask(
            to: remoteMac,
            intent: .forcedReconnect
        )
        Task {
            do {
                _ = try await attempt.value
            } catch is CancellationError {
                return
            } catch {
                NSLog(
                    "[Graftty] requested reconnect to %@ failed: %@",
                    remoteMac.label,
                    String(describing: error)
                )
            }
        }
        return .ok
    }

    @discardableResult
    func connect(to remoteMac: RemoteMac, allowsWake: Bool = false) async throws -> RemoteMacConnectionRegistry.Entry {
        try await connectionTask(to: remoteMac, intent: allowsWake ? .interaction : .ordinary).value
    }

    func reconnectAfterMaintenance(_ remote: RemoteMac) async throws {
        let identity = RemoteMacIdentity(remote)
        guard savedRemoteMacs.contains(where: { RemoteMacIdentity($0) == identity }),
              connectionState(for: identity) != .needsPairing else {
            throw LinuxHostSetupError.invalidPlan("This host's saved pairing changed during maintenance.")
        }
        prepareForExplicitReconnect(identity: identity)
        let attempt = connectionTask(to: remote, intent: .forcedReconnect)
        _ = try await withTaskCancellationHandler {
            try await attempt.value
        } onCancel: { attempt.cancel() }
        try Task.checkCancellation()
    }

    @discardableResult
    func connectFromUserSelection(
        to remoteMac: RemoteMac
    ) async throws -> RemoteMacConnectionRegistry.Entry {
        try await connectionTask(
            to: remoteMac,
            intent: .selectionRecovery
        ).value
    }

    private func connectionTask(
        to remoteMac: RemoteMac,
        intent: ConnectionIntent = .ordinary
    ) -> Task<RemoteMacConnectionRegistry.Entry, Error> {
        let identity = RemoteMacIdentity(remoteMac)
        var supersededAttempt: ConnectAttempt?
        if let pending = connectAttempts[identity] {
            if intent.rawValue > pending.intent.rawValue {
                supersededAttempt = pending
            } else {
                return pending.task
            }
        }
        let attemptID = UUID()
        connectAttemptIDs[identity] = attemptID
        connectionStates[identity] = .connecting
        let registry = connectionRegistry
        let attemptToSupersede = supersededAttempt
        let task = Task { @MainActor [weak self] in
            guard let self else { throw CancellationError() }
            do {
                if let attemptToSupersede {
                    attemptToSupersede.task.cancel()
                }
                if intent.disconnectsLocalConnection {
                    await registry.disconnectAndWait(identity: identity)
                }
                try Task.checkCancellation()
                guard self.connectAttemptIDs[identity] == attemptID else {
                    throw CancellationError()
                }
                return try await self.performConnect(
                    to: remoteMac,
                    identity: identity,
                    attemptID: attemptID,
                    replacingExistingHostConnection:
                        intent.replacesExistingHostConnection,
                    allowsWake: intent.allowsWake
                )
            } catch {
                // Teardown can suspend and be cancelled before performConnect
                // owns cleanup. Clear only this attempt, never its successor.
                if self.connectAttemptIDs[identity] == attemptID {
                    self.connectAttemptIDs[identity] = nil
                    if self.connectAttempts[identity]?.id == attemptID { self.connectAttempts[identity] = nil }
                    self.connectionStates[identity] = error is CancellationError ? .offline : .failed
                }
                throw error
            }
        }
        connectAttempts[identity] = ConnectAttempt(
            id: attemptID,
            intent: intent,
            task: task
        )
        return task
    }

    private func refreshWakeableHostIDs() async {
        let provider = wakeableHostIDsProvider
        let hostIDs = await Task.detached { provider() }.value
        if wakeableHostIDs != hostIDs { wakeableHostIDs = hostIDs }
    }

    private func prepareForExplicitReconnect(identity: RemoteMacIdentity) {
        stopPaneFeedRecovery(identity: identity)
        invalidatePaneControlQueue(for: identity)
        worktreePanesByRemote[identity] = nil
        repositoriesByRemote[identity] = nil
        resetNotificationSnapshot(for: identity)
        refreshRelayRoutes()
    }

    private func performConnect(
        to remoteMac: RemoteMac,
        identity: RemoteMacIdentity,
        attemptID: UUID,
        replacingExistingHostConnection: Bool,
        allowsWake: Bool
    ) async throws -> RemoteMacConnectionRegistry.Entry {
        do {
            let entry = try await connectionRegistry.connect(
                to: remoteMac,
                replacingExistingHostConnection: replacingExistingHostConnection,
                allowsWake: allowsWake
            )
            try Task.checkCancellation()
            guard connectAttemptIDs[identity] == attemptID else {
                throw CancellationError()
            }
            connectAttemptIDs[identity] = nil
            if connectAttempts[identity]?.id == attemptID {
                connectAttempts[identity] = nil
            }
            connectionStates[identity] = .connected
            // The panes channel publishes an initial snapshot through
            // `onPaneSnapshot`. Reading `store.current` here races that first
            // frame: an empty default can incorrectly prime notification
            // state, then replay durable attention when the real first frame
            // arrives.
            // A host signs its wake details during the dial, so a host paired
            // moments ago can already sleep and keep its rows.
            await refreshWakeableHostIDs()
            return entry
        } catch {
            let requiresPairing = Self.requiresPairing(after: error)
            let attemptIsCurrent = connectAttemptIDs[identity] == attemptID
            let terminalCallbackFinishedAttempt = requiresPairing
                && connectAttemptIDs[identity] == nil
                && connectionStates[identity] == .failed
            if attemptIsCurrent || terminalCallbackFinishedAttempt {
                connectAttemptIDs[identity] = nil
                connectionStates[identity] = requiresPairing ? .needsPairing : .failed
                worktreePanesByRemote[identity] = nil
                repositoriesByRemote[identity] = nil
                resetNotificationSnapshot(for: identity)
                refreshRelayRoutes()
            }
            if connectAttempts[identity]?.id == attemptID {
                connectAttempts[identity] = nil
            }
            throw error
        }
    }

    func disconnect(identity: RemoteMacIdentity) {
        stopPaneFeedRecovery(identity: identity)
        connectAttemptIDs[identity] = nil
        connectAttempts.removeValue(forKey: identity)?.task.cancel()
        invalidatePaneControlQueue(for: identity)
        connectionRegistry.disconnect(identity: identity)
        connectionStates[identity] = .offline
        worktreePanesByRemote[identity] = nil
        repositoriesByRemote[identity] = nil
        resetNotificationSnapshot(for: identity)
        refreshRelayRoutes()
    }

    func activateRemoteNotification(_ event: RemoteNotificationEvent) {
        notificationActivation = event
    }

    func consumeRemoteNotificationActivation() {
        notificationActivation = nil
    }

    func openTerminalSession(
        identity: RemoteMacIdentity,
        sessionName: String,
        preferPaged: Bool = MacPagedTerminalRenderer.isSupported,
        initialGrid: DisplayGrid? = nil
    ) async throws -> any WebSocketClient & Sendable {
        try await connectionRegistry.openTerminalSession(
            identity: identity,
            sessionName: sessionName,
            preferPaged: preferPaged,
            initialGrid: initialGrid
        )
    }

    func forwardedPortURL(on remoteMac: RemoteMac, worktreePath: String,
                          sessionName: String, binding: PortBinding) async throws -> URL {
        let identity = RemoteMacIdentity(remoteMac)
        guard let worktree = worktreePanesByRemote[identity]?.first(where: { $0.path == worktreePath }) else {
            throw RemoteWorktreePortTarget.Failure.unavailable
        }
        let target = try RemoteWorktreePortTarget(worktree: worktree, sessionName: sessionName, binding: binding)
        return try await connectionRegistry.forwardedURL(identity: identity, host: target.host, port: target.port)
    }

    func sendPaneControl(
        on remoteMac: RemoteMac,
        request: PaneControlRequest
    ) async -> PaneControlResponse {
        await queuePaneControl(on: remoteMac, request: request).value
    }

    /// Enqueue synchronously on the main actor before any connection await.
    /// UI callers use the returned task so back-to-back pane commands retain
    /// the order in which their actions were dispatched.
    func queuePaneControl(
        on remoteMac: RemoteMac,
        request: PaneControlRequest
    ) -> Task<PaneControlResponse, Never> {
        enqueuePaneControl(
            identity: RemoteMacIdentity(remoteMac),
            request: request,
            connecting: remoteMac
        )
    }

    func sendRelayedPaneControl(
        _ request: PaneControlRequest
    ) async -> PaneControlResponse? {
        let translated: PaneControlRequest
        let identity: RemoteMacIdentity
        var splitWorktreePath: String?
        switch request {
        case .split(let target, let direction):
            guard let route = relayRouter.resolvePane(target) else { return nil }
            identity = route.identity
            splitWorktreePath = route.worktreePath
            translated = .split(target: route.sessionName, direction: direction)
        case .close(let target):
            guard let route = relayRouter.resolvePane(target) else { return nil }
            identity = route.identity
            translated = .close(target: route.sessionName)
        case .swap(let source, let target):
            guard let sourceRoute = relayRouter.resolvePane(source),
                  let targetRoute = relayRouter.resolvePane(target),
                  sourceRoute.identity == targetRoute.identity,
                  sourceRoute.worktreePath == targetRoute.worktreePath else {
                return nil
            }
            identity = sourceRoute.identity
            translated = .swap(
                source: sourceRoute.sessionName,
                target: targetRoute.sessionName
            )
        case .equalize(let target):
            guard let route = relayRouter.resolvePane(target) else { return nil }
            identity = route.identity
            translated = .equalize(target: route.sessionName)
        case .resize(let target, let direction, let amount, let viewportExtent):
            guard let route = relayRouter.resolvePane(target) else { return nil }
            identity = route.identity
            translated = .resize(
                target: route.sessionName,
                direction: direction,
                amount: amount,
                viewportExtent: viewportExtent
            )
        }
        let response = await enqueuePaneControl(
            identity: identity,
            request: translated,
            connecting: nil
        ).value
        guard case .splitCreated(let sessionName) = response,
              let splitWorktreePath else {
            return response
        }
        return .splitCreated(sessionName: relayRouter.registerCreatedPane(
            identity: identity,
            worktreePath: splitWorktreePath,
            sessionName: sessionName
        ))
    }

    private func enqueuePaneControl(
        identity: RemoteMacIdentity,
        request: PaneControlRequest,
        connecting remoteMac: RemoteMac?
    ) -> Task<PaneControlResponse, Never> {
        let preceding = paneControlOperations[identity]?.task
        let operationID = UUID()
        let epoch = paneControlEpochs[identity, default: 0]
        let registry = connectionRegistry
        let task = Task { @MainActor [weak self] in
            guard let self else {
                return PaneControlResponse.error(
                    code: "cancelled",
                    message: "pane command was cancelled"
                )
            }
            defer {
                if self.paneControlOperations[identity]?.id == operationID {
                    self.paneControlOperations[identity] = nil
                }
            }
            if let preceding {
                _ = await preceding.value
            }
            guard !Task.isCancelled,
                  self.paneControlEpochs[identity, default: 0] == epoch else {
                return PaneControlResponse.error(
                    code: "cancelled",
                    message: "pane command was cancelled"
                )
            }
            if let remoteMac {
                do {
                    // Pane input is the user acting on this host.
                    _ = try await self.connect(to: remoteMac, allowsWake: true)
                } catch {
                    guard !Task.isCancelled,
                          self.paneControlEpochs[identity, default: 0]
                            == epoch else {
                        return .error(
                            code: "cancelled",
                            message: "pane command was cancelled"
                        )
                    }
                    return .error(
                        code: "downstream-unavailable",
                        message: String(describing: error)
                    )
                }
                guard !Task.isCancelled,
                      self.paneControlEpochs[identity, default: 0] == epoch else {
                    return PaneControlResponse.error(
                        code: "cancelled",
                        message: "pane command was cancelled"
                    )
                }
            }
            do {
                let response = try await registry.sendPaneControl(
                    identity: identity,
                    request: request
                )
                guard self.paneControlEpochs[identity, default: 0] == epoch else {
                    return .error(
                        code: "cancelled",
                        message: "pane command was cancelled"
                    )
                }
                return response
            } catch {
                guard !Task.isCancelled,
                      self.paneControlEpochs[identity, default: 0] == epoch else {
                    return .error(
                        code: "cancelled",
                        message: "pane command was cancelled"
                    )
                }
                return .error(
                    code: "downstream-unavailable",
                    message: String(describing: error)
                )
            }
        }
        paneControlOperations[identity] = PaneControlOperation(
            id: operationID,
            task: task
        )
        return task
    }

    private func invalidatePaneControlQueue(for identity: RemoteMacIdentity) {
        paneControlEpochs[identity, default: 0] &+= 1
        paneControlOperations.removeValue(forKey: identity)?.task.cancel()
    }

    func sendWorktreeManagement(
        identity: RemoteMacIdentity,
        request: WorktreeManagementRequest
    ) async throws -> WorktreeManagementResponse {
        try await connectionRegistry.sendWorktreeManagement(
            identity: identity,
            request: request
        )
    }

    func agentChatConnection(
        identity: RemoteMacIdentity, worktreePath: String, agentID: String
    ) -> AgentChatConnection {
        connectionRegistry.agentChatConnection(identity: identity, worktreePath: worktreePath, agentID: agentID)
    }

    func repositories(on remoteMac: RemoteMac, includeRelayed: Bool = false) async throws
        -> [RemoteRepositoryInfo] {
        _ = try await connect(to: remoteMac)
        let response = try await sendWorktreeManagement(
            identity: RemoteMacIdentity(remoteMac),
            request: .listRepositories
        )
        guard case .repositories(let repositories) = response else {
            if case .error(_, let message, _, _) = response { throw ProjectControlError.host(message) }
            throw ProjectControlError.unexpectedResponse
        }
        return repositories.filter { ($0.origin?.relayDepth ?? 0) <= (includeRelayed ? 1 : 0) }
    }

    /// Resolve management aliases before comparing raw repository IDs. The
    /// pinned identity must still match the saved host and be connected.
    func editableRepositoryTarget(for project: SidebarProject) -> RelayedRepositoryTarget? {
        guard project.isAvailable, project.supportsWorktreeEditing == true,
              let route = relayRouter.resolveRepository(project.repositoryID),
              project.owner?.deviceID == (route.downstreamOwnerID ?? route.identity.id),
              savedRemoteMacs.contains(where: { RemoteMacIdentity($0) == route.identity }),
              connectionState(for: route.identity) == .connected else { return nil }
        return route
    }

    func addWorktreeRepository(for project: SidebarProject) async throws -> (RemoteMac, RemoteRepositoryInfo) {
        guard let route = editableRepositoryTarget(for: project),
              let mac = savedRemoteMacs.first(where: { RemoteMacIdentity($0) == route.identity }) else {
            throw ProjectControlError.unavailable
        }
        // Capture the owner and repository before suspension. A selection
        // change must not retarget the sheet to a different project.
        let repositories = try await refreshRepositories(on: mac, includeRelayed: route.downstreamOwnerID != nil)
        guard savedRemoteMacs.contains(where: { RemoteMacIdentity($0) == route.identity }),
              connectionState(for: route.identity) == .connected else { throw ProjectControlError.unavailable }
        guard let repository = repositories.first(where: { $0.id == route.repositoryID }) else {
            throw ProjectControlError.missingRepository
        }
        return (mac, repository)
    }

    func setProjectRank(_ rank: String, changedAt: Double, for project: SidebarProject) async throws {
        guard let route = relayRouter.resolveRepository(project.repositoryID) else { throw ProjectControlError.unavailable }
        try expectOK(await sendWorktreeManagement(identity: route.identity,
            request: .setProjectRank(repositoryID: route.repositoryID, rank: rank, changedAt: changedAt)))
    }

    func setPinnedRank(_ rank: String, worktree: WorktreePanes, on remoteMac: RemoteMac) async throws {
        guard let repositoryID = worktree.repositoryID else { throw ProjectControlError.unavailable }
        try expectOK(await sendWorktreeManagement(identity: RemoteMacIdentity(remoteMac),
            request: .setPinnedRank(repositoryID: repositoryID, worktreeID: worktree.path, rank: rank)))
    }

    /// A row on an older host, which has no rank to write.
    func moveWorktree(_ source: WorktreePanes, relativeTo target: WorktreePanes, after: Bool, on remoteMac: RemoteMac) async throws {
        guard let repositoryID = source.repositoryID else { throw ProjectControlError.unavailable }
        try expectOK(await sendWorktreeManagement(identity: RemoteMacIdentity(remoteMac),
            request: .moveWorktree(repositoryID: repositoryID, worktreeID: source.path, relativeTo: target.path, after: after)))
    }

    private func expectOK(_ response: WorktreeManagementResponse) throws {
        switch response {
        case .ok: return
        case .error(_, let message, _, _): throw ProjectControlError.host(message)
        default: throw ProjectControlError.unexpectedResponse
        }
    }

    @discardableResult
    func refreshRepositories(on remoteMac: RemoteMac, includeRelayed: Bool = false) async throws
        -> [RemoteRepositoryInfo] {
        let repositories = try await repositories(on: remoteMac, includeRelayed: includeRelayed)
        repositoriesByRemote[RemoteMacIdentity(remoteMac)] = repositories
        return repositories
    }

    func createWorktree(
        on remoteMac: RemoteMac,
        repositoryID: String,
        worktreeName: String,
        branch: BranchSelection,
        agent: WorktreeAgentConfiguration = .init()
    ) async -> WorktreeManagementResponse {
        let existingSource: RemoteRepositoryInfo.Branch.Source?
        switch branch {
        case .createNew:
            existingSource = nil
        case .useExisting(_, let source):
            switch source {
            case .local:
                existingSource = .local
            case .remoteOnly:
                existingSource = .remoteOnly
            }
        }
        let response = await forwardManagement(
            identity: RemoteMacIdentity(remoteMac),
            request: .create(
                repositoryID: repositoryID,
                worktreeName: worktreeName,
                branchName: branch.branchName,
                existingSource: existingSource,
                agent: agent
            )
        )
        _ = try? await refreshRepositories(on: remoteMac)
        return response
    }

    func deleteWorktree(
        on remoteMac: RemoteMac,
        worktreePath: String,
        force: Bool
    ) async -> WorktreeManagementResponse {
        let identity = RemoteMacIdentity(remoteMac)
        // A sleeping host's rows stay listed, and removing one needs that host.
        if connectionState(for: identity) != .connected {
            do {
                _ = try await connect(to: remoteMac, allowsWake: true)
            } catch {
                return Self.downstreamManagementError(error)
            }
        }
        let response = await forwardManagement(
            identity: identity,
            request: .delete(worktreeID: worktreePath, force: force)
        )
        if case .deleted = response {
            removeCachedWorktree(path: worktreePath, from: identity)
        }
        return response
    }

    func openWorktree(
        on remoteMac: RemoteMac,
        worktreePath: String
    ) async -> WorktreeManagementResponse {
        do {
            _ = try await connectFromUserSelection(to: remoteMac)
            return try await sendWorktreeManagement(
                identity: RemoteMacIdentity(remoteMac),
                request: .open(worktreeID: worktreePath)
            )
        } catch {
            return Self.downstreamManagementError(error)
        }
    }

    func pullDefaultBranch(
        on remoteMac: RemoteMac,
        repositoryID: String
    ) async -> WorktreeManagementResponse {
        let response = await forwardManagement(
            identity: RemoteMacIdentity(remoteMac),
            request: .pullDefaultBranch(repositoryID: repositoryID)
        )
        _ = try? await refreshRepositories(on: remoteMac)
        return response
    }

    /// Viewing remote content acknowledges only exact notification occurrences.
    /// Broad legacy acknowledgements would also retire stopped-agent requests.
    func acknowledgeViewedAttention(
        on remoteMac: RemoteMac,
        worktreePath: String,
        paneSessionName: String? = nil
    ) async {
        let identity = RemoteMacIdentity(remoteMac)
        guard let worktree = worktreePanesByRemote[identity]?.first(where: { $0.path == worktreePath }),
              await sidebarSnapshot(for: remoteMac)?.projects
                .first(where: { $0.id == SidebarProjection.projectID(worktree) })?.supportsWorktreeEditing == true else { return }
        for item in SidebarProjection.activity([worktree]) {
            guard paneSessionName == nil || item.paneID == paneSessionName,
                  let request = SidebarInteractionPolicy.acknowledgementOnOpen(for: item, supportsExactAcknowledgement: true) else { continue }
            _ = await forwardManagement(identity: identity, request: request)
        }
    }

    /// STATE-2.13: leaving a remote worktree retires its finished turn on the
    /// Mac that owns it, so every client stops showing it.
    func acknowledgeLeftFinishedTurn(on remoteMac: RemoteMac, worktreePath: String) async {
        let identity = RemoteMacIdentity(remoteMac)
        guard let worktree = worktreePanesByRemote[identity]?.first(where: { $0.path == worktreePath }),
              await sidebarSnapshot(for: remoteMac)?.projects
                .first(where: { $0.id == SidebarProjection.projectID(worktree) })?.supportsWorktreeEditing == true else { return }
        for item in SidebarProjection.activity([worktree]) {
            guard let request = SidebarInteractionPolicy.acknowledgementOnLeave(for: item, supportsExactAcknowledgement: true) else { continue }
            _ = await forwardManagement(identity: identity, request: request)
        }
    }

    struct SidebarRelaySnapshot {
        var projects: [SidebarProject] = []
        var authoritativeOwnerIDs: Set<RemoteDeviceID> = []
        var worktrees: [WorktreePanes] = []
    }

    /// Contents and removal authority come from the same per-owner read. A
    /// first frame arriving later must not turn an earlier empty read into an
    /// authoritative deletion of that owner's cached projects and order.
    func sidebarRelaySnapshot(includeRelayed: Bool = false) async -> SidebarRelaySnapshot {
        var result = SidebarRelaySnapshot()
        var snapshots: [RemoteMacIdentity: [WorktreePanes]] = [:]
        for mac in savedRemoteMacs where connectionState(for: RemoteMacIdentity(mac)) == .connected
            && paneFeedFailures[RemoteMacIdentity(mac)] == nil {
            let identity = RemoteMacIdentity(mac)
            let frame = await connectionRegistry.panesSnapshot(for: identity)
            guard connectionState(for: identity) == .connected, paneFeedFailures[identity] == nil,
                  savedRemoteMacs.contains(where: { RemoteMacIdentity($0) == identity }) else { continue }
            let rows: [WorktreePanes]
            let sidebar: SidebarSnapshot?
            if case .snapshot(let worktrees, let metadata) = frame {
                rows = worktrees.map { RemoteWorktreeRelayRouter.normalizingSidebarIdentity($0, ownerID: mac.id, ownerLabel: mac.label) }
                sidebar = metadata
            } else {
                rows = worktreePanesByRemote[identity] ?? []
                sidebar = nil
            }
            snapshots[identity] = rows
            let projects = sidebar?.projects ?? SidebarProjection.projects(rows)
            let promoted = relayRouter.promoteProjects(projects, from: mac, includeRelayed: includeRelayed)
            result.projects += promoted
            rememberSnapshot(of: mac, projects: promoted.filter { $0.owner?.deviceID == mac.id }, rows: rows.filter { ($0.origin?.relayDepth ?? 0) == 0 })
            if sidebar != nil {
                result.authoritativeOwnerIDs.insert(mac.id)
                if includeRelayed { result.authoritativeOwnerIDs.formUnion(promoted.filter(\.isAvailable).compactMap { $0.owner?.deviceID }) }
            }
        }
        result.worktrees = relayRouter.promotedWorktrees(snapshots: snapshots, remoteMacs: savedRemoteMacs, includeRelayed: includeRelayed)
        if includeRelayed {
            result.projects = preferredProjectRoutes(result.projects)
            result.worktrees = MergedWorktreeList.deduplicated(result.worktrees)
        }
        return result
    }

    private func preferredProjectRoutes(_ projects: [SidebarProject]) -> [SidebarProject] {
        var best: [String: SidebarProject] = [:]
        var order: [String] = []
        for project in projects {
            guard let previous = best[project.id] else {
                best[project.id] = project
                order.append(project.id)
                continue
            }
            if (project.isAvailable && !previous.isAvailable)
                || (project.isAvailable == previous.isAvailable && (project.owner?.relayDepth ?? 0) < (previous.owner?.relayDepth ?? 0)) {
                best[project.id] = project
            }
        }
        return order.compactMap { best[$0] }
    }

    struct SleepingSnapshot {
        var hostIDs: Set<RemoteDeviceID> = []
        var projects: [SidebarProject] = []
        var rows: [WorktreePanes] = []
    }

    /// The last report from each unreachable host that can be woken. Its rows
    /// have to stay visible, or there would be nothing to open to wake it.
    /// Deliberately separate from `worktreePanesByRemote`, so they're never relayed.
    func sleepingSnapshot() -> SleepingSnapshot {
        let liveRelayedHostIDs = Set(healthyWorktreeSnapshots.flatMap { identity, rows -> [RemoteDeviceID] in
            guard connectionState(for: identity) == .connected else { return [] }
            return rows.compactMap { $0.origin?.deviceID }
        })
        var result = SleepingSnapshot()
        for mac in savedRemoteMacs where wakeableHostIDs.contains(mac.id) {
            guard connectionState(for: RemoteMacIdentity(mac)) != .connected,
                  !liveRelayedHostIDs.contains(mac.id),
                  let snapshot = hostSnapshots[mac.id] else { continue }
            let origin = WorktreeOrigin(deviceID: mac.id, deviceLabel: mac.label, relayDepth: 0)
            result.hostIDs.insert(mac.id)
            result.rows += snapshot.rows.map { $0.with(origin: origin) }
            result.projects += snapshot.projects.map { project in
                var project = project
                project.isAvailable = false
                project.owner = WorktreeOrigin(deviceID: mac.id, deviceLabel: mac.label, relayDepth: 1)
                return project
            }
        }
        return result
    }

    /// Connects for something the user asked of this host, sending a wake if
    /// it has wake details, and registers the routes its project rows use.
    func wake(_ remoteMac: RemoteMac) async throws {
        _ = try await connect(to: remoteMac, allowsWake: true)
        _ = await sidebarRelaySnapshot()
    }

    /// Reports arrive often, and sleeping rows only need to be roughly current.
    private func rememberSnapshot(of mac: RemoteMac, projects: [SidebarProject], rows: [WorktreePanes]) {
        guard wakeableHostIDs.contains(mac.id) else { return }
        let snapshot = HostSnapshotCache.Snapshot(projects: projects, rows: rows)
        guard hostSnapshots[mac.id] != snapshot else { return }
        hostSnapshots[mac.id] = snapshot
        let now = Date()
        guard now.timeIntervalSince(hostSnapshotSavedAt[mac.id] ?? .distantPast) > 30 else { return }
        hostSnapshotSavedAt[mac.id] = now
        let cache = hostSnapshotCache
        Task.detached(priority: .utility) { try? cache.save(hostID: mac.id, projects: projects, rows: rows) }
    }

    func notificationProjectIdentity(for event: RemoteNotificationEvent) async -> (SidebarProject, Data?)? {
        guard let fallback = event.identityProject else { return nil }
        guard let mac = savedRemoteMacs.first(where: { mac in
            event.originFingerprint == RemoteMacIdentity(mac).fingerprint
        }) else { return (fallback, nil) }
        let snapshot = await sidebarSnapshot(for: mac)
        var project = snapshot?.projects.first { $0.id == fallback.id } ?? fallback
        for _ in 0..<2 {
            guard let revision = project.iconRevision else { return (project, nil) }
            let response = try? await sendWorktreeManagement(identity: RemoteMacIdentity(mac),
                request: .projectIcon(repositoryID: project.repositoryID, revision: revision))
            let current = await sidebarSnapshot(for: mac)?.projects.first { $0.id == fallback.id } ?? project
            project = current
            if current.iconRevision != revision { continue }
            if case .icon(let data) = response { return (current, data.flatMap { PNGThumbnail.projectIcon($0, revision: revision) }) }
            return (current, nil)
        }
        return (project, nil)
    }

    func sidebarSnapshot(for mac: RemoteMac) async -> SidebarSnapshot? {
        await connectionRegistry.sidebarSnapshot(for: RemoteMacIdentity(mac))
    }

    func promotedRepositoriesForRelay() async -> [RemoteRepositoryInfo] {
        var promoted: [RemoteRepositoryInfo] = []
        for remoteMac in savedRemoteMacs
        where connectionState(for: RemoteMacIdentity(remoteMac)) == .connected {
            do {
                let repositories = try await repositories(on: remoteMac)
                promoted += relayRouter.promotedRepositories(
                    repositories,
                    from: remoteMac
                )
            } catch {
                continue
            }
        }
        return promoted
    }

    /// LAYOUT-2.218: retires one of a remote row's requests on the Mac that owns it.
    /// A merged-sidebar row reads its relay-promoted context, whose IDs only this
    /// Mac's router resolves; a raw row's IDs already name the owning Mac's worktree.
    func retireRequest(_ request: WorktreeManagementRequest, on remoteMac: RemoteMac) async throws -> WorktreeManagementResponse {
        if case let .acknowledgeOccurrence(worktreeID, _, _) = request, relayRouter.resolveWorktree(worktreeID) != nil {
            return await sendRelayedWorktreeManagement(request)
                ?? .error(code: "not-found", message: "This request's pane is no longer available.", forceAllowed: false, shortStatus: nil)
        }
        return try await sendWorktreeManagement(identity: RemoteMacIdentity(remoteMac), request: request)
    }

    func sendRelayedWorktreeManagement(
        _ request: WorktreeManagementRequest
    ) async -> WorktreeManagementResponse? {
        switch request {
        case .agentSkills, .placement: return nil // Admission belongs to the directly authenticated parent.
        case let .addAgent(worktreeID, provider, operationID):
            guard let route = relayRouter.resolveWorktree(worktreeID) else { return nil }
            let response = await forwardManagement(identity: route.identity,
                request: .addAgent(worktreeID: route.path, provider: provider, operationID: operationID))
            guard case .created(let path, let pane) = response else { return response }
            let promoted = relayRouter.registerCreatedWorktree(identity: route.identity, path: path, paneSessionName: pane)
            return .created(worktreeID: promoted.worktreeID, paneID: promoted.paneID)
        case let .agentConversation(worktreeID, agentID, action):
            guard let route = relayRouter.resolveWorktree(worktreeID) else { return nil }
            return await forwardManagement(identity: route.identity,
                request: .agentConversation(worktreeID: route.path, agentID: agentID, action: action))
        case .worktreeAgentCompletions(let worktreeID):
            guard let route = relayRouter.resolveWorktree(worktreeID) else { return nil }
            let response = await forwardManagement(identity: route.identity,
                request: .worktreeAgentCompletions(worktreeID: route.path))
            guard case .agentCompletions(let candidates) = response else { return response }
            // Match the viewer's opaque current-worktree ID while leaving
            // inserted addresses relative to the terminal-owning host.
            return .agentCompletions(candidates.map { candidate in
                AgentCompletionCandidate(address: candidate.address, projectPath: candidate.projectPath,
                    projectName: candidate.projectName,
                    worktreePath: candidate.worktreePath == route.path ? worktreeID : candidate.worktreePath,
                    worktreeName: candidate.worktreeName, hostName: candidate.hostName, runtime: candidate.runtime,
                    isCurrentProject: candidate.isCurrentProject)
            })
        case let .openResource(worktreeID, request):
            if case .port = request {
                return .error(code: "port-route-unavailable", message: "Connect directly to this worktree's Mac to open its ports.", forceAllowed: false, shortStatus: nil)
            }
            if case .authenticate = request {
                return .error(code: "authentication-route-unavailable", message: "Connect directly to this worktree's Mac to complete sign-in.", forceAllowed: false, shortStatus: nil)
            }
            guard let route = relayRouter.resolveWorktree(worktreeID) else { return nil }
            let response = await forwardManagement(
                identity: route.identity,
                request: .openResource(worktreeID: route.path, request: request)
            )
            // A direct-tcpip browser channel terminates on this intermediary,
            // not the Mac that owns the relayed worktree. Files can be relayed
            // safely; hide URL offers until the tunnel protocol carries a route.
            if case .openResource(.offers(let offers)) = response {
                return .openResource(.offers(offers.filter { $0.url == nil }))
            }
            return response

        case .agentCompletions, .tailcatEndpoint, .hostPresentation, .listRemoteMacConnections, .moveProject,
             .connectRemoteMac:
            return nil

        case .listRepositories:
            return .repositories(await promotedRepositoriesForRelay())

        case .create(let repositoryID, let worktreeName, let branchName, let existingSource, let launchDefaultAgent, let agent):
            guard let route = relayRouter.resolveRepository(repositoryID) else {
                return nil
            }
            do {
                let response = try await sendWorktreeManagement(
                    identity: route.identity,
                    request: .create(
                        repositoryID: route.repositoryID,
                        worktreeName: worktreeName,
                        branchName: branchName,
                        existingSource: existingSource,
                        launchDefaultAgent: launchDefaultAgent,
                        agent: agent
                    )
                )
                guard case .created(let worktreeID, let paneID) = response else {
                    return response
                }
                let promoted = relayRouter.registerCreatedWorktree(
                    identity: route.identity,
                    path: worktreeID,
                    paneSessionName: paneID
                )
                return .created(
                    worktreeID: promoted.worktreeID,
                    paneID: promoted.paneID
                )
            } catch {
                return Self.downstreamManagementError(error)
            }

        case .pullDefaultBranch(let repositoryID):
            guard let route = relayRouter.resolveRepository(repositoryID) else {
                return nil
            }
            return await forwardManagement(
                identity: route.identity,
                request: .pullDefaultBranch(repositoryID: route.repositoryID)
            )

        case .open(let worktreeID):
            guard let route = relayRouter.resolveWorktree(worktreeID) else {
                return nil
            }
            return await forwardManagement(
                identity: route.identity,
                request: .open(worktreeID: route.path)
            )

        case .delete(let worktreeID, let force):
            guard let route = relayRouter.resolveWorktree(worktreeID) else {
                return nil
            }
            let response = await forwardManagement(
                identity: route.identity,
                request: .delete(worktreeID: route.path, force: force)
            )
            if case .deleted = response {
                removeCachedWorktree(
                    path: route.path,
                    from: route.identity
                )
            }
            return response

        case let .worktreeIcon(worktreeID, revision):
            guard let route = relayRouter.resolveWorktree(worktreeID) else { return nil }
            return await forwardManagement(identity: route.identity, request: .worktreeIcon(worktreeID: route.path, revision: revision))

        case let .projectIcon(repositoryID, revision):
            guard let route = relayRouter.resolveRepository(repositoryID) else { return nil }
            return await forwardManagement(identity: route.identity, request: .projectIcon(repositoryID: route.repositoryID, revision: revision))

        case let .setWorktreeOrder(repositoryID, mode):
            guard let route = relayRouter.resolveRepository(repositoryID) else { return nil }
            return await forwardManagement(identity: route.identity, request: .setWorktreeOrder(repositoryID: route.repositoryID, mode: mode))

        case let .moveWorktree(repositoryID, worktreeID, relativeTo, after):
            guard let repo = relayRouter.resolveRepository(repositoryID),
                  let worktree = relayRouter.resolveWorktree(worktreeID),
                  let target = relayRouter.resolveWorktree(relativeTo),
                  repo.identity == worktree.identity, repo.identity == target.identity else { return nil }
            return await forwardManagement(identity: repo.identity, request: .moveWorktree(repositoryID: repo.repositoryID, worktreeID: worktree.path, relativeTo: target.path, after: after))

        case let .setPinnedRank(repositoryID, worktreeID, rank):
            guard let repo = relayRouter.resolveRepository(repositoryID),
                  let worktree = relayRouter.resolveWorktree(worktreeID),
                  repo.identity == worktree.identity else { return nil }
            return await forwardManagement(identity: repo.identity, request: .setPinnedRank(repositoryID: repo.repositoryID, worktreeID: worktree.path, rank: rank))

        case let .setProjectRank(repositoryID, rank, changedAt):
            guard let repo = relayRouter.resolveRepository(repositoryID) else { return nil }
            return await forwardManagement(identity: repo.identity, request: .setProjectRank(repositoryID: repo.repositoryID, rank: rank, changedAt: changedAt))

        case let .acknowledgeOccurrence(worktreeID, paneID, occurrence):
            guard let route = relayRouter.resolveWorktree(worktreeID) else { return nil }
            var downstreamPane: String?
            if let paneID {
                guard let pane = relayRouter.resolvePane(paneID), pane.identity == route.identity,
                      pane.worktreePath == route.path else { return nil }
                downstreamPane = pane.sessionName
            }
            return await forwardManagement(identity: route.identity, request: .acknowledgeOccurrence(worktreeID: route.path, paneID: downstreamPane, occurrence: occurrence))

        case let .explainRequest(worktreeID, paneID):
            guard let route = relayRouter.resolveWorktree(worktreeID), let pane = relayRouter.resolvePane(paneID),
                  pane.identity == route.identity, pane.worktreePath == route.path else { return nil }
            return await forwardManagement(identity: route.identity, request: .explainRequest(worktreeID: route.path, paneID: pane.sessionName))

        case let .conversationMap(worktreeID, paneID, messages):
            guard let route = relayRouter.resolveWorktree(worktreeID), let pane = relayRouter.resolvePane(paneID),
                  pane.identity == route.identity, pane.worktreePath == route.path else { return nil }
            return await forwardManagement(identity: route.identity, request: .conversationMap(
                worktreeID: route.path, paneID: pane.sessionName, messages: messages))

        case let .terminalText(worktreeID, paneID, lines):
            guard let route = relayRouter.resolveWorktree(worktreeID), let pane = relayRouter.resolvePane(paneID),
                  pane.identity == route.identity, pane.worktreePath == route.path else { return nil }
            return await forwardManagement(identity: route.identity, request: .terminalText(
                worktreeID: route.path, paneID: pane.sessionName, lines: lines))

        case let .answerRequest(worktreeID, paneID, occurrence, text):
            guard let route = relayRouter.resolveWorktree(worktreeID), let pane = relayRouter.resolvePane(paneID),
                  pane.identity == route.identity, pane.worktreePath == route.path else { return nil }
            return await forwardManagement(identity: route.identity, request: .answerRequest(
                worktreeID: route.path, paneID: pane.sessionName, occurrence: occurrence, text: text))

        case .acknowledge(let worktreeID, let paneID):
            guard let worktreeRoute = relayRouter.resolveWorktree(worktreeID)
            else { return nil }
            let downstreamPaneID: String?
            if let paneID {
                guard let paneRoute = relayRouter.resolvePane(paneID),
                      paneRoute.identity == worktreeRoute.identity,
                      paneRoute.worktreePath == worktreeRoute.path else {
                    return nil
                }
                downstreamPaneID = paneRoute.sessionName
            } else {
                downstreamPaneID = nil
            }
            return await forwardManagement(
                identity: worktreeRoute.identity,
                request: .acknowledge(
                    worktreeID: worktreeRoute.path,
                    paneID: downstreamPaneID
                )
            )
        }
    }

    private func forwardManagement(
        identity: RemoteMacIdentity,
        request: WorktreeManagementRequest
    ) async -> WorktreeManagementResponse {
        do {
            return try await sendWorktreeManagement(
                identity: identity,
                request: request
            )
        } catch {
            return Self.downstreamManagementError(error)
        }
    }

    private static func downstreamManagementError(
        _ error: Error
    ) -> WorktreeManagementResponse {
        .error(
            code: "downstream-unavailable",
            message: String(describing: error),
            forceAllowed: false,
            shortStatus: nil
        )
    }

    private var healthyWorktreeSnapshots: [RemoteMacIdentity: [WorktreePanes]] {
        worktreePanesByRemote.filter { paneFeedFailures[$0.key] == nil }
    }

    func promotedWorktreesForRelay(includeRelayed: Bool = false, deduplicate: Bool = true) -> [WorktreePanes] {
        let rows = relayRouter.promotedWorktrees(
            snapshots: healthyWorktreeSnapshots,
            remoteMacs: savedRemoteMacs,
            includeRelayed: includeRelayed
        )
        return includeRelayed && deduplicate ? MergedWorktreeList.deduplicated(rows) : rows
    }

    /// Raw worktree paths belong to the peer that delivered them, even when
    /// their origin names a third host. Prefer its direct connection if present.
    func remoteMac(delivering row: WorktreePanes) -> RemoteMac? {
        let matches = savedRemoteMacs.filter { mac in
            let identity = RemoteMacIdentity(mac)
            return connectionState(for: identity) == .connected && paneFeedFailures[identity] == nil
                && worktreePanesByRemote[identity]?.contains(where: {
                    $0.path == row.path && $0.origin?.deviceID == row.origin?.deviceID
                }) == true
        }
        return matches.first(where: { $0.id == row.origin?.deviceID }) ?? matches.first
            ?? savedRemoteMacs.first(where: { $0.id == row.origin?.deviceID && (row.origin?.relayDepth ?? 0) == 0 })
    }

    func remoteMac(delivering project: SidebarProject) -> RemoteMac? {
        if let route = relayRouter.resolveRepository(project.repositoryID) {
            return savedRemoteMacs.first { RemoteMacIdentity($0) == route.identity }
        }
        return savedRemoteMacs.first { $0.id == project.owner?.deviceID }
    }

    private func isLiveRouteHost(_ identity: RemoteMacIdentity) -> Bool {
        connectionState(for: identity) == .connected && paneFeedFailures[identity] == nil
    }

    private var hostRouteCandidates: [HostRouteResolver<RemoteMacIdentity>.Host] {
        let live = savedRemoteMacs.filter { isLiveRouteHost(RemoteMacIdentity($0)) }
        let offline = savedRemoteMacs.filter { !isLiveRouteHost(RemoteMacIdentity($0)) }
        return (live + offline).map { .init(id: RemoteMacIdentity($0), peer: .init(deviceID: $0.id, fingerprint: $0.fingerprint)) }
    }

    private func savedRouteHost(_ candidate: HostRouteResolver<RemoteMacIdentity>.Host) throws -> RemoteMac {
        guard let mac = savedRemoteMacs.first(where: { RemoteMacIdentity($0) == candidate.id }),
              mac.id == candidate.peer.deviceID, mac.fingerprint == candidate.peer.fingerprint else { throw ProjectControlError.unavailable }
        return mac
    }

    private func connectRouteHost(_ candidate: HostRouteResolver<RemoteMacIdentity>.Host) async throws {
        _ = try await connectFromUserSelection(to: savedRouteHost(candidate))
        if paneFeedFailures[candidate.id] != nil { try await connectionRegistry.renewPaneFeed(identity: candidate.id) }
    }

    private func sendRouteRequest(_ candidate: HostRouteResolver<RemoteMacIdentity>.Host, _ request: WorktreeManagementRequest) async throws -> WorktreeManagementResponse {
        _ = try savedRouteHost(candidate)
        return try await sendWorktreeManagement(identity: candidate.id, request: request)
    }

    private func routeRows(_ candidate: HostRouteResolver<RemoteMacIdentity>.Host) async throws -> [WorktreePanes] {
        _ = try savedRouteHost(candidate)
        guard connectionState(for: candidate.id) == .connected, paneFeedFailures[candidate.id] == nil else { throw ProjectControlError.unavailable }
        if case .snapshot(let rows, _) = await connectionRegistry.panesSnapshot(for: candidate.id) {
            applyPaneSnapshot(rows, from: candidate.id)
        }
        return worktreePanesByRemote[candidate.id] ?? []
    }

    private func routeOperations(owner: RemoteDeviceID, pins: Set<RemoteMacConnectionSummary.ID>) -> HostRouteResolver<RemoteMacIdentity>.Operations {
        let validate: @MainActor () throws -> Void = { [self] in
            try Task.checkCancellation()
            guard Set(hostRouteCandidates.filter { $0.peer.deviceID == owner }.map(\.peer)) == pins else {
                throw ProjectControlError.unavailable
            }
        }
        return .init(connect: { [self] host in
            try validate()
            try await connectRouteHost(host)
            try validate()
        }, send: { [self] host, request in
            try validate()
            let reply = try await sendRouteRequest(host, request)
            try validate()
            return reply
        }, fetch: { [self] host in
            try validate()
            let rows = try await routeRows(host)
            try validate()
            return rows
        })
    }

    func connectHostUsingAvailableRoutes(_ remoteMac: RemoteMac) async throws {
        let candidates = hostRouteCandidates
        let peer = RemoteMacConnectionSummary.ID(deviceID: remoteMac.id, fingerprint: remoteMac.fingerprint)
        let pins = Set(candidates.filter { $0.peer.deviceID == remoteMac.id }.map(\.peer))
        guard pins.contains(peer) else { throw ProjectControlError.unavailable }
        let operations = routeOperations(owner: remoteMac.id, pins: pins)
        _ = try await hostRouteResolver.resolve(target: .init(peer), hosts: candidates,
            connect: operations.connect, send: operations.send)
    }

    func resolveWorktreeRoute(_ worktree: WorktreePanes, from remoteMac: RemoteMac, excluding: Set<RemoteMacIdentity> = []) async throws -> (mac: RemoteMac, worktree: WorktreePanes) {
        let candidates = hostRouteCandidates
        let owner = worktree.origin?.deviceID ?? remoteMac.id
        let originalPins = Set(candidates.filter { $0.peer.deviceID == owner }.map(\.peer))
        let source = candidates.first { $0.id == RemoteMacIdentity(remoteMac) }
        let operations = routeOperations(owner: owner, pins: originalPins)
        let liveHosts = Set(candidates.map(\.id).filter { isLiveRouteHost($0) })
        let resolved = try await hostRouteResolver.resolveWorktree(worktree, source: source, hosts: candidates, excluding: excluding,
            liveHosts: liveHosts, connect: operations.connect, send: operations.send, fetch: operations.fetch)
        let currentPins = Set(hostRouteCandidates.filter { $0.peer.deviceID == owner }.map(\.peer))
        guard originalPins == currentPins, currentPins.isEmpty || currentPins.contains(resolved.route.destination) else {
            throw ProjectControlError.unavailable
        }
        return (try savedRouteHost(resolved.route.host), resolved.worktree)
    }

    private func refreshRelayRoutes() {
        _ = relayRouter.promotedWorktrees(
            snapshots: healthyWorktreeSnapshots,
            remoteMacs: savedRemoteMacs
        )
    }

    private func relayedTerminalClient(alias: String, preferPaged: Bool, initialGrid: DisplayGrid?) async throws -> any WebSocketClient & Sendable {
        guard let target = relayRouter.resolvePane(alias),
              let remoteMac = savedRemoteMacs.first(where: {
                  RemoteMacIdentity($0) == target.identity
              }) else {
            throw RelayError.unknownPaneAlias(alias)
        }
        _ = try await connect(to: remoteMac)
        return try await openTerminalSession(
            identity: target.identity,
            sessionName: target.sessionName,
            preferPaged: preferPaged,
            initialGrid: initialGrid
        )
    }

    func openRelayedTerminal(alias: String, initialGrid: DisplayGrid? = nil) async throws -> RelayedTerminalByteStream {
        RelayedTerminalByteStream(client: try await relayedTerminalClient(alias: alias, preferPaged: false, initialGrid: initialGrid))
    }

    func openRelayedPagedTerminal(alias: String, initialGrid: DisplayGrid? = nil) async throws -> RelayedPagedTerminalStream {
        try RelayedPagedTerminalStream(client: await relayedTerminalClient(alias: alias, preferPaged: true, initialGrid: initialGrid))
    }

    private func applyPaneSnapshot(
        _ snapshot: [WorktreePanes],
        from identity: RemoteMacIdentity
    ) {
        paneFeedFailures[identity] = nil
        let ownerLabel = savedRemoteMacs.first { RemoteMacIdentity($0) == identity }?.label ?? identity.id.value
        let normalized = snapshot.map {
            RemoteWorktreeRelayRouter.normalizingSidebarIdentity($0, ownerID: identity.id, ownerLabel: ownerLabel)
        }
        worktreePanesByRemote[identity] = normalized
        processAttentionTransitions(normalized, from: identity)
        refreshRelayRoutes()
    }

    private func processAttentionTransitions(
        _ snapshot: [WorktreePanes],
        from identity: RemoteMacIdentity
    ) {
        let current = attentionEvents(in: snapshot, from: identity)
        let currentKeys = Set(current.map(\.key))
        guard notificationSnapshotsPrimed.contains(identity) else {
            let previous = activeAttentionByRemote[identity]
            notificationSnapshotsPrimed.insert(identity)
            activeAttentionByRemote[identity] = currentKeys
            // A first-ever snapshot may be arbitrarily old, so it only seeds
            // the baseline. On reconnect, compare with the final pre-disconnect
            // baseline and collapse newly observed offline attention into one
            // actionable summary.
            guard let previous else { return }
            let additions = current.filter { !previous.contains($0.key) }
            if let summary = makeReconnectSummary(
                for: additions.map(\.event),
                from: identity
            ) {
                onRemoteNotification?(summary, { [weak self] in
                    additions.contains { self?.activeAttentionByRemote[identity]?.contains($0.key) == true }
                })
            }
            return
        }
        let previous = activeAttentionByRemote[identity] ?? []
        activeAttentionByRemote[identity] = currentKeys
        for item in current where !previous.contains(item.key) {
            onRemoteNotification?(item.event, { [weak self] in
                self?.activeAttentionByRemote[identity]?.contains(item.key) == true
            })
        }
    }

    private func attentionEvents(
        in snapshot: [WorktreePanes],
        from identity: RemoteMacIdentity
    ) -> [(key: RemoteAttentionKey, event: RemoteNotificationEvent)] {
        guard let remoteMac = savedRemoteMacs.first(where: {
            RemoteMacIdentity($0) == identity
        }) else { return [] }

        var events: [(RemoteAttentionKey, RemoteNotificationEvent)] = []
        for worktree in snapshot
        where (worktree.origin?.relayDepth ?? 0) == 0 {
            let origin = worktree.origin ?? WorktreeOrigin(
                deviceID: remoteMac.id,
                deviceLabel: remoteMac.label,
                relayDepth: 0
            )
            let recapItem = SidebarProjection.activity([worktree]).first(where: { $0.agentStop != nil })
            let recapPaneID = recapItem.flatMap { SidebarProjection.attentionPaneRoute(for: $0, in: worktree) }
            func supersedesAgentAttention(paneID: String?, timestamp: Date?) -> Bool {
                guard let stop = worktree.sidebar?.unseenAgentStop,
                      paneID == recapPaneID else { return false }
                return timestamp.map { $0 <= stop.stoppedAt } ?? true
            }
            if let stop = recapItem?.agentStop, let recap = stop.recap, let question = stop.question {
                events.append(makeAttentionEvent(
                    remoteMac: remoteMac, origin: origin, worktree: worktree,
                    paneID: recapPaneID,
                    text: question, kind: .agentStop, attentionTimestamp: stop.stoppedAt, recapTitle: recap.title
                ))
            }
            let worktreeTimestamp = worktree.sidebar?.attentionTimestamps?["worktree"]
                .map(Date.init(timeIntervalSinceReferenceDate:)) ?? worktree.attentionTimestamp
            if let text = worktree.attentionText,
               worktree.attentionSource != .commandFinished,
               worktree.attentionSource != .agentStop || !supersedesAgentAttention(paneID: nil, timestamp: worktreeTimestamp) {
                let kind: RemoteNotificationEvent.Kind
                switch worktree.attentionSource {
                case .agentStop:
                    kind = .agentStop
                case .userNotify, .none:
                    kind = .userNotify
                case .commandFinished:
                    continue
                }
                events.append(makeAttentionEvent(
                    remoteMac: remoteMac,
                    origin: origin,
                    worktree: worktree,
                    paneID: nil,
                    text: text,
                    kind: kind,
                    attentionTimestamp: worktreeTimestamp
                ))
            }
            for leaf in worktree.layout?.leaves ?? [] {
                guard let text = leaf.attentionText else { continue }
                let paneSlotID = worktree.sidebar?.paneIDs?[leaf.sessionName] ?? leaf.sessionName
                let timestamp = worktree.sidebar?.attentionTimestamps?[paneSlotID]
                    .map(Date.init(timeIntervalSinceReferenceDate:)) ?? leaf.attentionTimestamp
                let kind: RemoteNotificationEvent.Kind
                switch leaf.attentionSource {
                case .agentStop:
                    if supersedesAgentAttention(paneID: leaf.sessionName, timestamp: timestamp) { continue }
                    kind = .agentStop
                case .userNotify:
                    kind = .userNotify
                case .commandFinished, .none:
                    continue
                }
                events.append(makeAttentionEvent(
                    remoteMac: remoteMac,
                    origin: origin,
                    worktree: worktree,
                    paneID: leaf.sessionName,
                    text: text,
                    kind: kind,
                    attentionTimestamp: timestamp
                ))
            }
        }
        return events
    }

    private func makeAttentionEvent(
        remoteMac: RemoteMac,
        origin: WorktreeOrigin,
        worktree: WorktreePanes,
        paneID: String?,
        text: String,
        kind: RemoteNotificationEvent.Kind,
        attentionTimestamp: Date?,
        recapTitle: String? = nil
    ) -> (RemoteAttentionKey, RemoteNotificationEvent) {
        let key = RemoteAttentionKey(
            worktreeID: worktree.path,
            paneID: paneID,
            text: recapTitle.map { $0 + "\n" + text } ?? text,
            kind: kind,
            attentionTimestamp: attentionTimestamp
        )
        let worktreeName = worktree.displayName.isEmpty
            ? worktree.displayBranch
            : worktree.displayName
        let title = kind == .agentStop ? (worktree.sidebar?.brief?.title ?? recapTitle ?? text) : "Notification from \(remoteMac.label)"
        let body: String
        if recapTitle != nil {
            let identity = [worktree.effectiveEmoji, worktreeName].compactMap { $0 }.joined(separator: " ")
            body = "\(identity) on \(remoteMac.label)\n\(text)"
        } else {
            body = kind == .agentStop
                ? "\(worktreeName) on \(remoteMac.label): \(text)"
                : "\(worktreeName): \(text)"
        }
        return (key, RemoteNotificationEvent(
            id: UUID(),
            kind: kind,
            origin: origin,
            originFingerprint: RemoteMacIdentity(remoteMac).fingerprint,
            worktreeID: worktree.path,
            paneID: paneID,
            title: title,
            body: body,
            timestamp: attentionTimestamp ?? Date(),
            identityProject: worktree.iconIdentity == .project ? SidebarProjection.projects([worktree]).first : nil
        ))
    }

    private func makeReconnectSummary(
        for events: [RemoteNotificationEvent],
        from identity: RemoteMacIdentity
    ) -> RemoteNotificationEvent? {
        guard let first = events.first,
              let remoteMac = savedRemoteMacs.first(where: {
                  RemoteMacIdentity($0) == identity
              }) else {
            return nil
        }
        let itemCount = events.count
        let worktreeCount = Set(events.map(\.worktreeID)).count
        let itemNoun = itemCount == 1 ? "item" : "items"
        let worktreeNoun = worktreeCount == 1 ? "worktree" : "worktrees"
        let verb = itemCount == 1 ? "needs" : "need"
        return RemoteNotificationEvent(
            id: UUID(),
            kind: .reconnectSummary,
            origin: first.origin,
            originFingerprint: identity.fingerprint,
            worktreeID: first.worktreeID,
            paneID: first.paneID,
            title: "\(remoteMac.label) needs attention",
            body: """
            \(itemCount) \(itemNoun) across \(worktreeCount) remote \
            \(worktreeNoun) \(verb) attention.
            """,
            timestamp: Date(),
            identityProject: first.identityProject
        )
    }

    private func resetNotificationSnapshot(for identity: RemoteMacIdentity) {
        notificationSnapshotsPrimed.remove(identity)
        // Preserve the final connected snapshot as the reconnect baseline.
        // Without it, unchanged durable badges would be misreported as newly
        // accumulated offline attention.
    }

    private func removeCachedWorktree(
        path: String,
        from identity: RemoteMacIdentity
    ) {
        worktreePanesByRemote[identity]?.removeAll { $0.path == path }
        refreshRelayRoutes()
    }

    func setDiscoveryBrowser(_ discoveryBrowser: RemoteMacDiscoveryBrowsing?) {
        self.discoveryBrowser = discoveryBrowser
    }

    func startDiscovery() {
        discoveryLeaseCount += 1
        if discoveryLeaseCount == 1 {
            discoveryBrowser?.start()
        }
    }

    func stopDiscovery() {
        guard discoveryLeaseCount > 0 else { return }
        discoveryLeaseCount -= 1
        guard discoveryLeaseCount == 0 else { return }
        discoveryBrowser?.stop()
        clearDiscoveryCandidates()
    }

    func publishDiscoveryCandidate(_ candidate: GrafttyBonjourCandidate) throws {
        let identity = RemoteMacIdentity(candidate)
        candidatesByIdentity[identity] = candidate
        discoveryCandidates = candidatesByIdentity.values.sorted {
            if $0.discoveredAt == $1.discoveredAt {
                return $0.label < $1.label
            }
            return $0.discoveredAt > $1.discoveredAt
        }

        guard let existing = savedRemoteMacs.first(where: { RemoteMacIdentity($0) == identity }) else {
            return
        }

        let refreshed = GrafttyBonjourBrowser.remoteMac(from: candidate, existing: existing)
        try store.add(refreshed)
        savedRemoteMacs = store.remoteMacs
        markDiscoveredIfIdle(identity)
    }

    private func markDiscoveredIfIdle(_ identity: RemoteMacIdentity) {
        // Rediscovery (Bonjour TTL refresh) must not downgrade a live
        // connection back to `.discovered`; only note reachability when the
        // remote is otherwise idle.
        switch connectionState(for: identity) {
        case .connecting, .connected, .needsPairing:
            break
        case .offline, .discovered, .failed:
            connectionStates[identity] = .discovered
        }
    }

    func removeDiscoveryCandidate(identity: RemoteMacIdentity) {
        guard candidatesByIdentity.removeValue(forKey: identity) != nil else {
            return
        }
        discoveryCandidates = candidatesByIdentity.values.sorted {
            if $0.discoveredAt == $1.discoveredAt {
                return $0.label < $1.label
            }
            return $0.discoveredAt > $1.discoveredAt
        }
        if connectionState(for: identity) == .discovered {
            connectionStates[identity] = .offline
        }
    }

    func maintenanceHost(for remote: RemoteMac) -> PinnedHost? {
        let host = trustedLinuxHosts[remote.id]
        return Self.canMaintain(remote, state: connectionState(for: RemoteMacIdentity(remote)), pinned: host) ? host : nil
    }

    static func canMaintain(_ remote: RemoteMac, state: RemoteMacConnectionState, pinned: PinnedHost?) -> Bool {
        state == .connected && remote.directEndpoint != nil && pinned?.kind == .linux
            && pinned?.id == remote.id && pinned?.fingerprint == remote.fingerprint
    }

    func saveMaintenanceDestination(_ destination: LinuxHostDestination, for identity: RemoteMacIdentity) throws {
        guard var remote = savedRemoteMacs.first(where: { RemoteMacIdentity($0) == identity }) else {
            throw LinuxHostSetupError.invalidPlan("This host is no longer saved.")
        }
        remote.maintenanceDestination = destination
        try store.update(remote)
        savedRemoteMacs = store.remoteMacs
    }

    func recordPairingResult(_ result: RemoteMacPairingSaveResult, transport: RemoteHostTransport = .webRTC, directEndpoint: DirectSSHEndpoint? = nil, maintenanceDestination: LinuxHostDestination? = nil) throws {
        guard case .paired(let pinnedHost) = result else { return }

        let remoteMac = RemoteMac(
            id: pinnedHost.id,
            label: pinnedHost.displayName,
            fingerprint: pinnedHost.fingerprint,
            lastKnownBaseURL: pinnedHost.routes.first?.baseURL
                ?? Self.baseURL(fromPairingURL: pinnedHost.pairingURL),
            transport: transport,
            directEndpoint: directEndpoint,
            maintenanceDestination: maintenanceDestination,
            routes: pinnedHost.routes,
            lastSuccessfulRoute: pinnedHost.lastSuccessfulRoute,
            addedAt: pinnedHost.pinnedAt,
            lastUsedAt: pinnedHost.lastConnectedAt,
            lastDiscoveredAt: nil
        )
        try store.add(remoteMac)
        savedRemoteMacs = store.remoteMacs
        trustedLinuxHosts[pinnedHost.id] = pinnedHost.kind == .linux ? pinnedHost : nil
        linuxPinGeneration &+= 1
        connectionStates[RemoteMacIdentity(remoteMac)] = .offline
    }

    /// A runner saved with direct SSH reported its Tailcat endpoint, already
    /// in Keychain; connect over Tailcat from now on (REMOTE-33.15).
    func useTailcat(for identity: RemoteMacIdentity) {
        guard var remoteMac = savedRemoteMacs.first(where: { RemoteMacIdentity($0) == identity }),
              remoteMac.transport != .tailcat else { return }
        remoteMac.transport = .tailcat
        do {
            try store.update(remoteMac)
            savedRemoteMacs = store.remoteMacs
        } catch {
            NSLog("[Graftty] could not save the runner's Tailcat transport: %@", String(describing: error))
        }
    }

    private static func baseURL(fromPairingURL pairingURL: URL) -> URL? {
        guard var components = URLComponents(url: pairingURL, resolvingAgainstBaseURL: false) else {
            return pairingURL
        }
        components.path = ""
        components.query = nil
        components.fragment = nil
        return components.url
    }

    private static func requiresPairing(after error: Error) -> Bool {
        guard case PinnedHostKeyError.hostKeyMismatch = error else {
            return false
        }
        return true
    }

    private func clearDiscoveryCandidates() {
        let removedIdentities = Array(candidatesByIdentity.keys)
        candidatesByIdentity.removeAll()
        discoveryCandidates.removeAll()
        for identity in removedIdentities where connectionState(for: identity) == .discovered {
            connectionStates[identity] = .offline
        }
    }
}

private extension RemoteMacConnectionSummary.State {
    init(_ state: RemoteMacConnectionState) {
        switch state {
        case .offline: self = .offline
        case .discovered: self = .discovered
        case .connecting: self = .connecting
        case .connected: self = .connected
        case .failed: self = .failed
        case .needsPairing: self = .needsPairing
        }
    }
}

enum RemoteMacAccessServices {
    typealias SignalingChallengeAcceptor =
        @Sendable (
            SignalingChallengeRequest
        ) async -> Result<SignalingChallengeResponse, PairingErrorResponse>
    typealias SignalingOfferAcceptor = @Sendable (
            AuthenticatedSignalingOffer) async -> LANSignalingOfferResult

    /// Per-bucket cap on the unauthenticated LAN pairing/signaling endpoints.
    /// The server is reachable pre-trust on `0.0.0.0`, and a legitimate
    /// pairing makes ~1 request per bucket, so this is generous enough to
    /// never affect a real user while throttling a flood from an on-network
    /// attacker (without it the handler defaults to `.disabled`).
    static let lanRateLimit = LANRemoteAccessRateLimit(maxRequests: 60, window: 60)

    @MainActor
    static func makeLANRouteHandler(
        lanBaseURLProvider: @escaping @Sendable () -> URL,
        hostPairingCoordinator: RemoteMacHostPairingCoordinator,
        acceptSignalingChallenge: @escaping SignalingChallengeAcceptor = { _ in
            .failure(
                PairingErrorResponse(
                    code: .authenticationFailed,
                    error: "not authenticated"
                ))
        },
        acceptSignalingOffer: @escaping SignalingOfferAcceptor
    ) -> LANRemoteAccessRouteHandler {
        LANRemoteAccessRouteHandler(
            lanBaseURLProvider: lanBaseURLProvider,
            rateLimit: lanRateLimit,
            beginPairing: { validFor, lanBaseURL in
                await hostPairingCoordinator.beginPairing(
                    validFor: validFor,
                    lanBaseURL: lanBaseURL
                )
            },
            handleIntroduce: { request in
                await hostPairingCoordinator.handleIntroduce(request)
            },
            handleAwaitOutcome: { request in
                await hostPairingCoordinator.handleAwaitOutcome(request)
            },
            handleCancelPairing: { request in
                await hostPairingCoordinator.handleCancel(request)
            },
            handleSignalingChallenge: acceptSignalingChallenge,
            handleSignalingOffer: acceptSignalingOffer
        )
    }
}
