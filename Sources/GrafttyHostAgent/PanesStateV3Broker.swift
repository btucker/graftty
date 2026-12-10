import Foundation
import GrafttyProtocol

/// Per-subscriber 1-slot coalescing delivery mailbox for `panes-state-v3`.
/// Instead of queuing stale delta frames (which could skip a `baseRevision` under
/// backpressure), this retains only the newest target snapshot and computes a
/// single coalesced delta from `lastDelivered` to `target` when ready to write.
private actor V3SubscriberMailbox {
    enum Work: Sendable {
        case initial(frames: [PanesStatePublication], deliveredState: PanesStateV3Snapshot)
        case resync(target: PanesStateV3Snapshot, resources: HostResourceSnapshot?, sendResyncRequired: Bool)
        case target(PanesStateV3Snapshot)
        case resources(PanesStatePublication)
    }

    private var pendingInitial: (frames: [PanesStatePublication], deliveredState: PanesStateV3Snapshot)?
    private var pendingResync: (target: PanesStateV3Snapshot, resources: HostResourceSnapshot?, sendResyncRequired: Bool)?
    private var pendingTarget: PanesStateV3Snapshot?
    private var pendingResources: PanesStatePublication?
    private var finished = false
    private var waiter: CheckedContinuation<Work?, Never>?

    func enqueueInitial(frames: [PanesStatePublication], deliveredState: PanesStateV3Snapshot) {
        guard !finished else { return }
        pendingInitial = (frames, deliveredState)
        resumeIfWaiting()
    }

    func enqueueResync(target: PanesStateV3Snapshot, resources: HostResourceSnapshot?, sendResyncRequired: Bool) {
        guard !finished else { return }
        pendingResync = (target, resources, sendResyncRequired)
        pendingTarget = nil
        pendingResources = nil
        resumeIfWaiting()
    }

    func enqueueTarget(_ target: PanesStateV3Snapshot, resources: HostResourceSnapshot? = nil) {
        guard !finished else { return }
        if let existingResync = pendingResync {
            // Upgrade pending resync to the newest target directly.
            pendingResync = (target, resources ?? existingResync.resources, existingResync.sendResyncRequired)
        } else {
            pendingTarget = target
            // Discard any older queued resource frame; callers enqueue fresh resources right after if needed.
            pendingResources = nil
        }
        resumeIfWaiting()
    }

    func enqueueResources(_ publication: PanesStatePublication) {
        guard !finished else { return }
        if let existingResync = pendingResync, case let .resources(sample) = publication.message {
            pendingResync = (existingResync.target, sample, existingResync.sendResyncRequired)
        } else {
            pendingResources = publication
        }
        resumeIfWaiting()
    }

    func finish() {
        finished = true
        pendingInitial = nil
        pendingResync = nil
        pendingTarget = nil
        pendingResources = nil
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: nil)
        }
    }

    func next() async -> Work? {
        if let ready = takeNext() { return ready }
        guard !finished else { return nil }
        return await withCheckedContinuation { continuation in
            if let ready = takeNext() {
                continuation.resume(returning: ready)
            } else if finished {
                continuation.resume(returning: nil)
            } else {
                waiter = continuation
            }
        }
    }

    private func takeNext() -> Work? {
        if let initial = pendingInitial {
            pendingInitial = nil
            return .initial(frames: initial.frames, deliveredState: initial.deliveredState)
        }
        if let resync = pendingResync {
            pendingResync = nil
            return .resync(target: resync.target, resources: resync.resources, sendResyncRequired: resync.sendResyncRequired)
        }
        if let target = pendingTarget {
            pendingTarget = nil
            return .target(target)
        }
        if let resources = pendingResources {
            pendingResources = nil
            return .resources(resources)
        }
        return nil
    }

    private func resumeIfWaiting() {
        guard let waiter, let ready = takeNext() else { return }
        self.waiter = nil
        waiter.resume(returning: ready)
    }
}

