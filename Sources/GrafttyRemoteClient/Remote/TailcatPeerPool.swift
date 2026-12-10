import Foundation
import GrafttyProtocol
#if canImport(Network)
import Network
#endif
#if canImport(AppKit)
import AppKit
#endif

/// Task-local dial overrides propagated from `TailcatHostDialer` into
/// `TailcatPeerPool` without altering intermediate connection closures.
public struct TailcatDialOptions: Sendable, Equatable {
    public var dialTimeout: Duration?
    public var bypassWarmPeer: Bool

    public init(dialTimeout: Duration? = nil, bypassWarmPeer: Bool = false) {
        self.dialTimeout = dialTimeout
        self.bypassWarmPeer = bypassWarmPeer
    }

    @TaskLocal public static var current = TailcatDialOptions()
}

/// Platform-neutral snapshot of active network path identity used to detect
/// real network transitions (interface/gateway/status changes) without
/// evicting warm peers on the initial `NWPathMonitor` callback.
public struct TailcatNetworkPathSignature: Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        case satisfied
        case unsatisfied
        case requiresConnection
    }

    public let status: Status
    public let interfaces: [String]
    public let gateways: [String]

    public init(status: Status, interfaces: [String], gateways: [String]) {
        self.status = status
        self.interfaces = interfaces.sorted()
        self.gateways = gateways.sorted()
    }
}

#if canImport(Network)
extension TailcatNetworkPathSignature {
    init(path: NWPath) {
        let status: Status = switch path.status {
        case .satisfied: .satisfied
        case .unsatisfied: .unsatisfied
        case .requiresConnection: .requiresConnection
        @unknown default: .unsatisfied
        }
        let interfaces = path.availableInterfaces.map { "\($0.index):\($0.name)" }
        let gateways = path.gateways.map { String(describing: $0) }
        self.init(status: status, interfaces: interfaces, gateways: gateways)
    }
}
#endif

public enum TailcatPeerPoolError: Error, Sendable, Equatable {
    case dialTimedOut
    case peerInvalidated
}

/// Abstraction over a persistent Tailcat peer handle so `TailcatPeerPool` can
/// be unit-tested deterministically without real WireGuard/DERP networking.
public protocol TailcatWarmPeerHandle: AnyObject, Sendable {
    associatedtype Pipe: Sendable
    func dial(port: UInt16) async throws -> Pipe
    func dial(port: UInt16, timeout: Duration?) async throws -> Pipe
    func close() async
}

public extension TailcatWarmPeerHandle {
    func dial(port: UInt16, timeout: Duration?) async throws -> Pipe {
        try await dial(port: port)
    }
}

