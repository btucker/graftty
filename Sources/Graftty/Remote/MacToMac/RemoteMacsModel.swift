import Combine
import Foundation
import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient
import GrafttyTailcat
import Observation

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
    let compute = ComputeCoordinator()
    let socketApprovals: RemoteSocketApprovals
    let worktreeDetails = WorktreeDetailCache()
    let downstreamConnections = DownstreamHostConnections<RemoteMacIdentity>()
    /// Narrow `@Observable` store of paired device kinds so `MainWindow`'s
    /// remote-host placeholder updates without observing `RemoteMacsModel`.
    @Observable @MainActor
    final class PairedHostKindCache {
        struct Entry: Equatable {
            let fingerprint: RemoteIdentityFingerprint
            let kind: RemoteDeviceKind
        }
        var byDeviceID: [RemoteDeviceID: Entry] = [:]
    }
    let pairedHostKinds = PairedHostKindCache()
    @Published private var pairedHosts: [RemoteDeviceID: PinnedHost] = [:] {
        didSet {
            let next = pairedHosts.mapValues { PairedHostKindCache.Entry(fingerprint: $0.fingerprint, kind: $0.kind) }
            if pairedHostKinds.byDeviceID != next {
                pairedHostKinds.byDeviceID = next
            }
        }
    }
    private let agentLinkSessions = AgentLinkSessions()
    private let maintenancePins: PinnedHostStore
    private let hostSnapshotCache: HostSnapshotCache
    private let clearTailcatEndpoint: @Sendable (RemoteIdentityFingerprint) throws -> Void
    private let wakeableHostIDsProvider: @Sendable () -> Set<RemoteDeviceID>
    @Published private var wakeableHostIDs: Set<RemoteDeviceID> = []
    @Published private var hostSnapshots: [RemoteDeviceID: HostSnapshotCache.Snapshot] = [:]
    private var loadedHostSnapshotIDs: Set<RemoteDeviceID> = []
    private var hostSnapshotSavedAt: [RemoteDeviceID: Date] = [:]
    private var pinGeneration: UInt64 = 0
    @Published private(set) var worktreePanesByRemote: [RemoteMacIdentity: [WorktreePanes]] = [:]
    let worktreePanesDidChange = PassthroughSubject<[RemoteMacIdentity: [WorktreePanes]], Never>()
    @Published private(set) var repositoriesByRemote:
        [RemoteMacIdentity: [RemoteRepositoryInfo]] = [:]
    @Published private(set) var notificationActivation:
        RemoteNotificationEvent?
    /// Fired after `notificationActivation` is stored so windows that do not
    /// subscribe to `objectWillChange` still activate clicked remote notifications.
    let notificationActivationDidChange = PassthroughSubject<RemoteNotificationEvent, Never>()

    private let store: RemoteMacStore
    private let conversationBackup: DelegatedConversationBackup?
    private var conversationBackups: [RemoteMacIdentity: Task<Void, Never>] = [:]
    private let connectionRegistry: RemoteMacConnectionRegistry
    private let pairedClientRouter = RemoteWorktreeRelayRouter(directRoutesOnly: true)
    var relayOwnershipStore: SessionDisplayOwnershipStore?
    /// Opens what other Macs offer to this one.
    private lazy var openArrivals = RemoteOpenArrivals(model: self)
    func controlChanged(in source: any ControlledPaneSource) { openArrivals.controlChanged(in: source) }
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
    private var connectAttempts: [RemoteMacIdentity: ConnectAttempt] = [:]
    private var pendingReconnects: [RemoteMacIdentity: Task<Void, Never>] = [:]
    private let reconnectSleep: @Sendable (Duration) async throws -> Void
    private var paneControlOperations:
        [RemoteMacIdentity: PaneControlOperation] = [:]
    private var paneControlEpochs: [RemoteMacIdentity: UInt64] = [:]
    private var notificationSnapshotsPrimed: Set<RemoteMacIdentity> = []
    private var activeAttentionByRemote:
        [RemoteMacIdentity: Set<RemoteAttentionKey>] = [:]

    private struct RemoteAttentionKey: Hashable {
        let worktreeID: String
        let paneID: String?
        /// Nil for a timed prompt. The host renames an open one in place and keeps its time (AGENT-3.7).
        let text: String?
        let kind: RemoteNotificationEvent.Kind
        let attentionTimestamp: Date?
    }

    init(
        store: RemoteMacStore? = nil,
        socketApprovals: RemoteSocketApprovals? = nil,
        connectionRegistry: RemoteMacConnectionRegistry? = nil,
        conversationBackup: DelegatedConversationBackup? = nil,
        relayRouter: RemoteWorktreeRelayRouter? = nil,
        paneFeedRetryDelay: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(1)) },
        reconnectSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        maintenancePins: PinnedHostStore = PinnedHostStore(directory: PinnedHostStore.defaultDirectory),
        hostSnapshotCache: HostSnapshotCache = HostSnapshotCache(),
        wakeableHostIDs: (@Sendable () -> Set<RemoteDeviceID>)? = nil,
        clearTailcatEndpoint: @escaping @Sendable (RemoteIdentityFingerprint) throws -> Void = {
            try TailcatCredentials.saveEndpoint(nil, for: $0)
        }
    ) {
        self.socketApprovals = socketApprovals ?? RemoteSocketApprovals()
        self.store = store ?? RemoteMacStore()
        self.conversationBackup = conversationBackup
        self.clearTailcatEndpoint = clearTailcatEndpoint
        self.maintenancePins = maintenancePins
        self.hostSnapshotCache = hostSnapshotCache
        self.wakeableHostIDsProvider = wakeableHostIDs ?? {
            Set(((try? maintenancePins.list()) ?? []).filter { $0.wakeOnLAN != nil }.map(\.id))
        }
        self.paneFeedRetryDelay = paneFeedRetryDelay
        self.reconnectSleep = reconnectSleep
        let registry = connectionRegistry ?? RemoteMacConnectionRegistry(snapshotCache: hostSnapshotCache)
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
        registry.onWakeOnLANLearned = { [weak self] _ in
            Task { await self?.refreshWakeableHostIDs() }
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
                self.clearRemoteState(for: identity)
                return
            }
            let wasConnected = self.connectionStates[identity] == .connected
            switch state {
            case .failed:
                self.connectionStates[identity] = .failed
            case .closed:
                self.connectionStates[identity] = .offline
            case .idle, .connecting, .connected:
                return
            }
            self.conversationBackups.removeValue(forKey: identity)?.cancel()
            self.stopPaneFeedRecovery(identity: identity)
            self.invalidatePaneControlQueue(for: identity)
            self.clearRemoteState(for: identity)
            // During setup the dial owns retry and can still report a trust error.
            if wasConnected { self.scheduleReconnect(identity: identity) }
        }
    }

    func connectSavedHostsAtLaunch() async {
        compute.startSampling(model: self)
        await loadSavedRemotes()
        for remote in savedRemoteMacs where connectionState(for: RemoteMacIdentity(remote)) == .offline {
            _ = connectionTask(to: remote)
        }
    }

    private func scheduleReconnect(identity: RemoteMacIdentity, after previousDelay: TimeInterval? = nil) {
        guard pendingReconnects[identity] == nil, connectAttempts[identity] == nil else { return }
        let delay = HostReconnectBackoff.nextDelay(after: previousDelay)
        pendingReconnects[identity] = Task { @MainActor [weak self, reconnectSleep] in
            do { try await reconnectSleep(.seconds(delay)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.pendingReconnects[identity] = nil
            // Re-read the exact saved pairing. Its transport may have changed
            // while we waited, or the user may have forgotten the host.
            guard let remote = try? self.store.get(id: identity.id, fingerprint: identity.fingerprint),
                  self.connectionState(for: identity) != .needsPairing else { return }
            _ = self.connectionTask(to: remote, retryDelay: delay)
        }
    }

    func setTeamRouter(_ router: RemoteTeamRouter, gitRelay: ParentGitRelay? = nil) {
        connectionRegistry.teamRouter = router
        connectionRegistry.gitRelay = gitRelay
        router.allowGitRelay = gitRelay.map { relay in
            { [weak self] device, source, creation in
                // The grant names the verified key, so it needs a host this Mac connected to.
                let hosts = self?.savedRemoteMacs.filter { $0.id == device && self?.connectionState(for: RemoteMacIdentity($0)) == .connected } ?? []
                guard hosts.count == 1, let origin = creation.origin,
                      let added = try? await relay.allow(branch: creation.branchName, origin: origin.identityKey, repositoryPath: source,
                                               host: .init(deviceID: device, fingerprint: hosts[0].fingerprint)) else { return .unavailable }
                return added ? .added : .existing
            }
        }
        router.withdrawGitRelay = gitRelay.map { relay in
            { [weak self] device, creation in
                guard let origin = creation.origin else { return }
                for remote in self?.savedRemoteMacs ?? [] where remote.id == device {
                    try? await relay.withdraw(branch: creation.branchName, origin: origin.identityKey,
                                              host: .init(deviceID: device, fingerprint: remote.fingerprint))
                }
            }
        }
        router.savedHostName = { [weak self] device in
            let matches = self?.savedRemoteMacs.filter { $0.id == device } ?? []
            return matches.count == 1 ? matches[0].customLabel : nil
        }
    }

    func loadSavedRemotes() async {
        await store.loadIfNeeded()
        let pins = maintenancePins
        let generation = pinGeneration
        let hosts = await Task.detached { (try? pins.list()) ?? [] }.value
        if pinGeneration == generation {
            pairedHosts = Dictionary(hosts.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            pinGeneration &+= 1
        }
        savedRemoteMacs = store.remoteMacs
        await refreshWakeableHostIDs()
        let savedIDs = Set(savedRemoteMacs.map(\.id))
        let removedSnapshotIDs = hostSnapshots.keys.filter { !savedIDs.contains($0) }
        loadedHostSnapshotIDs.formIntersection(savedIDs)
        for id in removedSnapshotIDs {
            hostSnapshots[id] = nil
            hostSnapshotSavedAt[id] = nil
        }
        var seenLoadIDs: Set<RemoteDeviceID> = []
        let idsToLoad = savedRemoteMacs.map(\.id).filter {
            hostSnapshots[$0] == nil && wakeableHostIDs.contains($0) && !loadedHostSnapshotIDs.contains($0) && seenLoadIDs.insert($0).inserted
        }
        if !removedSnapshotIDs.isEmpty || !idsToLoad.isEmpty {
            let cache = hostSnapshotCache
            let loaded = await Task.detached(priority: .utility) {
                for id in removedSnapshotIDs {
                    cache.remove(hostID: id)
                }
                var results: [RemoteDeviceID: HostSnapshotCache.Snapshot] = [:]
                for id in idsToLoad {
                    if let snapshot = cache.load(hostID: id) {
                        results[id] = snapshot
                    }
                }
                return results
            }.value
            let currentSavedIDs = Set(store.remoteMacs.map(\.id))
            for id in idsToLoad where currentSavedIDs.contains(id) {
                loadedHostSnapshotIDs.insert(id)
                if hostSnapshots[id] == nil, let snapshot = loaded[id] {
                    hostSnapshots[id] = snapshot
                }
            }
        }
        for remoteMac in savedRemoteMacs {
            let identity = RemoteMacIdentity(remoteMac)
            connectionStates[identity] = connectionStates[identity] ?? .offline
        }
        savedRemoteMacs = store.remoteMacs
    }

    func agentLinkDownstream(_ route: AgentLinkRoute) throws -> DirectSSHHostConnection {
        guard let tree = pairedClientRouter.resolveWorktree(route.worktree),
              let pane = pairedClientRouter.resolvePane(route.pane),
              pane.downstreamOwnerID == nil, tree.downstreamOwnerID == nil,
              pane.identity == tree.identity, pane.worktreePath == tree.path,
              tree.identity.id == route.target.device,
              connectionState(for: tree.identity) == .connected, paneFeedFailures[tree.identity] == nil,
              let rows = worktreePanesByRemote[tree.identity], let live = route.target.resolve(in: rows),
              live.path == tree.path, live.session == pane.sessionName,
              let connection = browserConnection(for: tree.identity) else { throw AgentLink.Failure.unavailable }
        return connection
    }

    func relayedAgentPage(_ url: URL, via identity: RemoteMacIdentity, route: AgentLinkRoute)
        async throws -> (AgentLink, DirectSSHHostConnection) {
        let matches = savedRemoteMacs.filter { $0.id == route.target.device }
        guard matches.count == 1, let origin = matches.first, origin.id != identity.id,
              connectionState(for: RemoteMacIdentity(origin)) != .connected,
              connectionState(for: RemoteMacIdentity(origin)) != .needsPairing,
              connectionState(for: identity) == .connected, paneFeedFailures[identity] == nil,
              let relay = browserConnection(for: identity) else { throw AgentLink.Failure.unavailable }
        return try await agentLinkSessions.open(url, route: route, origin: origin.fingerprint,
                                                relay: relay, pins: maintenancePins)
    }

    func browserConnection(for identity: RemoteMacIdentity) -> DirectSSHHostConnection? {
        connectionRegistry.browserConnection(for: identity)
    }

    func mcpConnection(for peer: RemoteMacConnectionSummary.ID) async throws -> (any MCPHostLink)? {
        try await connectionRegistry.mcpConnection(for: .init(id: peer.deviceID, fingerprint: peer.fingerprint))
    }

    func paneFeedFailure(for identity: RemoteMacIdentity) -> String? { paneFeedFailures[identity] }

    private func recoverPaneFeed(identity: RemoteMacIdentity, reason: String) {
        paneFeedFailures[identity] = reason
        relayRouter.evictHost(identity)
        pairedClientRouter.evictHost(identity)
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
        if paneFeedFailures[identity] != nil {
            paneFeedFailures[identity] = nil
        }
    }

    deinit { for recovery in paneFeedRecoveries.values { recovery.task.cancel() } }

    func classicalKeyExchangeNotice(for identity: RemoteMacIdentity) -> String? {
        connectionRegistry.classicalKeyExchangeNotice(for: identity)
    }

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
                state: state, kind: pairedKind(for: remoteMac), resourceObservation: observation,
                computeStatus: compute.status(for: .init(deviceID: remoteMac.id, fingerprint: remoteMac.fingerprint))))
        }
        return summaries
    }

    private func savedRemote(matching target: String) throws -> RemoteMac {
        let idMatches = savedRemoteMacs.filter { $0.id.value == target }
        let matches = idMatches.isEmpty
            ? savedRemoteMacs.filter { $0.label == target }
            : idMatches
        guard !matches.isEmpty else {
            throw ProjectControlError.host(
                "Unknown Remote Host '\(target)'. Use a saved name or device ID from the Remote Hosts sidebar."
            )
        }
        guard matches.count == 1 else {
            let choices = matches.map { "\($0.label): \($0.id.value)" }.joined(separator: ", ")
            throw ProjectControlError.host("Ambiguous remote host '\(target)'; use a unique device ID or name: \(choices)")
        }
        return matches[0]
    }

    func renameSavedRemote(target: String, name: String) async -> ResponseMessage {
        await store.loadIfNeeded()
        savedRemoteMacs = store.remoteMacs
        do {
            let remote = try savedRemote(matching: target)
            try applyRemoteHostName(RemoteMacIdentity(remote), name: name)
            return .ok
        } catch { return .error(error.localizedDescription) }
    }

    func renameSavedRemote(identity: RemoteMacIdentity, name: String) async throws {
        await store.loadIfNeeded()
        try applyRemoteHostName(identity, name: name)
    }

    private func applyRemoteHostName(_ identity: RemoteMacIdentity, name: String) throws {
        try store.rename(id: identity.id, fingerprint: identity.fingerprint, name: name)
        savedRemoteMacs = store.remoteMacs
    }

    func reconnectRemoteMac(target: String) async -> ResponseMessage {
        await loadSavedRemotes()
        let remoteMac: RemoteMac
        do { remoteMac = try savedRemote(matching: target) }
        catch { return .error(error.localizedDescription) }
        switch await reconnectRemoteMac(deviceID: remoteMac.id, fingerprint: remoteMac.fingerprint) {
        case .ok:
            return .ok
        case .error(_, let message, _, _):
            return .error(message)
        default:
            return .error("Unexpected response to remote host reconnect")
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
                message: "This host is no longer saved on the connected host.",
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
                message: "Pair \(remoteMac.label) again on the connected host.",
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
        intent: ConnectionIntent = .ordinary,
        retryDelay: TimeInterval? = nil
    ) -> Task<RemoteMacConnectionRegistry.Entry, Error> {
        let identity = RemoteMacIdentity(remoteMac)
        // A removed host must not get a connection back, even from a connect
        // that began while its removal was in progress.
        guard (try? store.get(id: remoteMac.id, fingerprint: remoteMac.fingerprint)) != nil else {
            return Task { throw LinuxHostSetupError.invalidPlan("This host is no longer saved.") }
        }
        pendingReconnects.removeValue(forKey: identity)?.cancel()
        var supersededAttempt: ConnectAttempt?
        if let pending = connectAttempts[identity] {
            if intent.rawValue > pending.intent.rawValue {
                supersededAttempt = pending
            } else {
                return pending.task
            }
        }
        let attemptID = UUID()
        // Leave Connect or Retry available during quiet dials. A user action
        // can upgrade the attempt and wake a sleeping host immediately.
        if intent.allowsWake || connectionState(for: identity) == .connected {
            connectionStates[identity] = .connecting
        }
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
                guard self.connectAttempts[identity]?.id == attemptID else {
                    throw CancellationError()
                }
                let entry = try await registry.connect(
                    to: remoteMac,
                    replacingExistingHostConnection: intent.replacesExistingHostConnection,
                    allowsWake: intent.allowsWake
                )
                try Task.checkCancellation()
                guard self.connectAttempts[identity]?.id == attemptID, registry.isCurrentConnection(entry) else {
                    throw CancellationError()
                }
                self.connectAttempts[identity] = nil
                self.connectionStates[identity] = .connected
                self.startConversationBackup(identity)
                // Only onPaneSnapshot can prime notifications. The store may
                // still be empty while its first frame is on the way.
                await self.refreshWakeableHostIDs()
                return entry
            } catch {
                // A disconnect or a stronger attempt owns all subsequent state.
                if self.connectAttempts[identity]?.id == attemptID {
                    self.connectAttempts[identity] = nil
                    let needsPairing = Self.requiresPairing(after: error)
                    self.connectionStates[identity] = needsPairing ? .needsPairing : (Task.isCancelled ? .offline : .failed)
                    self.clearRemoteState(for: identity)
                    // The registry can throw CancellationError when its transport
                    // drops during setup, even though this request is still live.
                    if !needsPairing && !Task.isCancelled {
                        self.scheduleReconnect(identity: identity, after: retryDelay)
                    }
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
        clearRemoteState(for: identity)
    }

    private func startConversationBackup(_ identity: RemoteMacIdentity) {
        conversationBackups.removeValue(forKey: identity)?.cancel()
        guard let backup = conversationBackup else { return }
        conversationBackups[identity] = Task { [weak self] in
            while !Task.isCancelled, self?.connectionState(for: identity) == .connected {
                do {
                    let earliestRetry = ContinuousClock.now + .seconds(5)
                    guard let send = try await self?.openProjectSetupChannel(identity: identity) else { return }
                    try await backup.refresh(peer: .init(deviceID: identity.id, fingerprint: identity.fingerprint), send: send)
                    _ = try await WorktreeConversationMigration.check(send(.projectSetup(.conversations(.waitForBackup))))
                    try await Task.sleep(until: earliestRetry, clock: .continuous)
                } catch {
                    do { try await Task.sleep(for: .seconds(60)) } catch { return }
                }
            }
        }
    }

    func disconnect(identity: RemoteMacIdentity) {
        pendingReconnects.removeValue(forKey: identity)?.cancel()
        conversationBackups.removeValue(forKey: identity)?.cancel()
        stopPaneFeedRecovery(identity: identity)
        connectAttempts.removeValue(forKey: identity)?.task.cancel()
        invalidatePaneControlQueue(for: identity)
        connectionRegistry.disconnect(identity: identity)
        if connectionStates[identity] != .offline {
            connectionStates[identity] = .offline
        }
        clearRemoteState(for: identity)
    }

    /// Forgets a saved host: disconnects it, then deletes its trust pin, saved
    /// Tailcat endpoint, cached snapshot and saved record. The host keeps
    /// trusting this Mac until removed from the host's paired-device list.
    /// A pin or record failure is rethrown and leaves the record saved.
    func removeSavedHost(_ remote: RemoteMac) async throws {
        let identity = RemoteMacIdentity(remote)
        disconnect(identity: identity)
        try await connectionRegistry.gitRelay?.revoke(host: .init(deviceID: remote.id, fingerprint: remote.fingerprint))
        await store.loadIfNeeded()
        let sharesDeviceID = store.remoteMacs.contains {
            $0.id == remote.id && $0.fingerprint != remote.fingerprint
        }
        if !sharesDeviceID {
            let pins = maintenancePins
            let id = remote.id
            do {
                try await Task.detached { try pins.remove(id: id) }.value
            } catch PinnedHostStore.Error.notFound {
                // A host with no surviving pin is still removable.
            }
        }
        do {
            try clearTailcatEndpoint(remote.fingerprint)
        } catch {
            // Best effort: the host is still removed, with its endpoint left in the Keychain.
            NSLog("[Graftty] could not delete a removed host's saved Tailcat endpoint: %@", String(describing: error))
        }
        if !sharesDeviceID {
            let cache = hostSnapshotCache
            let removedID = remote.id
            await Task.detached(priority: .utility) { cache.remove(hostID: removedID) }.value
            hostSnapshots[remote.id] = nil
            loadedHostSnapshotIDs.remove(remote.id)
            hostSnapshotSavedAt[remote.id] = nil
            connectionRegistry.clearResumeSeed(for: remote.id)
            worktreeDetails.removeEntries(matchingPrefix: "\(remote.id.value)\u{0}")
        }
        await agentLinkSessions.close(remote.id)
        try store.delete(id: remote.id, fingerprint: remote.fingerprint)
        compute.permissions.forget(.init(deviceID: remote.id, fingerprint: remote.fingerprint))
        // No await between the delete and this disconnect: a connect that
        // began during the awaits above is cancelled here, and later ones
        // are refused because the host is no longer saved.
        savedRemoteMacs = store.remoteMacs
        disconnect(identity: identity)
        await loadSavedRemotes()
        connectionStates[identity] = nil
        paneFeedFailures[identity] = nil
    }

    func activateRemoteNotification(_ event: RemoteNotificationEvent) {
        notificationActivation = event
        notificationActivationDidChange.send(event)
    }

    func consumeRemoteNotificationActivation() {
        notificationActivation = nil
    }

    func openTerminalSession(
        identity: RemoteMacIdentity,
        sessionName: String,
        preferPaged: Bool = MacPagedTerminalRenderer.isSupported,
        initialGrid: DisplayGrid? = nil,
        hello: TerminalAttachHello? = nil,
        visibility: TerminalVisibility? = nil,
        resume: TerminalResumeCursor? = nil,
        passThroughBinaryPaging: Bool = false,
        adaptiveOutputWindow: Bool = false
    ) async throws -> any WebSocketClient & Sendable {
        try await connectionRegistry.openTerminalSession(
            identity: identity,
            sessionName: sessionName,
            preferPaged: preferPaged,
            initialGrid: initialGrid,
            hello: hello,
            visibility: visibility,
            resume: resume,
            passThroughBinaryPaging: passThroughBinaryPaging,
            adaptiveOutputWindow: adaptiveOutputWindow
        )
    }

    func forwardedPortURL(on remoteMac: RemoteMac, worktreePath: String,
                          sessionName: String, binding: PortBinding) async throws -> URL {
        let identity = RemoteMacIdentity(remoteMac)
        guard let worktree = worktreePanesByRemote[identity]?.first(where: { $0.path == worktreePath }) else {
            throw RemoteWorktreePortTarget.Failure.unavailable
        }
        let target = try RemoteWorktreePortTarget(worktree: worktree, sessionName: sessionName, binding: binding)
        let response = try await sendWorktreeManagement(identity: identity,
            request: .openResource(worktreeID: worktreePath, request: .port(binding.port)))
        if case .error(code: "unsupported", _, _, _) = response {
            // Older runners authorize the direct channel without the port request.
            return try await connectionRegistry.forwardedURL(identity: identity, host: target.host, port: target.port)
        }
        guard case .openResource(.url(let url)) = response, let endpoint = BrowserDestination(url: url),
              endpoint.isLoopback, endpoint.numericHost == target.host, endpoint.port == binding.port else {
            throw RemoteWorktreePortTarget.Failure.unavailable
        }
        return try await connectionRegistry.forwardedURL(identity: identity, host: endpoint.host, port: target.port)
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
        _ request: PaneControlRequest, includeRelayed: Bool = false
    ) async -> PaneControlResponse? {
        let router = includeRelayed ? relayRouter : pairedClientRouter
        let translated: PaneControlRequest
        let identity: RemoteMacIdentity
        var splitRoute: RelayedPaneTarget?
        switch request {
        case .split(let target, let direction):
            guard let route = router.resolvePane(target) else { return nil }
            identity = route.identity
            splitRoute = route
            translated = .split(target: route.sessionName, direction: direction)
        case let .close(target, confirmIfRunning):
            guard let route = router.resolvePane(target) else { return nil }
            identity = route.identity
            translated = .close(target: route.sessionName, confirmIfRunning: confirmIfRunning)
        case .swap(let source, let target):
            guard let sourceRoute = router.resolvePane(source),
                  let targetRoute = router.resolvePane(target),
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
            guard let route = router.resolvePane(target) else { return nil }
            identity = route.identity
            translated = .equalize(target: route.sessionName)
        case .resize(let target, let direction, let amount, let viewportExtent):
            guard let route = router.resolvePane(target) else { return nil }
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
              let splitRoute else {
            return response
        }
        return .splitCreated(sessionName: router.registerCreatedPane(
            identity: identity,
            worktreePath: splitRoute.worktreePath,
            sessionName: sessionName,
            downstreamOwner: splitRoute.downstreamOwnerID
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

    func openProjectSetupChannel(identity: RemoteMacIdentity) async throws -> ProjectSetupSend {
        try await connectionRegistry.openProjectSetupChannel(identity: identity)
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

    static func detailCacheKey(identity: RemoteMacIdentity, worktreePath: String) -> String {
        "\(identity.id.value)\u{0}\(worktreePath)"
    }

    func hydrated(
        _ row: WorktreePanes,
        identity: RemoteMacIdentity,
        cacheWorktreePath: String? = nil
    ) -> WorktreePanes {
        worktreeDetails.hydrated(
            row,
            key: Self.detailCacheKey(identity: identity, worktreePath: cacheWorktreePath ?? row.path)
        )
    }

    func ensureDetailLoaded(for row: WorktreePanes, identity: RemoteMacIdentity) async {
        let key = Self.detailCacheKey(identity: identity, worktreePath: row.path)
        await worktreeDetails.ensureLoaded(for: row, key: key) { [weak self] worktreeID, knownRevision in
            guard let self else { return nil }
            let request = WorktreeManagementRequest.worktreeDetail(worktreeID: worktreeID, knownRevision: knownRevision)
            let isRelayed = await MainActor.run { self.relayRouter.resolveWorktree(worktreeID) != nil }
            let response: WorktreeManagementResponse?
            if isRelayed {
                response = await self.sendRelayedWorktreeManagement(request)
            } else {
                response = try? await self.sendWorktreeManagement(identity: identity, request: request)
            }
            guard case .worktreeDetail(let result) = response else { return nil }
            return result
        }
    }

    func agentChatConnection(
        identity: RemoteMacIdentity, worktreePath: String, agentID: String, features: AgentChatFeatures = .fullChat
    ) -> AgentChatConnection {
        connectionRegistry.agentChatConnection(identity: identity, worktreePath: worktreePath, agentID: agentID, features: features)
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

    func setWorktreeQueue(_ action: WorktreeQueueAction, worktree: WorktreePanes, on remoteMac: RemoteMac) async throws {
        guard let repositoryID = worktree.repositoryID, let entryID = worktree.sidebar?.entryID else { throw ProjectControlError.unavailable }
        try expectOK(await sendWorktreeManagement(identity: RemoteMacIdentity(remoteMac),
            request: .setWorktreeQueue(repositoryID: repositoryID, worktreeID: worktree.path, entryID: entryID, action: action)))
    }

    func setWorktreePinned(_ isPinned: Bool, rank: String?, worktree: WorktreePanes, on remoteMac: RemoteMac) async throws {
        guard let repositoryID = worktree.repositoryID else { throw ProjectControlError.unavailable }
        try expectOK(await sendWorktreeManagement(identity: RemoteMacIdentity(remoteMac),
            request: .setWorktreePinned(repositoryID: repositoryID, worktreeID: worktree.path, isPinned: isPinned, rank: rank)))
    }

    func setWorktreeAutoTrack(_ isEnabled: Bool, worktree: WorktreePanes, on remoteMac: RemoteMac) async throws {
        guard let repositoryID = worktree.repositoryID else { throw ProjectControlError.unavailable }
        try expectOK(await sendWorktreeManagement(identity: RemoteMacIdentity(remoteMac),
            request: .setWorktreeAutoTrack(repositoryID: repositoryID, worktreeID: worktree.path, isEnabled: isEnabled)))
    }

    /// A row on an older host, which has no rank to write.
    func moveWorktree(_ source: WorktreePanes, relativeTo target: WorktreePanes, after: Bool, on remoteMac: RemoteMac) async throws {
        guard let repositoryID = source.repositoryID else { throw ProjectControlError.unavailable }
        try expectOK(await sendWorktreeManagement(identity: RemoteMacIdentity(remoteMac),
            request: .moveWorktree(repositoryID: repositoryID, worktreeID: source.path, relativeTo: target.path, after: after)))
    }

    func renameWorktree(target: String, name: String, on host: String) async throws {
        await loadSavedRemotes()
        let remoteMac = try savedRemote(matching: host)
        try expectOK(await sendWorktreeManagement(identity: RemoteMacIdentity(remoteMac),
            request: .renameByAddress(address: target, name: name)))
    }

    func renameWorktree(_ worktree: WorktreePanes, name: String, on remoteMac: RemoteMac) async throws {
        let request = WorktreeManagementRequest.rename(worktreeID: worktree.path, name: name)
        if worktree.path.hasPrefix("relay-worktree-") {
            guard let response = await sendRelayedWorktreeManagement(request) else {
                throw ProjectControlError.unavailable
            }
            try expectOK(response)
        } else {
            try expectOK(await sendWorktreeManagement(identity: RemoteMacIdentity(remoteMac), request: request))
        }
    }

    func expectOK(_ response: WorktreeManagementResponse) throws {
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
                launchDefaultAgent: agent.launchAgent,
                agent: agent
            )
        )
        _ = try? await refreshRepositories(on: remoteMac)
        return response
    }

    func deleteWorktree(
        on remoteMac: RemoteMac,
        worktreePath: String,
        force: Bool,
        endProcesses: [DetachedProcess] = []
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
            request: .delete(worktreeID: worktreePath, force: force, endProcesses: endProcesses)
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
    func sidebarRelaySnapshot(
        includeRelayed: Bool = false,
        excludingDeviceIDs: Set<RemoteDeviceID> = []
    ) async -> SidebarRelaySnapshot {
        let router = includeRelayed ? relayRouter : pairedClientRouter
        var result = SidebarRelaySnapshot()
        var snapshots: [RemoteMacIdentity: [WorktreePanes]] = [:]
        let persistCache = excludingDeviceIDs.isEmpty
        for mac in savedRemoteMacs where connectionState(for: RemoteMacIdentity(mac)) == .connected
            && paneFeedFailures[RemoteMacIdentity(mac)] == nil {
            if !includeRelayed, excludingDeviceIDs.contains(mac.id) {
                let identity = RemoteMacIdentity(mac)
                snapshots[identity] = worktreePanesByRemote[identity] ?? []
                continue
            }
            let identity = RemoteMacIdentity(mac)
            let frame = await connectionRegistry.panesSnapshot(for: identity)
            guard connectionState(for: identity) == .connected, paneFeedFailures[identity] == nil,
                  savedRemoteMacs.contains(where: { RemoteMacIdentity($0) == identity }) else { continue }
            let rows: [WorktreePanes]
            let sidebar: SidebarSnapshot?
            if case .snapshot(let worktrees, let metadata, _) = frame {
                rows = worktrees.map { RemoteWorktreeRelayRouter.normalizingSidebarIdentity($0, ownerID: mac.id, ownerLabel: mac.label) }
                sidebar = metadata
            } else {
                rows = worktreePanesByRemote[identity] ?? []
                sidebar = nil
            }
            snapshots[identity] = rows
            let projects = sidebar?.projects ?? SidebarProjection.projects(rows)
            let promoted = router.promoteProjects(
                projects,
                from: mac,
                includeRelayed: includeRelayed,
                excludingDeviceIDs: excludingDeviceIDs,
                updateRoutes: true
            )
            result.projects += promoted
            if persistCache {
                rememberSnapshot(of: mac, projects: promoted.filter { $0.owner?.deviceID == mac.id }, rows: rows.filter { ($0.origin?.relayDepth ?? 0) == 0 })
            }
            if sidebar != nil {
                result.authoritativeOwnerIDs.insert(mac.id)
                if includeRelayed { result.authoritativeOwnerIDs.formUnion(promoted.filter(\.isAvailable).compactMap { $0.owner?.deviceID }) }
            }
        }
        result.worktrees = router.promotedWorktrees(
            snapshots: snapshots,
            remoteMacs: savedRemoteMacs,
            includeRelayed: includeRelayed,
            excludingDeviceIDs: excludingDeviceIDs,
            updateRoutes: true
        )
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

    /// The value inputs to promoted rows, raw routes and the sleeping snapshot.
    /// Reading them shares their storage until a host changes.
    struct SidebarInputs: Equatable {
        let hosts: [RemoteMac]
        let rows: [RemoteMacIdentity: [WorktreePanes]]
        let connections: [RemoteMacIdentity: RemoteMacConnectionState]
        let failures: [RemoteMacIdentity: String]
        let wakeable: Set<RemoteDeviceID>
        let snapshots: [RemoteDeviceID: HostSnapshotCache.Snapshot]
    }

    var sidebarInputs: SidebarInputs {
        SidebarInputs(hosts: savedRemoteMacs, rows: worktreePanesByRemote, connections: connectionStates,
                      failures: paneFeedFailures, wakeable: wakeableHostIDs, snapshots: hostSnapshots)
    }

    struct SleepingSnapshot: Equatable {
        var hostIDs: Set<RemoteDeviceID> = []
        var projects: [SidebarProject] = []
        var rows: [WorktreePanes] = []
    }

    /// The last report from each unreachable host that can be woken. Its rows
    /// have to stay visible, or there would be nothing to open to wake it.
    /// Deliberately separate from `worktreePanesByRemote`, so they're never relayed.
    func sleepingSnapshot() -> SleepingSnapshot {
        var result = SleepingSnapshot()
        for mac in savedRemoteMacs where wakeableHostIDs.contains(mac.id) {
            guard connectionState(for: RemoteMacIdentity(mac)) != .connected,
                  let snapshot = hostSnapshots[mac.id] else { continue }
            let origin = WorktreeOrigin(deviceID: mac.id, deviceLabel: mac.label, relayDepth: 0)
            result.hostIDs.insert(mac.id)
            result.rows += snapshot.rows.map { $0.with(origin: origin) }
            result.projects += snapshot.projects.map { project in
                var project = project
                project.isAvailable = false
                project.repositoryID = RemoteWorktreeRelayRouter.sleepingProjectAlias(project.id, identity: RemoteMacIdentity(mac))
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
        _ = await sidebarRelaySnapshot(includeRelayed: true)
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
        hostSnapshotCache.enqueueSave(hostID: mac.id, projects: projects, rows: rows)
    }

    func notificationProjectIdentity(
        for event: RemoteNotificationEvent,
        iconCache: ProjectIconCache? = nil
    ) async -> (SidebarProject, Data?)? {
        let iconCache = iconCache ?? SidebarHostController.shared.remoteIconCache
        guard let fallback = event.identityProject else { return nil }
        guard let mac = savedRemoteMacs.first(where: { mac in
            event.originFingerprint == RemoteMacIdentity(mac).fingerprint
        }) else { return (fallback, nil) }
        let snapshot = await sidebarSnapshot(for: mac)
        var project = snapshot?.projects.first { $0.id == fallback.id } ?? fallback
        for _ in 0..<2 {
            guard let revision = project.iconRevision else { return (project, nil) }
            let cacheKey = ProjectIconCache.Key(projectID: project.id, owner: project.owner?.deviceID ?? mac.id)
            if let cached = iconCache.cachedIcon(forKey: cacheKey, revision: revision) {
                return (project, cached)
            }
            let response = try? await sendWorktreeManagement(identity: RemoteMacIdentity(mac),
                request: .projectIcon(repositoryID: project.repositoryID, revision: revision))
            let current = await sidebarSnapshot(for: mac)?.projects.first { $0.id == fallback.id } ?? project
            project = current
            if current.iconRevision != revision { continue }
            if case .icon(let data?) = response {
                let thumbnail = await Task.detached(priority: .utility) {
                    PNGThumbnail.projectIcon(data, revision: revision)
                }.value
                return (current, thumbnail)
            }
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
                promoted += pairedClientRouter.promotedRepositories(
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

    func sendRelayedWorktreeManagement(_ request: WorktreeManagementRequest) async -> WorktreeManagementResponse? {
        await sendRelayedWorktreeManagement(request, through: relayRouter)
    }

    func sendPairedClientWorktreeManagement(_ request: WorktreeManagementRequest) async -> WorktreeManagementResponse? {
        await sendRelayedWorktreeManagement(request, through: pairedClientRouter)
    }

    private func sendRelayedWorktreeManagement(
        _ request: WorktreeManagementRequest, through router: RemoteWorktreeRelayRouter
    ) async -> WorktreeManagementResponse? {
        switch request {
        case .compute, .hostFile, .hostApproval, .projectSetup, .setupProject, .agentSkills, .placement, .renameRemoteMac, .renameByAddress: return nil // Admission belongs to the directly authenticated parent.
        case let .agentModels(provider, target):
            guard let target else { return nil }
            if let route = router.resolveWorktree(target) {
                return await forwardManagement(identity: route.identity, request: .agentModels(provider: provider, target: route.path))
            }
            guard let route = router.resolveRepository(target) else { return nil }
            return await forwardManagement(identity: route.identity, request: .agentModels(provider: provider, target: route.repositoryID))
        case let .addAgent(worktreeID, provider, model, operationID):
            guard let route = router.resolveWorktree(worktreeID) else { return nil }
            let response = await forwardManagement(identity: route.identity,
                request: .addAgent(worktreeID: route.path, provider: provider, model: model, operationID: operationID))
            guard case .created(let path, let pane) = response else { return response }
            let promoted = router.registerCreatedWorktree(identity: route.identity, path: path, paneSessionName: pane, downstreamOwner: route.downstreamOwnerID)
            return .created(worktreeID: promoted.worktreeID, paneID: promoted.paneID)
        case let .agentConversation(worktreeID, agentID, action):
            guard let route = router.resolveWorktree(worktreeID) else { return nil }
            return await forwardManagement(identity: route.identity,
                request: .agentConversation(worktreeID: route.path, agentID: agentID, action: action))
        case .worktreeAgentCompletions(let worktreeID):
            guard let route = router.resolveWorktree(worktreeID) else { return nil }
            let response = await forwardManagement(identity: route.identity,
                request: .worktreeAgentCompletions(worktreeID: route.path))
            guard case .agentCompletions(let candidates) = response else { return response }
            // Match the viewer's opaque current-worktree ID while leaving
            // inserted addresses relative to the terminal-owning host.
            return .agentCompletions(candidates.map { candidate in
                var result = candidate
                if result.worktreePath == route.path { result.worktreePath = worktreeID }
                return result
            })
        case let .openResource(worktreeID, request):
            if case .port = request {
                return .error(code: "port-route-unavailable", message: "Connect directly to this worktree's host to open its ports.", forceAllowed: false, shortStatus: nil)
            }
            if case .authenticate = request {
                return .error(code: "authentication-route-unavailable", message: "Connect directly to this worktree's host to complete sign-in.", forceAllowed: false, shortStatus: nil)
            }
            // An offer is addressed to a directly connected device, never to one behind a relay.
            if case .openOnHost = request { return nil }
            guard let route = router.resolveWorktree(worktreeID) else { return nil }
            if case let .read(id, _) = request {
                let listed = await forwardManagement(identity: route.identity, request: .openResource(worktreeID: route.path, request: .list))
                guard case .openResource(.offers(let offers)) = listed,
                      offers.contains(where: { $0.id == id && canForwardOffer($0, through: router) }) else { return nil }
            }
            let response = await forwardManagement(
                identity: route.identity,
                request: .openResource(worktreeID: route.path, request: request)
            )
            // A direct-tcpip browser channel terminates on this intermediary,
            // not the Mac that owns the relayed worktree. Files can be relayed
            // safely; hide URL offers until the tunnel protocol carries a route.
            if case .openResource(.offers(let offers)) = response {
                let files = offers.filter { canForwardOffer($0, through: router) }
                return .openResource(.offers(files.map { router.promotedOffer($0, in: route) }))
            }
            return response

        case .runnerUpdate, .agentCompletions, .watchAccess, .tailcatEndpoint, .wakeOnLAN, .hostPresentation, .listRemoteMacConnections, .moveProject,
             .connectRemoteMac:
            return nil

        case .listRepositories:
            return .repositories(await promotedRepositoriesForRelay())

        case .create(let repositoryID, let worktreeName, let branchName, let existingSource, let launchDefaultAgent, let agent):
            guard let route = router.resolveRepository(repositoryID) else {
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
                let promoted = router.registerCreatedWorktree(
                    identity: route.identity,
                    path: worktreeID,
                    paneSessionName: paneID, downstreamOwner: route.downstreamOwnerID
                )
                return .created(
                    worktreeID: promoted.worktreeID,
                    paneID: promoted.paneID
                )
            } catch {
                return Self.downstreamManagementError(error)
            }

        case .pullDefaultBranch(let repositoryID):
            guard let route = router.resolveRepository(repositoryID) else {
                return nil
            }
            return await forwardManagement(
                identity: route.identity,
                request: .pullDefaultBranch(repositoryID: route.repositoryID)
            )

        case .open(let worktreeID):
            guard let route = router.resolveWorktree(worktreeID) else {
                return nil
            }
            return await forwardManagement(
                identity: route.identity,
                request: .open(worktreeID: route.path)
            )

        case .rename(let worktreeID, let name):
            guard let route = router.resolveWorktree(worktreeID) else { return nil }
            return await forwardManagement(identity: route.identity, request: .rename(worktreeID: route.path, name: name))

        case .deletionPreview(let worktreeID):
            guard let route = router.resolveWorktree(worktreeID) else { return nil }
            return await forwardManagement(identity: route.identity, request: .deletionPreview(worktreeID: route.path))

        case .delete(let worktreeID, let force, let endProcesses):
            guard let route = router.resolveWorktree(worktreeID) else {
                return nil
            }
            let response = await forwardManagement(
                identity: route.identity,
                request: .delete(worktreeID: route.path, force: force, endProcesses: endProcesses)
            )
            if case .deleted = response {
                removeCachedWorktree(
                    path: route.path,
                    from: route.identity
                )
            }
            return response

        case let .worktreeIcon(worktreeID, revision, preferSVG):
            guard let route = router.resolveWorktree(worktreeID) else { return nil }
            return await forwardManagement(
                identity: route.identity,
                request: .worktreeIcon(worktreeID: route.path, revision: revision, preferSVG: preferSVG)
            )

        case let .worktreeDetail(worktreeID, knownRevision):
            guard let route = router.resolveWorktree(worktreeID) else { return nil }
            // When relaying an older v1/v2/v2z downstream host that sent full
            // inline cold detail, serve directly from the cached row so older
            // hosts that don't understand `.worktreeDetail` still work seamlessly.
            if let cachedRow = worktreePanesByRemote[route.identity]?.first(where: {
                $0.path == route.path && (router !== pairedClientRouter || ($0.origin?.relayDepth ?? 0) == 0)
            }) {
                let localResult = cachedRow.worktreeDetailResult(knownRevision: knownRevision)
                if case .empty = localResult {
                    // Downstream row is already hot-projected (v3) or has no inline detail; forward upstream.
                } else {
                    return .worktreeDetail(localResult)
                }
            }
            return await forwardManagement(
                identity: route.identity,
                request: .worktreeDetail(worktreeID: route.path, knownRevision: knownRevision)
            )

        case let .projectIcon(repositoryID, revision):
            guard let route = router.resolveRepository(repositoryID) else { return nil }
            return await forwardManagement(identity: route.identity, request: .projectIcon(repositoryID: route.repositoryID, revision: revision))

        case let .setWorktreeOrder(repositoryID, mode):
            guard let route = router.resolveRepository(repositoryID) else { return nil }
            return await forwardManagement(identity: route.identity, request: .setWorktreeOrder(repositoryID: route.repositoryID, mode: mode))

        case let .moveWorktree(repositoryID, worktreeID, relativeTo, after):
            guard let repo = router.resolveRepository(repositoryID),
                  let worktree = router.resolveWorktree(worktreeID),
                  let target = router.resolveWorktree(relativeTo),
                  repo.identity == worktree.identity, repo.identity == target.identity else { return nil }
            return await forwardManagement(identity: repo.identity, request: .moveWorktree(repositoryID: repo.repositoryID, worktreeID: worktree.path, relativeTo: target.path, after: after))

        case let .setPinnedRank(repositoryID, worktreeID, rank):
            guard let repo = router.resolveRepository(repositoryID),
                  let worktree = router.resolveWorktree(worktreeID),
                  repo.identity == worktree.identity else { return nil }
            return await forwardManagement(identity: repo.identity, request: .setPinnedRank(repositoryID: repo.repositoryID, worktreeID: worktree.path, rank: rank))

        case let .setWorktreeQueue(repositoryID, worktreeID, entryID, action):
            guard let repo = router.resolveRepository(repositoryID),
                  let worktree = router.resolveWorktree(worktreeID),
                  repo.identity == worktree.identity else { return nil }
            return await forwardManagement(identity: repo.identity, request: .setWorktreeQueue(
                repositoryID: repo.repositoryID, worktreeID: worktree.path, entryID: entryID, action: action))

        case let .setWorktreePinned(repositoryID, worktreeID, isPinned, rank):
            guard let repo = router.resolveRepository(repositoryID),
                  let worktree = router.resolveWorktree(worktreeID),
                  repo.identity == worktree.identity else { return nil }
            return await forwardManagement(identity: repo.identity, request: .setWorktreePinned(repositoryID: repo.repositoryID, worktreeID: worktree.path, isPinned: isPinned, rank: rank))

        case let .setWorktreeAutoTrack(repositoryID, worktreeID, isEnabled):
            guard let repo = router.resolveRepository(repositoryID),
                  let worktree = router.resolveWorktree(worktreeID),
                  repo.identity == worktree.identity else { return nil }
            return await forwardManagement(identity: repo.identity, request: .setWorktreeAutoTrack(
                repositoryID: repo.repositoryID, worktreeID: worktree.path, isEnabled: isEnabled))

        case let .setProjectRank(repositoryID, rank, changedAt):
            guard let repo = router.resolveRepository(repositoryID) else { return nil }
            return await forwardManagement(identity: repo.identity, request: .setProjectRank(repositoryID: repo.repositoryID, rank: rank, changedAt: changedAt))

        case let .acknowledgeOccurrence(worktreeID, paneID, occurrence):
            guard let route = router.resolveWorktree(worktreeID) else { return nil }
            var downstreamPane: String?
            if let paneID {
                guard let pane = router.resolvePane(paneID), pane.identity == route.identity,
                      pane.worktreePath == route.path else { return nil }
                downstreamPane = pane.sessionName
            }
            return await forwardManagement(identity: route.identity, request: .acknowledgeOccurrence(worktreeID: route.path, paneID: downstreamPane, occurrence: occurrence))

        case let .explainRequest(worktreeID, paneID):
            guard let route = router.resolveWorktree(worktreeID), let pane = router.resolvePane(paneID),
                  pane.identity == route.identity, pane.worktreePath == route.path else { return nil }
            return await forwardManagement(identity: route.identity, request: .explainRequest(worktreeID: route.path, paneID: pane.sessionName))

        case let .terminalText(worktreeID, paneID, lines):
            guard let route = router.resolveWorktree(worktreeID), let pane = router.resolvePane(paneID),
                  pane.identity == route.identity, pane.worktreePath == route.path else { return nil }
            return await forwardManagement(identity: route.identity, request: .terminalText(
                worktreeID: route.path, paneID: pane.sessionName, lines: lines))

        case let .answerRequest(worktreeID, paneID, occurrence, text, sender):
            guard let route = router.resolveWorktree(worktreeID), let pane = router.resolvePane(paneID),
                  pane.identity == route.identity, pane.worktreePath == route.path else { return nil }
            return await forwardManagement(identity: route.identity, request: .answerRequest(
                worktreeID: route.path, paneID: pane.sessionName, occurrence: occurrence, text: text, sender: sender))

        case .acknowledge(let worktreeID, let paneID):
            guard let worktreeRoute = router.resolveWorktree(worktreeID)
            else { return nil }
            let downstreamPaneID: String?
            if let paneID {
                guard let paneRoute = router.resolvePane(paneID),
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

    /// The owning host lists what this Mac may see. A resource addressed to this Mac
    /// is not for the clients behind it. Previews stay hidden only from paired clients.
    private func canForwardOffer(_ offer: RemoteOpenOffer, through router: RemoteWorktreeRelayRouter) -> Bool {
        offer.url == nil && offer.browserOwnerDeviceID == nil
            && (router !== pairedClientRouter || offer.previewOwnerDeviceID == nil)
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

    func promotedWorktreesForRelay(includeRelayed: Bool = false, deduplicate: Bool = true,
                                  recordSource: ((WorktreePanes, WorktreePanes) -> Void)? = nil) -> [WorktreePanes] {
        let router = includeRelayed ? relayRouter : pairedClientRouter
        let rows = router.promotedWorktrees(
            snapshots: healthyWorktreeSnapshots,
            remoteMacs: savedRemoteMacs,
            includeRelayed: includeRelayed, recordSource: recordSource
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

    func connectHost(_ remoteMac: RemoteMac) async throws {
        let identity = RemoteMacIdentity(remoteMac)
        guard savedRemoteMacs.contains(where: { RemoteMacIdentity($0) == identity }) else {
            throw ProjectControlError.unavailable
        }
        _ = try await connectFromUserSelection(to: remoteMac)
        guard paneFeedFailures[identity] != nil else { return }
        do {
            try await connectionRegistry.renewPaneFeed(identity: identity)
        } catch where connectionState(for: identity) != .connected {
            // Renewal found the connection dead and closed it.
            _ = try await connectFromUserSelection(to: remoteMac)
        }
    }

    /// Connects and refreshes `worktree` on `remoteMac` directly when the host
    /// is not yet connected (for example, waking a sleeping Mac).
    func ensureWorktree(_ worktree: WorktreePanes, on remoteMac: RemoteMac) async throws -> WorktreePanes {
        let identity = RemoteMacIdentity(remoteMac)
        if connectionState(for: identity) != .connected || paneFeedFailures[identity] != nil {
            try await connectHost(remoteMac)
        }
        if case .snapshot(let rows, _, _) = await connectionRegistry.panesSnapshot(for: identity) {
            applyPaneSnapshot(rows, from: identity)
        }
        return worktreePanesByRemote[identity]?.first { $0.path == worktree.path } ?? worktree
    }

    func relayTerminalTarget(alias: String, includeRelayed: Bool = false) throws -> (RelayedPaneTarget, RemoteMac) {
        guard let target = (includeRelayed ? relayRouter : pairedClientRouter).resolvePane(alias),
              let remoteMac = savedRemoteMacs.first(where: {
                  RemoteMacIdentity($0) == target.identity
              }) else {
            throw RelayError.unknownPaneAlias(alias)
        }
        return (target, remoteMac)
    }

    private func relayedTerminalClient(
        alias: String,
        preferPaged: Bool,
        initialGrid: DisplayGrid?,
        hello: TerminalAttachHello? = nil,
        visibility: TerminalVisibility? = nil,
        resume: TerminalResumeCursor? = nil,
        passThroughBinaryPaging: Bool = false,
        includeRelayed: Bool
    ) async throws -> any WebSocketClient & Sendable {
        let (target, remoteMac) = try relayTerminalTarget(alias: alias, includeRelayed: includeRelayed)
        relayOwnershipStore?.register(sessionName: alias, worktreePath: (includeRelayed ? relayRouter : pairedClientRouter).worktreeAlias(for: target))
        _ = try await connect(to: remoteMac)
        return try await openTerminalSession(
            identity: target.identity,
            sessionName: target.sessionName,
            preferPaged: preferPaged,
            initialGrid: initialGrid,
            hello: hello,
            visibility: visibility,
            resume: resume,
            passThroughBinaryPaging: passThroughBinaryPaging
        )
    }

    private func openRelayedTerminalClient(
        alias: String,
        preferPaged: Bool,
        initialGrid: DisplayGrid?,
        visibility: TerminalVisibility?,
        resume: TerminalResumeCursor?,
        passThroughBinaryPaging: Bool,
        includeRelayed: Bool = false
    ) async throws -> (
        client: any WebSocketClient & Sendable,
        displayClientID: DisplayClientID,
        grid: DisplayGrid,
        visibility: TerminalVisibility
    ) {
        let displayClientID = DisplayClientID(UUID().uuidString)
        let grid = initialGrid ?? .daemonFallback
        let effectiveVisibility = visibility ?? .visible
        let hello = TerminalAttachHello(
            clientID: displayClientID,
            kind: .mac,
            role: .preview,
            visible: false,
            cols: grid.cols,
            rows: grid.rows,
            // The owning host sees this Mac, which would not open another device's link.
            opensLinks: nil
        )
        let client = try await relayedTerminalClient(
            alias: alias,
            preferPaged: preferPaged,
            initialGrid: initialGrid,
            hello: hello,
            visibility: effectiveVisibility,
            resume: resume,
            passThroughBinaryPaging: passThroughBinaryPaging,
            includeRelayed: includeRelayed
        )
        return (client, displayClientID, grid, effectiveVisibility)
    }

    func openRelayedTerminal(
        alias: String,
        initialGrid: DisplayGrid? = nil,
        visibility: TerminalVisibility? = nil,
        resume: TerminalResumeCursor? = nil,
        includeRelayed: Bool = false
    ) async throws -> RelayedTerminalByteStream {
        let opened = try await openRelayedTerminalClient(
            alias: alias,
            preferPaged: false,
            initialGrid: initialGrid,
            visibility: visibility,
            resume: resume,
            passThroughBinaryPaging: false,
            includeRelayed: includeRelayed
        )
        return RelayedTerminalByteStream(
            client: opened.client,
            displayClientID: opened.displayClientID,
            initialGrid: opened.grid,
            initialVisibility: opened.visibility
        )
    }

    func openRelayedPagedTerminal(
        alias: String,
        initialGrid: DisplayGrid? = nil,
        visibility: TerminalVisibility? = nil,
        resume: TerminalResumeCursor? = nil
    ) async throws -> RelayedPagedTerminalStream {
        let opened = try await openRelayedTerminalClient(
            alias: alias,
            preferPaged: true,
            initialGrid: initialGrid,
            visibility: visibility,
            resume: resume,
            passThroughBinaryPaging: true
        )
        return try RelayedPagedTerminalStream(
            client: opened.client,
            displayClientID: opened.displayClientID,
            initialGrid: opened.grid,
            initialVisibility: opened.visibility
        )
    }

    private func clearRemoteState(for identity: RemoteMacIdentity) {
        let removedPanes = worktreePanesByRemote[identity] != nil
        if removedPanes {
            worktreePanesByRemote[identity] = nil
        }
        if repositoriesByRemote[identity] != nil {
            repositoriesByRemote[identity] = nil
        }
        resetNotificationSnapshot(for: identity)
        relayRouter.evictHost(identity)
        pairedClientRouter.evictHost(identity)
        if removedPanes {
            worktreePanesDidChange.send(worktreePanesByRemote)
        }
    }

    private func applyPaneSnapshot(
        _ snapshot: [WorktreePanes],
        from identity: RemoteMacIdentity
    ) {
        let recoveredFeed = paneFeedFailures[identity] != nil
        if recoveredFeed {
            paneFeedFailures[identity] = nil
        }
        let remoteMac = savedRemoteMacs.first { RemoteMacIdentity($0) == identity }
        let ownerLabel = remoteMac?.label ?? identity.id.value
        let normalized = snapshot.map {
            RemoteWorktreeRelayRouter.normalizingSidebarIdentity($0, ownerID: identity.id, ownerLabel: ownerLabel)
        }
        let snapshotChanged = worktreePanesByRemote[identity] != normalized
        if snapshotChanged {
            worktreePanesByRemote[identity] = normalized
        }
        if snapshotChanged || recoveredFeed || !notificationSnapshotsPrimed.contains(identity) {
            processAttentionTransitions(normalized, from: identity)
        }
        if snapshotChanged || recoveredFeed {
            if let remoteMac {
                relayRouter.updateRoutes(for: remoteMac, snapshot: normalized)
                pairedClientRouter.updateRoutes(for: remoteMac, snapshot: normalized)
            } else {
                relayRouter.evictHost(identity)
                pairedClientRouter.evictHost(identity)
            }
        }
        if snapshotChanged {
            worktreePanesDidChange.send(worktreePanesByRemote)
        }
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
        let isTimedPrompt = kind == .agentStop && recapTitle == nil && attentionTimestamp != nil
        let key = RemoteAttentionKey(
            worktreeID: worktree.path,
            paneID: paneID,
            text: isTimedPrompt ? nil : recapTitle.map { $0 + "\n" + text } ?? text,
            kind: kind,
            attentionTimestamp: attentionTimestamp
        )
        let worktreeName = worktree.displayName.isEmpty
            ? worktree.displayBranch
            : worktree.displayName
        let shown = kind == .agentStop && recapTitle == nil ? AgentPermissionText.withoutAction(text) : text
        let title = kind == .agentStop ? (worktree.sidebar?.brief?.title ?? recapTitle ?? shown) : "Notification from \(remoteMac.label)"
        let body: String
        if recapTitle != nil {
            let identity = [worktree.effectiveEmoji, worktreeName].compactMap { $0 }.joined(separator: " ")
            body = "\(identity) on \(remoteMac.label)\n\(shown)"
        } else {
            body = kind == .agentStop
                ? "\(worktreeName) on \(remoteMac.label): \(shown)"
                : "\(worktreeName): \(shown)"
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
        guard var rows = worktreePanesByRemote[identity] else { return }
        let before = rows.count
        rows.removeAll { $0.path == path }
        guard rows.count != before else { return }
        worktreePanesByRemote[identity] = rows
        if paneFeedFailures[identity] == nil,
           let remoteMac = savedRemoteMacs.first(where: { RemoteMacIdentity($0) == identity }) {
            relayRouter.updateRoutes(for: remoteMac, snapshot: rows)
            pairedClientRouter.updateRoutes(for: remoteMac, snapshot: rows)
        } else {
            relayRouter.evictHost(identity)
            pairedClientRouter.evictHost(identity)
        }
        worktreePanesDidChange.send(worktreePanesByRemote)
    }

    func pairedKind(for remote: RemoteMac) -> RemoteDeviceKind? {
        guard let entry = pairedHostKinds.byDeviceID[remote.id], entry.fingerprint == remote.fingerprint else { return nil }
        return entry.kind
    }

    func maintenanceHost(for remote: RemoteMac) -> PinnedHost? {
        let host = pairedHosts[remote.id]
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

    func recordPairingResult(_ result: RemoteMacPairingSaveResult, transport: RemoteHostTransport = .tailcat, directEndpoint: DirectSSHEndpoint? = nil, maintenanceDestination: LinuxHostDestination? = nil) throws {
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
        pairedHosts[pinnedHost.id] = pinnedHost
        pinGeneration &+= 1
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
}
