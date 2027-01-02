import CryptoKit
import Foundation
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient
import GrafttyTailcat

struct RemoteMacIdentity: Hashable, Sendable {
    var id: RemoteDeviceID
    var fingerprint: RemoteIdentityFingerprint

    init(id: RemoteDeviceID, fingerprint: RemoteIdentityFingerprint) {
        self.id = id
        self.fingerprint = fingerprint
    }

    init(_ remoteMac: RemoteMac) {
        self.init(id: remoteMac.id, fingerprint: remoteMac.fingerprint)
    }

    /// Names this host in saved keys. It must stay the same across launches.
    var storageKey: String { "\(id.value).\(fingerprint.rawBytes.base64EncodedString())" }

    /// The key of one of this host's tabs in this device's `AgentViewState`.
    func agentTab(worktreePath: String, session: String) -> AgentTabKey {
        AgentTabKey(host: storageKey, worktreePath: worktreePath, session: session)
    }

    /// Previews of a paired host's worktrees use this key where local ones use their path.
    func previewKey(_ worktreePath: String) -> String { "remote-preview:\(self):" + worktreePath }
    /// The worktree path in `key`, when it names one of this host's worktrees.
    func previewedPath(_ key: String) -> String? {
        let prefix = previewKey("")
        return key.hasPrefix(prefix) ? String(key.dropFirst(prefix.count)) : nil
    }
}

@MainActor
final class RemoteMacConnectionRegistry {
    private struct InFlightAttempt {
        let id: UUID
        let replacesExistingHostConnection: Bool
        let allowsWake: Bool
        let task: Task<Entry, Error>
    }

    private struct DisconnectWork {
        let entry: Entry?
        let attempt: InFlightAttempt?
    }

    struct Entry: Identifiable, Equatable, Sendable {
        let id: UUID
        let identity: RemoteMacIdentity
        var remoteMac: RemoteMac
        let createdAt: Date
        let connection: any RemoteHostLink
        var paneEnvironment: RemoteMacPaneEnvironment

        func sendPaneControl(
            _ request: PaneControlRequest
        ) async throws -> PaneControlResponse {
            guard let client = paneEnvironment.paneControlClient else {
                throw ConnectionError.paneEnvironmentUnavailable(identity)
            }
            switch request {
            case let .split(target, direction):
                return try await client.split(target: target, direction: direction)
            case let .close(target, confirmIfRunning):
                return try await client.close(target: target, confirmIfRunning: confirmIfRunning)
            case let .swap(source, target):
                return try await client.swap(source: source, target: target)
            case .equalize(let target):
                return try await client.equalize(target: target)
            case let .resize(
                target,
                direction,
                amount,
                viewportExtent
            ):
                return try await client.resize(
                    target: target,
                    direction: direction,
                    amount: amount,
                    viewportExtent: viewportExtent
                )
            }
        }

        static func == (lhs: Entry, rhs: Entry) -> Bool {
            lhs.id == rhs.id
                && lhs.identity == rhs.identity
                && lhs.remoteMac == rhs.remoteMac
                && lhs.createdAt == rhs.createdAt
        }
    }

    typealias ConnectionFactory = @MainActor @Sendable (RemoteMac, RemoteMacIdentity) async throws -> Entry
    typealias IntentAwareConnectionFactory = @MainActor @Sendable (
        RemoteMac,
        RemoteMacIdentity,
        Bool
    ) async throws -> Entry
    typealias WakeAwareConnectionFactory = @MainActor @Sendable (
        RemoteMac,
        RemoteMacIdentity,
        Bool,
        Bool
    ) async throws -> Entry
    typealias IdentityProvider = @MainActor @Sendable () throws -> Curve25519.Signing.PrivateKey
    typealias PinnedHostProvider = @Sendable (RemoteDeviceID) -> PinnedHost?
    typealias PinnedHostUpdater = @Sendable (PinnedHost) throws -> Void
    typealias DirectHostConnectionFactory = @MainActor @Sendable (
        Curve25519.Signing.PrivateKey,
        RemoteIdentityFingerprint
    ) -> any DirectHostLink
    typealias PaneEnvironmentBuilder = @Sendable (
        any RemoteHostLink,
        @escaping @Sendable ([WorktreePanes]) async -> Void,
        @escaping @Sendable (String) async -> Void
    ) async -> RemoteMacPaneEnvironment
    typealias PaneSnapshotHandler = @MainActor @Sendable (RemoteMacIdentity, [WorktreePanes]) -> Void
    typealias ConnectionStateHandler = @MainActor @Sendable (
        RemoteMacIdentity,
        RemoteHostConnectionState
    ) -> Void

