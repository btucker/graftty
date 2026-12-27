import Foundation
import GrafttyKit
import GrafttyProtocol
import NIOConcurrencyHelpers

/// Bounded byte-credit gate between a stream's single `readerTask` and the
/// channel's async `ForwardCommand` consumer, preserving end-to-end SSH/TCP
/// flow control (`REMOTE-9.17`) without blocking control commands.
final class OutputBackpressureGate: @unchecked Sendable {
    private let lock = NIOLock()
    private let byteLimit: Int
    private var queuedBytes = 0
    private var cancelled = false
    private var waiter: CheckedContinuation<Void, Never>?

    init(byteLimit: Int = 128 * 1024) {
        self.byteLimit = max(1, byteLimit)
    }

    func acquire(_ bytes: Int) async {
        guard bytes > 0 else { return }
        while !Task.isCancelled {
            let needsWait: Bool = lock.withLock {
                if cancelled || queuedBytes < byteLimit {
                    queuedBytes += bytes
                    return false
                }
                return true
            }
            guard needsWait else { return }
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let resumeNow: Bool = lock.withLock {
                        if cancelled || Task.isCancelled || queuedBytes < byteLimit {
                            return true
                        }
                        waiter = continuation
                        return false
                    }
                    if resumeNow {
                        continuation.resume()
                    }
                }
            } onCancel: {
                self.cancel()
            }
        }
    }

    func release(_ bytes: Int) {
        guard bytes > 0 else { return }
        let cont: CheckedContinuation<Void, Never>? = lock.withLock {
            queuedBytes = max(0, queuedBytes - bytes)
            guard queuedBytes < byteLimit, let pending = waiter else { return nil }
            waiter = nil
            return pending
        }
        cont?.resume()
    }

    func cancel() {
        let cont: CheckedContinuation<Void, Never>? = lock.withLock {
            cancelled = true
            let pending = waiter
            waiter = nil
            return pending
        }
        cont?.resume()
    }
}

/// Single-consumer hub around a `PagedTerminalStream` (or raw-forwarding
/// relay stream) that allows seamlessly parking a paused stream while an SSH
/// channel disconnects and re-attaching it to a new `TerminalSessionHandler`
/// without creating a second `AsyncStream` iterator or losing any bytes.
public final class TerminalStreamHub: @unchecked Sendable {
    public enum Event: Sendable {
        case item(PagedTerminalRelayItem, cursor: TerminalResumeCursor)
        case finished
    }

    private enum Sink {
        case active((Event) -> Void, OutputBackpressureGate?)
        case parked(pendingEvents: [PagedTerminalEvent])
        case closed
    }

    public let stream: any PagedTerminalStream
    private let lock = NIOLock()
    private var sink: Sink = .closed
    /// Authoritative delta buffer updated atomically on every item read by
    /// `readerTask`, eliminating any race window between `channelInactive` and
    /// async parking.
    private var deltaBuffer = TerminalOutputDeltaBuffer()
    private var readerTask: Task<Void, Never>?
    private var ended = false

    public init(stream: any PagedTerminalStream) {
        self.stream = stream
    }

    /// Starts the single reader task (idempotent) and routes all subsequent
    /// stream items to `handler`.
    func attach(
        backpressureGate: OutputBackpressureGate? = nil,
        handler: @escaping @Sendable (Event) -> Void
    ) {
        let (shouldStart, isEnded): (Bool, Bool) = lock.withLock {
            if ended {
                return (false, true)
            }
            sink = .active(handler, backpressureGate)
            if readerTask == nil {
                return (true, false)
            }
            return (false, false)
        }
        if isEnded {
            handler(.finished)
            return
        }
        if shouldStart {
            startReader()
        }
    }

    /// Synchronously redirects the running reader task into parked
    /// delta-buffering mode while no SSH channel is attached. Must be called
    /// synchronously from `channelInactive` before tearing down the handler's
    /// forwarding queue so zero bytes can drop in transit.
    public func park() -> Bool {
        let previousGate: OutputBackpressureGate?
        let parked: Bool
        (parked, previousGate) = lock.withLock {
            guard !ended, deltaBuffer.incarnation != 0 else { return (false, nil) }
            let gate: OutputBackpressureGate? = if case .active(_, let g) = sink { g } else { nil }
            sink = .parked(pendingEvents: [])
            return (true, gate)
        }
        previousGate?.cancel()
        return parked
    }

