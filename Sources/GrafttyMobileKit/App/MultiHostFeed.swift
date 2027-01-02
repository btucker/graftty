#if canImport(UIKit)
import Foundation
import GrafttyCommandUI
import GrafttyProtocol
import GrafttyRemoteClient
import Observation
import SwiftUI

/// Every paired host's worktrees, kept current together. Connections here are
/// quiet: opening the app never starts a sleeping host. Anything that needs a
/// host goes through its provider or `wake`, which may.
@Observable
@MainActor
public final class MultiHostFeed {
    public private(set) var state = MultiHostFeedState()
    /// Narrow `@Observable` set of currently live host IDs so views checking
    /// connectivity do not subscribe to `state` and re-evaluate on every delta.
    public private(set) var liveHostIDs: Set<UUID> = []
    public private(set) var hosts: [Host] = []
    public let worktreeDetails = WorktreeDetailCache()
    let downstreamConnections = DownstreamHostConnections<UUID>()
    let approvals: HostApprovalsModel
    /// True once every host has either answered or failed at least once.
    public private(set) var hasSettled = false

    private let coordinator: RemoteConnectionCoordinator?
    private let updates: (@MainActor (Host) -> AsyncStream<RemoteWorktreeUpdate>?)?
    private let isPaired: (@MainActor (Host) -> Bool)?
    private let cache: HostSnapshotCache
    private let onStateChange: (@MainActor (MultiHostFeed) -> Void)?
    private let stateChangeDebounce: Duration
    @ObservationIgnored private var stateChangeDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var loadedCacheDeviceIDs: Set<RemoteDeviceID> = []
    private var settledHosts: Set<UUID> = []
    private var savedAt: [UUID: Date] = [:]
    /// Callers currently running `observe()`. A restarted SwiftUI task can
    /// begin before the one it replaces has finished.
    private var observers = 0
    /// One stream per host, restarted only when how it dials the host changes.
    private var observations: [UUID: (dial: DialIdentity, task: Task<Void, Never>)] = [:]

    /// A fetch can see a reopened pane before this feed receives it. Keep its
    /// selection until the next report from that host, even across a host switch.
    private struct ActivationSeed {
        let hostID: UUID
        let id = UUID()
        var awaitsFrame = true
    }
    private var activationSeed: ActivationSeed?

    struct SelectionFrame: Equatable {
        let hostID: UUID
        let rows: [WorktreePanes]
        // SwiftUI may coalesce the seed and its replacement into one update.
        // Deliver the first frame after the seed even when its rows repeat.
        fileprivate let afterSeed: UUID?
    }

    /// What a host's stream dials with. A stream keeps its `Host`, and the
    /// coordinator's failure cooldown is keyed by its address, so a moved
    /// host gets a new stream; a rename or use does not.
    private struct DialIdentity: Equatable {
        let deviceID: RemoteDeviceID?
        let baseURL: URL
        let routes: [RemoteConnectionRoute]

        init(_ host: Host) {
            deviceID = host.remoteDeviceID
            baseURL = host.baseURL
            routes = host.routes
        }
    }

    public init(coordinator: RemoteConnectionCoordinator?,
                updates: (@MainActor (Host) -> AsyncStream<RemoteWorktreeUpdate>?)? = nil,
                isPaired: (@MainActor (Host) -> Bool)? = nil,
                cache: HostSnapshotCache = HostSnapshotCache(),
                approvals: HostApprovalsModel? = nil,
                onStateChange: (@MainActor (MultiHostFeed) -> Void)? = nil,
                stateChangeDebounce: Duration = .milliseconds(250)) {
        self.isPaired = isPaired
        self.approvals = approvals ?? HostApprovalsModel(send: { request, host, wakesHost in
            guard let coordinator else { throw RemoteConnectionCoordinator.ConnectionError.unavailable }
            return try await coordinator.sendWorktreeManagement(.hostApproval(request), to: host,
                                                                wake: wakesHost ? .now : .never)
        })
        self.coordinator = updates == nil ? coordinator : nil
        self.updates = updates
        self.cache = cache
        self.onStateChange = onStateChange
        self.stateChangeDebounce = stateChangeDebounce
    }

