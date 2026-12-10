import Foundation
import GrafttyKit
import GrafttyProtocol

/// One consumer drains this attachment's ordered events. Adjacent output can
/// share a batch; checkpoints, grids, raw binary frames, and history remain
/// ordering barriers.
final class RelayedPagedEventBuffer: @unchecked Sendable {
    enum EnqueueResult: Equatable { case accepted, overflow, finished }
    static let byteLimit = 4 * 1024 * 1024
    private static let eventLimit = 256
    private static let batchByteLimit = 256 * 1024
    private let lock = NSLock()
    private var buffered: [PagedTerminalRelayItem] = []
    private var bufferedBytes = 0
    private var waiter: CheckedContinuation<PagedTerminalRelayItem?, Never>?
    private var capacityWaiter: CheckedContinuation<Void, Never>?
    /// Room for the largest single control frame, so a producer that waits for
    /// capacity before each enqueue cannot overflow (REMOTE-13.27).
    private static let producerHeadroom = 1024 * 1024
    private var finished = false
    // Reserve one terminal outcome independently of the output budget.
    private var exitStatus: Int32?

    func enqueue(_ event: PagedTerminalEvent) -> EnqueueResult {
        enqueueItem(.event(event))
    }

    func enqueueItem(_ item: PagedTerminalRelayItem) -> EnqueueResult {
        if case .event(.ended(let status)) = item {
            finish(exitStatus: status)
            return .accepted
        }
        lock.lock()
        guard !finished else { lock.unlock(); return .finished }
        if let waiter {
            self.waiter = nil
            lock.unlock()
            waiter.resume(returning: item)
            return .accepted
        }
        let bytes = Self.payloadBytes(item)
        guard bytes <= Self.byteLimit - bufferedBytes else { lock.unlock(); return .overflow }
        if case .event(.output(let data)) = item,
           let lastBytes = buffered.last.flatMap(Self.outputByteCount),
           lastBytes <= Self.batchByteLimit - data.count {
            // Remove the old event before appending, so its Data can grow
            // without the queue retaining a second copy of every partial batch.
            if case .event(.output(var batch)) = buffered.removeLast() {
                batch.append(data)
                buffered.append(.event(.output(batch)))
            }
        } else {
            guard buffered.count < Self.eventLimit else { lock.unlock(); return .overflow }
            buffered.append(item)
        }
        bufferedBytes += bytes
        lock.unlock()
        return .accepted
    }

    /// Waits for room to enqueue. The relay stops taking upstream output here,
    /// which paces the upstream host instead of overflowing this queue.
    func waitForCapacity() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if finished || hasProducerCapacity {
                lock.unlock()
                continuation.resume()
            } else {
                precondition(capacityWaiter == nil, "A relayed terminal has one producer")
                capacityWaiter = continuation
                lock.unlock()
            }
        }
    }

    private var hasProducerCapacity: Bool {
        bufferedBytes <= Self.byteLimit - Self.producerHeadroom && buffered.count < Self.eventLimit
    }

    private func takeCapacityWaiter() -> CheckedContinuation<Void, Never>? {
        guard finished || hasProducerCapacity else { return nil }
        defer { capacityWaiter = nil }
        return capacityWaiter
    }

    func next() async -> PagedTerminalEvent? {
        while let item = await nextItem() {
            switch item {
            case .event(let event):
                return event
            case .rawBinary(let raw):
                if let decoded = try? raw.decodeEvent() {
                    return decoded
                }
            }
        }
        return nil
    }

    func nextItem() async -> PagedTerminalRelayItem? {
        await withCheckedContinuation { continuation in
            lock.lock()
            if !buffered.isEmpty {
                let item = buffered.removeFirst()
                bufferedBytes -= Self.payloadBytes(item)
                let producer = takeCapacityWaiter()
                lock.unlock()
                producer?.resume()
                continuation.resume(returning: item)
            } else if let status = exitStatus {
                exitStatus = nil
                lock.unlock()
                continuation.resume(returning: .event(.ended(status)))
            } else if finished {
                lock.unlock()
                continuation.resume(returning: nil)
            } else {
                precondition(waiter == nil, "A relayed terminal has one event consumer")
                waiter = continuation
                lock.unlock()
            }
        }
    }

    func finish(exitStatus: Int32? = nil) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        self.exitStatus = exitStatus
        let waiter = self.waiter
        self.waiter = nil
        if waiter != nil { self.exitStatus = nil }
        let producer = takeCapacityWaiter()
        lock.unlock()
        producer?.resume()
        waiter?.resume(returning: exitStatus.map { .event(.ended($0)) })
    }

    func cancel() {
        lock.lock()
        finished = true
        buffered.removeAll()
        bufferedBytes = 0
        exitStatus = nil
        let waiter = self.waiter
        self.waiter = nil
        let producer = takeCapacityWaiter()
        lock.unlock()
        producer?.resume()
        waiter?.resume(returning: nil)
    }

    private static func outputByteCount(_ item: PagedTerminalRelayItem) -> Int? {
        if case .event(.output(let data)) = item { return data.count }
        return nil
    }

    private static func payloadBytes(_ item: PagedTerminalRelayItem) -> Int {
        switch item {
        case .event(let event):
            switch event {
            case .output(let bytes): return bytes.count
            case .checkpoint(let checkpoint): return checkpoint.ready.count
            case .page(let page): return page.data.count
            case .grid, .unavailable, .ended: return 0
            }
        case .rawBinary(let raw):
            return raw.wire.count
        }
    }
}