    /// Queries missed bytes between `cursor` and `endCursor` from the hub's
    /// single authoritative `deltaBuffer` without including items still queued
    /// ahead in the forwarding pipe.
    func delta(
        for cursor: TerminalResumeCursor,
        upTo endCursor: TerminalResumeCursor,
        maxBytes: Int? = nil
    ) -> Data? {
        guard cursor.incarnation != 0,
              cursor.incarnation == endCursor.incarnation,
              cursor.mutationEpoch == endCursor.mutationEpoch else {
            return nil
        }
        if cursor.lastSeq == endCursor.lastSeq {
            return Data()
        }
        return lock.withLock {
            deltaBuffer.delta(for: cursor, upToSeq: endCursor.lastSeq, maxBytes: maxBytes)
        }
    }

    /// Atomically checks `cursor` against the hub's delta buffer and, on a hit,
    /// switches routing to `handler` while returning `(cursor, delta, pendingEvents)`
    /// so no bytes can slip between the delta snapshot and live forwarding.
    func reclaim(
        cursor: TerminalResumeCursor,
        backpressureGate: OutputBackpressureGate? = nil,
        handler: @escaping @Sendable (Event) -> Void
    ) -> (cursor: TerminalResumeCursor, delta: Data, pendingEvents: [PagedTerminalEvent])? {
        lock.withLock {
            guard !ended, case .parked(let pending) = sink else {
                return nil
            }
            guard let delta = deltaBuffer.delta(for: cursor) else {
                return nil
            }
            sink = .active(handler, backpressureGate)
            return (deltaBuffer.cursor, delta, pending)
        }
    }

    public func close() {
        let (task, gate): (Task<Void, Never>?, OutputBackpressureGate?) = lock.withLock {
            let activeGate: OutputBackpressureGate? = if case .active(_, let g) = sink { g } else { nil }
            sink = .closed
            ended = true
            let current = readerTask
            readerTask = nil
            return (current, activeGate)
        }
        gate?.cancel()
        task?.cancel()
        let stream = self.stream
        Task { await stream.close() }
    }

    private func startReader() {
        let stream = self.stream
        let task = Task(priority: .userInitiated) { [weak self] in
            if let raw = stream as? any PagedTerminalRawForwardingStream {
                for await item in raw.relayItems {
                    guard let self, !Task.isCancelled else { return }
                    await self.dispatchItem(item)
                }
            } else {
                for await event in stream.events {
                    guard let self, !Task.isCancelled else { return }
                    await self.dispatchItem(.event(event))
                }
            }
            await self?.dispatchFinished()
        }
        lock.withLock {
            if ended {
                task.cancel()
            } else {
                readerTask = task
            }
        }
    }

    private func dispatchItem(_ item: PagedTerminalRelayItem) async {
        // Apply bounded backpressure for live PTY output when an active
        // channel consumer is attached so a stalled viewer pauses the stream.
        if case .event(.output(let bytes)) = item, !bytes.isEmpty {
            let activeGate: OutputBackpressureGate? = lock.withLock {
                if case .active(_, let gate) = sink { return gate }
                return nil
            }
            if let activeGate {
                await activeGate.acquire(bytes.count)
            }
        }
        enum Action {
            case invoke((Event) -> Void, Event)
            case closeStream
            case none
        }
        let action: Action = lock.withLock {
            switch item {
            case .event(.output(let bytes)):
                deltaBuffer.append(bytes)
            case .event(.grid):
                deltaBuffer.bumpMutationEpoch()
            case .event(.checkpoint(let cp)):
                deltaBuffer.reset(incarnation: cp.incarnation, bumpEpoch: deltaBuffer.incarnation == cp.incarnation)
            case .rawBinary(let raw):
                if case .checkpoint(let cp) = raw.metadata.event {
                    deltaBuffer.reset(incarnation: cp.incarnation, bumpEpoch: deltaBuffer.incarnation == cp.incarnation)
                }
            case .streamSync(let synced):
                guard deltaBuffer.adoptUpstreamSync(synced) else { return .none }
            case .event(.ended):
                ended = true
            case .event(.page), .event(.unavailable):
                break
            }
            let postCursor = deltaBuffer.cursor
            switch sink {
            case .active(let handler, _):
                return .invoke(handler, .item(item, cursor: postCursor))
            case .parked(var pending):
                switch item {
                case .event(.output):
                    break
                case .event(.grid(let cols, let rows)):
                    pending.append(.grid(cols: cols, rows: rows))
                case .event(.checkpoint(let cp)):
                    pending = [.checkpoint(cp)]
                case .event(.ended):
                    sink = .closed
                    return .closeStream
                case .rawBinary, .streamSync, .event(.page), .event(.unavailable):
                    break
                }
                sink = .parked(pendingEvents: pending)
                return .none
            case .closed:
                return .none
            }
        }
        switch action {
        case .invoke(let handler, let event):
            handler(event)
        case .closeStream:
            let stream = self.stream
            Task { await stream.close() }
        case .none:
            break
        }
    }