    /// How hosts are reached over Tailcat; injectable for tests. Endpoints
    /// are secrets and stay in Keychain, never in the saved host list.
    struct TailcatRunnerAccess: Sendable {
        var endpoint: @Sendable (RemoteIdentityFingerprint) -> TailcatEndpoint?
        var saveEndpoint: @Sendable (TailcatEndpoint, RemoteIdentityFingerprint) throws -> Void
        var dial: @MainActor @Sendable (any DirectHostLink, TailcatEndpoint) async throws -> Void
        /// Asks a connected runner for its Tailcat endpoint; nil when it has none.
        var query: @MainActor @Sendable (any RemoteHostLink) async -> TailcatEndpoint?
        var wake: TailcatHostDialer.Wake = TailcatHostDialer.defaultWake
        var wakeRetryDelay: @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(2)) }

        static let live = TailcatRunnerAccess(
            endpoint: { try? TailcatCredentials.endpoint(for: $0) },
            saveEndpoint: { endpoint, fingerprint in try TailcatCredentials.saveEndpoint(endpoint, for: fingerprint) },
            dial: { link, endpoint in
                guard let direct = link as? DirectSSHHostConnection else { throw URLError(.unsupportedURL) }
                try await direct.connect(tailcat: endpoint)
            },
            query: { link in
                if case .tailcatEndpoint(let endpoint?) = try? await link.sendWorktreeManagement(.tailcatEndpoint) { return endpoint }
                return nil
            })
    }

    enum ConnectionError: Error, Equatable, Sendable, LocalizedError {
        /// A Tailcat host with no saved endpoint, or one that could not be dialed.
        case runnerUnreachable(RemoteMacIdentity)
        case missingDirectEndpoint(RemoteMacIdentity)
        case notConnected(RemoteMacIdentity)
        case paneEnvironmentUnavailable(RemoteMacIdentity)
        case connectionTerminated(RemoteMacIdentity)

        var errorDescription: String? {
            switch self {
            case .runnerUnreachable:
                // Hosts paired before Tailcat have no saved endpoint (REMOTE-33.43).
                return "Graftty couldn't reach this host over Tailcat. Check that it is running and online. "
                    + "If it was paired before Tailcat, copy a new invite from the host and pair again."
            case .missingDirectEndpoint, .notConnected, .paneEnvironmentUnavailable, .connectionTerminated:
                return nil
            }
        }
    }

    private struct ForwardKey: Hashable {
        let connectionID: UUID
        let host: String
        let port: Int
    }
    private struct ForwardAttempt {
        let id = UUID()
        let task: Task<LocalPortForward, Error>
    }
    private var portForwards: [ForwardKey: ForwardAttempt] = [:]
    private var entries: [RemoteMacIdentity: Entry] = [:]
    private var resumeSeeds: [RemoteDeviceID: PanesStateResumeSeed] = [:]
    private var missingResumeSeedIDs: Set<RemoteDeviceID> = []
    private var resumeSeedGenerations: [RemoteDeviceID: UInt64] = [:]
    private var resumeSeedSavedAt: [RemoteDeviceID: Date] = [:]
    private var suppressedResumeSaves: Set<RemoteDeviceID> = []
    private let snapshotCache: HostSnapshotCache
    private var paneFeedTokens: [UUID: UUID] = [:]
    private var failedPaneFeeds: [UUID: UUID] = [:]
    private var pendingPaneStores: [UUID: WorktreePanesStore] = [:]
    private var teamClients: [UUID: TeamChannelClient] = [:]
    private var postConnectTasks: [UUID: [Task<Void, Never>]] = [:]
    private var reconnectOnTeamClose: Set<UUID> = []
    var canReconnectFromHost: @MainActor (RemoteMacIdentity) -> Bool = { _ in false }
    var onReconnectFromHost: @MainActor (Entry) async -> Void = { _ in }
    weak var teamRouter: RemoteTeamRouter?
    var gitRelay: ParentGitRelay?
    private var inFlight: [RemoteMacIdentity: InFlightAttempt] = [:]
    private var legacyFactory: WakeAwareConnectionFactory?
    private let identityProvider: IdentityProvider
    private let pinnedHostProvider: PinnedHostProvider
    private let pinnedHostUpdater: PinnedHostUpdater?
    private let directConnectionFactory: DirectHostConnectionFactory
    private let paneEnvironmentBuilder: PaneEnvironmentBuilder?
    var onPaneSnapshot: PaneSnapshotHandler
    var onPaneFeedFailure: @MainActor (RemoteMacIdentity, String) -> Void = { _, _ in }
    var onConnectionStateChange: ConnectionStateHandler
    /// A direct-SSH runner reported a Tailcat endpoint, now saved; the owner
    /// switches the saved runner to Tailcat for later connections.
    var onTailcatEndpointLearned: @MainActor (RemoteMacIdentity) -> Void = { _ in }
    /// A Mac host's signed Wake-on-LAN advertisement was saved asynchronously
    /// after connect returned; the owner refreshes its wakeable-host set.
    var onWakeOnLANLearned: @MainActor (RemoteMacIdentity) -> Void = { _ in }
    private let tailcat: TailcatRunnerAccess
    private let now: @Sendable () -> Date

    var activeConnectionCount: Int {
        entries.count
    }

    init(factory: ConnectionFactory? = nil, snapshotCache: HostSnapshotCache = HostSnapshotCache()) {
        let identityStore = ClientIdentityStore(directory: ClientIdentityStore.defaultDirectory)
        let pinnedHostStore = PinnedHostStore(directory: PinnedHostStore.defaultDirectory)
        self.snapshotCache = snapshotCache
        if let factory {
            self.legacyFactory = { remoteMac, identity, _, _ in
                try await factory(remoteMac, identity)
            }
        } else {
            self.legacyFactory = nil
        }
        self.identityProvider = {
            try identityStore.loadOrGenerateAndPersist()
        }
        self.pinnedHostProvider = { try? pinnedHostStore.get(id: $0) }
        self.pinnedHostUpdater = { try pinnedHostStore.refreshConnectionMetadata($0) }
        self.directConnectionFactory = { clientKey, expectedHostFingerprint in
            DirectSSHHostConnection(clientKey: clientKey, expectedHostFingerprint: expectedHostFingerprint)
        }
        self.paneEnvironmentBuilder = nil
        self.onPaneSnapshot = { _, _ in }
        self.onConnectionStateChange = { _, _ in }
        self.tailcat = .live
        self.now = { Date() }
    }

    convenience init(
        intentAwareFactory: @escaping IntentAwareConnectionFactory
    ) {
        self.init(factory: nil)
        self.legacyFactory = { remoteMac, identity, replacing, _ in
            try await intentAwareFactory(remoteMac, identity, replacing)
        }
    }

    convenience init(wakeAwareFactory: @escaping WakeAwareConnectionFactory) {
        self.init(factory: nil)
        self.legacyFactory = wakeAwareFactory
    }

    init(
        identityProvider: @escaping IdentityProvider,
        pinnedHostProvider: @escaping PinnedHostProvider,
        pinnedHostUpdater: PinnedHostUpdater? = nil,
        directConnectionFactory: @escaping DirectHostConnectionFactory = { key, fingerprint in
            DirectSSHHostConnection(clientKey: key, expectedHostFingerprint: fingerprint)
        },
        paneEnvironmentBuilder: @escaping PaneEnvironmentBuilder,
        onPaneSnapshot: @escaping PaneSnapshotHandler = { _, _ in },
        tailcat: TailcatRunnerAccess = .live,
        snapshotCache: HostSnapshotCache = HostSnapshotCache(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.legacyFactory = nil
        self.snapshotCache = snapshotCache
        self.identityProvider = identityProvider
        self.pinnedHostProvider = pinnedHostProvider
        self.pinnedHostUpdater = pinnedHostUpdater
        self.directConnectionFactory = directConnectionFactory
        self.paneEnvironmentBuilder = paneEnvironmentBuilder
        self.onPaneSnapshot = onPaneSnapshot
        self.onConnectionStateChange = { _, _ in }
        self.tailcat = tailcat
        self.now = now
    }

    func browserConnection(for identity: RemoteMacIdentity) -> DirectSSHHostConnection? {
        entries[identity]?.connection as? DirectSSHHostConnection
    }

    /// Wait for an interactive attempt already in progress rather than opening
    /// a competing SSH connection that would replace that peer on the worker.
    func mcpConnection(for identity: RemoteMacIdentity) async throws -> (any MCPHostLink)? {
        if let attempt = inFlight[identity] { _ = try? await attempt.task.value }
        try Task.checkCancellation()
        guard let entry = entries[identity], await entry.connection.state == .connected,
              entries[identity]?.id == entry.id else { return nil }
        return entry.connection as? any MCPHostLink
    }

    func connect(
        to remoteMac: RemoteMac,
        replacingExistingHostConnection: Bool = false,
        allowsWake: Bool = false
    ) async throws -> Entry {
        try Task.checkCancellation()
        let identity = RemoteMacIdentity(remoteMac)
        if let existing = entries[identity] {
            let state = await existing.connection.state
            try Task.checkCancellation()
            // Pane-only recovery can replace the environment without changing
            // the transport ID while this state read is suspended.
            guard var current = entries[identity], current.id == existing.id else {
                return try await connect(
                    to: remoteMac,
                    replacingExistingHostConnection: replacingExistingHostConnection,
                    allowsWake: allowsWake
                )
            }
            if state.isTerminal {
                entries[identity] = nil
                broadcastDirectDeviceIDs()
                await close(current)
            } else {
                current.remoteMac = remoteMac
                entries[identity] = current
                return current
            }
        }

        var supersededAttempt: InFlightAttempt?
        if let pending = inFlight[identity] {
            // A quiet dial never sends a wake, so joining it would leave a
            // sleeping host asleep.
            if (replacingExistingHostConnection && !pending.replacesExistingHostConnection)
                || (allowsWake && !pending.allowsWake) {
                supersededAttempt = pending
            } else {
                let completed = try await pending.task.value
                try Task.checkCancellation()
                guard var current = entries[identity],
                      current.id == completed.id else {
                    throw CancellationError()
                }
                current.remoteMac = remoteMac
                entries[identity] = current
                return current
            }
        }

        try Task.checkCancellation()
        let attemptID = UUID()
        let attemptToSupersede = supersededAttempt
        let task = Task { @MainActor in
            if let attemptToSupersede {
                attemptToSupersede.task.cancel()
                _ = try? await attemptToSupersede.task.value
                try ensureCurrentAttempt(attemptID, identity: identity)
            }
            let entry: Entry
            let refreshedPinnedHost: PinnedHost?
            if let legacyFactory {
                entry = try await legacyFactory(
                    remoteMac,
                    identity,
                    replacingExistingHostConnection,
                    allowsWake
                )
                refreshedPinnedHost = nil
            } else {
                let dialed = try await dial(
                    remoteMac: remoteMac,
                    identity: identity,
                    attemptID: attemptID,
                    replacingExistingHostConnection: replacingExistingHostConnection,
                    allowsWake: allowsWake
                )
                entry = dialed.entry
                refreshedPinnedHost = dialed.refreshedPinnedHost
            }
            do {
                try ensureCurrentAttempt(attemptID, identity: identity)
                let state = await entry.connection.state
                try ensureCurrentAttempt(attemptID, identity: identity)
                guard !state.isTerminal else {
                    throw ConnectionError.connectionTerminated(identity)
                }
            } catch {
                await close(entry)
                throw error
            }
            entries[identity] = entry
            suppressedResumeSaves.remove(identity.id)
            persistResumeSeedIfAvailable(from: entry, forceDisk: true)
            broadcastDirectDeviceIDs()
            Task { await self.openTeamChannel(for: entry) }
            if let refreshedPinnedHost {
                schedulePostConnectQueries(for: entry, refreshedPinnedHost: refreshedPinnedHost)
            }
            return entry
        }
        inFlight[identity] = InFlightAttempt(
            id: attemptID,
            replacesExistingHostConnection: replacingExistingHostConnection,
            allowsWake: allowsWake,
            task: task
        )
        do {
            let entry = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            if Task.isCancelled {
                if entries[identity]?.id == entry.id {
                    entries[identity] = nil
                    broadcastDirectDeviceIDs()
                    await close(entry)
                }
                throw CancellationError()
            }
            if inFlight[identity]?.id == attemptID {
                inFlight[identity] = nil
            }
            guard entries[identity]?.id == entry.id else {
                throw CancellationError()
            }
            return entry
        } catch {
            if inFlight[identity]?.id == attemptID {
                inFlight[identity] = nil
            }
            throw error
        }
    }

    func disconnect(identity: RemoteMacIdentity) {
        let work = takeDisconnectWork(identity: identity)
        Task { await finishDisconnect(work) }
    }

    func disconnectAndWait(identity: RemoteMacIdentity) async {
        await finishDisconnect(takeDisconnectWork(identity: identity))
    }

    func disconnectAll() {
        for entry in entries.values {
            Task { await close(entry) }
        }
        entries.removeAll()
        for attempt in inFlight.values {
            attempt.task.cancel()
        }
        inFlight.removeAll()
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
        guard let entry = entries[identity] else {
            throw ConnectionError.notConnected(identity)
        }
        return try await entry.connection.openTerminalClient(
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

    func forwardedURL(identity: RemoteMacIdentity, host: String, port: Int) async throws -> URL {
        guard let entry = entries[identity] else { throw ConnectionError.notConnected(identity) }
        let key = ForwardKey(connectionID: entry.id, host: host, port: port)
        for _ in 0..<2 {
            let attempt: ForwardAttempt
            if let existing = portForwards[key] { attempt = existing }
            else {
                attempt = ForwardAttempt(task: Task { try await entry.connection.forwardLocalPort(host: host, port: port) })
                portForwards[key] = attempt
            }
            do {
                let forward = try await attempt.task.value
                guard entries[identity]?.id == entry.id else {
                    forward.stop()
                    throw ConnectionError.connectionTerminated(identity)
                }
                if forward.refreshIdleTimeout() {
                    return URL(string: "http://127.0.0.1:\(forward.localPort)/")!
                }
                if portForwards[key]?.id == attempt.id { portForwards[key] = nil }
            } catch {
                if portForwards[key]?.id == attempt.id { portForwards[key] = nil }
                throw error
            }
        }
        throw ConnectionError.connectionTerminated(identity)
    }

    func sendPaneControl(
        identity: RemoteMacIdentity,
        request: PaneControlRequest
    ) async throws -> PaneControlResponse {
        guard let entry = entries[identity] else {
            throw ConnectionError.notConnected(identity)
        }
        return try await entry.sendPaneControl(request)
    }

    func openProjectSetupChannel(identity: RemoteMacIdentity) async throws -> ProjectSetupSend {
        guard let entry = entries[identity] else { throw ConnectionError.notConnected(identity) }
        return try await entry.connection.openProjectSetupChannel()
    }

    func sendWorktreeManagement(
        identity: RemoteMacIdentity,
        request: WorktreeManagementRequest
    ) async throws -> WorktreeManagementResponse {
        guard let entry = entries[identity] else {
            throw ConnectionError.notConnected(identity)
        }
        return try await entry.connection.sendWorktreeManagement(request)
    }

    /// Chat for one tab on a remote Mac, through the link connected when the
    /// view opens.
    func agentChatConnection(
        identity: RemoteMacIdentity, worktreePath: String, agentID: String, features: AgentChatFeatures = .fullChat
    ) -> AgentChatConnection {
        .following(worktreePath: worktreePath, agentID: agentID, features: features) { [weak self] in
            await self?.entries[identity]?.connection
        }
    }

    private func dial(
        remoteMac: RemoteMac,
        identity: RemoteMacIdentity,
        attemptID: UUID,
        replacingExistingHostConnection: Bool,
        allowsWake: Bool
    ) async throws -> (entry: Entry, refreshedPinnedHost: PinnedHost) {
        if remoteMac.transport == .directSSH, remoteMac.directEndpoint == nil {
            throw ConnectionError.missingDirectEndpoint(identity)
        }
        let clientKey = try identityProvider()
        guard let pinnedHost = pinnedHostProvider(remoteMac.id) else { throw ConnectionError.notConnected(identity) }
        guard pinnedHost.fingerprint == identity.fingerprint else {
            throw PinnedHostKeyError.hostKeyMismatch(
                expected: identity.fingerprint,
                offered: pinnedHost.fingerprint
            )
        }

        let connection: any DirectHostLink
        var refreshedPinnedHost: PinnedHost
        switch remoteMac.transport {
        case .directSSH:
            guard let endpoint = remoteMac.directEndpoint else { throw ConnectionError.missingDirectEndpoint(identity) }
            let direct = directConnectionFactory(clientKey, identity.fingerprint)
            do {
                try await direct.connect(host: endpoint.host, port: endpoint.port)
                try ensureCurrentAttempt(attemptID, identity: identity)
                var refreshed = pinnedHost
                refreshed.lastConnectedAt = now()
                connection = direct
                refreshedPinnedHost = refreshed
            } catch {
                await direct.close()
                throw error
            }
        case .tailcat:
            do {
                let dialed = try await TailcatHostDialer.dial(
                    makeConnection: { self.directConnectionFactory(clientKey, identity.fingerprint) },
                    pinnedHost: pinnedHost,
                    allowsWake: allowsWake,
                    savedTailcatEndpoint: { self.tailcat.endpoint($0) },
                    dialEndpoint: { link, endpoint in try await self.tailcat.dial(link, endpoint) },
                    wake: tailcat.wake,
                    wakeRetryDelay: tailcat.wakeRetryDelay,
                    connectedAt: now,
                    checkpoint: { try self.ensureCurrentAttempt(attemptID, identity: identity) }
                )
                connection = dialed.connection
                refreshedPinnedHost = dialed.refreshedPin
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as PinnedHostKeyError {
                throw error
            } catch {
                throw ConnectionError.runnerUnreachable(identity)
            }
        }

        await observe(
            connection: connection,
            identity: identity,
            entryID: attemptID
        )

        var paneEnvironment: RemoteMacPaneEnvironment?
        do {
            paneFeedTokens[attemptID] = attemptID
            let onSnapshotCallback: @Sendable ([WorktreePanes]) async -> Void = { [weak self] snapshot in
                await self?.publishPaneSnapshot(
                    snapshot,
                    identity: identity,
                    entryID: attemptID,
                    feedID: attemptID
                )
            }
            let onClosedCallback: @Sendable (String) async -> Void = { [weak self] reason in
                await self?.handlePaneChannelClose(
                    reason: reason,
                    identity: identity,
                    entryID: attemptID,
                    feedID: attemptID
                )
            }
            let environment: RemoteMacPaneEnvironment
            if let paneEnvironmentBuilder {
                environment = await paneEnvironmentBuilder(connection, onSnapshotCallback, onClosedCallback)
            } else {
                let deviceID = identity.id
                environment = await RemoteMacPaneEnvironment.build(
                    remoteHost: connection,
                    resumeSeed: { [weak self] in
                        await self?.resumeSeed(for: deviceID)
                    },
                    directDeviceIDs: { [weak self] in
                        await self?.currentDirectDeviceIDs(excluding: deviceID) ?? []
                    },
                    onSnapshot: onSnapshotCallback,
                    onClosed: onClosedCallback
                )
            }
            paneEnvironment = environment
            try ensureCurrentAttempt(attemptID, identity: identity)
            guard !environment.isEmpty else {
                throw ConnectionError.paneEnvironmentUnavailable(identity)
            }
            if let pinnedHostUpdater {
                try TailcatHostDialer.persistRefreshedPin(refreshedPinnedHost, using: pinnedHostUpdater) { error in
                    NSLog(
                        "[Graftty] connected to remote host, but could not persist metadata: %@",
                        String(describing: error)
                    )
                }
            }

            let entry = Entry(
                id: attemptID,
                identity: identity,
                remoteMac: remoteMac,
                createdAt: now(),
                connection: connection,
                paneEnvironment: environment
            )
            return (entry: entry, refreshedPinnedHost: refreshedPinnedHost)
        } catch {
            paneFeedTokens[attemptID] = nil
            await paneEnvironment?.close()
            await connection.setOnStateChange(nil)
            await connection.close()
            throw error
        }
    }

    private func ensureCurrentAttempt(
        _ attemptID: UUID,
        identity: RemoteMacIdentity
    ) throws {
        try Task.checkCancellation()
        guard inFlight[identity]?.id == attemptID else {
            throw CancellationError()
        }
    }

    private func observe(
        connection: any RemoteHostLink,
        identity: RemoteMacIdentity,
        entryID: UUID
    ) async {
        await connection.observeTerminalState { [weak self] state in
            Task { @MainActor [weak self] in
                self?.handleTerminalState(
                    state,
                    identity: identity,
                    entryID: entryID
                )
            }
        }
    }

    private func handleTerminalState(
        _ state: RemoteHostConnectionState,
        identity: RemoteMacIdentity,
        entryID: UUID
    ) {
        var matchedCurrentConnection = false
        if let attempt = inFlight[identity], attempt.id == entryID {
            inFlight[identity] = nil
            attempt.task.cancel()
            matchedCurrentConnection = true
        }
        if let entry = entries[identity], entry.id == entryID {
            entries[identity] = nil
            matchedCurrentConnection = true
            broadcastDirectDeviceIDs()
            Task { await close(entry) }
        }
        guard matchedCurrentConnection else { return }
        onConnectionStateChange(identity, state)
    }

    private func handlePaneChannelClose(
        reason: String,
        identity: RemoteMacIdentity,
        entryID: UUID,
        feedID: UUID
    ) {
        guard paneFeedTokens[entryID] == feedID else { return }
        if entries[identity]?.id == entryID {
            failedPaneFeeds[entryID] = feedID
            onPaneFeedFailure(identity, reason)
            return
        }
        handleTerminalState(
            .failed(reason: "panes-state channel closed: \(reason)"),
            identity: identity,
            entryID: entryID
        )
    }

    /// Rebuild only a failed pane feed. The transport, terminal ownership,
    /// pane-control client, team channel, and connection identity survive,
    /// unless the host never answers: then the connection is dead and is closed.
    func renewPaneFeed(identity: RemoteMacIdentity) async throws {
        guard let entry = entries[identity] else { throw ConnectionError.notConnected(identity) }
        let entryID = entry.id
        let connection = entry.connection
        let feedID = UUID()
        paneFeedTokens[entryID] = feedID
        let deviceID = identity.id
        let store: WorktreePanesStore
        do {
            store = try await PanesStateSubscription.open(
                on: connection,
                resumeSeed: { [weak self] in
                    await self?.resumeSeed(for: deviceID)
                },
                directDeviceIDs: { [weak self] in
                    await self?.currentDirectDeviceIDs(excluding: deviceID) ?? []
                },
                onSnapshot: { [weak self] rows in
                    await self?.publishPaneSnapshot(rows, identity: identity, entryID: entryID, feedID: feedID)
                },
                onClosed: { [weak self] reason in
                    await self?.handlePaneChannelClose(reason: reason, identity: identity, entryID: entryID, feedID: feedID)
                }
            )
        } catch {
            // A newer renewal that is itself unanswered, or was cancelled,
            // says nothing for the connection. One that opened a store does.
            let hostAnsweredSince = pendingPaneStores[entryID] != nil
                || entries[identity]?.paneEnvironment.worktreePanesStore !== entry.paneEnvironment.worktreePanesStore
            if PanesStateChannelClient.hostNeverAnswered(error), !hostAnsweredSince {
                handleTerminalState(.failed(reason: "host stopped answering"), identity: identity, entryID: entryID)
            }
            throw error
        }
        guard entries[identity]?.id == entryID, paneFeedTokens[entryID] == feedID else {
            await store.unsubscribe()
            throw CancellationError()
        }
        pendingPaneStores[entryID] = store
        defer { if pendingPaneStores[entryID] === store { pendingPaneStores[entryID] = nil } }
        do {
            guard try await store.waitForFirstSnapshot(timeout: RemoteLinkDeadlines.firstSnapshot) == .received else {
                throw ConnectionError.paneEnvironmentUnavailable(identity)
            }
            try Task.checkCancellation()
            guard var current = entries[identity], current.id == entryID,
                  paneFeedTokens[entryID] == feedID else { throw CancellationError() }
            guard failedPaneFeeds[entryID] != feedID else { throw ConnectionError.paneEnvironmentUnavailable(identity) }
            let oldStore = current.paneEnvironment.worktreePanesStore
            current.paneEnvironment = RemoteMacPaneEnvironment(
                worktreePanesStore: store,
                paneControlClient: current.paneEnvironment.paneControlClient)
            entries[identity] = current
            await oldStore?.unsubscribe()
            // Publish once after installation too, so a reader can now obtain
            // the recovered rows and metadata together from this new store.
            let rows = await store.current
            guard failedPaneFeeds[entryID] != feedID else { throw ConnectionError.paneEnvironmentUnavailable(identity) }
            publishPaneSnapshot(rows, identity: identity, entryID: entryID, feedID: feedID)
        } catch {
            await store.unsubscribe()
            throw error
        }
    }

    func resourceObservation(for identity: RemoteMacIdentity) async -> HostResourceObservation? {
        guard let entry = entries[identity], let store = entry.paneEnvironment.worktreePanesStore else { return nil }
        let observation = await store.resourceObservation
        guard entries[identity]?.id == entry.id else { return nil }
        return observation
    }

    func sidebarSnapshot(for identity: RemoteMacIdentity) async -> SidebarSnapshot? {
        guard case .snapshot(_, let sidebar, _) = await panesSnapshot(for: identity) else { return nil }
        return sidebar
    }

    func resumeSeed(for deviceID: RemoteDeviceID) async -> PanesStateResumeSeed? {
        if let cached = resumeSeeds[deviceID] { return cached }
        if missingResumeSeedIDs.contains(deviceID) { return nil }
        let generation = resumeSeedGenerations[deviceID, default: 0]
        let cache = snapshotCache
        let loaded = await Task.detached(priority: .utility) {
            cache.loadResumeState(for: deviceID)
        }.value
        guard resumeSeedGenerations[deviceID, default: 0] == generation else {
            return resumeSeeds[deviceID]
        }
        if let loaded {
            resumeSeeds[deviceID] = loaded
            return loaded
        }
        missingResumeSeedIDs.insert(deviceID)
        return nil
    }

    func currentDirectDeviceIDs(excluding deviceID: RemoteDeviceID) -> [RemoteDeviceID] {
        entries.keys.map(\.id).filter { $0 != deviceID }
    }

    private func broadcastDirectDeviceIDs() {
        for (identity, entry) in entries {
            guard let store = entry.paneEnvironment.worktreePanesStore else { continue }
            let directIDs = currentDirectDeviceIDs(excluding: identity.id)
            Task { await store.updateDirectDeviceIDs(directIDs) }
        }
    }

    func panesSnapshot(for identity: RemoteMacIdentity) async -> PanesStateMessage? {
        guard let entry = entries[identity], let store = entry.paneEnvironment.worktreePanesStore else { return nil }
        let snapshot = await store.liveSnapshot
        guard entries[identity]?.id == entry.id,
              entries[identity]?.paneEnvironment.worktreePanesStore === store else { return nil }
        return snapshot
    }

    private func publishPaneSnapshot(
        _ snapshot: [WorktreePanes],
        identity: RemoteMacIdentity,
        entryID: UUID,
        feedID: UUID
    ) {
        guard paneFeedTokens[entryID] == feedID, failedPaneFeeds[entryID] != feedID else { return }
        let isCurrentAttempt = inFlight[identity]?.id == entryID
        let isCurrentEntry = entries[identity]?.id == entryID
        guard isCurrentAttempt || isCurrentEntry else { return }
        onPaneSnapshot(identity, snapshot)
        if let entry = entries[identity], entry.id == entryID {
            persistResumeSeedIfAvailable(from: entry, forceDisk: false)
        }
    }

    func clearResumeSeed(for deviceID: RemoteDeviceID) {
        suppressedResumeSaves.insert(deviceID)
        resumeSeeds[deviceID] = nil
        missingResumeSeedIDs.remove(deviceID)
        resumeSeedGenerations[deviceID, default: 0] &+= 1
        resumeSeedSavedAt[deviceID] = nil
        snapshotCache.cancelPendingSaves(for: deviceID)
    }

    private func persistResumeSeedIfAvailable(from entry: Entry, forceDisk: Bool) {
        guard let store = entry.paneEnvironment.worktreePanesStore else { return }
        let deviceID = entry.identity.id
        let cache = snapshotCache
        let nowProvider = now
        Task { [weak self] in
            guard let seed = await store.currentResumeSeed, let self else { return }
            guard !self.suppressedResumeSaves.contains(deviceID) else { return }
            self.resumeSeeds[deviceID] = seed
            self.missingResumeSeedIDs.remove(deviceID)
            self.resumeSeedGenerations[deviceID, default: 0] &+= 1
            let timestamp = nowProvider()
            let shouldWriteDisk = forceDisk
                || timestamp.timeIntervalSince(self.resumeSeedSavedAt[deviceID] ?? .distantPast) >= 30
            if shouldWriteDisk {
                self.resumeSeedSavedAt[deviceID] = timestamp
                cache.enqueueSaveResumeState(seed, for: deviceID)
            }
        }
    }

    func classicalKeyExchangeNotice(for identity: RemoteMacIdentity) -> String? {
        entries[identity]?.connection.classicalKeyExchangeNotice
    }

    func isCurrentConnection(_ entry: Entry) -> Bool {
        entries[entry.identity]?.id == entry.id
    }

    func teamChannelClosed(_ entry: Entry) async {
        let reconnect = reconnectOnTeamClose.remove(entry.id) != nil
        teamClients[entry.id] = nil
        await gitRelay?.closeConnection(entry.id)
        teamRouter?.unregister(deviceID: entry.identity.id, connectionID: entry.id)
        guard reconnect, isCurrentConnection(entry) else { return }
        await onReconnectFromHost(entry)
    }

    func handleTeamRequest(_ data: Data, for entry: Entry) async -> Data {
        if let request = try? JSONDecoder().decode(RemoteTeamRequest.self, from: data),
           request == .prepareReconnect {
            let response: RemoteTeamResponse
            if entries[entry.identity]?.id == entry.id, canReconnectFromHost(entry.identity) {
                reconnectOnTeamClose.insert(entry.id)
                response = .ok
            } else {
                response = .error("This host connection is no longer ready to reconnect; check the Remote Hosts sidebar")
            }
            return (try? JSONEncoder().encode(response)) ?? Data()
        }
        // Only a host this Mac dialed can use its Git access, and the dial verified the host's key.
        if case .gitRelay(let request) = try? JSONDecoder().decode(RemoteTeamRequest.self, from: data), let gitRelay {
            let response = isCurrentConnection(entry)
                ? await gitRelay.handle(request, from: .init(deviceID: entry.identity.id, fingerprint: entry.identity.fingerprint), connection: entry.id)
                : .error("The connection to the Mac was replaced.")
            return (try? JSONEncoder().encode(RemoteTeamResponse.gitRelay(response))) ?? Data()
        }
        return await teamRouter?.receive(from: entry.identity.id, data: data) ?? Data()
    }

    private func openTeamChannel(for entry: Entry) async {
        guard let router = teamRouter else { return }
        do {
            let client = try await entry.connection.makeTeamClient(
                handler: { [weak self] data in
                    await self?.handleTeamRequest(data, for: entry) ?? Data()
                },
                onClose: { [weak self] in
                    await self?.teamChannelClosed(entry)
                }
            )
            // Retain while opening so disconnect can close the subsystem too.
            guard entries[entry.identity]?.id == entry.id else {
                client.close()
                return
            }
            teamClients[entry.id] = client
            try await client.open()
            guard entries[entry.identity]?.id == entry.id,
                  teamClients[entry.id] != nil else {
                client.close()
                return
            }
            router.register(deviceID: entry.identity.id, connectionID: entry.id, label: entry.remoteMac.label) { data in
                try await client.send(data)
            }
        } catch {
            teamClients.removeValue(forKey: entry.id)?.close()
            router.unregister(deviceID: entry.identity.id, connectionID: entry.id)
            // Older Macs can continue providing terminals when they reject
            // the optional team subsystem.
        }
    }

    private func schedulePostConnectQueries(
        for entry: Entry,
        refreshedPinnedHost: PinnedHost
    ) {
        let identity = entry.identity
        let entryID = entry.id
        var tasks: [Task<Void, Never>] = []

        // An updated direct-SSH Linux runner also listens on Tailcat; learn its
        // endpoint asynchronously after connect returns so cold connect skips the RTT.
        if entry.remoteMac.transport == .directSSH, refreshedPinnedHost.kind == .linux {
            let tailcat = self.tailcat
            let task = Task { @MainActor [weak self] in
                guard let learned = await tailcat.query(entry.connection) else { return }
                guard !Task.isCancelled, let self, self.entries[identity]?.id == entryID else { return }
                do {
                    try tailcat.saveEndpoint(learned, identity.fingerprint)
                    self.onTailcatEndpointLearned(identity)
                } catch {
                    NSLog("[Graftty] could not save a runner's Tailcat endpoint; it stays on direct SSH")
                }
            }
            tasks.append(task)
        }

        // Request signed Wake-on-LAN addresses asynchronously after connect
        // returns (matching Mobile) to avoid blocking cold connect by 3 RTTs.
        if let pinnedHostUpdater, refreshedPinnedHost.kind == .mac {
            let task = Task { @MainActor [weak self] in
                let advertisement = await TailcatHostDialer.queryWakeOnLAN(
                    on: entry.connection,
                    pinnedHost: refreshedPinnedHost
                )
                guard !Task.isCancelled, let self, self.entries[identity]?.id == entryID,
                      let advertisement else { return }
                var updated = refreshedPinnedHost
                updated.wakeOnLAN = advertisement
                do {
                    try TailcatHostDialer.persistRefreshedPin(updated, using: pinnedHostUpdater) { error in
                        NSLog(
                            "[Graftty] connected to remote host, but could not persist wake-on-LAN metadata: %@",
                            String(describing: error)
                        )
                    }
                    self.onWakeOnLANLearned(identity)
                } catch {}
            }
            tasks.append(task)
        }

        if !tasks.isEmpty {
            postConnectTasks[entryID] = tasks
        }
    }

    private func close(_ entry: Entry) async {
        postConnectTasks.removeValue(forKey: entry.id)?.forEach { $0.cancel() }
        paneFeedTokens[entry.id] = nil
        failedPaneFeeds[entry.id] = nil
        let pendingStore = pendingPaneStores.removeValue(forKey: entry.id)
        await pendingStore?.unsubscribe()
        let forwards = portForwards.filter { $0.key.connectionID == entry.id }
        for (key, attempt) in forwards {
            portForwards[key] = nil
            attempt.task.cancel()
            Task { if let forward = try? await attempt.task.value { forward.stop() } }
        }
        reconnectOnTeamClose.remove(entry.id)
        teamRouter?.unregister(deviceID: entry.identity.id, connectionID: entry.id)
        teamClients.removeValue(forKey: entry.id)?.close()
        await entry.connection.setOnStateChange(nil)
        if !suppressedResumeSaves.contains(entry.identity.id),
           let seed = await entry.paneEnvironment.worktreePanesStore?.currentResumeSeed,
           !suppressedResumeSaves.contains(entry.identity.id) {
            resumeSeeds[entry.identity.id] = seed
            missingResumeSeedIDs.remove(entry.identity.id)
            resumeSeedGenerations[entry.identity.id, default: 0] &+= 1
            let deviceID = entry.identity.id
            resumeSeedSavedAt[deviceID] = now()
            snapshotCache.enqueueSaveResumeState(seed, for: deviceID)
        }
        await entry.paneEnvironment.close()
        await entry.connection.close()
    }

    private func takeDisconnectWork(
        identity: RemoteMacIdentity
    ) -> DisconnectWork {
        let entry = entries.removeValue(forKey: identity)
        if let entry {
            teamRouter?.unregister(deviceID: identity.id, connectionID: entry.id)
            broadcastDirectDeviceIDs()
        }
        let attempt = inFlight.removeValue(forKey: identity)
        attempt?.task.cancel()
        return DisconnectWork(entry: entry, attempt: attempt)
    }

    private func finishDisconnect(_ work: DisconnectWork) async {
        if let attempt = work.attempt {
            _ = try? await attempt.task.value
        }
        if let entry = work.entry {
            await close(entry)
        }
    }
}
