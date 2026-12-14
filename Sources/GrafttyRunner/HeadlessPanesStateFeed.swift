import Foundation
import GrafttyHostAgent
import GrafttyProtocol

/// Two-slot mailbox per subscriber so lightweight `.resources` updates can never
/// evict an undelivered `.snapshot` frame while still bounding memory to 1 snapshot
/// + 1 resource sample per slow viewer.
private actor SubscriberMailbox {
    private var pendingSnapshot: PanesStatePublication?
    private var pendingResources: PanesStatePublication?
    private var finished = false
    private var waiter: CheckedContinuation<PanesStatePublication?, Never>?

    func enqueueSnapshot(_ publication: PanesStatePublication) {
        guard !finished else { return }
        pendingSnapshot = publication
        // A newer full snapshot already embeds the latest resources.
        pendingResources = nil
        resumeIfWaiting()
    }

    func enqueueResources(_ publication: PanesStatePublication) {
        guard !finished else { return }
        pendingResources = publication
        resumeIfWaiting()
    }

    func finish() {
        finished = true
        pendingSnapshot = nil
        pendingResources = nil
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: nil)
        }
    }

    func next() async -> PanesStatePublication? {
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

    private func takeNext() -> PanesStatePublication? {
        if let snap = pendingSnapshot {
            pendingSnapshot = nil
            return snap
        }
        if let res = pendingResources {
            pendingResources = nil
            return res
        }
        return nil
    }

    private func resumeIfWaiting() {
        guard let waiter, let ready = takeNext() else { return }
        self.waiter = nil
        waiter.resume(returning: ready)
    }
}

/// Shared `PanesState` producer for the headless Linux runner.
///
/// Replaces per-subscriber 1s polling loops with a single shared producer:
/// - Encodes each structural snapshot once across all connected viewers.
/// - Emits hot-projected incremental `.delta` frames and revision resumes to
///   `panes-state-v3` subscribers via `PanesStateV3Broker`.
/// - Emits tiny `.resources(HostResourceSnapshot)` frames (~180 B) on v2z/v3
///   channels when only `hostResources` changes, instead of re-sending all
///   worktrees every 5 seconds.
/// - Throttles resource-only full snapshots for legacy v1/v2 viewers to
///   `legacyResourceRefreshInterval` (default 15s, within the 30s freshness window).
@MainActor
final class HeadlessPanesStateFeed {
    private struct Subscriber {
        let supportsResourceFrames: Bool
        let mailbox: SubscriberMailbox
    }

    private let pollInterval: Duration
    private let legacyResourceRefreshInterval: Duration
    private let ticks: (@Sendable () -> AsyncStream<Void>)?
    private let snapshot: @Sendable @MainActor () async -> PanesStateMessage
    private let localDeviceID: RemoteDeviceID?
    private var subscribers: [UUID: Subscriber] = [:]
    private var v3SubscriberCount = 0
    private var v3Broker: PanesStateV3Broker?
    private var pollTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var refreshRequested = false
    private var refreshGeneration: UInt64 = 0
    private var latestSnapshot: PanesStatePublication?
    private var lastStructuralMessage: PanesStateMessage?
    private var lastResources: HostResourceSnapshot?
    private var lastLegacyFullBroadcast: ContinuousClock.Instant?

    private var hasAnySubscribers: Bool {
        !subscribers.isEmpty || v3SubscriberCount > 0
    }

    init(
        localDeviceID: RemoteDeviceID? = nil,
        pollInterval: Duration = .seconds(1),
        legacyResourceRefreshInterval: Duration = .seconds(15),
        ticks: (@Sendable () -> AsyncStream<Void>)? = nil,
        snapshot: @escaping @Sendable @MainActor () async -> PanesStateMessage
    ) {
        self.localDeviceID = localDeviceID
        self.pollInterval = pollInterval
        self.legacyResourceRefreshInterval = legacyResourceRefreshInterval
        self.ticks = ticks
        self.snapshot = snapshot
    }

    private func ensureV3Broker() -> PanesStateV3Broker {
        if let existing = v3Broker { return existing }
        let snapshot = self.snapshot
        let broker = PanesStateV3Broker(
            localDeviceID: localDeviceID,
            onSubscriberCountChanged: { [weak self] _ in
                await self?.reconcileV3SubscriberCount()
            },
            fetchSnapshot: { _ in
                await snapshot()
            }
        )
        v3Broker = broker
        return broker
    }

    func subscribeV3(
        _ hello: PanesStateChannelHandler.V3ClientHello,
        _ onChange: @escaping @Sendable (PanesStatePublication) async -> Void
    ) async -> PanesStateChannelHandler.V3SubscriptionHandle {
        let broker = ensureV3Broker()
        // The broker reports its first viewer only after building the
        // initial snapshot. Catch changes made while that work suspended.
        let generation = refreshGeneration
        let wasIdle = v3SubscriberCount == 0
        let handle = await broker.subscribe(hello, onChange: onChange)
        await reconcileV3SubscriberCount()
        if wasIdle, generation != refreshGeneration { requestRefresh() }
        return handle
    }

