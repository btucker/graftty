#if canImport(UIKit)
import CryptoKit
import Foundation
import Observation
import GrafttyCommandUI
import GrafttyProtocol
import os

public enum RemoteWorktreeLoadStage: Sendable, Equatable {
    case connecting
    case openingChannel
    case waitingForSnapshot
}

public typealias RemoteWorktreeLoadProgress =
    @MainActor @Sendable (RemoteWorktreeLoadStage) -> Void

/// Negotiates and caches per-host `RemoteHostConnection`s on demand.
///
/// `connection(for:)` is the single entry point: it fast-nils for a
/// host that isn't paired, returns an already-live connection, dedups
/// concurrent negotiation requests for the same host onto one in-flight
/// `Task`, and returns `nil` on ANY negotiation failure — including a
/// `503`/busy response from the host, which is a transient condition
/// and deliberately NOT cached as a permanent failure, so the very next
/// call retries from scratch.
///
/// `@MainActor` because the registry (`liveConnections`,
/// `inFlightAttempts`) is read and mutated from UI call sites (Task 3's
/// `RootView`) with no synchronization of its own — actor isolation is
/// that synchronization. Every mutation site in this file is synchronous
/// up to its first `await`, which is what makes the dedup
/// check-then-insert on `inFlightAttempts` atomic: two concurrent calls
/// to `connection(for:)` for the same host are always processed one at a
/// time by the MainActor's serial executor, so the second call is
/// guaranteed to observe the first call's freshly-stored `Task` before
/// it has a chance to start its own.
@MainActor
public final class RemoteConnectionCoordinator {
    public enum WakePolicy: Sendable {
        /// Background connections, so opening the app doesn't start sleeping machines.
        case never
        /// Today's single-host path: the user chose this host, and automatic
        /// retries still honor the failure cooldown.
        case whileDialing
        /// An interaction needs this host: skips the cooldown, and redials with
        /// a wake if it finds a quiet dial in flight.
        case now
    }

    public enum ConnectionError: LocalizedError {
        case pairingRequired
        case unavailable
        case paneSnapshotTimedOut
        case paneChannelClosed

        public var errorDescription: String? {
            switch self {
            case .pairingRequired:
                return "Pair this host before connecting."
            case .unavailable:
                return "The paired host is unavailable."
            case .paneSnapshotTimedOut:
                return "Timed out waiting for the host's worktree list."
            case .paneChannelClosed:
                return "The host closed the worktree channel."
            }
        }
    }

    private let identityStore: ClientIdentityStore
    private let deviceIDStore: ClientDeviceIDStore
    public private(set) var localDeviceID: RemoteDeviceID?
    private var authenticationOffers = RemoteAuthenticationOffers()
    private var previewAutoOpen = RemotePreviewAutoOpen()
    let previewHistory = RemotePreviewHistory()
    /// One open-resource poll per worktree for every control that shows it.
    let resourceOfferPolls = ResourceOfferPolls()

    func reservePreviewAutoOpen(_ offer: RemoteOpenOffer?, isReady: Bool, canPresent: Bool) -> Bool {
        previewAutoOpen.take(offer, isReady: isReady, canPresent: canPresent)
    }

    func completePreviewAutoOpen(_ id: UUID) { previewAutoOpen.complete(id) }
    func deferPreviewAutoOpen(_ id: UUID) { previewAutoOpen.deferPresentation(of: id) }

    func completeAuthenticationOffer(_ id: UUID) { authenticationOffers.complete(id) }
    func dismissAuthenticationOffer(_ id: UUID) { authenticationOffers.dismiss(id) }

    func deferAuthenticationOffer(_ id: UUID) { authenticationOffers.deferPresentation(of: id) }

    func consumeAuthenticationOffer(_ offers: [RemoteOpenOffer], sessionName: String,
                                    ownerDeviceID: RemoteDeviceID?, canPresent: Bool) -> RemoteOpenOffer? {
        authenticationOffers.consume(offers, sessionName: sessionName, ownerDeviceID: ownerDeviceID,
                                     canPresent: canPresent)
    }
    private let agentLinkSessions = AgentLinkSessions()
    private let pinnedHostStore: PinnedHostStore
    private let snapshotCache: HostSnapshotCache
    private let presentationDiskStore: PresentationDiskStore
    private var hostDeviceIDs: [UUID: RemoteDeviceID] = [:]
    private var resumeSeeds: [RemoteDeviceID: PanesStateResumeSeed] = [:]
    private var missingResumeSeedIDs: Set<RemoteDeviceID> = []
    private var resumeSeedGenerations: [RemoteDeviceID: UInt64] = [:]
    private let connectionFactory: @Sendable (Curve25519.Signing.PrivateKey, RemoteIdentityFingerprint) -> DirectSSHHostConnection
    private let tailcatEndpoint: TailcatHostDialer.EndpointLookup
    private let dialEndpoint: @Sendable (DirectSSHHostConnection, TailcatEndpoint) async throws -> Void
    private let wake: TailcatHostDialer.Wake
    private let wakeRetryDelay: @Sendable () async throws -> Void
    private let now: @Sendable () -> Date
    /// Internal seam for controlling the final actor hop in connection tests.
    var stateAfterRegistration: (DirectSSHHostConnection) async -> DirectSSHHostConnection.State = { await $0.state }
    /// Internal seam for holding a completed dial before registration.
    var beforeRegistration: (() async -> Void)?
    /// Internal seam for clearing a host's cached Tailcat endpoint on forget.
    var clearTailcatEndpoint: (RemoteIdentityFingerprint) throws -> Void = {
        #if canImport(Security)
        try RemoteTailcatEndpointStore.save(nil, for: $0)
        #endif
    }

    func classicalKeyExchangeNotice(for hostID: UUID) -> String? {
        liveConnections.byHost[hostID]?.classicalKeyExchangeNotice
    }

