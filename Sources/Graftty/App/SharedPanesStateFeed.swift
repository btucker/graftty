import Foundation
import GrafttyHostAgent
import GrafttyProtocol

/// One producer per projection (local V1 or relayed V2), with independent,
/// bounded delivery to each viewer. A slow write cannot delay its siblings.
@MainActor
final class SharedPanesStateFeed {
    private let changes: AppStateChanges
    private let settle: @Sendable (Duration) async -> Void
    private let ticks: @Sendable () -> AsyncStream<Void>
    private let snapshot: @Sendable @MainActor () async -> PanesStateMessage
    private let onSubscriberCountChanged: (@MainActor @Sendable (Int) -> Void)?
    private var observer: Task<Void, Never>?
    private var generation = UUID()
    private var latest: PanesStatePublication?
    private var subscribers: [UUID: AsyncStream<PanesStatePublication>.Continuation] = [:]

    init(changes: AppStateChanges,
         settle: @escaping @Sendable (Duration) async -> Void = AppStateChanges.waitToSettle,
         ticks: @escaping @Sendable () -> AsyncStream<Void> = { AppStateChanges.ticks(every: AppStateChanges.safetyNetInterval) },
         onSubscriberCountChanged: (@MainActor @Sendable (Int) -> Void)? = nil,
         snapshot: @escaping @Sendable @MainActor () async -> PanesStateMessage) {
        self.changes = changes
        self.settle = settle
        self.ticks = ticks
        self.onSubscriberCountChanged = onSubscriberCountChanged
        self.snapshot = snapshot
    }

    func subscribe(_ onChange: @escaping @Sendable (PanesStatePublication) async -> Void) async -> PanesStateChannelHandler.Cancellable {
        let id = UUID()
        let (updates, update) = AsyncStream<PanesStatePublication>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (initial, sentInitial) = AsyncStream<Void>.makeStream()
        subscribers[id] = update
        onSubscriberCountChanged?(subscribers.count)
        if let latest { update.yield(latest) }
        let delivery = Task {
            defer { sentInitial.finish() }
            for await publication in updates {
                guard !Task.isCancelled else { return }
                await onChange(publication)
                sentInitial.finish()
            }
        }
        if observer == nil {
            let generation = self.generation
            observer = Task { [weak self, changes, settle, ticks, snapshot] in
                await changes.observe(settle: settle, ticks: ticks()) { [weak self] in
                    let message = await snapshot()
                    guard let self, self.generation == generation, self.latest?.message != message else { return }
                    // Encoding a large sidebar must not monopolize the UI actor.
                    let publication = await Task.detached { PanesStatePublication(message) }.value
                    guard !Task.isCancelled, self.generation == generation else { return }
                    self.latest = publication
                    for subscriber in self.subscribers.values { subscriber.yield(publication) }
                }
            }
        }
        let cancellation = PanesStateChannelHandler.Cancellable { [weak self] in
            update.finish()
            delivery.cancel()
            Task { @MainActor in self?.removeSubscriber(id) }
        }
        for await _ in initial {}
        if Task.isCancelled { cancellation.cancel() }
        return cancellation
    }

    private func removeSubscriber(_ id: UUID) {
        guard subscribers.removeValue(forKey: id) != nil else { return }
        onSubscriberCountChanged?(subscribers.count)
        guard subscribers.isEmpty else { return }
        generation = UUID()
        observer?.cancel()
        observer = nil
        latest = nil
    }

    deinit {
        observer?.cancel()
        if !subscribers.isEmpty, let notify = onSubscriberCountChanged {
            Task { @MainActor in notify(0) }
        }
    }
}

/// Mac host producer for `panes-state-v3@graftty.dev`, backed by `PanesStateV3Broker`.
/// Passes the common `directDeviceIDs` intersection into `snapshot` so the relay
/// router skips SHA-256 alias work for remote Macs already directly connected to
/// every active v3 viewer.
@MainActor
final class SharedPanesStateV3Feed {
    private let changes: AppStateChanges
    private let settle: @Sendable (Duration) async -> Void
    private let ticks: @Sendable () -> AsyncStream<Void>
    private let snapshot: @Sendable @MainActor (Set<RemoteDeviceID>) async -> PanesStateMessage
    private let onSubscriberCountChanged: (@MainActor @Sendable (Int) -> Void)?
    private let localDeviceID: RemoteDeviceID
    private var broker: PanesStateV3Broker?
    private var observer: Task<Void, Never>?
    private var generation = UUID()
    private var lastReportedSubscriberCount = 0

    init(
        localDeviceID: RemoteDeviceID,
        changes: AppStateChanges,
        settle: @escaping @Sendable (Duration) async -> Void = AppStateChanges.waitToSettle,
        ticks: @escaping @Sendable () -> AsyncStream<Void> = { AppStateChanges.ticks(every: AppStateChanges.safetyNetInterval) },
        onSubscriberCountChanged: (@MainActor @Sendable (Int) -> Void)? = nil,
        snapshot: @escaping @Sendable @MainActor (Set<RemoteDeviceID>) async -> PanesStateMessage
    ) {
        self.localDeviceID = localDeviceID
        self.changes = changes
        self.settle = settle
        self.ticks = ticks
        self.onSubscriberCountChanged = onSubscriberCountChanged
        self.snapshot = snapshot
    }

    private func ensureBroker() -> PanesStateV3Broker {
        if let existing = broker { return existing }
        let snapshot = self.snapshot
        let created = PanesStateV3Broker(
            localDeviceID: localDeviceID,
            onSubscriberCountChanged: { [weak self] _ in
                await self?.reconcileObserver()
            },
            fetchSnapshot: { excluded in
                await snapshot(excluded)
            }
        )
        broker = created
        return created
    }

    func subscribe(
        _ hello: PanesStateChannelHandler.V3ClientHello,
        _ onChange: @escaping @Sendable (PanesStatePublication) async -> Void
    ) async -> PanesStateChannelHandler.V3SubscriptionHandle {
        let broker = ensureBroker()
        let handle = await broker.subscribe(hello, onChange: onChange)
        await reconcileObserver()
        return handle
    }

    private func reconcileObserver() async {
        guard let broker else { return }
        let subscriberCount = await broker.subscriberCount
        if subscriberCount != lastReportedSubscriberCount {
            lastReportedSubscriberCount = subscriberCount
            onSubscriberCountChanged?(subscriberCount)
        }
        if subscriberCount > 0 {
            guard observer == nil else { return }
            let generation = self.generation
            let changes = self.changes
            let settle = self.settle
            let ticks = self.ticks
            let snapshot = self.snapshot
            observer = Task { [weak self] in
                await changes.observe(settle: settle, ticks: ticks()) { [weak self] in
                    guard let self, self.generation == generation else { return }
                    let excluded = await broker.commonExcludedDeviceIDs
                    let message = await snapshot(excluded)
                    guard !Task.isCancelled, self.generation == generation else { return }
                    await broker.publish(message, fetchedExcluding: excluded)
                }
            }
        } else {
            generation = UUID()
            observer?.cancel()
            observer = nil
        }
    }

    deinit {
        observer?.cancel()
        if lastReportedSubscriberCount > 0, let notify = onSubscriberCountChanged {
            Task { @MainActor in notify(0) }
        }
    }
}