    public func isLive(_ hostID: UUID) -> Bool {
        liveHostIDs.contains(hostID)
    }

    public func setHosts(_ hosts: [Host]) {
        let paired = hosts.filter { isPaired?($0) ?? coordinator?.isPaired($0) ?? true }
        guard paired != self.hosts else { return }
        let previousHostIDs = Set(self.hosts.map(\.id))
        let pairedHostIDs = Set(paired.map(\.id))
        let removedDeviceIDs = Set(self.hosts.filter { !pairedHostIDs.contains($0.id) }.compactMap(\.remoteDeviceID))
        loadedCacheDeviceIDs.subtract(removedDeviceIDs)
        self.hosts = paired
        approvals.hostsChanged(paired)
        for removedID in previousHostIDs.subtracting(pairedHostIDs) {
            worktreeDetails.removeEntries(matchingPrefix: "\(removedID.uuidString)\u{0}")
        }
        var next = state
        next.setHosts(paired.map { host in
            .init(id: host.id, label: host.label, deviceID: host.remoteDeviceID,
                  isWakeable: coordinator?.hasWakeAddresses(host) ?? false, customLabel: host.customLabel)
        })
        if next != state {
            state = next
            syncLiveHostIDs()
            scheduleStateChangeNotification()
        }
        loadHostSnapshotCachesOffMain(for: paired)
        settledHosts.formIntersection(paired.map(\.id))
        let nextSettled = settledHosts.count == paired.count
        if hasSettled != nextSettled { hasSettled = nextSettled }
        syncObservations()
    }

    private func loadHostSnapshotCachesOffMain(for hosts: [Host]) {
        let targets: [(hostID: UUID, deviceID: RemoteDeviceID)] = hosts.compactMap { host in
            guard let deviceID = host.remoteDeviceID,
                  !loadedCacheDeviceIDs.contains(deviceID),
                  state.needsReconnect(host.id),
                  state.snapshot(of: host.id)?.rows.isEmpty == true else { return nil }
            return (host.id, deviceID)
        }
        guard !targets.isEmpty else { return }
        for target in targets { loadedCacheDeviceIDs.insert(target.deviceID) }
        let cache = cache
        Task { @MainActor [weak self] in
            let loaded: [(UUID, RemoteDeviceID, HostSnapshotCache.Snapshot)] = await Task.detached(priority: .utility) {
                targets.compactMap { target in
                    guard let snapshot = cache.load(hostID: target.deviceID) else { return nil }
                    return (target.hostID, target.deviceID, snapshot)
                }
            }.value
            guard let self, !loaded.isEmpty else { return }
            var next = self.state
            var changed = false
            for (hostID, deviceID, snapshot) in loaded {
                guard self.hosts.contains(where: { $0.id == hostID && $0.remoteDeviceID == deviceID }) else { continue }
                if next.setCacheIfChanged(snapshot, for: hostID) {
                    changed = true
                    if let seed = snapshot.resumeState {
                        self.coordinator?.recordResumeSeed(seed, for: deviceID)
                    }
                }
            }
            if changed {
                self.state = next
                self.syncLiveHostIDs()
                self.scheduleStateChangeNotification()
            }
        }
    }

    /// Runs until cancelled, with one observation per host. A change to the
    /// host list starts or stops only the hosts it adds or removes (IOS-10.13).
    public func observe() async {
        observers += 1
        syncObservations()
        let (cancelled, finish) = AsyncStream<Never>.makeStream()
        await withTaskCancellationHandler {
            for await _ in cancelled {}
        } onCancel: {
            finish.finish()
        }
        observers -= 1
        syncObservations()
    }