    @Observable
    fileprivate final class LiveConnections {
        var byHost: [UUID: DirectSSHHostConnection] = [:]
    }
    private let liveConnections = LiveConnections()
    /// Long-lived authenticated panes-state subscriptions. Keeping these
    /// alongside the connection replaces HTTP polling without repeatedly
    /// opening a new SSH child channel.
    private var panesStores: [UUID: WorktreePanesStore] = [:]
    private struct PanesAttempt {
        let id: UUID
        let connectionIdentity: ObjectIdentifier
        let task: Task<WorktreePanesStore?, Never>
    }
    private var panesStoreAttempts: [UUID: PanesAttempt] = [:]
    private struct CachedPresentation {
        var refreshedForConnection: ObjectIdentifier?
        var value: RemoteHostPresentation
    }
    private var presentations: [UUID: CachedPresentation] = [:]
    private var loadedPersistedPresentationIDs: Set<UUID> = []
    private struct PresentationRefreshAttempt {
        let connectionIdentity: ObjectIdentifier
        let task: Task<RemoteHostPresentation?, Never>
    }
    private var presentationRefreshTasks: [UUID: PresentationRefreshAttempt] = [:]
    /// Per-host waiters parked inside `worktreeUpdates`'s retry sleep, resumed
    /// immediately when a connection registers or access re-enables.
    private var worktreeRetryWakeWaiters: [UUID: [UUID: CheckedContinuation<Void, Never>]] = [:]
    var worktreeRetryClock: any Clock = SystemClock()
    // The wall clock is for pin metadata. Clock changes must not extend retries.
    var retryTime: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    /// One negotiation attempt, identified independently of the `Task`
    /// itself so `invalidate(host:)` can mark exactly THIS attempt as
    /// stale without the ambiguity a bare `Set<UUID>` keyed by `host.id`
    /// had: that older design let a SECOND attempt for the same host
    /// (started after the first one's slot was cleared) inherit a stray
    /// `invalidatedWhileInFlight` entry the first attempt's `defer` never
    /// got to clear if it was replaced rather than awaited to completion.
    /// Keying invalidation by attempt id instead of host id makes each
    /// attempt's identity — and the invalidation that targets it — a
    /// closed pair with no shared outer state to leak between attempts.
    private struct Attempt {
        let id: UUID
        let wake: WakePolicy
        let task: Task<DirectSSHHostConnection?, Never>
    }

    /// At most one in-flight negotiation `Task` per host. Concurrent
    /// callers for the same host await this same `Task` instead of
    /// starting a second negotiation (and, downstream, a second unique signed
    /// offer that would hit `WebRTCHostAgent`'s busy guard on the host side).
    private var inFlightAttempts: [UUID: Attempt] = [:]

    /// Attempt ids (see `Attempt`) whose `invalidate(host:)` call landed
    /// while that specific attempt was still in flight — i.e. scenePhase
    /// flapping (background → foreground → background) fast enough that
    /// a foreground rebuild's negotiation hadn't finished before the next
    /// background teardown fired. `negotiate(host:pinnedHost:attemptID:)`
    /// consults this set in the same uninterrupted (no-`await`) stretch
    /// where it would otherwise register the freshly negotiated
    /// connection, so EVERY awaiter of that negotiation (the original
    /// caller and any concurrent dedup'd callers via `inFlightAttempts`)
    /// observes the same `nil` outcome — closing the connection instead
    /// of resurrecting one the app already asked to tear down.
    ///
    /// Invalidation removes the attempt from the dedup slot immediately
    /// and requests cancellation, allowing a foreground rebuild to start a
    /// fresh dial. The attempt id remains here until the old task exits so
    /// cancellation-unaware WebRTC work still closes its result instead of
    /// registering a connection or imposing a failure cooldown.
    private var invalidatedAttempts: Set<UUID> = []

    /// Keep the expired delay until the next dial finishes. Only an actual
    /// failed negotiation advances backoff, even when several views observe it.
    private struct FailureCooldown {
        let route: URL
        let delay: TimeInterval
        let until: TimeInterval
    }
    private var failureCooldowns: [UUID: FailureCooldown] = [:]

    /// A lock/background transition is a transport capability boundary, not
    /// merely a visual overlay. `desiredConnectionsAllowed` records the
    /// latest scene/auth state while `connectionsAllowed` stays false until
    /// any asynchronous teardown has completed.
    private var desiredConnectionsAllowed: Bool
    private var connectionsAllowed: Bool
    /// Changes at every suspension, including a suspension during pending resume.
    private var connectionGeneration = UUID()
    private var connectionTeardownTask: Task<Void, Never>?

    private static let logger = Logger(
        subsystem: "com.quotably.graftty",
        category: "remote-connection-coordinator"
    )

