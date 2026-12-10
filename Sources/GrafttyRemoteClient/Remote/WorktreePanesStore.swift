import Foundation
import GrafttyProtocol

/// Client-side façade for the `panes-state@graftty.dev` SSH subsystem.
/// Opens the channel via the supplied `PanesStateChannelDriver`,
/// receives decoded `[WorktreePanes]` snapshots from the driver's
/// inbound-snapshot callback, and exposes `current: [WorktreePanes]`
/// as actor-isolated observable state the sidebar can read.
///
/// The public method surface (`subscribe`, `unsubscribe`, `current`,
/// `connectionState`) is unchanged from R4 — `RootView` consumers don't
/// need to change.
public actor WorktreePanesStore {

    public enum SubscriptionError: Error, Equatable {
        case closedDuringOpen(reason: String)
    }

    public enum ConnectionState: Sendable, Equatable {
        case idle
        case subscribed
        case closed(reason: String)
    }

    /// Only the store publishes or finishes; observers get `frameUpdates()`.
    private nonisolated let frames = LatestValueBroadcast<PanesStateMessage>()

    /// The latest applied frame, if any, then every later one: rows and
    /// sidebar metadata together, for observers that react to changes instead
    /// of re-reading `current`. Ends when the channel closes or the client
    /// unsubscribes.
    public nonisolated func frameUpdates() -> AsyncStream<PanesStateMessage> {
        frames.updates()
    }
    public private(set) var current: [WorktreePanes] = []
    public private(set) var sidebar: SidebarSnapshot?
    public private(set) var currentRevision: String?
    public private(set) var resourceObservation: HostResourceObservation?
    public var currentSnapshot: PanesStateMessage? {
        hasReceivedSnapshot ? .snapshot(current, sidebar: sidebar, revision: currentRevision) : nil
    }
    public var currentResumeSeed: PanesStateResumeSeed? {
        guard hasReceivedSnapshot, let revision = currentRevision else { return nil }
        return PanesStateResumeSeed(
            revision: revision,
            rows: current,
            sidebar: PanesStateV3Snapshot.strippingResources(from: sidebar)
        )
    }

    /// Rows and metadata from one actor read, excluding a closed feed's cache.
    public var liveSnapshot: PanesStateMessage? {
        if case .closed = connectionState { return nil }
        return currentSnapshot
    }

    /// A consumer that already fetched rows may reconcile only against the
    /// same frame. Nil differs from a matching legacy frame without metadata.
    public func navigationSnapshot(matching worktrees: [WorktreePanes]) -> PanesStateMessage? {
        current == worktrees ? currentSnapshot : nil
    }
    public private(set) var connectionState: ConnectionState = .idle {
        didSet { resumeFirstSnapshotWaitersIfSettled() }
    }
    /// Distinguishes a legitimate first empty snapshot from "the SSH
    /// subsystem is open but has not delivered its initial state yet."
    public private(set) var hasReceivedSnapshot = false {
        didSet { resumeFirstSnapshotWaitersIfSettled() }
    }

    public enum FirstSnapshotOutcome: Sendable, Equatable {
        case received, closed, timedOut
    }

    private var firstSnapshotWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    private let driver: PanesStateChannelDriver
    nonisolated var observedCloseReason: String? { driver.observedCloseReason }

    public init(driver: PanesStateChannelDriver) {
        self.driver = driver
    }

    deinit {
        // A managed feed must not keep renewing after its last owner leaves.
        if case .closed = connectionState {} else { driver.close() }
    }

    func applySnapshotIfOpen(_ snapshot: [WorktreePanes]) -> Bool {
        guard case .closed = connectionState else {
            applySnapshot(snapshot)
            return true
        }
        return false
    }

    public func subscribe() async throws {
        try await driver.open()
        if case .idle = connectionState, let reason = observedCloseReason {
            markClosed(reason: reason)
        }
        switch connectionState {
        case .idle:
            connectionState = .subscribed
        case .subscribed:
            break
        case .closed(let reason):
            await driver.shutdown()
            throw SubscriptionError.closedDuringOpen(reason: reason)
        }
    }

    public func unsubscribe() async {
        if case .closed = connectionState { return }
        self.connectionState = .closed(reason: "unsubscribed")
        clearResources()
        frames.finish()
        await driver.shutdown()
    }

    public var supportsKeepalive: Bool {
        (driver as? PanesStateKeepaliveSupporting)?.supportsKeepalive ?? false
    }

    /// Updates directly-connected peer device IDs on a live `panes-state-v3`
    /// subscription so intermediary hosts omit or restore relayed rows.
    public func updateDirectDeviceIDs(_ ids: [RemoteDeviceID]) async {
        guard case .closed = connectionState else {
            await (driver as? PanesStateV3SessionControlling)?.updateDirectDeviceIDs(ids)
            return
        }
    }

    func ping(deadline: ReplyDeadline) async throws {
        guard let keepalive = driver as? PanesStateKeepaliveSupporting else {
            throw PanesStateChannelClient.ClientError.subsystemRejected
        }
        try await keepalive.ping(deadline: deadline)
    }

    /// Applies a lightweight resource-only sample without republishing `[WorktreePanes]`.
    public func applyResources(_ sample: HostResourceSnapshot, receivedAt: Date = Date()) {
        guard case .closed = connectionState else {
            guard sample.isValid else { return }
            sidebar?.hostResources = sample
            if sample.sampledAt <= receivedAt.timeIntervalSince1970 + 5,
               resourceObservation.map({ sample.sampledAt > $0.sample.sampledAt }) ?? true {
                resourceObservation = HostResourceObservation(sample: sample, receivedAt: receivedAt.timeIntervalSince1970)
            }
            return
        }
    }

    /// Called by the channel driver's `onSnapshot` callback when a new
    /// snapshot arrives. Wired up by whoever constructs the driver +
    /// store (see Task 12 for production wiring; tests inject directly).
    public func applySnapshot(_ snapshot: [WorktreePanes], receivedAt: Date = Date()) {
        // The channel's serial drain awaits this callback before decoding the
        // next frame, so these metadata and rows belong to the same frame.
        self.sidebar = (driver as? SidebarSnapshotProviding)?.sidebarSnapshot
        self.currentRevision = (driver as? PanesStateRevisionProviding)?.currentRevision
        if case .closed = connectionState {
            clearResources()
        } else if let sample = sidebar?.hostResources, sample.isValid {
            // Unchanged/replayed samples must not renew the local receipt timestamp.
            if sample.sampledAt <= receivedAt.timeIntervalSince1970 + 5,
               resourceObservation.map({ sample.sampledAt > $0.sample.sampledAt }) ?? true {
                resourceObservation = HostResourceObservation(sample: sample, receivedAt: receivedAt.timeIntervalSince1970)
            }
        } else { clearResources() }
        self.current = snapshot
        self.hasReceivedSnapshot = true
        frames.publish(.snapshot(snapshot, sidebar: sidebar, revision: currentRevision))
    }

    /// Suspends until the first snapshot is applied or the channel closes,
    /// whichever comes first; a close is reported even if a snapshot also
    /// arrived. Reports `.timedOut` only when `timeout` elapses first.
    public func waitForFirstSnapshot(timeout: Duration) async throws -> FirstSnapshotOutcome {
        try await waitForFirstSnapshot(deadline: .after(timeout))
    }

    func waitForFirstSnapshot(deadline: ReplyDeadline) async throws -> FirstSnapshotOutcome {
        if firstSnapshotOutcome == nil {
            let id = UUID()
            let disarm = deadline.schedule { [weak self] in
                Task { await self?.resumeFirstSnapshotWaiter(id) }
            }
            defer { disarm() }
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if firstSnapshotOutcome != nil || Task.isCancelled {
                        continuation.resume()
                    } else {
                        firstSnapshotWaiters[id] = continuation
                    }
                }
            } onCancel: {
                Task { await self.resumeFirstSnapshotWaiter(id) }
            }
        }
        try Task.checkCancellation()
        return firstSnapshotOutcome ?? .timedOut
    }

    private var firstSnapshotOutcome: FirstSnapshotOutcome? {
        if case .closed = connectionState { return .closed }
        return hasReceivedSnapshot ? .received : nil
    }

    private func resumeFirstSnapshotWaiter(_ id: UUID) {
        firstSnapshotWaiters.removeValue(forKey: id)?.resume()
    }

    private func resumeFirstSnapshotWaitersIfSettled() {
        guard firstSnapshotOutcome != nil, !firstSnapshotWaiters.isEmpty else { return }
        let waiters = firstSnapshotWaiters.values
        firstSnapshotWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    /// Called by the channel driver's `onClosed` callback when the SSH
    /// channel closes.
    public func markClosed(reason: String) {
        self.connectionState = .closed(reason: reason)
        clearResources()
        frames.finish()
    }

    private func clearResources() {
        resourceObservation = nil
        sidebar?.hostResources = nil
    }
}