    private func syncObservations() {
        let wanted = observers > 0 ? hosts : []
        for (id, observation) in observations {
            guard let host = wanted.first(where: { $0.id == id }),
                  DialIdentity(host) == observation.dial else {
                observation.task.cancel()
                observations[id] = nil
                continue
            }
        }
        for host in wanted where observations[host.id] == nil {
            observations[host.id] = (DialIdentity(host), Task { [weak self] in await self?.observe(host) })
        }
    }

    private func observe(_ host: Host) async {
        let stream = updates?(host) ?? coordinator?.worktreeUpdates(for: host, wake: .never)
        guard let stream else { markSettled(host.id); return }
        approvals.hostIsReconnecting(host.id)
        for await update in stream {
            guard !Task.isCancelled else { return }
            // The saved host may have been renamed since this stream opened.
            receive(update, from: self.host(id: host.id) ?? host)
        }
    }

    func receive(_ update: RemoteWorktreeUpdate, from host: Host) {
        markSettled(host.id)
        switch update {
        case .unavailable:
            approvals.hostBecameUnavailable(host.id)
            updateStateIfChanged { $0.markUnavailableIfChanged(host.id) }
        case let .frame(.snapshot(rows, metadata, revision)):
            if let metadata { approvals.receive(revision: metadata.approvalRevision, from: host) }
            apply(rows, projects: metadata?.projects ?? SidebarProjection.projects(rows), from: host.id)
            saveSnapshot(of: host, wireRows: rows, wireSidebar: metadata, revision: revision)
        case .frame(.resources), .frame(.ping), .frame(.pong), .frame(.hello), .frame(.delta), .frame(.resyncRequired):
            break
        }
    }

    /// IOS-10.10: hosts repeat frames while agents work. Writing an equal state
    /// would still redraw every view that reads it, so only a change is stored.
    private func updateStateIfChanged(_ change: (inout MultiHostFeedState) -> Bool) {
        var next = state
        guard change(&next) else { return }
        state = next
        syncLiveHostIDs()
        scheduleStateChangeNotification()
    }

    private func syncLiveHostIDs() {
        let nextLive = state.liveHostIDs
        if liveHostIDs != nextLive {
            liveHostIDs = nextLive
        }
    }

