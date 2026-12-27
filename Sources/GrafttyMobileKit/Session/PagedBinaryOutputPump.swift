import Foundation

/// Decoupled PTY binary consumer for paged mobile terminals so control and
/// history-page frames (`.ownership`, `.grid`, `.page`, `.unavailable`,
/// `.streamSync`, `.resumeAck`) dispatch immediately even while Ghostty's
/// parser backlog gate pauses live output feeding.
@MainActor
final class PagedBinaryOutputPump {
    typealias OnComplete = @MainActor (_ processingNanoseconds: UInt64?) -> Void

    private struct Entry {
        let data: Data
        let syncGeneration: UInt64
        let onComplete: OnComplete
    }

    private let maxQueuedBytes: Int
    private let waitForParserBacklog: @MainActor () async -> Void
    private let applyOutput: @MainActor (_ data: Data, _ countsTowardStreamSeq: Bool) async -> UInt64?
    private let afterApply: @MainActor () async -> Void

    private var queue: [Entry] = []
    private var queuedBytes = 0
    private var inFlightSyncGeneration: UInt64?
    private var pumpTask: Task<Void, Never>?
    private var pumpGeneration: UInt64 = 0
    private var syncGeneration: UInt64 = 0
    private var capacityWaiter: CheckedContinuation<Void, Never>?
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        maxQueuedBytes: Int = 2 * 1024 * 1024,
        waitForParserBacklog: @escaping @MainActor () async -> Void,
        applyOutput: @escaping @MainActor (_ data: Data, _ countsTowardStreamSeq: Bool) async -> UInt64?,
        afterApply: @escaping @MainActor () async -> Void
    ) {
        self.maxQueuedBytes = maxQueuedBytes
        self.waitForParserBacklog = waitForParserBacklog
        self.applyOutput = applyOutput
        self.afterApply = afterApply
    }

    /// Marks that the stream cursor was synchronized (`.checkpoint`,
    /// `.streamSync`, or `.resumeAck`). Earlier queued chunks still render
    /// in order without inflating `streamSeq`.
    func noteCursorSync() {
        syncGeneration &+= 1
    }

    /// True when pre-sync output is still waiting to reach the terminal parser
    /// (so suspending now must discard fast-resume rather than skip those bytes).
    var hasUnappliedPreSyncOutput: Bool {
        if let inFlight = inFlightSyncGeneration, inFlight != syncGeneration {
            return true
        }
        return queue.contains { $0.syncGeneration != syncGeneration }
    }

    /// Enqueues live paged PTY bytes, exerting backpressure once the bounded
    /// queue reaches `maxQueuedBytes`. `onComplete` fires exactly once per
    /// non-empty chunk with its measured parse duration (or `nil` when
    /// superseded, discarded on reset, or buffered while no surface is attached).
    func enqueue(_ data: Data, onComplete: @escaping OnComplete = { _ in }) async {
        guard !data.isEmpty else { return }
        let startGeneration = pumpGeneration
        while queuedBytes >= maxQueuedBytes, pumpGeneration == startGeneration, !Task.isCancelled {
            await withCheckedContinuation { continuation in
                capacityWaiter = continuation
            }
        }
        guard pumpGeneration == startGeneration, !Task.isCancelled else {
            onComplete(nil)
            return
        }
        queue.append(Entry(data: data, syncGeneration: syncGeneration, onComplete: onComplete))
        queuedBytes += data.count
        guard pumpTask == nil else { return }
        pumpGeneration &+= 1
        let activeGeneration = pumpGeneration
        pumpTask = Task { @MainActor [weak self] in
            defer { self?.finish(pumpGeneration: activeGeneration) }
            while let next = self?.dequeue(pumpGeneration: activeGeneration) {
                await self?.waitForParserBacklog()
                guard let self, self.pumpGeneration == activeGeneration, !Task.isCancelled else {
                    next.onComplete(nil)
                    return
                }
                let elapsed = await self.apply(next, pumpGeneration: activeGeneration)
                next.onComplete(elapsed)
                guard self.pumpGeneration == activeGeneration, !Task.isCancelled else { return }
                await self.afterApply()
                guard self.pumpGeneration == activeGeneration, !Task.isCancelled else { return }
            }
        }
    }

    func drain() async {
        let startGeneration = pumpGeneration
        while (!queue.isEmpty || pumpTask != nil), pumpGeneration == startGeneration, !Task.isCancelled {
            await withCheckedContinuation { continuation in
                drainWaiters.append(continuation)
            }
        }
    }

    func reset() {
        pumpGeneration &+= 1
        pumpTask?.cancel()
        pumpTask = nil
        inFlightSyncGeneration = nil
        let discarded = queue
        queue.removeAll()
        queuedBytes = 0
        resumeCapacityWaiter()
        resumeDrainWaiters()
        for entry in discarded {
            entry.onComplete(nil)
        }
    }

    private func dequeue(pumpGeneration: UInt64) -> Entry? {
        guard self.pumpGeneration == pumpGeneration, !Task.isCancelled, !queue.isEmpty else {
            return nil
        }
        let next = queue.removeFirst()
        inFlightSyncGeneration = next.syncGeneration
        queuedBytes = max(0, queuedBytes - next.data.count)
        if queuedBytes < maxQueuedBytes {
            resumeCapacityWaiter()
        }
        return next
    }

    private func apply(_ entry: Entry, pumpGeneration: UInt64) async -> UInt64? {
        defer {
            if self.pumpGeneration == pumpGeneration {
                inFlightSyncGeneration = nil
            }
        }
        return await applyOutput(entry.data, entry.syncGeneration == syncGeneration)
    }

    private func finish(pumpGeneration: UInt64) {
        guard self.pumpGeneration == pumpGeneration else { return }
        inFlightSyncGeneration = nil
        pumpTask = nil
        resumeDrainWaiters()
        resumeCapacityWaiter()
    }

    private func resumeCapacityWaiter() {
        let waiter = capacityWaiter
        capacityWaiter = nil
        waiter?.resume()
    }

    private func resumeDrainWaiters() {
        let waiters = drainWaiters
        drainWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}