    func subscribe(
        supportsResourceFrames: Bool,
        _ onChange: @escaping @Sendable (PanesStatePublication) async -> Void
    ) async -> PanesStateChannelHandler.Cancellable {
        let id = UUID()
        let mailbox = SubscriberMailbox()
        let (initialStream, initialDone) = AsyncStream<Void>.makeStream()
        subscribers[id] = Subscriber(supportsResourceFrames: supportsResourceFrames, mailbox: mailbox)

        let cached = latestSnapshot
        if let cached, Self.extractResources(cached.message) == lastResources {
            await mailbox.enqueueSnapshot(cached)
        } else {
            let initial = await snapshot()
            let publication = await Task.detached { PanesStatePublication(initial) }.value
            if let latestSnapshot, latestSnapshot !== cached {
                // A newer broadcast finished while the snapshot was encoding.
                await mailbox.enqueueSnapshot(latestSnapshot)
            } else {
                // A fresh sample for one joiner must not advance the last
                // broadcast state for viewers still waiting for a change.
                if cached == nil {
                    latestSnapshot = publication
                    lastStructuralMessage = Self.strippingResources(initial)
                    lastResources = Self.extractResources(initial)
                    lastLegacyFullBroadcast = .now
                }
                await mailbox.enqueueSnapshot(publication)
            }
        }

        let delivery = Task {
            defer { initialDone.finish() }
            while let publication = await mailbox.next() {
                guard !Task.isCancelled else { return }
                await onChange(publication)
                initialDone.finish()
            }
        }

        startPollLoopIfNeeded()

        let cancellation = PanesStateChannelHandler.Cancellable { [weak self] in
            Task { await mailbox.finish() }
            delivery.cancel()
            Task { @MainActor in self?.removeSubscriber(id) }
        }
        for await _ in initialStream {}
        if Task.isCancelled { cancellation.cancel() }
        return cancellation
    }

    private func reconcileV3SubscriberCount() async {
        let count = await v3Broker?.subscriberCount ?? 0
        v3SubscriberCount = count
        if hasAnySubscribers {
            startPollLoopIfNeeded()
        } else {
            stopPollLoopIfIdle()
        }
    }

    /// Coalesce mutations without postponing a refresh indefinitely. A change
    /// during publication schedules one more pass on the same serial producer.
    func requestRefresh() {
        refreshGeneration &+= 1
        guard hasAnySubscribers else { return }
        refreshRequested = true
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            while let self, self.refreshRequested {
                try? await Task.sleep(for: .milliseconds(20))
                guard !Task.isCancelled else { return }
                self.refreshRequested = false
                await self.pollOnce()
                guard !Task.isCancelled else { return }
            }
            self?.refreshTask = nil
        }
    }

    private func startPollLoopIfNeeded() {
        guard pollTask == nil, hasAnySubscribers else { return }
        pollTask = Task { [weak self] in
            await self?.runPollLoop()
        }
    }

    // Reconcile resource samples and other changes outside AppState.
    private func runPollLoop() async {
        if let ticks {
            for await _ in ticks() {
                guard !Task.isCancelled, hasAnySubscribers else { return }
                requestRefresh()
            }
            return
        }
        while !Task.isCancelled {
            try? await Task.sleep(for: pollInterval)
            guard !Task.isCancelled, hasAnySubscribers else { return }
            requestRefresh()
        }
    }

    private func pollOnce() async {
        let next = await snapshot()
        guard !Task.isCancelled, hasAnySubscribers else { return }

        if v3SubscriberCount > 0, let broker = v3Broker {
            await broker.publish(next)
        }

        guard !subscribers.isEmpty else { return }

        let nextStructural = Self.strippingResources(next)
        let nextResources = Self.extractResources(next)

        if nextStructural != lastStructuralMessage {
            let publication = await Task.detached { PanesStatePublication(next) }.value
            guard !Task.isCancelled, !subscribers.isEmpty else { return }
            latestSnapshot = publication
            lastStructuralMessage = nextStructural
            lastResources = nextResources
            lastLegacyFullBroadcast = .now
            for subscriber in subscribers.values {
                await subscriber.mailbox.enqueueSnapshot(publication)
            }
        } else if nextResources != lastResources {
            lastResources = nextResources
            let hasV2Z = subscribers.values.contains { $0.supportsResourceFrames }
            let hasLegacy = subscribers.values.contains { !$0.supportsResourceFrames }

            if let sample = nextResources, hasV2Z {
                let resourcePub = await Task.detached { PanesStatePublication(.resources(sample)) }.value
                guard !Task.isCancelled, !subscribers.isEmpty else { return }
                for subscriber in subscribers.values where subscriber.supportsResourceFrames {
                    await subscriber.mailbox.enqueueResources(resourcePub)
                }
            }
            let now = ContinuousClock.now
            let legacyDue = lastLegacyFullBroadcast.map { now - $0 >= legacyResourceRefreshInterval } ?? true
            if hasLegacy, legacyDue {
                let publication = await Task.detached { PanesStatePublication(next) }.value
                guard !Task.isCancelled, !subscribers.isEmpty else { return }
                latestSnapshot = publication
                lastLegacyFullBroadcast = now
                for subscriber in subscribers.values where !subscriber.supportsResourceFrames {
                    await subscriber.mailbox.enqueueSnapshot(publication)
                }
            }
        }
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers.removeValue(forKey: id)
        if subscribers.isEmpty {
            latestSnapshot = nil
            lastStructuralMessage = nil
            lastResources = nil
            lastLegacyFullBroadcast = nil
        }
        stopPollLoopIfIdle()
    }

    private func stopPollLoopIfIdle() {
        guard !hasAnySubscribers else { return }
        pollTask?.cancel()
        pollTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        refreshRequested = false
    }

    static func strippingResources(_ message: PanesStateMessage) -> PanesStateMessage {
        guard case .snapshot(let worktrees, let sidebar, let revision) = message else { return message }
        guard var stripped = sidebar else { return message }
        stripped.hostResources = nil
        return .snapshot(worktrees, sidebar: stripped, revision: revision)
    }

    static func extractResources(_ message: PanesStateMessage) -> HostResourceSnapshot? {
        guard case .snapshot(_, let sidebar, _) = message else { return nil }
        return sidebar?.hostResources
    }

    deinit {
        pollTask?.cancel()
        refreshTask?.cancel()
    }
}