    private func scheduleStateChangeNotification() {
        // Coalesce bursts within a fixed window instead of cancelling on every
        // delta so sustained multi-host traffic never starves Watch updates.
        guard onStateChange != nil, stateChangeDebounceTask == nil else { return }
        let delay = stateChangeDebounce
        stateChangeDebounceTask = Task { @MainActor [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, let self else { return }
            self.stateChangeDebounceTask = nil
            self.onStateChange?(self)
        }
    }

    private func markSettled(_ id: UUID) {
        settledHosts.insert(id)
        let nextSettled = settledHosts.count == hosts.count
        if hasSettled != nextSettled { hasSettled = nextSettled }
    }

    /// Sleeping rows only need to be roughly current; v3 resume seeds are also
    /// persisted so cold launches and foreground resumes skip full re-downloads.
    private func saveSnapshot(
        of host: Host,
        wireRows: [WorktreePanes] = [],
        wireSidebar: SidebarSnapshot? = nil,
        revision: String? = nil
    ) {
        let resumeSeed: PanesStateResumeSeed? = revision.map {
            PanesStateResumeSeed(
                revision: $0,
                rows: wireRows,
                sidebar: PanesStateV3Snapshot.strippingResources(from: wireSidebar)
            )
        }
        if let resumeSeed, let device = host.remoteDeviceID {
            coordinator?.recordResumeSeed(resumeSeed, for: device)
        }
        guard Date().timeIntervalSince(savedAt[host.id] ?? .distantPast) > 30 else { return }
        savedAt[host.id] = Date()
        // A host signs its wake details when dialed, so check them again here.
        let isWakeable = coordinator?.hasWakeAddresses(host) ?? false
        updateStateIfChanged { $0.setWakeableIfChanged(isWakeable, for: host.id) }
        guard let device = host.remoteDeviceID else { return }
        let cache = cache
        if isWakeable, let snapshot = state.snapshot(of: host.id) {
            let localRows = snapshot.rows.filter { ($0.origin?.relayDepth ?? 0) == 0 }
            let projects = snapshot.projects
            cache.enqueueSave(hostID: device, projects: projects, rows: localRows, resumeState: resumeSeed)
        } else if let resumeSeed {
            cache.enqueueSaveResumeState(resumeSeed, for: device)
        }
    }

    public func host(id: UUID?) -> Host? { hosts.first { $0.id == id } }

    public static func detailCacheKey(hostID: UUID, worktreePath: String) -> String {
        "\(hostID.uuidString)\u{0}\(worktreePath)"
    }

    public func hydrated(_ row: WorktreePanes, on hostID: UUID) -> WorktreePanes {
        worktreeDetails.hydrated(row, key: Self.detailCacheKey(hostID: hostID, worktreePath: row.path))
    }

    public func ensureDetailLoaded(for row: WorktreePanes, on host: Host) async {
        guard let coordinator else { return }
        let key = Self.detailCacheKey(hostID: host.id, worktreePath: row.path)
        await worktreeDetails.ensureLoaded(for: row, key: key) { worktreeID, knownRevision in
            guard let response = try? await coordinator.sendWorktreeManagement(
                .worktreeDetail(worktreeID: worktreeID, knownRevision: knownRevision),
                to: host,
                wake: .never
            ), case .worktreeDetail(let result) = response else { return nil }
            return result
        }
    }

    private func apply(_ rows: [WorktreePanes], projects: [SidebarProject], from hostID: UUID) {
        updateStateIfChanged { $0.applyIfChanged(rows: rows, projects: projects, from: hostID) }
        if activationSeed?.hostID == hostID, activationSeed?.awaitsFrame == true {
            activationSeed?.awaitsFrame = false
        }
    }

    func selectionFrame(for hostID: UUID?) -> SelectionFrame? {
        guard let hostID, isLive(hostID) else { return nil }
        let seed = activationSeed?.hostID == hostID ? activationSeed : nil
        guard seed?.awaitsFrame != true else { return nil }
        return SelectionFrame(hostID: hostID, rows: state.presentedRows(of: hostID), afterSeed: seed?.id)
    }

    /// Use live rows when they already contain the resolved target. Otherwise
    /// the fetch supplies the detail and navigation until the host reports again.
    func rowsForActivation(of worktree: WorktreePanes, paneID: String?, fetched: [WorktreePanes],
                           on hostID: UUID) -> [WorktreePanes] {
        let rows = state.rawRows(of: hostID)
        if let live = rows.first(where: { $0.path == worktree.path }),
           MergedWorktreeList.isSameWorktree(live, worktree),
           live.state == worktree.state, live.showsCreationProgress == worktree.showsCreationProgress,
           live.layout == worktree.layout || live.layout?.leaves.contains(where: { $0.sessionName == paneID }) == true {
            if activationSeed?.awaitsFrame == true { activationSeed = nil }
            return state.presentedRows(rows, from: hostID)
        }
        activationSeed = ActivationSeed(hostID: hostID)
        return state.presentedRows(fetched, from: hostID)
    }

    public func host(for row: WorktreePanes) -> Host? { host(id: state.hostID(for: row)) }

    /// The host that reported a project, preferring its owner over a relay.
    public func host(for project: SidebarProject) -> Host? {
        hosts.first { $0.remoteDeviceID == project.owner?.deviceID && state.isLive($0.id) }
            ?? hosts.first { candidate in state.isLive(candidate.id) && state.snapshot(of: candidate.id)?.projects.contains { $0.id == project.id } == true }
            ?? hosts.first { $0.remoteDeviceID == project.owner?.deviceID }
    }

    /// Records or replaces the requests sent through `provider(for:)`.
    @ObservationIgnored var providerForTesting: (@MainActor (Host) -> RemoteConnectionProvider)?

    /// Requests through this need the host, so by default they wake it. That
    /// has to skip the cooldown: this feed's quiet dials fail while a host sleeps.
    /// Background reads of a host that's already live pass `.never`.
    public func provider(for host: Host, wake: RemoteConnectionCoordinator.WakePolicy = .now) -> RemoteConnectionProvider {
        if let providerForTesting { return providerForTesting(host) }
        if let coordinator { return makeRemoteConnectionProvider(coordinator: coordinator, host: host, sessionName: "worktree-management", wake: wake) }
        return { nil }
    }

    /// Fresh rows from one host, dialing it if needed.
    public func fetchRows(on host: Host) async throws -> [WorktreePanes] {
        guard let coordinator else { throw RelayedWorktreeManagementClient.ClientError.pairedConnectionUnavailable }
        return try await coordinator.worktreePanes(for: host, wake: .now)
    }

    /// Connects and refreshes `worktree` on `host` directly when `host` is not
    /// yet live (for example, waking a sleeping Mac).
    public func ensureWorktree(_ worktree: WorktreePanes, on host: Host) async throws -> WorktreePanes {
        if coordinator == nil, updates != nil { return worktree }
        if state.isLive(host.id) {
            return state.presentedRows(of: host.id).first { $0.path == worktree.path } ?? worktree
        }
        let rows = try await fetchRows(on: host)
        let frame = await coordinator?.navigationSnapshot(for: host, matching: rows) ?? .snapshot(rows)
        receive(.frame(frame), from: host)
        return state.presentedRows(of: host.id).first { $0.path == worktree.path } ?? worktree
    }

    /// An interaction needs this host. True once its live rows have arrived.
    public func wake(_ host: Host) async -> Bool {
        guard let coordinator, await coordinator.connection(for: host, wake: .now) != nil else { return false }
        coordinator.wakeWorktreeUpdates(for: host.id)
        if state.isLive(host.id) { return true }
        if let rows = try? await coordinator.worktreePanes(for: host, wake: .now) {
            let frame = await coordinator.navigationSnapshot(for: host, matching: rows) ?? .snapshot(rows)
            guard !Task.isCancelled, let currentHost = self.host(id: host.id) else { return false }
            receive(.frame(frame), from: currentHost)
        }
        return state.isLive(host.id)
    }

    /// The person asked to try again, so hosts that aren't connected may wake.
    /// A connection this opens reaches the feed through that host's observation.
    public func retry() async {
        guard coordinator != nil else { return }
        await withTaskGroup(of: Void.self) { group in
            for host in hosts where !state.isLive(host.id) {
                group.addTask { @MainActor in
                    _ = await self.wake(host)
                }
            }
        }
        await refresh()
    }

    public func refresh() async {
        guard let coordinator else { return }
        for host in hosts where state.isLive(host.id) {
            if let rows = try? await coordinator.worktreePanes(for: host),
               let projects = state.snapshot(of: host.id)?.projects {
                apply(rows, projects: projects, from: host.id)
            }
        }
    }
}

private struct MultiHostFeedKey: EnvironmentKey {
    static let defaultValue: MultiHostFeed? = nil
}

extension EnvironmentValues {
    var multiHostFeed: MultiHostFeed? {
        get { self[MultiHostFeedKey.self] }
        set { self[MultiHostFeedKey.self] = newValue }
    }
}
/// Follows one value derived from the shared feed and hands each change to
/// `apply`. Reading the feed here, rather than in the view's body, keeps a
/// frame from any host from re-evaluating that whole view. The value is nil
/// while the view isn't following.
struct FollowsFeed<Value: Equatable>: ViewModifier {
    @Environment(\.multiHostFeed) private var feed
    var isFollowing = true
    let read: @MainActor (MultiHostFeed) -> Value
    let apply: @MainActor (Value?) -> Void

    private var value: Value? {
        guard isFollowing, let feed else { return nil }
        return read(feed)
    }

    func body(content: Content) -> some View {
        content.onChange(of: value, initial: true) { _, value in apply(value) }
    }
}
#endif
