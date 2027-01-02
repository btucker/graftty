import Foundation
import GrafttyProtocol
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// MARK: - TrustedPeerStore

/// File-backed store for trusted (paired) remote peers.
///
/// Peers are persisted in a single JSON file (`trusted-peers.json`) inside
/// the given directory. The file is written atomically to avoid corruption
/// from a crash mid-write.
///
/// An NSLock serializes each instance, and an advisory file lock protects
/// complete read/modify/write transactions across app and CLI processes.
public final class TrustedPeerStore: @unchecked Sendable {

    // MARK: Errors

    public enum Error: Swift.Error, Equatable {
        /// A peer with the same fingerprint already exists in the store.
        case duplicateFingerprint
        /// No peer with the given ID was found.
        case notFound
        case changedIdentity
        case invalidStore
    }

    // MARK: Storage layout

    private static let fileName = "trusted-peers.json"

    private struct Envelope: Codable {
        var version: Int
        var peers: [TrustedPeer]
    }

    private struct FileStamp: Equatable {
        let dev: UInt64
        let ino: UInt64
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
        let ctimeSec: Int
        let ctimeNsec: Int
    }

    private enum FileState: Equatable {
        case missing
        case present(FileStamp)
    }

    private struct CachedSnapshot {
        let state: FileState
        let byID: [RemoteDeviceID: TrustedPeer]
        let byFingerprint: [RemoteIdentityFingerprint: TrustedPeer]
        let sortedPeers: [TrustedPeer]

        init(state: FileState, peers: [TrustedPeer]) {
            self.state = state
            var byID: [RemoteDeviceID: TrustedPeer] = [:]
            var byFingerprint: [RemoteIdentityFingerprint: TrustedPeer] = [:]
            byID.reserveCapacity(peers.count)
            byFingerprint.reserveCapacity(peers.count)
            for peer in peers {
                if byID[peer.id] == nil { byID[peer.id] = peer }
                let fp = peer.fingerprint
                if byFingerprint[fp] == nil { byFingerprint[fp] = peer }
            }
            self.byID = byID
            self.byFingerprint = byFingerprint
            self.sortedPeers = peers.sorted { lhs, rhs in
                switch (lhs.lastSeenAt, rhs.lastSeenAt) {
                case (.some(let l), .some(let r)):
                    return l > r
                case (.some, .none):
                    // lhs was seen; rhs was not — lhs ranks higher
                    return true
                case (.none, .some):
                    return false
                case (.none, .none):
                    // Neither seen — fall back to pairedAt desc
                    return lhs.pairedAt > rhs.pairedAt
                }
            }
        }
    }

    /// Result of a non-blocking cache probe validated against `stat(2)`.
    public enum CachedLookupResult: Sendable, Equatable {
        case hit(TrustedPeer?)
        case miss
    }

    // MARK: Properties

    private let file: JSONFileStore<Envelope>
    private let lock = NSLock()
    /// Lightweight lock guarding `cached` only; never held across `ExclusiveFileLock` or disk I/O.
    private let cacheLock = NSLock()
    private var cached: CachedSnapshot?

    // MARK: Init

    public convenience init(directory: URL) {
        self.init(directory: directory, readData: { try PrivateFile.read(from: $0) })
    }

    init(directory: URL, readData: @escaping @Sendable (URL) throws -> Data) {
        file = JSONFileStore(
            fileURL: directory.appendingPathComponent(Self.fileName),
            dates: .iso8601,
            outputFormatting: [.prettyPrinted, .sortedKeys],
            ownsDirectory: true,
            readData: readData
        )
    }

    // MARK: Public API

    /// Adds a new trusted peer. Throws `.duplicateFingerprint` if a peer with
    /// the same public-key fingerprint is already stored.
    public func add(_ peer: TrustedPeer) throws {
        lock.lock()
        defer { lock.unlock() }
        let fileLock = try ExclusiveFileLock(url: file.fileURL.appendingPathExtension("lock"))
        defer { withExtendedLifetime(fileLock) {} }
        var envelope = try _load()
        let fingerprint = peer.fingerprint
        guard !envelope.peers.contains(where: { $0.fingerprint == fingerprint }) else {
            throw Error.duplicateFingerprint
        }
        envelope.peers.append(peer)
        try _save(envelope)
    }