    private func dispatchFinished() async {
        enum Action {
            case invoke((Event) -> Void)
            case closeStream
            case none
        }
        let action: Action = lock.withLock {
            ended = true
            switch sink {
            case .active(let handler, _):
                return .invoke(handler)
            case .parked:
                sink = .closed
                return .closeStream
            case .closed:
                return .none
            }
        }
        switch action {
        case .invoke(let handler):
            handler(.finished)
        case .closeStream:
            let stream = self.stream
            Task { await stream.close() }
        case .none:
            break
        }
    }
}

/// Holds briefly paused `TerminalStreamHub`s across mobile background →
/// foreground reconnects so returning clients with a matching
/// `(incarnation, mutationEpoch, lastSeq)` reclaim the warm stream and
/// receive only missed delta bytes instead of re-attaching from scratch.
public actor TerminalWarmSessionStore {
    public static let shared = TerminalWarmSessionStore()
    public static let defaultTTL: Duration = .seconds(45)
    public static let defaultMaxEntries = 16

    public struct Key: Hashable, Sendable {
        public let deviceID: RemoteDeviceID
        public let sessionName: String

        public init(deviceID: RemoteDeviceID, sessionName: String) {
            self.deviceID = deviceID
            self.sessionName = sessionName
        }
    }

    public struct ReclaimedSession: Sendable {
        public let hub: TerminalStreamHub
        public let cursor: TerminalResumeCursor
        public let delta: Data
        public let pendingEvents: [PagedTerminalEvent]
    }

    private final class ParkedEntry {
        let id = UUID()
        let hub: TerminalStreamHub
        var expiryTask: Task<Void, Never>?

        init(hub: TerminalStreamHub) {
            self.hub = hub
        }
    }

    private let ttl: Duration
    private let maxEntries: Int
    private var entries: [Key: ParkedEntry] = [:]
    private var order: [Key] = []

    public init(ttl: Duration = defaultTTL, maxEntries: Int = defaultMaxEntries) {
        self.ttl = ttl
        self.maxEntries = max(1, maxEntries)
    }

    /// Registers a `TerminalStreamHub` that has already been synchronously
    /// transitioned into parked mode via `hub.park()`.
    public func registerParked(key: Key, hub: TerminalStreamHub) {
        if let existing = entries.removeValue(forKey: key) {
            order.removeAll { $0 == key }
            closeEntry(existing)
        }
        while entries.count >= maxEntries, let oldestKey = order.first {
            order.removeFirst()
            if let oldest = entries.removeValue(forKey: oldestKey) {
                closeEntry(oldest)
            }
        }
        let entry = ParkedEntry(hub: hub)
        entries[key] = entry
        order.append(key)
        let ttl = self.ttl
        entry.expiryTask = Task { [weak self] in
            try? await Task.sleep(for: ttl)
            guard !Task.isCancelled else { return }
            await self?.expire(key: key, id: entry.id)
        }
    }

    /// Convenience for callers/tests that park and register in one step.
    public func park(key: Key, hub: TerminalStreamHub) {
        guard hub.park() else {
            hub.close()
            return
        }
        registerParked(key: key, hub: hub)
    }

    /// Atomically claims and re-attaches a parked stream matching `cursor`.
    func claim(
        key: Key,
        cursor: TerminalResumeCursor,
        backpressureGate: OutputBackpressureGate? = nil,
        handler: @escaping @Sendable (TerminalStreamHub.Event) -> Void
    ) -> ReclaimedSession? {
        guard let entry = entries.removeValue(forKey: key) else { return nil }
        order.removeAll { $0 == key }
        entry.expiryTask?.cancel()
        entry.expiryTask = nil
        guard let reclaimed = entry.hub.reclaim(cursor: cursor, backpressureGate: backpressureGate, handler: handler) else {
            entry.hub.close()
            return nil
        }
        return ReclaimedSession(
            hub: entry.hub,
            cursor: reclaimed.cursor,
            delta: reclaimed.delta,
            pendingEvents: reclaimed.pendingEvents
        )
    }

    public func evict(deviceID: RemoteDeviceID) {
        let keys = entries.keys.filter { $0.deviceID == deviceID }
        for key in keys {
            if let entry = entries.removeValue(forKey: key) {
                order.removeAll { $0 == key }
                closeEntry(entry)
            }
        }
    }

    public func evictAll() {
        let all = entries.values
        entries.removeAll()
        order.removeAll()
        for entry in all {
            closeEntry(entry)
        }
    }

    public var parkedCount: Int { entries.count }

    private func expire(key: Key, id: UUID) {
        guard let entry = entries[key], entry.id == id else { return }
        entries.removeValue(forKey: key)
        order.removeAll { $0 == key }
        closeEntry(entry)
    }

    private func closeEntry(_ entry: ParkedEntry) {
        entry.expiryTask?.cancel()
        entry.expiryTask = nil
        entry.hub.close()
    }
}