/// Shared cross-platform `panes-state-v3` broker used by both the Mac host and
/// the headless Linux runner.
///
/// Responsibilities:
/// - Hot-projects worktrees once per structural update (stripping cold detail
///   and host-internal deduplication fields), reusing cached per-path hot rows
///   for unchanged worktrees and short-circuiting idle ticks before hashing.
/// - Maintains a bounded ring buffer of recent filtered snapshots for delta
///   resume across reconnects (`hello(lastRevision:)`).
/// - Filters relayed worktrees/projects per subscriber according to each
///   client's advertised `directDeviceIDs` (and computes the common exclusion
///   intersection so intermediary relays can skip SHA-256 promotion work).
/// - Emits compact `.delta` frames touching only modified worktrees, 0-worktree
///   `.delta` acks on unchanged revision resume, `.resyncRequired` + `.snapshot`
///   on evicted/unknown revisions, and lightweight `.resources` telemetry frames.
public actor PanesStateV3Broker {
    private struct Subscriber {
        var directDeviceIDs: Set<RemoteDeviceID>
        let mailbox: V3SubscriberMailbox
        var deliveryTask: Task<Void, Never>?
    }

    private struct RawStructuralKey: Equatable {
        let worktrees: [WorktreePanes]
        let sidebar: SidebarSnapshot?
        let fetchedExcluding: Set<RemoteDeviceID>
    }

    private let localDeviceID: RemoteDeviceID?
    private let ringBufferCapacity: Int
    private let onSubscriberCountChanged: (@Sendable (Int) async -> Void)?
    private let fetchSnapshot: @Sendable (Set<RemoteDeviceID>) async -> PanesStateMessage

    private var subscribers: [UUID: Subscriber] = [:]
    private var latestUnfilteredHot: PanesStateV3Snapshot?
    private var latestResources: HostResourceSnapshot?
    private var lastFetchedExcluded: Set<RemoteDeviceID> = []
    private var lastRawStructural: RawStructuralKey?
    private var hotRowCache: [String: (raw: WorktreePanes, hot: WorktreePanes)] = [:]
    // Origin IDs observed in host data, including origins omitted by the last fetch.
    private var knownRelayIDs: Set<RemoteDeviceID> = []
    private var needsFreshFetch = true
    private var nextEpoch: UInt64 = 0
    private var appliedEpoch: UInt64 = 0

    /// Bounded FIFO ring buffer of recent filtered snapshots keyed by revision.
    /// Retained across 0-subscriber idle gaps so foreground reconnects can resume.
    private var ringBuffer: [String: PanesStateV3Snapshot] = [:]
    private var ringOrder: [String] = []

    public init(
        localDeviceID: RemoteDeviceID? = nil,
        ringBufferCapacity: Int = 32,
        onSubscriberCountChanged: (@Sendable (Int) async -> Void)? = nil,
        fetchSnapshot: @escaping @Sendable (Set<RemoteDeviceID>) async -> PanesStateMessage
    ) {
        self.localDeviceID = localDeviceID
        self.ringBufferCapacity = max(1, ringBufferCapacity)
        self.onSubscriberCountChanged = onSubscriberCountChanged
        self.fetchSnapshot = fetchSnapshot
    }

    /// Intersection of all active subscribers' `directDeviceIDs` (empty when no
    /// subscribers are connected). Intermediary hosts can skip promoting these
    /// remote peers in `RemoteWorktreeRelayRouter` when only v3 clients listen.
    public var commonExcludedDeviceIDs: Set<RemoteDeviceID> {
        computeCommonExcluded()
    }

    public var subscriberCount: Int {
        subscribers.count
    }

    /// Subscribe a new `panes-state-v3` client after its initial `.hello`.
    public func subscribe(
        _ hello: PanesStateChannelHandler.V3ClientHello,
        onChange: @escaping @Sendable (PanesStatePublication) async -> Void
    ) async -> PanesStateChannelHandler.V3SubscriptionHandle {
        let id = UUID()
        let mailbox = V3SubscriberMailbox()
        let directSet = Set(hello.directDeviceIDs)
        let wasEmpty = subscribers.isEmpty
        subscribers[id] = Subscriber(directDeviceIDs: directSet, mailbox: mailbox, deliveryTask: nil)

        let commonExcluded = computeCommonExcluded()
        if needsFreshFetch || latestUnfilteredHot == nil || !lastFetchedExcluded.isSubset(of: commonExcluded) {
            await refreshLatestSnapshot(excluding: commonExcluded, notifyingExcept: id)
        }

        let currentUnfiltered = latestUnfilteredHot ?? PanesStateV3Snapshot.make(worktrees: [], sidebar: nil)
        let currentFiltered = filter(currentUnfiltered, excluding: directSet)
        recordInRingBuffer(currentFiltered)

        let initialFrames = await buildInitialFrames(
            lastRevision: hello.lastRevision,
            currentFiltered: currentFiltered,
            latestResources: latestResources
        )
        await mailbox.enqueueInitial(frames: initialFrames, deliveredState: currentFiltered)

        let deliveryTask = Task {
            var lastDelivered: PanesStateV3Snapshot?
            while let work = await mailbox.next() {
                guard !Task.isCancelled else { return }
                switch work {
                case let .initial(frames, deliveredState):
                    for frame in frames {
                        guard !Task.isCancelled else { return }
                        await onChange(frame)
                    }
                    lastDelivered = deliveredState

                case let .resync(target, resources, sendResyncRequired):
                    if sendResyncRequired {
                        let notice = await Task.detached { PanesStatePublication(.resyncRequired) }.value
                        guard !Task.isCancelled else { return }
                        await onChange(notice)
                    }
                    let snapMessage = Self.snapshotMessage(for: target, resources: resources)
                    let snap = await Task.detached { PanesStatePublication(snapMessage) }.value
                    guard !Task.isCancelled else { return }
                    await onChange(snap)
                    lastDelivered = target

                case .target(let target):
                    if let base = lastDelivered {
                        if base.revision == target.revision { continue }
                        let message = PanesStateDelta.diff(from: base, to: target)
                            ?? .snapshot(target.worktrees, sidebar: target.sidebar, revision: target.revision)
                        let pub = await Task.detached { PanesStatePublication(message) }.value
                        guard !Task.isCancelled else { return }
                        await onChange(pub)
                        lastDelivered = target
                    } else {
                        let pub = await Task.detached {
                            PanesStatePublication(.snapshot(target.worktrees, sidebar: target.sidebar, revision: target.revision))
                        }.value
                        guard !Task.isCancelled else { return }
                        await onChange(pub)
                        lastDelivered = target
                    }

                case .resources(let pub):
                    await onChange(pub)
                }
            }
        }

        if subscribers[id] != nil {
            subscribers[id]?.deliveryTask = deliveryTask
        } else {
            deliveryTask.cancel()
            await mailbox.finish()
        }

        if wasEmpty {
            await onSubscriberCountChanged?(subscribers.count)
        }

        return PanesStateChannelHandler.V3SubscriptionHandle(
            updateHello: { [weak self] nextHello in
                await self?.updateHello(for: id, hello: nextHello)
            },
            cancel: { [weak self] in
                Task { await self?.removeSubscriber(id) }
            }
        )
    }

    /// Publishes a newly captured full host snapshot to all active v3 subscribers.
    /// Short-circuits idle polls before hashing, reuses per-path hot projections
    /// for unchanged worktrees, and emits per-subscriber deltas or lightweight
    /// `.resources` frames.
    public func publish(
        _ message: PanesStateMessage,
        fetchedExcluding: Set<RemoteDeviceID> = []
    ) async {
        guard case let .snapshot(worktrees, sidebar, _) = message else { return }
        guard !subscribers.isEmpty else { return }
        let commonExcluded = computeCommonExcluded()
        // Reject a stale fetch that excluded a peer now needed by an active subscriber.
        guard fetchedExcluding.isSubset(of: commonExcluded) else { return }

        let nextResources = sidebar?.hostResources
        let structuralSidebar = PanesStateV3Snapshot.strippingResources(from: sidebar)
        let rawKey = RawStructuralKey(worktrees: worktrees, sidebar: structuralSidebar, fetchedExcluding: fetchedExcluding)

        // Idle fast-path: skip hot-projection and SHA-256 hashing when raw structural input is identical.
        if latestUnfilteredHot != nil, rawKey == lastRawStructural {
            if nextResources != latestResources {
                latestResources = nextResources
                if let sample = nextResources {
                    let pub = await Task.detached { PanesStatePublication(.resources(sample)) }.value
                    for subscriber in subscribers.values {
                        await subscriber.mailbox.enqueueResources(pub)
                    }
                }
            }
            return
        }

        nextEpoch += 1
        let epoch = nextEpoch
        let cacheSnapshot = hotRowCache
        let (unfiltered, updatedCache) = await Task.detached {
            Self.buildHotSnapshot(worktrees: worktrees, sidebar: structuralSidebar, cache: cacheSnapshot)
        }.value

        // Re-check actor invariants after awaiting off-actor hashing.
        guard epoch >= appliedEpoch else { return }
        guard !subscribers.isEmpty else {
            needsFreshFetch = true
            return
        }
        guard fetchedExcluding.isSubset(of: computeCommonExcluded()) else { return }

        appliedEpoch = epoch
        hotRowCache = updatedCache
        updateKnownRelayIDs(worktrees, sidebar: structuralSidebar, excluded: fetchedExcluding)
        lastRawStructural = rawKey
        lastFetchedExcluded = fetchedExcluding
        needsFreshFetch = false

        let structuralChanged = latestUnfilteredHot?.revision != unfiltered.revision
        let resourcesChanged = nextResources != latestResources
        latestResources = nextResources

        if structuralChanged {
            latestUnfilteredHot = unfiltered
            let resourcePub: PanesStatePublication?
            if resourcesChanged, let sample = nextResources {
                resourcePub = await Task.detached { PanesStatePublication(.resources(sample)) }.value
            } else {
                resourcePub = nil
            }
            for subscriber in subscribers.values {
                let filtered = filter(unfiltered, excluding: subscriber.directDeviceIDs)
                recordInRingBuffer(filtered)
                await subscriber.mailbox.enqueueTarget(filtered, resources: nextResources)
                if let resourcePub {
                    await subscriber.mailbox.enqueueResources(resourcePub)
                }
            }
        } else if resourcesChanged, let sample = nextResources {
            let pub = await Task.detached { PanesStatePublication(.resources(sample)) }.value
            for subscriber in subscribers.values {
                await subscriber.mailbox.enqueueResources(pub)
            }
        }
    }

    private func updateHello(for id: UUID, hello: PanesStateChannelHandler.V3ClientHello) async {
        guard var subscriber = subscribers[id] else { return }
        let newDirect = Set(hello.directDeviceIDs)
        subscriber.directDeviceIDs = newDirect
        subscribers[id] = subscriber

        let commonExcluded = computeCommonExcluded()
        if !lastFetchedExcluded.isSubset(of: commonExcluded) || latestUnfilteredHot == nil {
            await refreshLatestSnapshot(excluding: commonExcluded, notifyingExcept: id)
        }

        guard let currentSubscriber = subscribers[id], let unfiltered = latestUnfilteredHot else { return }
        let filtered = filter(unfiltered, excluding: currentSubscriber.directDeviceIDs)
        recordInRingBuffer(filtered)

        if hello.lastRevision == nil {
            // Explicit client resync request (e.g. after detecting a baseRevision mismatch).
            await currentSubscriber.mailbox.enqueueResync(
                target: filtered,
                resources: latestResources,
                sendResyncRequired: false
            )
        } else {
            await currentSubscriber.mailbox.enqueueTarget(filtered, resources: latestResources)
        }
    }

    private func removeSubscriber(_ id: UUID) async {
        guard let removed = subscribers.removeValue(forKey: id) else { return }
        removed.deliveryTask?.cancel()
        await removed.mailbox.finish()
        if subscribers.isEmpty {
            needsFreshFetch = true
            await onSubscriberCountChanged?(0)
        }
    }

    private func refreshLatestSnapshot(
        excluding excluded: Set<RemoteDeviceID>,
        notifyingExcept triggeringID: UUID?
    ) async {
        nextEpoch += 1
        let epoch = nextEpoch
        let fetched = await fetchSnapshot(excluded)
        guard case let .snapshot(worktrees, sidebar, _) = fetched else { return }
        let structuralSidebar = PanesStateV3Snapshot.strippingResources(from: sidebar)
        let cacheSnapshot = hotRowCache
        let (unfiltered, updatedCache) = await Task.detached {
            Self.buildHotSnapshot(worktrees: worktrees, sidebar: structuralSidebar, cache: cacheSnapshot)
        }.value

        // Re-check actor invariants after awaiting fetch + hashing.
        guard epoch >= appliedEpoch else { return }
        guard !subscribers.isEmpty else {
            needsFreshFetch = true
            return
        }
        guard excluded.isSubset(of: computeCommonExcluded()) else {
            // Another subscriber joined/changed with a stricter exclusion set during fetch.
            let tighter = computeCommonExcluded()
            if tighter != excluded {
                await refreshLatestSnapshot(excluding: tighter, notifyingExcept: triggeringID)
            }
            return
        }

        let previousRevision = latestUnfilteredHot?.revision
        let previousResources = latestResources
        let nextResources = sidebar?.hostResources

        appliedEpoch = epoch
        hotRowCache = updatedCache
        updateKnownRelayIDs(worktrees, sidebar: structuralSidebar, excluded: excluded)
        lastRawStructural = RawStructuralKey(worktrees: worktrees, sidebar: structuralSidebar, fetchedExcluding: excluded)
        latestUnfilteredHot = unfiltered
        latestResources = nextResources
        lastFetchedExcluded = excluded
        needsFreshFetch = false

        // Notify other already-connected subscribers if the refresh observed newer state,
        // otherwise a subsequent publish() seeing the same revision would skip them.
        if previousRevision != nil, previousRevision != unfiltered.revision {
            let resourcePub: PanesStatePublication?
            if nextResources != previousResources, let sample = nextResources {
                resourcePub = await Task.detached { PanesStatePublication(.resources(sample)) }.value
            } else {
                resourcePub = nil
            }
            for (subID, subscriber) in subscribers where subID != triggeringID {
                let filtered = filter(unfiltered, excluding: subscriber.directDeviceIDs)
                recordInRingBuffer(filtered)
                await subscriber.mailbox.enqueueTarget(filtered, resources: nextResources)
                if let resourcePub {
                    await subscriber.mailbox.enqueueResources(resourcePub)
                }
            }
        }
    }

    private func buildInitialFrames(
        lastRevision: String?,
        currentFiltered: PanesStateV3Snapshot,
        latestResources: HostResourceSnapshot?
    ) async -> [PanesStatePublication] {
        guard let lastRevision else {
            let snapMessage = Self.snapshotMessage(for: currentFiltered, resources: latestResources)
            return await Task.detached {
                [PanesStatePublication(snapMessage)]
            }.value
        }

        if lastRevision == currentFiltered.revision {
            // Unchanged resume: 0 worktree bytes!
            return await Task.detached {
                var frames = [PanesStatePublication(.delta(baseRevision: lastRevision, revision: currentFiltered.revision))]
                if let sample = latestResources {
                    frames.append(PanesStatePublication(.resources(sample)))
                }
                return frames
            }.value
        }

        if let base = ringBuffer[lastRevision],
           let delta = PanesStateDelta.diff(from: base, to: currentFiltered) {
            return await Task.detached {
                var frames = [PanesStatePublication(delta)]
                if let sample = latestResources {
                    frames.append(PanesStatePublication(.resources(sample)))
                }
                return frames
            }.value
        }

        // Unknown or evicted lastRevision -> resyncRequired + full snapshot.
        let snapMessage = Self.snapshotMessage(for: currentFiltered, resources: latestResources)
        return await Task.detached {
            [
                PanesStatePublication(.resyncRequired),
                PanesStatePublication(snapMessage),
            ]
        }.value
    }

    private func filter(_ unfiltered: PanesStateV3Snapshot, excluding directDeviceIDs: Set<RemoteDeviceID>) -> PanesStateV3Snapshot {
        let directDeviceIDs = directDeviceIDs.intersection(knownRelayIDs)
        guard !directDeviceIDs.isEmpty else { return unfiltered }
        let (rows, sidebar) = RemoteRelayExclusion.filter(
            worktrees: unfiltered.worktrees,
            sidebar: unfiltered.sidebar,
            localDeviceID: localDeviceID,
            excludingDirectDeviceIDs: directDeviceIDs
        )
        if rows == unfiltered.worktrees && sidebar == unfiltered.sidebar {
            return unfiltered
        }
        return PanesStateV3Snapshot.make(worktrees: rows, sidebar: sidebar)
    }

    private func recordInRingBuffer(_ snapshot: PanesStateV3Snapshot) {
        if ringBuffer[snapshot.revision] != nil {
            ringBuffer[snapshot.revision] = snapshot
            return
        }
        ringBuffer[snapshot.revision] = snapshot
        ringOrder.append(snapshot.revision)
        while ringOrder.count > ringBufferCapacity {
            let evicted = ringOrder.removeFirst()
            ringBuffer.removeValue(forKey: evicted)
        }
    }

    private func updateKnownRelayIDs(_ rows: [WorktreePanes], sidebar: SidebarSnapshot?, excluded: Set<RemoteDeviceID>) {
        var ids = excluded.intersection(knownRelayIDs)
        for row in rows {
            if let origin = row.origin, origin.relayDepth > 0 { ids.insert(origin.deviceID) }
        }
        for project in sidebar?.projects ?? [] {
            if let owner = project.owner, owner.relayDepth > 0 { ids.insert(owner.deviceID) }
        }
        if let localDeviceID { ids.remove(localDeviceID) }
        knownRelayIDs = ids
    }

    private func computeCommonExcluded() -> Set<RemoteDeviceID> {
        var iterator = subscribers.values.makeIterator()
        guard let first = iterator.next() else { return [] }
        var common = first.directDeviceIDs.intersection(knownRelayIDs)
        while !common.isEmpty, let next = iterator.next() {
            common.formIntersection(next.directDeviceIDs)
        }
        return common
    }

    /// Patches the freshest `hostResources` sample into a full `.snapshot` message
    /// (structural snapshots are stored stripped of volatile `hostResources`).
    private static func snapshotMessage(
        for snapshot: PanesStateV3Snapshot,
        resources: HostResourceSnapshot?
    ) -> PanesStateMessage {
        guard let resources else {
            return .snapshot(snapshot.worktrees, sidebar: snapshot.sidebar, revision: snapshot.revision)
        }
        var sidebar = snapshot.sidebar ?? SidebarSnapshot(projects: [])
        sidebar.hostResources = resources
        return .snapshot(snapshot.worktrees, sidebar: sidebar, revision: snapshot.revision)
    }

    /// Hot-projects worktrees using a per-path raw->hot cache so unchanged
    /// worktrees skip cold-detail JSON encoding and SHA-256 hashing.
    private static func buildHotSnapshot(
        worktrees: [WorktreePanes],
        sidebar: SidebarSnapshot?,
        cache: [String: (raw: WorktreePanes, hot: WorktreePanes)]
    ) -> (PanesStateV3Snapshot, [String: (raw: WorktreePanes, hot: WorktreePanes)]) {
        var nextCache: [String: (raw: WorktreePanes, hot: WorktreePanes)] = [:]
        nextCache.reserveCapacity(worktrees.count)
        var hotRows: [WorktreePanes] = []
        hotRows.reserveCapacity(worktrees.count)
        for row in worktrees {
            if let cached = cache[row.path], cached.raw == row {
                hotRows.append(cached.hot)
                nextCache[row.path] = cached
            } else {
                let hot = row.hotColdSplit().hot
                hotRows.append(hot)
                nextCache[row.path] = (raw: row, hot: hot)
            }
        }
        let snapshot = PanesStateV3Snapshot.make(worktrees: hotRows, sidebar: sidebar)
        return (snapshot, nextCache)
    }
}