    /// Persists trust established by a completed verification-code ceremony.
    ///
    /// Repeating the same ceremony is idempotent, and a newly confirmed key
    /// for the same stable device ID replaces the prior key. A fingerprint
    /// already assigned to a *different* device ID remains an error.
    public func upsertAfterPairing(_ peer: TrustedPeer) throws {
        lock.lock()
        defer { lock.unlock() }
        let fileLock = try ExclusiveFileLock(url: file.fileURL.appendingPathExtension("lock"))
        defer { withExtendedLifetime(fileLock) {} }
        var envelope = try _load()
        guard !envelope.peers.contains(where: {
            $0.id != peer.id && $0.fingerprint == peer.fingerprint
        }) else {
            throw Error.duplicateFingerprint
        }
        let previous = envelope.peers.first { $0.id == peer.id }
        envelope.peers.removeAll { $0.id == peer.id }
        envelope.peers.append(peer)
        try _save(envelope)
        if let previous, previous.publicKey != peer.publicKey || previous.capabilities.portTunnel != peer.capabilities.portTunnel {
            Self.endPortAccess(of: peer.id)
        }
    }

    /// Provider enrollment may add a new identity, but must never replace a key
    /// or restore permissions removed from an already trusted peer.
    public func enrollWithoutReplacingIdentity(_ peer: TrustedPeer) throws {
        lock.lock()
        defer { lock.unlock() }
        let fileLock = try ExclusiveFileLock(url: file.fileURL.appendingPathExtension("lock"))
        defer { withExtendedLifetime(fileLock) {} }
        var envelope = try file.load() ?? Envelope(version: RemoteAccessProtocol.version, peers: [])
        guard envelope.version == RemoteAccessProtocol.version,
              Set(envelope.peers.map(\.id)).count == envelope.peers.count,
              Set(envelope.peers.map(\.fingerprint)).count == envelope.peers.count else { throw Error.invalidStore }
        if let existing = envelope.peers.first(where: { $0.id == peer.id }) {
            guard existing.publicKey == peer.publicKey, existing.kind == peer.kind else { throw Error.changedIdentity }
            return
        }
        guard !envelope.peers.contains(where: { $0.fingerprint == peer.fingerprint }) else { throw Error.duplicateFingerprint }
        envelope.peers.append(peer)
        try _save(envelope)
    }

    /// Observers can release transports after a successful local unpair.
    public static let didRemovePeer = Notification.Name("Graftty.TrustedPeerStore.didRemovePeer")

    /// Removes the peer with the given ID. Throws `.notFound` if absent.
    public func remove(id: RemoteDeviceID) throws {
        try removeStoredPeer(id: id)
        NotificationCenter.default.post(name: Self.didRemovePeer, object: self)
    }

    private static func endPortAccess(of device: RemoteDeviceID) {
        BrowserTunnelApprovalStore.shared.revoke(deviceID: device)
        WorktreePageAccessStore.shared.revoke(device)
    }

    private func removeStoredPeer(id: RemoteDeviceID) throws {
        lock.lock()
        defer { lock.unlock() }
        let fileLock = try ExclusiveFileLock(url: file.fileURL.appendingPathExtension("lock"))
        defer { withExtendedLifetime(fileLock) {} }
        var envelope = try _load()
        guard let idx = envelope.peers.firstIndex(where: { $0.id == id }) else {
            throw Error.notFound
        }
        envelope.peers.remove(at: idx)
        try _save(envelope)
        Self.endPortAccess(of: id)
    }

    /// Replaces the stored peer with the updated value. Throws `.notFound` if
    /// no peer with the same ID exists.
    public func update(_ peer: TrustedPeer) throws {
        lock.lock()
        defer { lock.unlock() }
        let fileLock = try ExclusiveFileLock(url: file.fileURL.appendingPathExtension("lock"))
        defer { withExtendedLifetime(fileLock) {} }
        var envelope = try _load()
        guard let idx = envelope.peers.firstIndex(where: { $0.id == peer.id }) else {
            throw Error.notFound
        }
        let previous = envelope.peers[idx]
        envelope.peers[idx] = peer
        try _save(envelope)
        if previous.capabilities.portTunnel != peer.capabilities.portTunnel || previous.publicKey != peer.publicKey {
            Self.endPortAccess(of: peer.id)
        }
    }

    /// Returns the peer with the given ID, or `nil` if not found.
    public func get(id: RemoteDeviceID) throws -> TrustedPeer? {
        try _loadSnapshot().byID[id]
    }

    /// Returns `true` if any stored peer has the given fingerprint.
    public func contains(fingerprint: RemoteIdentityFingerprint) throws -> Bool {
        try _loadSnapshot().byFingerprint[fingerprint] != nil
    }