    /// `directory` mirrors the one-directory construction pattern used by
    /// `PairDeviceFlowView.buildModel` (both now go through
    /// `ClientRemoteStores`): the client identity key, the client's
    /// stable device ID, and the pinned-host records all live as sibling
    /// files under the same directory.
    ///
    /// `connectionFactory`, `tailcatEndpoint`, `dialEndpoint`, `wake`, and
    /// `now` are test seams. Production dials `DirectSSHHostConnection` over
    /// Tailcat using Keychain endpoints and Wake-on-LAN.
    public init(
        directory: URL = ClientIdentityStore.defaultDirectory,
        connectionFactory: (@Sendable (Curve25519.Signing.PrivateKey, RemoteIdentityFingerprint) -> DirectSSHHostConnection)? = nil,
        tailcatEndpoint: @escaping TailcatHostDialer.EndpointLookup = { try TailcatHostDialer.keychainTailcatEndpoint(for: $0) },
        dialEndpoint: @escaping @Sendable (DirectSSHHostConnection, TailcatEndpoint) async throws -> Void = {
            try await $0.connect(tailcat: $1)
        },
        wake: @escaping TailcatHostDialer.Wake = TailcatHostDialer.defaultWake,
        wakeRetryDelay: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(2)) },
        now: @escaping @Sendable () -> Date = { Date() },
        connectionsAllowedInitially: Bool = true
    ) {
        let stores = ClientRemoteStores(directory: directory)
        self.identityStore = stores.identityStore
        self.deviceIDStore = stores.deviceIDStore
        self.pinnedHostStore = stores.pinnedHostStore
        self.snapshotCache = HostSnapshotCache(directory: directory.appendingPathComponent("HostSnapshots"))
        self.presentationDiskStore = PresentationDiskStore(directory: directory.appendingPathComponent("HostPresentations"))
        self.connectionFactory = connectionFactory ?? { clientKey, expectedHostFingerprint in
            DirectSSHHostConnection(clientKey: clientKey, expectedHostFingerprint: expectedHostFingerprint)
        }
        self.tailcatEndpoint = tailcatEndpoint
        self.dialEndpoint = dialEndpoint
        self.wake = wake
        self.wakeRetryDelay = wakeRetryDelay
        self.now = now
        self.desiredConnectionsAllowed = connectionsAllowedInitially
        self.connectionsAllowed = connectionsAllowedInitially
    }

    /// Native integration fixtures authenticate their transport directly and
    /// supply that transport's device identity without starting a second dial.
    convenience init(authenticatedDeviceID: RemoteDeviceID, directory: URL) {
        self.init(directory: directory, connectionsAllowedInitially: false)
        self.localDeviceID = authenticatedDeviceID
    }

    /// Enables or suspends all coordinator consumers. Suspension takes
    /// effect synchronously so polling/list/presentation tasks cannot redial
    /// while the existing channels are being closed. A resume waits for that
    /// teardown to finish before allowing a fresh negotiation.
    public func setConnectionsAllowed(_ allowed: Bool) {
        guard desiredConnectionsAllowed != allowed else { return }
        desiredConnectionsAllowed = allowed

        if !allowed {
            connectionsAllowed = false
            connectionGeneration = UUID()
            guard connectionTeardownTask == nil else { return }
            let teardown = detachAllConnections()
            connectionTeardownTask = Task { [weak self] in
                guard let self else { return }
                await self.closeDetachedConnections(teardown)
                self.finishConnectionTeardown()
            }
        } else {
            Task { await RemoteTailcatPeerPool.cancelScheduledEvictions() }
            if connectionTeardownTask == nil {
                connectionsAllowed = true
                wakeAllWorktreeUpdates()
            }
        }
    }

    /// Returns a live connection for `host`, negotiating one if none
    /// exists yet. Returns `nil` fast when `host` isn't paired
    /// (`remoteDeviceID` is `nil`, or `PinnedHostStore` has no matching
    /// entry), when `host` is within its post-failure cooldown window
    /// (see `FailureCooldown`), and when negotiation fails for any
    /// reason. Callers surface authenticated-connection unavailability and
    /// never treat nil as permission to downgrade to an unpaired transport.
    /// An explicit retry clears local state and signs permission to replace
    /// this device's stale host connection. Automatic refreshes keep the
    /// cooldown and never request replacement.
    ///
    /// `wake` says whether this dial may wake a sleeping host: see `WakePolicy`.
    public func connection(
        for host: Host,
        replacingExistingConnection: Bool = false,
        wake: WakePolicy = .whileDialing
    ) async -> DirectSSHHostConnection? {
        guard desiredConnectionsAllowed else { return nil }
        let generation = connectionGeneration
        if replacingExistingConnection {
            await invalidate(host: host)
        }
        if let connectionTeardownTask {
            await connectionTeardownTask.value
        }
        guard permitsConnections(in: generation) else { return nil }
        guard let pinnedHost = pinnedHost(for: host) else { return nil }

        if let inFlight = inFlightAttempts[host.id] {
            let result = await inFlight.task.value
            guard permitsConnections(in: generation) else { return nil }
            if result != nil || wake != .now || inFlight.wake == .now { return result }
            if inFlightAttempts[host.id]?.id == inFlight.id { inFlightAttempts[host.id] = nil }
            return await connection(for: host, replacingExistingConnection: replacingExistingConnection, wake: .now)
        }
        if let live = liveConnections.byHost[host.id] {
            return live
        }
        let route = host.baseURL
        if let cooldown = failureCooldowns[host.id] {
            if wake != .now, cooldown.route == route, retryTime() < cooldown.until {
                return nil
            }
            if cooldown.route != route { failureCooldowns[host.id] = nil }
        }
        let attemptID = UUID()
        let task = Task<DirectSSHHostConnection?, Never> { [weak self] in
            await self?.negotiate(
                host: host,
                pinnedHost: pinnedHost,
                attemptID: attemptID,
                generation: generation,
                allowsWake: wake != .never
            )
        }
        inFlightAttempts[host.id] = Attempt(id: attemptID, wake: wake, task: task)
        let result = await task.value
        // Clear only if the slot still holds THIS attempt: while it does,
        // every OTHER concurrent caller takes the `inFlight.task.value`
        // branch above instead of storing a new Task, so nothing can have
        // overwritten this slot between `await task.value` resuming and
        // this line running (no suspension point in between) — the check
        // is defensive precision, not a race fix.
        if inFlightAttempts[host.id]?.id == attemptID {
            inFlightAttempts[host.id] = nil
        }
        guard permitsConnections(in: generation) else { return nil }
        return result
    }

    /// Evicts and closes the live connection for `host`, if any, and
    /// unconditionally clears any post-failure cooldown for `host`.
    /// Used by background teardown and reconnect paths that need to
    /// force a fresh negotiation on next use.
    ///
    /// Clearing the cooldown unconditionally (not just when there was a
    /// live connection to close) matters for the background→foreground
    /// cycle: `invalidate(host:)` on backgrounding must not leave behind
    /// a cooldown that then blocks the foreground rebuild's immediate
    /// re-negotiation — `invalidate` is a user-driven fresh start, so it
    /// always wins over a stale failure timer.
    ///
    /// If a negotiation for `host` is still in flight (IPAD-5.1 fired
    /// mid-`IPAD-5.2` rebuild), there is no live connection to remove
    /// yet — instead this marks and cancels that attempt, removes it from
    /// the dedup slot so a later foreground request can dial immediately,
    /// and makes `negotiate(host:pinnedHost:attemptID:)` self-evict if
    /// cancellation-unaware work still reaches completion.
    public func invalidate(host: Host) async {
        await invalidate(host: host, persistResumeSeed: true)
    }

    private func invalidate(host: Host, persistResumeSeed: Bool) async {
        failureCooldowns[host.id] = nil
        clearPresentationRefreshState(for: host.id)
        panesStoreAttempts[host.id]?.task.cancel()
        panesStoreAttempts[host.id] = nil
        let panesStore = panesStores.removeValue(forKey: host.id)
        if let inFlight = inFlightAttempts[host.id] {
            invalidatedAttempts.insert(inFlight.id)
            inFlight.task.cancel()
            inFlightAttempts[host.id] = nil
        }
        let connection = liveConnections.byHost.removeValue(forKey: host.id)
        if persistResumeSeed, let panesStore, let deviceID = host.remoteDeviceID, let seed = await panesStore.currentResumeSeed {
            recordResumeSeed(seed, for: deviceID)
            snapshotCache.enqueueSaveResumeState(seed, for: deviceID)
        }
        notifyDirectDeviceIDsChanged()
        await panesStore?.unsubscribe()
        guard let connection else { return }
        // Detach the observer BEFORE closing: this is an intentional,
        // caller-driven close, not a terminal signal the coordinator
        // needs to react to — without this, `close()`'s `.closed`
        // transition would still fire `onStateChange`, costing a
        // pointless `Task { await self?.evict(...) }` hop back in here
        // for a connection this method already removed from the
        // registry itself.
        await connection.setOnStateChange(nil)
        await connection.close()
    }

    /// Evicts and closes EVERY live connection, invalidates every
    /// in-flight negotiation attempt (per-attempt, via the same
    /// `invalidatedAttempts` mechanism `invalidate(host:)` uses), and
    /// unconditionally clears every host's failure cooldown. Used by
    /// `RootView`'s `.background` scenePhase transition: unlike
    /// `invalidate(host:)`, which only reaches whichever host a
    /// currently-mounted view happens to be watching, this closes the
    /// gap for a connection negotiated by a view that has since been
    /// popped off the navigation stack (and so has no `driveLifecycle`/
    /// `driveConnection` task left to call the per-host `invalidate`
    /// on background) — nothing survives into the background, and
    /// foreground re-negotiates every host from a clean slate.
    public func invalidateAll() async {
        await closeDetachedConnections(detachAllConnections())
    }

    private struct DetachedConnections {
        let stores: [(UUID, WorktreePanesStore)]
        let connections: [DirectSSHHostConnection]
    }

    /// Remove capabilities before the first actor hop. Async cleanup owns only
    /// this snapshot, so it cannot evict a later generation's connections.
    private func detachAllConnections() -> DetachedConnections {
        failureCooldowns.removeAll()
        clearAllPresentationRefreshState()
        for attempt in panesStoreAttempts.values {
            attempt.task.cancel()
        }
        panesStoreAttempts.removeAll()
        let stores = Array(panesStores)
        panesStores.removeAll()
        for attempt in inFlightAttempts.values {
            invalidatedAttempts.insert(attempt.id)
            attempt.task.cancel()
        }
        inFlightAttempts.removeAll()
        let connections = Array(liveConnections.byHost.values)
        liveConnections.byHost.removeAll()
        return DetachedConnections(stores: stores, connections: connections)
    }

    private func closeDetachedConnections(_ teardown: DetachedConnections) async {
        for (hostID, store) in teardown.stores {
            if let deviceID = hostDeviceIDs[hostID], let seed = await store.currentResumeSeed {
                recordResumeSeed(seed, for: deviceID)
                snapshotCache.enqueueSaveResumeState(seed, for: deviceID)
            }
            await store.unsubscribe()
        }
        for connection in teardown.connections {
            // Intentional closure must not trigger a terminal-state eviction.
            await connection.setOnStateChange(nil)
            await connection.close()
        }
    }

    private func permitsConnections(in generation: UUID) -> Bool {
        desiredConnectionsAllowed && connectionsAllowed && connectionGeneration == generation
    }

    /// Whether this host has wake metadata. This says nothing about its power state.
    public func hasWakeAddresses(_ host: Host) -> Bool {
        pinnedHost(for: host)?.wakeOnLAN != nil
    }

    /// Single source of truth for "is `host` paired" — the same
    /// two-part check `connection(for:)` performs before ever attempting
    /// to negotiate (a non-nil `remoteDeviceID` AND a matching
    /// `PinnedHostStore` entry). UI routing and authenticated channel
    /// factories read this same gate so their definition of a usable paired
    /// host cannot drift.
    public func isPaired(_ host: Host) -> Bool {
        pairedKind(for: host) != nil
    }

    func pairedKind(for host: Host) -> RemoteDeviceKind? { pinnedHost(for: host)?.kind }

    func pairedPeerIdentity(for host: Host) -> RemoteMacConnectionSummary.ID? {
        guard let pin = pinnedHost(for: host) else { return nil }
        return .init(deviceID: pin.id, fingerprint: .init(of: pin.publicKey))
    }

    /// Returns metadata only when the applied frame matches the fetched rows.
    public func navigationSnapshot(for host: Host, matching worktrees: [WorktreePanes]) async -> PanesStateMessage? {
        guard let store = panesStores[host.id] else { return nil }
        let snapshot = await store.navigationSnapshot(matching: worktrees)
        guard panesStores[host.id] === store else { return nil }
        return snapshot
    }

    /// Returns the latest authenticated worktree snapshot, establishing one
    /// long-lived panes-state-v2 subscription on first use. V2 includes the
    /// connected Mac's one-hop Remote Mac rows; older peers fall back to V1.
    public func worktreePanes(
        for host: Host,
        onProgress: RemoteWorktreeLoadProgress? = nil,
        reconnect: Bool = false,
        wake: WakePolicy = .whileDialing
    ) async throws -> [WorktreePanes] {
        try await subscribedPanesStore(for: host, onProgress: onProgress, reconnect: reconnect, wake: wake).current
    }

    /// The host's panes-state store once it has applied its first snapshot,
    /// opening the long-lived subscription on first use.
    private func subscribedPanesStore(
        for host: Host,
        onProgress: RemoteWorktreeLoadProgress? = nil,
        reconnect: Bool = false,
        wake: WakePolicy = .whileDialing
    ) async throws -> WorktreePanesStore {
        let clock = ContinuousClock()
        let loadStarted = clock.now
        onProgress?(.connecting)
        guard isPaired(host) else { throw ConnectionError.pairingRequired }
        guard let connection = await connection(for: host, replacingExistingConnection: reconnect, wake: wake) else {
            throw ConnectionError.unavailable
        }
        let connectionFinished = clock.now
        if onProgress != nil {
            Self.logger.info(
                "worktree load host=\(host.id, privacy: .public) stage=connect duration_ms=\(Self.milliseconds(loadStarted.duration(to: connectionFinished)), privacy: .public)"
            )
        }

        onProgress?(.openingChannel)
        let store = try await panesStore(
            for: host,
            connection: connection
        )
        let channelFinished = clock.now
        if onProgress != nil {
            Self.logger.info(
                "worktree load host=\(host.id, privacy: .public) stage=open-channel duration_ms=\(Self.milliseconds(connectionFinished.duration(to: channelFinished)), privacy: .public)"
            )
        }

        onProgress?(.waitingForSnapshot)
        switch try await store.waitForFirstSnapshot(timeout: RemoteLinkDeadlines.firstSnapshot) {
        case .closed:
            await discardPanesStore(store, hostID: host.id)
            throw ConnectionError.paneChannelClosed
        case .timedOut:
            await discardPanesStore(store, hostID: host.id)
            throw ConnectionError.paneSnapshotTimedOut
        case .received:
            if onProgress != nil {
                let snapshotFinished = clock.now
                Self.logger.info(
                    "worktree load host=\(host.id, privacy: .public) stage=first-snapshot duration_ms=\(Self.milliseconds(channelFinished.duration(to: snapshotFinished)), privacy: .public) total_ms=\(Self.milliseconds(loadStarted.duration(to: snapshotFinished)), privacy: .public)"
                )
            }
            return store
        }
    }

    /// The latest applied worktree frame for `host`, then each newer one
    /// (a slow observer skips to the newest), across reconnects, without
    /// polling (IOS-4.51). Each subscription shares `worktreePanes(for:)`'s
    /// connection dedup, failure cooldown and first-snapshot wait.
    public func worktreeUpdates(for host: Host, wake: WakePolicy = .whileDialing) -> AsyncStream<RemoteWorktreeUpdate> {
        RemoteWorktreeUpdates.stream(
            subscribe: { [weak self] in
                guard let self else { throw ConnectionError.unavailable }
                // Observe the store that passed the first-snapshot wait,
                // not whatever the registry holds after the await.
                return try await self.subscribedPanesStore(for: host, wake: wake).frameUpdates()
            },
            retryDelay: { [weak self] in
                guard let self else { throw CancellationError() }
                try await self.waitForWorktreeUpdateRetry(hostID: host.id)
            }
        )
    }

    /// Wakes any `worktreeUpdates` retry loop currently sleeping for `hostID`
    /// so freshly registered connections subscribe immediately instead of
    /// waiting for the fallback retry.
    public func wakeWorktreeUpdates(for hostID: UUID) {
        guard let waiters = worktreeRetryWakeWaiters.removeValue(forKey: hostID) else { return }
        for continuation in waiters.values {
            continuation.resume()
        }
    }

    private func wakeAllWorktreeUpdates() {
        for hostID in Array(worktreeRetryWakeWaiters.keys) {
            wakeWorktreeUpdates(for: hostID)
        }
    }

    private func waitForWorktreeUpdateRetry(hostID: UUID) async throws {
        let waiterID = UUID()
        let clock = worktreeRetryClock
        // A short-lived pane channel on a healthy transport still waits one second.
        let delay = max(1, failureCooldowns[hostID].map { $0.until - retryTime() } ?? 0)
        let sleepTask = Task { @MainActor [weak self] in
            do {
                try await clock.sleep(for: delay)
            } catch {
                return
            }
            self?.resumeWorktreeRetryWaiter(hostID: hostID, waiterID: waiterID)
        }
        defer {
            sleepTask.cancel()
            resumeWorktreeRetryWaiter(hostID: hostID, waiterID: waiterID)
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume()
                    return
                }
                self.worktreeRetryWakeWaiters[hostID, default: [:]][waiterID] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resumeWorktreeRetryWaiter(hostID: hostID, waiterID: waiterID)
            }
        }
        try Task.checkCancellation()
    }

    private func resumeWorktreeRetryWaiter(hostID: UUID, waiterID: UUID) {
        guard let continuation = worktreeRetryWakeWaiters[hostID]?.removeValue(forKey: waiterID) else { return }
        if worktreeRetryWakeWaiters[hostID]?.isEmpty == true {
            worktreeRetryWakeWaiters[hostID] = nil
        }
        continuation.resume()
    }

    private nonisolated static func milliseconds(
        _ duration: Duration
    ) -> Int64 {
        let components = duration.components
        return components.seconds * 1_000
            + components.attoseconds / 1_000_000_000_000_000
    }

    /// Sends a typed request over the mutually-authenticated SSH control
    /// channel. The child channel is intentionally request-scoped; the
    /// panes-state subscription above is the only long-lived control channel.
    public func sendWorktreeManagement(
        _ request: WorktreeManagementRequest,
        to host: Host,
        wake: WakePolicy = .now
    ) async throws -> WorktreeManagementResponse {
        guard isPaired(host) else { throw ConnectionError.pairingRequired }
        guard let connection = await connection(for: host, wake: wake) else {
            throw ConnectionError.unavailable
        }
        return try await connection.sendWorktreeManagement(request)
    }

    /// Chat for one agent tab, through the connection in use when the view opens.
    public func agentChatConnection(worktreePath: String, agentID: String, on host: Host,
                                    features: AgentChatFeatures = .fullChat) -> AgentChatConnection {
        .following(worktreePath: worktreePath, agentID: agentID, features: features) { [weak self] in
            guard let self, await self.isPaired(host) else { return nil }
            return await self.connection(for: host, wake: .now)
        }
    }

    /// Synchronously returns the cached presentation for `host` (from memory or
    /// persistent disk storage) so terminal views can mount immediately across
    /// reconnects without waiting on a `.hostPresentation` RPC.
    public func cachedPresentation(for host: Host) -> RemoteHostPresentation? {
        guard desiredConnectionsAllowed, isPaired(host) else { return nil }
        if let cached = presentations[host.id] {
            return cached.value
        }
        guard !loadedPersistedPresentationIDs.contains(host.id) else { return nil }
        loadedPersistedPresentationIDs.insert(host.id)
        guard let disk = presentationDiskStore.load(hostID: host.id) else { return nil }
        presentations[host.id] = CachedPresentation(refreshedForConnection: nil, value: disk)
        return disk
    }

    /// Returns the cached presentation immediately when available while kicking
    /// off an asynchronous background refresh for the current connection. Falls
    /// back to awaiting the RPC on a cold cache miss.
    public func presentation(for host: Host, wake: WakePolicy = .whileDialing) async
        -> RemoteHostPresentation? {
        guard desiredConnectionsAllowed, isPaired(host) else { return nil }
        if let cached = cachedPresentation(for: host) {
            schedulePresentationRefreshIfNeeded(for: host, wake: wake)
            return cached
        }
        return await refreshPresentation(for: host, wake: wake)
    }

    /// Fetches a fresh `.hostPresentation` RPC once per live connection
    /// (deduplicating concurrent callers), updates memory + disk persistence,
    /// and returns the latest presentation (or the retained cached copy on error).
    public func refreshPresentation(for host: Host, wake: WakePolicy = .whileDialing) async
        -> RemoteHostPresentation? {
        guard desiredConnectionsAllowed, isPaired(host) else { return nil }
        let cachedBefore = cachedPresentation(for: host)
        guard let connection = await connection(for: host, wake: wake) else {
            guard desiredConnectionsAllowed, isPaired(host) else { return nil }
            return cachedBefore
        }
        guard desiredConnectionsAllowed, isPaired(host) else { return nil }
        let connectionIdentity = ObjectIdentifier(connection)
        if let existing = presentations[host.id],
           existing.refreshedForConnection == connectionIdentity {
            return existing.value
        }
        if let inFlight = presentationRefreshTasks[host.id],
           inFlight.connectionIdentity == connectionIdentity {
            return await inFlight.task.value
        }
        presentationRefreshTasks[host.id]?.task.cancel()
        let hostID = host.id
        let task = Task<RemoteHostPresentation?, Never> { @MainActor [weak self] in
            guard let response = try? await connection.sendWorktreeManagement(
                .hostPresentation
            ), case .hostPresentation(let presentation) = response else {
                guard let self, self.desiredConnectionsAllowed, self.connectionsAllowed, self.isPaired(host) else {
                    return nil
                }
                return self.presentations[hostID]?.value
            }
            guard let self,
                  self.desiredConnectionsAllowed,
                  self.connectionsAllowed,
                  self.isPaired(host),
                  let current = self.liveConnections.byHost[hostID],
                  ObjectIdentifier(current) == connectionIdentity else {
                return nil
            }
            let previous = self.presentations[hostID]?.value
            self.presentations[hostID] = CachedPresentation(
                refreshedForConnection: connectionIdentity,
                value: presentation
            )
            self.loadedPersistedPresentationIDs.insert(hostID)
            if previous != presentation {
                self.presentationDiskStore.save(presentation, for: hostID)
            }
            return presentation
        }
        presentationRefreshTasks[hostID] = PresentationRefreshAttempt(
            connectionIdentity: connectionIdentity,
            task: task
        )
        let result = await task.value
        if presentationRefreshTasks[hostID]?.connectionIdentity == connectionIdentity {
            presentationRefreshTasks[hostID] = nil
        }
        return result
    }

    private func schedulePresentationRefreshIfNeeded(for host: Host, wake: WakePolicy) {
        if let current = liveConnections.byHost[host.id] {
            let id = ObjectIdentifier(current)
            if presentations[host.id]?.refreshedForConnection == id
                || presentationRefreshTasks[host.id]?.connectionIdentity == id {
                return
            }
        }
        Task { @MainActor [weak self] in
            _ = await self?.refreshPresentation(for: host, wake: wake)
        }
    }

    private func clearPresentationRefreshState(for hostID: UUID) {
        presentationRefreshTasks[hostID]?.task.cancel()
        presentationRefreshTasks[hostID] = nil
        if var cached = presentations[hostID] {
            cached.refreshedForConnection = nil
            presentations[hostID] = cached
        }
    }

    private func clearAllPresentationRefreshState() {
        for attempt in presentationRefreshTasks.values {
            attempt.task.cancel()
        }
        presentationRefreshTasks.removeAll()
        for hostID in Array(presentations.keys) {
            presentations[hostID]?.refreshedForConnection = nil
        }
    }

    private func removePersistedPresentation(for hostID: UUID) {
        presentationRefreshTasks[hostID]?.task.cancel()
        presentationRefreshTasks[hostID] = nil
        presentations[hostID] = nil
        loadedPersistedPresentationIDs.remove(hostID)
        presentationDiskStore.remove(hostID: hostID)
    }

    func flushPresentationPersistenceForTesting() async {
        await presentationDiskStore.flush()
    }

    // Revocation uses an existing authenticated link only. Never redial or wake
    // a sleeping Mac as a side effect of disabling the Watch.
    func revokeWatchAccess(hostID: UUID) async {
        guard let connection = liveConnections.byHost[hostID] else { return }
        _ = try? await connection.sendWorktreeManagement(.watchAccess(hostID: nil))
    }

    /// Forgetting a host removes the local trust pin, any cached Tailcat
    /// endpoint in Keychain, and closes all channels. The host intentionally
    /// continues to trust this device until the user also removes it from the
    /// host's paired-device list.
    public func forget(_ host: Host) async throws {
        await invalidate(host: host, persistResumeSeed: false)
        removePersistedPresentation(for: host.id)
        previewHistory.remove(hostID: host.id)
        guard let deviceID = host.remoteDeviceID else { return }
        resumeSeeds[deviceID] = nil
        missingResumeSeedIDs.remove(deviceID)
        resumeSeedGenerations[deviceID, default: 0] &+= 1
        hostDeviceIDs[host.id] = nil
        let existingPin = try? pinnedHostStore.get(id: deviceID)
        let cache = snapshotCache
        await Task.detached(priority: .utility) {
            cache.remove(hostID: deviceID)
            HostSnapshotCache().remove(hostID: deviceID)
        }.value
        if let fingerprint = existingPin?.fingerprint {
            if let endpoint = try? tailcatEndpoint(fingerprint) {
                await RemoteTailcatPeerPool.invalidate(address: endpoint.address)
            }
            try? clearTailcatEndpoint(fingerprint)
        }
        do {
            try pinnedHostStore.remove(id: deviceID)
        } catch PinnedHostStore.Error.notFound {
            // A legacy host row may have no surviving pin. Forget is
            // idempotent from the user's point of view.
        }
        await agentLinkSessions.close(deviceID)
        // Re-clear after async disk removal and pin deletion so a concurrent
        // dial during the suspension cannot resurrect a stale in-memory seed.
        resumeSeeds[deviceID] = nil
        missingResumeSeedIDs.remove(deviceID)
        resumeSeedGenerations[deviceID, default: 0] &+= 1
    }

    func relayedAgentPage(_ url: URL, route: AgentLinkRoute, via relay: Host, origin: Host)
        async throws -> (AgentLink, DirectSSHHostConnection) {
        guard desiredConnectionsAllowed, connectionsAllowed, relay.id != origin.id,
              let relayPin = pinnedHost(for: relay), relayPin.id != route.target.device,
              let pin = pinnedHost(for: origin), pin.id == route.target.device,
              liveConnections.byHost[origin.id] == nil,
              let outer = liveConnections.byHost[relay.id] else { throw AgentLink.Failure.unavailable }
        return try await agentLinkSessions.open(url, route: route, origin: pin.fingerprint,
                                                relay: outer, pins: pinnedHostStore)
    }

    private func pinnedHost(for host: Host) -> PinnedHost? {
        guard let remoteDeviceID = host.remoteDeviceID else { return nil }
        return (try? pinnedHostStore.get(id: remoteDeviceID)) ?? nil
    }

    private func panesStore(
        for host: Host,
        connection: DirectSSHHostConnection
    ) async throws -> WorktreePanesStore {
        let connectionIdentity = ObjectIdentifier(connection)
        guard let current = liveConnections.byHost[host.id],
              ObjectIdentifier(current) == connectionIdentity else {
            throw ConnectionError.unavailable
        }
        if let existing = panesStores[host.id] {
            if case .closed = await existing.connectionState {
                if panesStores[host.id] === existing {
                    panesStores[host.id] = nil
                    notifyDirectDeviceIDsChanged()
                }
                await existing.unsubscribe()
            } else {
                guard let current = liveConnections.byHost[host.id],
                      ObjectIdentifier(current) == connectionIdentity else {
                    throw ConnectionError.unavailable
                }
                return existing
            }
        }
        if let attempt = panesStoreAttempts[host.id],
           attempt.connectionIdentity == connectionIdentity {
            guard let store = await attempt.task.value else {
                throw ConnectionError.paneChannelClosed
            }
            guard let current = liveConnections.byHost[host.id],
                  ObjectIdentifier(current) == connectionIdentity
            else {
                throw ConnectionError.unavailable
            }
            return store
        }

        if let deviceID = host.remoteDeviceID {
            hostDeviceIDs[host.id] = deviceID
        }
        let hostID = host.id
        let deviceID = host.remoteDeviceID
        let attempt = Task<WorktreePanesStore?, Never> { [weak self] in
            do {
                return try await Self.makePanesStore(
                    connection: connection,
                    hostID: hostID,
                    resumeSeed: { [weak self] in
                        guard let deviceID else { return nil }
                        return await self?.resumeSeed(for: deviceID)
                    },
                    directDeviceIDs: { [weak self] in
                        await self?.currentDirectDeviceIDs(excluding: hostID) ?? []
                    }
                )
            } catch {
                await self?.panesStoreOpenFailed(error, hostID: hostID, connection: connection)
                return nil
            }
        }
        let attemptID = UUID()
        panesStoreAttempts[host.id] = PanesAttempt(
            id: attemptID,
            connectionIdentity: connectionIdentity,
            task: attempt
        )
        let built = await attempt.value
        if panesStoreAttempts[host.id]?.id == attemptID {
            panesStoreAttempts[host.id] = nil
        }
        guard let built else {
            throw ConnectionError.paneChannelClosed
        }
        guard let current = liveConnections.byHost[host.id],
              ObjectIdentifier(current) == connectionIdentity else {
            await built.unsubscribe()
            throw ConnectionError.unavailable
        }
        panesStores[host.id] = built
        notifyDirectDeviceIDsChanged()
        return built
    }

    /// Records the latest `panes-state-v3` revision state for instant reconnect resume.
    func recordResumeSeed(_ seed: PanesStateResumeSeed, for deviceID: RemoteDeviceID) {
        resumeSeeds[deviceID] = seed
        missingResumeSeedIDs.remove(deviceID)
        resumeSeedGenerations[deviceID, default: 0] &+= 1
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

    func currentDirectDeviceIDs(excluding hostID: UUID) -> [RemoteDeviceID] {
        panesStores.keys.compactMap { id in
            guard id != hostID else { return nil }
            return hostDeviceIDs[id]
        }
    }

    private func notifyDirectDeviceIDsChanged() {
        for (hostID, store) in panesStores {
            let directIDs = currentDirectDeviceIDs(excluding: hostID)
            Task { await store.updateDirectDeviceIDs(directIDs) }
        }
    }

    /// A host that never answered has a dead connection. Close it so the next
    /// request dials again instead of reusing it.
    func panesStoreOpenFailed(_ error: any Error, hostID: UUID, connection: DirectSSHHostConnection) async {
        guard PanesStateChannelClient.hostNeverAnswered(error) else { return }
        evict(hostID: hostID, connectionIdentity: ObjectIdentifier(connection))
        await connection.close()
    }

    private nonisolated static func makePanesStore(
        connection: DirectSSHHostConnection,
        hostID: UUID,
        resumeSeed: @escaping @Sendable () async -> PanesStateResumeSeed?,
        directDeviceIDs: @escaping @Sendable () async -> [RemoteDeviceID]
    ) async throws -> WorktreePanesStore {
        try await PanesStateSubscription.open(
            on: connection,
            resumeSeed: resumeSeed,
            directDeviceIDs: directDeviceIDs,
            onSnapshot: { snapshot in
                await MobileAgentNotifications.shared.receive(snapshot, hostID: hostID)
            }
        )
    }

    private func negotiate(
        host: Host,
        pinnedHost: PinnedHost,
        attemptID: UUID,
        generation: UUID,
        allowsWake: Bool
    ) async -> DirectSSHHostConnection? {
        let failureRoute = host.baseURL
        defer { invalidatedAttempts.remove(attemptID) }
        guard permitsConnections(in: generation), !invalidatedAttempts.contains(attemptID) else { return nil }
        guard let clientKey = try? identityStore.loadOrGenerateAndPersist() else {
            Self.logger.warning("no client identity available; cannot dial host \(host.id, privacy: .public)")
            return fail(host: host, route: failureRoute)
        }
        guard let clientDeviceID = try? deviceIDStore.loadOrGenerateAndPersist() else {
            Self.logger.warning("no client device id available; cannot dial host \(host.id, privacy: .public)")
            return fail(host: host, route: failureRoute)
        }

        localDeviceID = clientDeviceID
        let connection: DirectSSHHostConnection
        let refreshedPin: PinnedHost
        do {
            let dialed = try await TailcatHostDialer.dial(
                makeConnection: { self.connectionFactory(clientKey, pinnedHost.fingerprint) },
                pinnedHost: pinnedHost,
                allowsWake: allowsWake,
                savedTailcatEndpoint: tailcatEndpoint,
                dialEndpoint: dialEndpoint,
                wake: wake,
                wakeRetryDelay: wakeRetryDelay,
                connectedAt: now,
                checkpoint: {
                    guard self.permitsConnections(in: generation), !self.invalidatedAttempts.contains(attemptID) else {
                        throw CancellationError()
                    }
                }
            )
            connection = dialed.connection
            refreshedPin = dialed.refreshedPin
        } catch {
            guard permitsConnections(in: generation), !invalidatedAttempts.contains(attemptID) else {
                return nil
            }
            Self.logger.warning("dialing host \(host.id, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            return fail(host: host, route: failureRoute)
        }

        let connectionIdentity = ObjectIdentifier(connection)
        await connection.observeTerminalState { [weak self] _ in
            Task { await self?.evict(hostID: host.id, connectionIdentity: connectionIdentity) }
        }

        await beforeRegistration?()
        guard permitsConnections(in: generation), !invalidatedAttempts.contains(attemptID) else {
            await connection.close()
            return nil
        }

        liveConnections.byHost[host.id] = connection
        if let deviceID = host.remoteDeviceID {
            hostDeviceIDs[host.id] = deviceID
        }

        let state = await stateAfterRegistration(connection)
        if state.isTerminal {
            evict(hostID: host.id, connectionIdentity: connectionIdentity)
            await connection.close()
            guard permitsConnections(in: generation), !invalidatedAttempts.contains(attemptID) else {
                return nil
            }
            return fail(host: host, route: failureRoute)
        }

        guard permitsConnections(in: generation),
              !Task.isCancelled,
              !invalidatedAttempts.contains(attemptID),
              liveConnections.byHost[host.id] === connection else {
            evict(hostID: host.id, connectionIdentity: connectionIdentity)
            await connection.close()
            return nil
        }
        do {
            try TailcatHostDialer.persistRefreshedPin(refreshedPin, using: pinnedHostStore.refreshConnectionMetadata) { error in
                Self.logger.warning(
                    "connected to host \(host.id, privacy: .public), but could not persist metadata: \(String(describing: error), privacy: .public)"
                )
            }
        } catch {
            evict(hostID: host.id, connectionIdentity: connectionIdentity)
            await connection.close()
            guard permitsConnections(in: generation), !invalidatedAttempts.contains(attemptID) else { return nil }
            Self.logger.warning("dialing host \(host.id, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            return fail(host: host, route: failureRoute)
        }

        if refreshedPin.kind == .mac {
            let store = pinnedHostStore
            Task {
                if let advertisement = await TailcatHostDialer.queryWakeOnLAN(on: connection, pinnedHost: refreshedPin) {
                    var updated = refreshedPin
                    updated.wakeOnLAN = advertisement
                    try? store.refreshConnectionMetadata(updated)
                }
            }
        }

        failureCooldowns[host.id] = nil
        wakeWorktreeUpdates(for: host.id)
        return connection
    }

    private func fail(host: Host, route: URL) -> DirectSSHHostConnection? {
        let delay = HostReconnectBackoff.nextDelay(after: failureCooldowns[host.id]?.delay)
        failureCooldowns[host.id] = FailureCooldown(
            route: route,
            delay: delay,
            until: retryTime() + delay
        )
        return nil
    }

    private func discardPanesStore(
        _ store: WorktreePanesStore,
        hostID: UUID
    ) async {
        if let current = panesStores[hostID],
           ObjectIdentifier(current) == ObjectIdentifier(store) {
            panesStores[hostID] = nil
            notifyDirectDeviceIDsChanged()
        }
        await store.unsubscribe()
    }

    private func finishConnectionTeardown() {
        connectionTeardownTask = nil
        if desiredConnectionsAllowed {
            connectionsAllowed = true
            wakeAllWorktreeUpdates()
        } else {
            Task { await RemoteTailcatPeerPool.scheduleBackgroundEviction() }
        }
    }

    /// Removes `hostID`'s live connection if — and only if — it is still
    /// the exact connection identified by `connectionIdentity`. Guards
    /// against a stale terminal notification from a connection that was
    /// already evicted and replaced (e.g. a slow `.failed` report that
    /// lands after a newer negotiation for the same host already
    /// succeeded) from evicting the newer, live connection out from
    /// under a caller. `internal` (not `private`) so the guard itself is
    /// directly testable via `@testable import`.
    func evict(hostID: UUID, connectionIdentity: ObjectIdentifier) {
        guard
            let current = liveConnections.byHost[hostID],
            ObjectIdentifier(current) == connectionIdentity
        else {
            return
        }
        liveConnections.byHost.removeValue(forKey: hostID)
        clearPresentationRefreshState(for: hostID)
        if let attempt = panesStoreAttempts[hostID], attempt.connectionIdentity == connectionIdentity {
            panesStoreAttempts[hostID] = nil
            attempt.task.cancel()
        }
        if let store = panesStores.removeValue(forKey: hostID) {
            let deviceID = hostDeviceIDs[hostID]
            Task { [weak self] in
                if let deviceID, let seed = await store.currentResumeSeed {
                    self?.recordResumeSeed(seed, for: deviceID)
                }
                await store.unsubscribe()
            }
        }
        notifyDirectDeviceIDsChanged()
    }

    /// Test-only seam: seeds the registry directly, bypassing a real
    /// negotiation. Used by the stale-eviction-guard test to set up a
    /// KNOWN "newer" connection before exercising `evict` with a stale
    /// identity — `internal` so it's reachable via `@testable import`
    /// without being part of the public API.
    func registerLiveConnectionForTesting(_ connection: DirectSSHHostConnection, hostID: UUID) {
        liveConnections.byHost[hostID] = connection
        wakeWorktreeUpdates(for: hostID)
    }

    func registerPanesStoreForTesting(_ store: WorktreePanesStore, hostID: UUID) {
        panesStores[hostID] = store
    }

    func registeredConnectionForTesting(hostID: UUID) -> DirectSSHHostConnection? {
        liveConnections.byHost[hostID]
    }

    func setClearTailcatEndpointForTesting(_ handler: @escaping (RemoteIdentityFingerprint) throws -> Void) {
        clearTailcatEndpoint = handler
    }
}

/// Serializes persistent `RemoteHostPresentation` disk writes and removals per
/// `hostID` using generation guards so `forget(_:)` never races with an
/// in-flight background write and older refreshes cannot overwrite newer ones.
private final class PresentationDiskStore: @unchecked Sendable {
    private let directory: URL
    private let queue = DispatchQueue(label: "com.quotably.graftty.presentation-disk-store", qos: .utility)
    private let lock = NSLock()
    private var generations: [UUID: UInt64] = [:]

    init(directory: URL) {
        self.directory = directory
    }

    private func fileURL(for hostID: UUID) -> URL {
        directory.appendingPathComponent("\(hostID.uuidString).json")
    }

    func load(hostID: UUID) -> RemoteHostPresentation? {
        lock.withLock {
            guard let data = try? Data(contentsOf: fileURL(for: hostID)) else { return nil }
            return try? JSONDecoder.shared.decode(RemoteHostPresentation.self, from: data)
        }
    }

    func save(_ presentation: RemoteHostPresentation, for hostID: UUID) {
        let generation = lock.withLock { () -> UInt64 in
            let next = (generations[hostID] ?? 0) &+ 1
            generations[hostID] = next
            return next
        }
        let dir = directory
        let url = fileURL(for: hostID)
        queue.async { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                guard self.generations[hostID] == generation else { return }
                do {
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    let encoded = try JSONEncoder.shared.encode(presentation)
                    try encoded.write(to: url, options: .atomic)
                } catch {
                    // Best-effort cache persistence; in-memory cache stays intact.
                }
            }
        }
    }

    func remove(hostID: UUID) {
        lock.withLock {
            generations[hostID] = (generations[hostID] ?? 0) &+ 1
            try? FileManager.default.removeItem(at: fileURL(for: hostID))
        }
    }

    func flush() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }
}
#endif
