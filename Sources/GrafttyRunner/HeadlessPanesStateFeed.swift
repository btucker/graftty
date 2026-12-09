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
/// - Emits tiny `.resources(HostResourceSnapshot)` frames (~180 B) on v2z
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
    private var subscribers: [UUID: Subscriber] = [:]
    private var pollTask: Task<Void, Never>?
    private var latestSnapshot: PanesStatePublication?
    private var lastStructuralMessage: PanesStateMessage?
    private var lastResources: HostResourceSnapshot?
    private var lastLegacyFullBroadcast: ContinuousClock.Instant?

    init(
        pollInterval: Duration = .seconds(1),
        legacyResourceRefreshInterval: Duration = .seconds(15),
        ticks: (@Sendable () -> AsyncStream<Void>)? = nil,
        snapshot: @escaping @Sendable @MainActor () async -> PanesStateMessage
    ) {
        self.pollInterval = pollInterval
        self.legacyResourceRefreshInterval = legacyResourceRefreshInterval
        self.ticks = ticks
        self.snapshot = snapshot
    }

    func subscribe(
        supportsResourceFrames: Bool,
        _ onChange: @escaping @Sendable (PanesStatePublication) async -> Void
    ) async -> PanesStateChannelHandler.Cancellable {
        let id = UUID()
        let mailbox = SubscriberMailbox()
        let (initialStream, initialDone) = AsyncStream<Void>.makeStream()
        subscribers[id] = Subscriber(supportsResourceFrames: supportsResourceFrames, mailbox: mailbox)

        let needsFreshInitial: Bool
        if let latest = latestSnapshot {
            needsFreshInitial = Self.extractResources(latest.message) != lastResources
        } else {
            needsFreshInitial = true
        }
        if needsFreshInitial {
            let initial = await snapshot()
            let publication = await Task.detached { PanesStatePublication(initial) }.value
            latestSnapshot = publication
            lastStructuralMessage = Self.strippingResources(initial)
            lastResources = Self.extractResources(initial)
            lastLegacyFullBroadcast = .now
        }
        if let latest = latestSnapshot {
            await mailbox.enqueueSnapshot(latest)
        }

        let delivery = Task {
            defer { initialDone.finish() }
            while let publication = await mailbox.next() {
                guard !Task.isCancelled else { return }
                await onChange(publication)
                initialDone.finish()
            }
        }

        if pollTask == nil {
            pollTask = Task { [weak self] in
                await self?.runPollLoop()
            }
        }

        let cancellation = PanesStateChannelHandler.Cancellable { [weak self] in
            Task { await mailbox.finish() }
            delivery.cancel()
            Task { @MainActor in self?.removeSubscriber(id) }
        }
        for await _ in initialStream {}
        if Task.isCancelled { cancellation.cancel() }
        return cancellation
    }

    private func runPollLoop() async {
        if let ticks {
            for await _ in ticks() {
                guard !Task.isCancelled, !subscribers.isEmpty else { return }
                await pollOnce()
            }
            return
        }
        while !Task.isCancelled {
            try? await Task.sleep(for: pollInterval)
            guard !Task.isCancelled, !subscribers.isEmpty else { return }
            await pollOnce()
        }
    }

    private func pollOnce() async {
        let next = await snapshot()
        guard !Task.isCancelled, !subscribers.isEmpty else { return }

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
        guard subscribers.isEmpty else { return }
        pollTask?.cancel()
        pollTask = nil
        latestSnapshot = nil
        lastStructuralMessage = nil
        lastResources = nil
        lastLegacyFullBroadcast = nil
    }

    static func strippingResources(_ message: PanesStateMessage) -> PanesStateMessage {
        guard case .snapshot(let worktrees, let sidebar) = message else { return message }
        guard var stripped = sidebar else { return message }
        stripped.hostResources = nil
        return .snapshot(worktrees, sidebar: stripped)
    }

    static func extractResources(_ message: PanesStateMessage) -> HostResourceSnapshot? {
        guard case .snapshot(_, let sidebar) = message else { return nil }
        return sidebar?.hostResources
    }

    deinit { pollTask?.cancel() }
}