/// Shared pool of warm Tailcat peers keyed by remote host Tailcat address.
///
/// Reusing an already-bootstrapped `TailcatPeer` across brief foreground /
/// background transitions avoids cold-booting tsnet, DERP relays, and
/// WireGuard handshakes on every SSH reconnect while still closing individual
/// TCP pipes on disconnect, bounding stale warm-peer dials with a short
/// timeout, deduplicating concurrent `makePeer` calls, and evicting peers on
/// network transitions, system wake, explicit invalidation, or `idleTTL`.
public actor TailcatPeerPool<Handle: TailcatWarmPeerHandle> {
    public struct Lease: Sendable {
        public let pipe: Handle.Pipe
        public let release: @Sendable () async -> Void
        public let reusedWarmPeer: Bool

        public init(
            pipe: Handle.Pipe,
            release: @escaping @Sendable () async -> Void,
            reusedWarmPeer: Bool
        ) {
            self.pipe = pipe
            self.release = release
            self.reusedWarmPeer = reusedWarmPeer
        }
    }

    private final class Entry {
        let peer: Handle
        var activePipes: Int = 0
        var evictionTask: Task<Void, Never>?
        var evictionGeneration: UInt64 = 0
        var isClosed: Bool = false

        init(peer: Handle) {
            self.peer = peer
        }

        func cancelEviction() {
            evictionGeneration &+= 1
            evictionTask?.cancel()
            evictionTask = nil
        }

        func claimClose() -> Bool {
            guard !isClosed else { return false }
            isClosed = true
            return true
        }
    }

    private final class InFlightCreation {
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<Entry, Error>] = [:]
    }

    public static var defaultIdleTTL: Duration { .seconds(120) }
    public static var defaultWarmPeerDialTimeout: Duration { .seconds(4) }

    private let makePeer: @Sendable (String) async throws -> Handle
    private let closePipe: @Sendable (Handle.Pipe) async -> Void
    private var idleTTL: Duration
    private let warmPeerDialTimeout: Duration
    private var entries: [String: Entry] = [:]
    private var creatingPeers: [String: InFlightCreation] = [:]
    private var lastNetworkPathSignature: TailcatNetworkPathSignature?

    public init(
        idleTTL: Duration = defaultIdleTTL,
        warmPeerDialTimeout: Duration = defaultWarmPeerDialTimeout,
        makePeer: @escaping @Sendable (String) async throws -> Handle,
        closePipe: @escaping @Sendable (Handle.Pipe) async -> Void
    ) {
        self.idleTTL = idleTTL
        self.warmPeerDialTimeout = warmPeerDialTimeout
        self.makePeer = makePeer
        self.closePipe = closePipe
    }

    /// Dials `endpoint` using an existing warm peer for `endpoint.address` when
    /// available (bounded by `warmPeerDialTimeout`), transparently replacing a
    /// stale peer with a fresh peer if dialing on the warm peer fails or times
    /// out. Concurrent cold dials for the same address share a single
    /// `makePeer` call.
    public func dial(
        endpoint: TailcatEndpoint,
        timeout: Duration? = nil,
        bypassWarmPeer: Bool = false
    ) async throws -> Lease {
        let taskOptions = TailcatDialOptions.current
        let effectiveTimeout = timeout ?? taskOptions.dialTimeout
        let effectiveBypassWarmPeer = bypassWarmPeer || taskOptions.bypassWarmPeer
        let address = endpoint.address

        if effectiveBypassWarmPeer {
            await invalidate(address: address)
        } else if let existing = entries[address] {
            existing.cancelEviction()
            existing.activePipes += 1
            let warmTimeout = effectiveTimeout.map { min($0, warmPeerDialTimeout) } ?? warmPeerDialTimeout
            do {
                let pipe = try await dialWithTimeout(peer: existing.peer, port: endpoint.port, timeout: warmTimeout)
                return makeLease(address: address, entry: existing, pipe: pipe, reused: true)
            } catch is CancellationError where Task.isCancelled {
                await releaseActivePipe(address: address, entry: existing, evictIfCached: false)
                throw CancellationError()
            } catch {
                await releaseActivePipe(address: address, entry: existing, evictIfCached: true)
            }
        }

        let entry = try await acquireFreshEntry(for: address, bypassWarmPeer: effectiveBypassWarmPeer)
        do {
            let pipe = try await dialWithTimeout(peer: entry.peer, port: endpoint.port, timeout: effectiveTimeout)
            return makeLease(address: address, entry: entry, pipe: pipe, reused: false)
        } catch {
            let isCallerCancellation = error is CancellationError && Task.isCancelled
            await releaseActivePipe(address: address, entry: entry, evictIfCached: !isCallerCancellation)
            throw error
        }
    }

    private func acquireFreshEntry(for address: String, bypassWarmPeer: Bool) async throws -> Entry {
        try Task.checkCancellation()
        if !bypassWarmPeer, let existing = entries[address] {
            existing.cancelEviction()
            existing.activePipes += 1
            return existing
        }

        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let creation: InFlightCreation
                if let existingCreation = creatingPeers[address] {
                    creation = existingCreation
                } else {
                    let newCreation = InFlightCreation()
                    creatingPeers[address] = newCreation
                    let makePeer = self.makePeer
                    newCreation.task = Task { [weak self] in
                        do {
                            let peer = try await makePeer(address)
                            guard let self else {
                                await peer.close()
                                return
                            }
                            await self.finishPeerCreation(address: address, creation: newCreation, result: .success(peer))
                        } catch {
                            await self?.finishPeerCreation(address: address, creation: newCreation, result: .failure(error))
                        }
                    }
                    creation = newCreation
                }
                creation.waiters[waiterID] = continuation
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelPeerCreationWaiter(address: address, waiterID: waiterID)
            }
        }
    }

    private func cancelPeerCreationWaiter(
        address: String,
        waiterID: UUID
    ) {
        guard let target = creatingPeers[address],
              let continuation = target.waiters.removeValue(forKey: waiterID) else { return }
        if target.waiters.isEmpty {
            creatingPeers.removeValue(forKey: address)
            target.task?.cancel()
        }
        continuation.resume(throwing: CancellationError())
    }

    private func finishPeerCreation(
        address: String,
        creation: InFlightCreation,
        result: Result<Handle, Error>
    ) async {
        guard creatingPeers[address] === creation else {
            if case .success(let peer) = result {
                await peer.close()
            }
            return
        }
        creatingPeers.removeValue(forKey: address)
        let waiters = creation.waiters
        creation.waiters.removeAll()

        switch result {
        case .success(let peer):
            guard !waiters.isEmpty else {
                await peer.close()
                return
            }
            let entry = Entry(peer: peer)
            let replaced = entries.updateValue(entry, forKey: address)
            if let replaced {
                await detachAndCloseIfIdle(replaced)
            }
            for continuation in waiters.values {
                entry.activePipes += 1
                continuation.resume(returning: entry)
            }
        case .failure(let error):
            for continuation in waiters.values {
                continuation.resume(throwing: error)
            }
        }
    }

    private func cancelInFlightCreation(_ creation: InFlightCreation, error: any Error) {
        let waiters = creation.waiters
        creation.waiters.removeAll()
        creation.task?.cancel()
        for continuation in waiters.values {
            continuation.resume(throwing: error)
        }
    }

    private func detachAndCloseIfIdle(_ entry: Entry) async {
        entry.cancelEviction()
        if entry.activePipes == 0, entry.claimClose() {
            await entry.peer.close()
        }
    }

    private func releaseActivePipe(address: String, entry: Entry, evictIfCached: Bool) async {
        entry.activePipes = max(0, entry.activePipes - 1)
        if evictIfCached, entries[address] === entry {
            entries.removeValue(forKey: address)
            entry.cancelEviction()
        }
        guard entry.activePipes == 0 else { return }
        if entries[address] === entry {
            scheduleEviction(address: address, entry: entry, after: idleTTL)
        } else if entry.claimClose() {
            await entry.peer.close()
        }
    }

    private func dialWithTimeout(
        peer: Handle,
        port: UInt16,
        timeout: Duration?
    ) async throws -> Handle.Pipe {
        guard let timeout else {
            return try await peer.dial(port: port, timeout: nil)
        }
        let closePipe = self.closePipe
        return try await withThrowingTaskGroup(of: Handle.Pipe?.self) { group in
            group.addTask {
                try await peer.dial(port: port, timeout: timeout)
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                return nil
            }
            defer { group.cancelAll() }
            do {
                guard let first = try await group.next(), let pipe = first else {
                    throw TailcatPeerPoolError.dialTimedOut
                }
                return pipe
            } catch {
                group.cancelAll()
                while let trailing = try? await group.next() {
                    if let leakedPipe = trailing {
                        await closePipe(leakedPipe)
                    }
                }
                throw error
            }
        }
    }

    private func makeLease(
        address: String,
        entry: Entry,
        pipe: Handle.Pipe,
        reused: Bool
    ) -> Lease {
        let closePipe = self.closePipe
        let lock = ReleaseOnce()
        return Lease(
            pipe: pipe,
            release: { [weak self] in
                guard lock.markReleased() else { return }
                await closePipe(pipe)
                await self?.releaseActivePipe(address: address, entry: entry, evictIfCached: false)
            },
            reusedWarmPeer: reused
        )
    }

    private func scheduleEviction(address: String, entry: Entry, after delay: Duration) {
        entry.cancelEviction()
        let generation = entry.evictionGeneration
        entry.evictionTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.evictIfIdle(address: address, entry: entry, generation: generation)
        }
    }

    private func evictIfIdle(address: String, entry: Entry, generation: UInt64) async {
        guard !Task.isCancelled,
              entries[address] === entry,
              entry.activePipes == 0,
              entry.evictionGeneration == generation else { return }
        entries.removeValue(forKey: address)
        entry.cancelEviction()
        if entry.claimClose() {
            await entry.peer.close()
        }
    }

    /// Schedules eviction of all currently idle warm peers after `delay`
    /// (for example, when entering iOS background so brief switches reuse the
    /// warm peer while long backgrounds release network resources).
    public func scheduleBackgroundEviction(after delay: Duration) {
        for (address, entry) in entries where entry.activePipes == 0 {
            scheduleEviction(address: address, entry: entry, after: delay)
        }
    }

    /// Cancels shortened background evictions (for example, on returning to
    /// foreground), restoring the normal `idleTTL` for any peers still idle.
    public func cancelScheduledEvictions() {
        for (address, entry) in entries {
            entry.cancelEviction()
            if entry.activePipes == 0 {
                scheduleEviction(address: address, entry: entry, after: idleTTL)
            }
        }
    }

    /// Records the latest network path signature and evicts cached warm peers
    /// when a real network transition occurs (ignoring the initial snapshot).
    public func handleNetworkPathChange(_ signature: TailcatNetworkPathSignature) async {
        guard let previous = lastNetworkPathSignature else {
            lastNetworkPathSignature = signature
            return
        }
        guard signature != previous else { return }
        lastNetworkPathSignature = signature
        await evictAll()
    }

    /// Evicts cached warm peers after system sleep/wake when existing
    /// WireGuard/DERP sockets may be silently half-open.
    public func handleSystemWake() async {
        await evictAll()
    }

    /// Immediately detaches the warm peer for `address` (closing it immediately
    /// if idle, or deferring closure until its active pipes release) and aborts
    /// any in-flight `makePeer` creation with `TailcatPeerPoolError.peerInvalidated`.
    public func invalidate(address: String) async {
        if let creation = creatingPeers.removeValue(forKey: address) {
            cancelInFlightCreation(creation, error: TailcatPeerPoolError.peerInvalidated)
        }
        guard let entry = entries.removeValue(forKey: address) else { return }
        await detachAndCloseIfIdle(entry)
    }

    /// Immediately detaches every cached warm peer (closing idle peers right
    /// away while letting active pipes finish before closing their detached
    /// peer) and aborts any in-flight creations.
    public func evictAll() async {
        let inFlight = Array(creatingPeers.values)
        creatingPeers.removeAll()
        for creation in inFlight {
            cancelInFlightCreation(creation, error: TailcatPeerPoolError.peerInvalidated)
        }
        let all = Array(entries.values)
        entries.removeAll()
        for entry in all {
            await detachAndCloseIfIdle(entry)
        }
    }

    public var warmPeerCount: Int { entries.count }

    public func hasWarmPeer(for address: String) -> Bool {
        entries[address] != nil
    }
}

