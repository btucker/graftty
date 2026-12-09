import Foundation
import GrafttyProtocol

/// Abstraction over a persistent Tailcat peer handle so `TailcatPeerPool` can
/// be unit-tested deterministically without real WireGuard/DERP networking.
public protocol TailcatWarmPeerHandle: AnyObject, Sendable {
    associatedtype Pipe: Sendable
    func dial(port: UInt16) async throws -> Pipe
    func close() async
}

/// Shared pool of warm Tailcat peers keyed by remote host Tailcat address.
///
/// Reusing an already-bootstrapped `TailcatPeer` across brief foreground /
/// background transitions avoids cold-booting tsnet, DERP relays, and
/// WireGuard handshakes on every SSH reconnect while still closing individual
/// TCP pipes on disconnect and evicting idle peers after `idleTTL`.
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

        init(peer: Handle) {
            self.peer = peer
        }
    }

    public static var defaultIdleTTL: Duration { .seconds(120) }

    private let makePeer: @Sendable (String) async throws -> Handle
    private let closePipe: @Sendable (Handle.Pipe) async -> Void
    private var idleTTL: Duration
    private var entries: [String: Entry] = [:]

    public init(
        idleTTL: Duration = defaultIdleTTL,
        makePeer: @escaping @Sendable (String) async throws -> Handle,
        closePipe: @escaping @Sendable (Handle.Pipe) async -> Void
    ) {
        self.idleTTL = idleTTL
        self.makePeer = makePeer
        self.closePipe = closePipe
    }

    /// Dials `endpoint` using an existing warm peer for `endpoint.address` when
    /// available, transparently replacing a stale peer with one fresh retry if
    /// dialing on the warm peer fails.
    public func dial(endpoint: TailcatEndpoint) async throws -> Lease {
        let address = endpoint.address
        if let existing = entries[address] {
            existing.evictionTask?.cancel()
            existing.evictionTask = nil
            existing.activePipes += 1
            do {
                let pipe = try await existing.peer.dial(port: endpoint.port)
                return makeLease(address: address, entry: existing, pipe: pipe, reused: true)
            } catch {
                existing.activePipes -= 1
                if entries[address] === existing {
                    entries.removeValue(forKey: address)
                }
                if existing.activePipes == 0 {
                    await existing.peer.close()
                }
            }
        }

        let peer = try await makePeer(address)
        let entry = Entry(peer: peer)
        entry.activePipes = 1
        let replaced = entries.updateValue(entry, forKey: address)
        replaced?.evictionTask?.cancel()
        if let replaced, replaced.activePipes == 0 {
            Task { await replaced.peer.close() }
        }
        do {
            let pipe = try await peer.dial(port: endpoint.port)
            return makeLease(address: address, entry: entry, pipe: pipe, reused: false)
        } catch {
            entry.activePipes -= 1
            if entries[address] === entry {
                entries.removeValue(forKey: address)
            }
            await peer.close()
            throw error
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
                await self?.pipeClosed(address: address, entry: entry)
            },
            reusedWarmPeer: reused
        )
    }

    private func pipeClosed(address: String, entry: Entry) {
        entry.activePipes = max(0, entry.activePipes - 1)
        guard entries[address] === entry else {
            if entry.activePipes == 0 {
                Task { await entry.peer.close() }
            }
            return
        }
        if entry.activePipes == 0 {
            scheduleEviction(address: address, entry: entry, after: idleTTL)
        }
    }

    private func scheduleEviction(address: String, entry: Entry, after delay: Duration) {
        entry.evictionTask?.cancel()
        entry.evictionTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.evictIfIdle(address: address, entry: entry)
        }
    }

    private func evictIfIdle(address: String, entry: Entry) async {
        guard entries[address] === entry, entry.activePipes == 0 else { return }
        entries.removeValue(forKey: address)
        entry.evictionTask = nil
        await entry.peer.close()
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
            entry.evictionTask?.cancel()
            entry.evictionTask = nil
            if entry.activePipes == 0 {
                scheduleEviction(address: address, entry: entry, after: idleTTL)
            }
        }
    }

    /// Immediately evicts and closes the warm peer for `address` (e.g. host
    /// forgotten or endpoint changed).
    public func invalidate(address: String) async {
        guard let entry = entries.removeValue(forKey: address) else { return }
        entry.evictionTask?.cancel()
        entry.evictionTask = nil
        await entry.peer.close()
    }

    /// Immediately evicts and closes every cached warm peer.
    public func evictAll() async {
        let all = entries.values
        entries.removeAll()
        for entry in all {
            entry.evictionTask?.cancel()
            entry.evictionTask = nil
            await entry.peer.close()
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

    public func close() async {
        await peer.close()
    }
}

/// Process-wide warm Tailcat peer pool used by `DirectSSHHostConnection.connect(tailcat:)`.
public enum SharedTailcatPeerPool {
    public static let shared = TailcatPeerPool<LiveTailcatPeerHandle>(
        makePeer: { address in
            let peer = try TailcatPeer.client(address: address)
            return LiveTailcatPeerHandle(peer: peer)
        },
        closePipe: { pipe in
            await pipe.close()
        }
    )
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