/// Protocol exposed for test substitution. `PanesStateChannelClient`
/// conforms; tests substitute a fake driver.
public protocol PanesStateChannelDriver: Sendable {
    /// A driver that delivers close callbacks asynchronously records the
    /// reason at observation so subscription setup can detect a queued close.
    var observedCloseReason: String? { get }
    func open() async throws
    func close()
    /// Completes channel teardown before an asynchronous owner releases it.
    func shutdown() async
}

extension PanesStateChannelDriver {
    public var observedCloseReason: String? { nil }
    public func shutdown() async { close() }
}

public protocol PanesStateCallbacksConfigurable: Sendable {
    func setCallbacks(
        onSnapshot: @escaping PanesStateChannelClient.OnSnapshot,
        onClosed: @escaping PanesStateChannelClient.OnClosed
    )
}

extension PanesStateChannelClient:
    PanesStateChannelDriver,
    PanesStateCallbacksConfigurable {}

public protocol SidebarSnapshotProviding: Sendable {
    var sidebarSnapshot: SidebarSnapshot? { get }
}
extension PanesStateChannelClient: SidebarSnapshotProviding {}

public protocol PanesStateRevisionProviding: Sendable {
    var currentRevision: String? { get }
}
extension PanesStateChannelClient: PanesStateRevisionProviding {}

public protocol PanesStateV3SessionControlling: Sendable {
    func updateDirectDeviceIDs(_ ids: [RemoteDeviceID]) async
}
extension PanesStateChannelClient: PanesStateV3SessionControlling {}

public protocol PanesStateResourcesConfigurable: Sendable {
    func setOnResources(_ onResources: @escaping PanesStateChannelClient.OnResources)
}
extension PanesStateChannelClient: PanesStateResourcesConfigurable {}

protocol PanesStateKeepaliveSupporting: Sendable {
    var supportsKeepalive: Bool { get }
    func ping(deadline: ReplyDeadline) async throws
}
extension PanesStateChannelClient: PanesStateKeepaliveSupporting {}