private final class ReleaseOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false

    func markReleased() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !released else { return false }
        released = true
        return true
    }
}

#if canImport(GrafttyTailcat)
import GrafttyTailcat

public final class LiveTailcatPeerHandle: TailcatWarmPeerHandle {
    private let peer: TailcatPeer

    public init(peer: TailcatPeer) {
        self.peer = peer
    }

    public func dial(port: UInt16) async throws -> TailcatPipe {
        try await peer.dial(port: port)
    }

    public func dial(port: UInt16, timeout: Duration?) async throws -> TailcatPipe {
        try await peer.dial(port: port, timeout: timeout)
    }

    public func close() async {
        await peer.close()
    }
}

private final class TailcatPoolSystemObserver: @unchecked Sendable {
    #if canImport(Network)
    private let pathMonitor: NWPathMonitor
    private let pathContinuation: AsyncStream<TailcatNetworkPathSignature>.Continuation
    private let pathConsumerTask: Task<Void, Never>
    #endif
    #if canImport(AppKit)
    private final class ObserverTokenBox: @unchecked Sendable {
        let token: NSObjectProtocol
        init(_ token: NSObjectProtocol) { self.token = token }
    }
    private let lock = NSLock()
    private var wakeObserver: ObserverTokenBox?
    #endif

    init(pool: TailcatPeerPool<LiveTailcatPeerHandle>) {
        #if canImport(Network)
        let (stream, continuation) = AsyncStream<TailcatNetworkPathSignature>.makeStream()
        self.pathContinuation = continuation
        self.pathConsumerTask = Task {
            for await signature in stream {
                await pool.handleNetworkPathChange(signature)
            }
        }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            continuation.yield(TailcatNetworkPathSignature(path: path))
        }
        monitor.start(queue: DispatchQueue(label: "com.graftty.tailcat.peer-pool.path"))
        self.pathMonitor = monitor
        #endif