    /// Returns the peer whose `publicKey`'s fingerprint matches the
    /// provided fingerprint, or `nil` if no peer has been paired with
    /// that key. Mirrors `PinnedHostStore.get(fingerprint:)` on the
    /// client side.
    public func get(fingerprint: RemoteIdentityFingerprint) throws -> TrustedPeer? {
        try _loadSnapshot().byFingerprint[fingerprint]
    }

    /// Non-blocking `stat(2)`-validated cache lookup for latency-sensitive
    /// callers (such as NIO EventLoops) so cache misses can offload `flock`,
    /// disk I/O, and JSON decoding to a background worker.
    public func cachedGet(fingerprint: RemoteIdentityFingerprint) -> CachedLookupResult {
        guard let snapshot = _cachedSnapshot() else { return .miss }
        return .hit(snapshot.byFingerprint[fingerprint])
    }

    /// Returns all peers, sorted by `lastSeenAt` descending (most recently
    /// seen first), with `pairedAt` descending as a tiebreak for peers that
    /// have never been seen (nil `lastSeenAt`).
    public func list() throws -> [TrustedPeer] {
        try _loadSnapshot().sortedPeers
    }

    // MARK: Default directory

    /// The production default storage directory.
    public static var defaultDirectory: URL {
        AppState.defaultDirectory
            .appendingPathComponent("Remote")
    }

    // MARK: Private helpers

    private static func fileState(at url: URL) -> FileState? {
        var st = stat()
        if stat(url.path, &st) == 0 {
            #if canImport(Darwin)
            let mtime = st.st_mtimespec
            let ctime = st.st_ctimespec
            #else
            let mtime = st.st_mtim
            let ctime = st.st_ctim
            #endif
            return .present(FileStamp(
                dev: UInt64(truncatingIfNeeded: st.st_dev),
                ino: UInt64(st.st_ino),
                size: Int64(st.st_size),
                mtimeSec: mtime.tv_sec,
                mtimeNsec: mtime.tv_nsec,
                ctimeSec: ctime.tv_sec,
                ctimeNsec: ctime.tv_nsec
            ))
        }
        let err = errno
        if err == ENOENT || err == ENOTDIR {
            return .missing
        }
        return nil
    }

    private func _cachedSnapshot() -> CachedSnapshot? {
        let candidate: CachedSnapshot? = cacheLock.withLock { cached }
        guard let candidate, let current = Self.fileState(at: file.fileURL), candidate.state == current else {
            return nil
        }
        return candidate
    }

    private func _loadSnapshot() throws -> CachedSnapshot {
        if let hit = _cachedSnapshot() {
            return hit
        }
        lock.lock()
        defer { lock.unlock() }
        if let hit = _cachedSnapshot() {
            return hit
        }
        let fileLock = try ExclusiveFileLock(url: file.fileURL.appendingPathExtension("lock"))
        defer { withExtendedLifetime(fileLock) {} }
        if let hit = _cachedSnapshot() {
            return hit
        }
        let stateBefore = Self.fileState(at: file.fileURL)
        let envelope = try _load()
        let stateAfter = Self.fileState(at: file.fileURL)
        let snapshot = CachedSnapshot(state: stateAfter ?? .missing, peers: envelope.peers)
        cacheLock.withLock {
            if let stateAfter, stateBefore == stateAfter {
                cached = snapshot
            } else {
                cached = nil
            }
        }
        return snapshot
    }

    /// Missing files and foreign protocol versions yield an empty envelope.
    /// Malformed contents are first moved aside; read and backup failures
    /// propagate before any mutation can replace the persisted peers.
    private func _load() throws -> Envelope {
        guard let envelope = try file.loadMovingAsideCorruptFile(),
              envelope.version == RemoteAccessProtocol.version else {
            return Envelope(version: RemoteAccessProtocol.version, peers: [])
        }
        return envelope
    }

    private func _save(_ envelope: Envelope) throws {
        let encoded = try file.encode(envelope)
        cacheLock.withLock { cached = nil }
        try file.write(encoded)
        // Decode the encoded ISO8601 payload in memory so cached Dates match disk round-trips.
        let persisted = try file.decode(encoded)
        let stateAfter = Self.fileState(at: file.fileURL)
        cacheLock.withLock {
            if let stateAfter {
                cached = CachedSnapshot(state: stateAfter, peers: persisted.peers)
            }
        }
    }
}