        #if canImport(AppKit)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let token = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: nil
            ) { _ in
                Task { await pool.handleSystemWake() }
            }
            self.lock.withLock { self.wakeObserver = ObserverTokenBox(token) }
        }
        #endif
    }

    deinit {
        #if canImport(Network)
        pathMonitor.cancel()
        pathContinuation.finish()
        pathConsumerTask.cancel()
        #endif
        #if canImport(AppKit)
        if let box = lock.withLock({ wakeObserver }) {
            Task { @MainActor in
                NSWorkspace.shared.notificationCenter.removeObserver(box.token)
            }
        }
        #endif
    }
}

/// Process-wide warm Tailcat peer pool used by `DirectSSHHostConnection.connect(tailcat:)`.
public enum SharedTailcatPeerPool {
    private final class Storage: Sendable {
        let pool: TailcatPeerPool<LiveTailcatPeerHandle>
        let observer: TailcatPoolSystemObserver

        init() {
            let pool = TailcatPeerPool<LiveTailcatPeerHandle>(
                makePeer: { address in
                    let peer = try TailcatPeer.client(address: address)
                    return LiveTailcatPeerHandle(peer: peer)
                },
                closePipe: { pipe in
                    await pipe.close()
                }
            )
            self.pool = pool
            self.observer = TailcatPoolSystemObserver(pool: pool)
        }
    }

    private static let storage = Storage()

    public static var shared: TailcatPeerPool<LiveTailcatPeerHandle> { storage.pool }
}
#endif

/// Platform-safe facade for `SharedTailcatPeerPool` so modules depending on
/// `GrafttyRemoteClient` (such as `GrafttyMobileKit`) don't need to import
/// `GrafttyTailcat` directly.
public enum RemoteTailcatPeerPool {
    public static func scheduleBackgroundEviction(after delay: Duration = .seconds(90)) async {
        #if canImport(GrafttyTailcat)
        await SharedTailcatPeerPool.shared.scheduleBackgroundEviction(after: delay)
        #endif
    }

    public static func cancelScheduledEvictions() async {
        #if canImport(GrafttyTailcat)
        await SharedTailcatPeerPool.shared.cancelScheduledEvictions()
        #endif
    }

    public static func invalidate(address: String) async {
        #if canImport(GrafttyTailcat)
        await SharedTailcatPeerPool.shared.invalidate(address: address)
        #endif
    }

    public static func evictAll() async {
        #if canImport(GrafttyTailcat)
        await SharedTailcatPeerPool.shared.evictAll()
        #endif
    }
}
