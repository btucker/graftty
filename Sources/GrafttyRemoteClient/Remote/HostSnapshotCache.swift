import Foundation
import GrafttyProtocol
import NIOConcurrencyHelpers

/// A host's last report, kept so its rows stay on screen while it sleeps
/// and so `panes-state-v3` reconnects can resume from `lastRevision` with
/// 0 worktree bytes when state is unchanged.
/// Local only: rows read from here are never relayed to other clients.
public struct HostSnapshotCache: Sendable {
    public struct Snapshot: Codable, Sendable, Equatable {
        public var projects: [SidebarProject]
        public var rows: [WorktreePanes]
        /// Optional `panes-state-v3` revision resume seed (retained for
        /// backwards-compatible decoding; new writes store the seed in a
        /// dedicated `<hostID>.resume.json` sibling file).
        public var resumeState: PanesStateResumeSeed?

        public init(
            projects: [SidebarProject],
            rows: [WorktreePanes],
            resumeState: PanesStateResumeSeed? = nil
        ) {
            self.projects = projects
            self.rows = rows
            self.resumeState = resumeState
        }
    }

    public let directory: URL

    public init(directory: URL = PinnedHostStore.defaultDirectory.appendingPathComponent("HostSnapshots")) {
        self.directory = directory
    }

    public func url(for hostID: RemoteDeviceID) -> URL {
        let name = hostID.value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "host"
        return directory.appendingPathComponent(name + ".json", isDirectory: false)
    }

    public func resumeURL(for hostID: RemoteDeviceID) -> URL {
        let name = hostID.value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "host"
        return directory.appendingPathComponent(name + ".resume.json", isDirectory: false)
    }

    /// Synchronously encodes outside the per-host file lock (reusing cached
    /// encoded `[WorktreePanes]` JSON when unchanged) and atomically writes
    /// the host snapshot and optional resume seed.
    public func save(
        hostID: RemoteDeviceID,
        projects: [SidebarProject],
        rows: [WorktreePanes],
        resumeState: PanesStateResumeSeed? = nil
    ) throws {
        try HostSnapshotCacheCoordinator.shared.withSlot(directory: directory, hostID: hostID) { slot in
            let snapshot = Snapshot(projects: projects, rows: rows, resumeState: nil)
            let generation = slot.currentGeneration()

            // Encode entirely outside fileLock so concurrent hosts never contend
            // on JSON serialization, and reuse encoded rows between snapshot and
            // resume seed when `[WorktreePanes]` is unchanged.
            let snapshotData = try slot.encodeSnapshot(snapshot)
            let resumeData = try resumeState.map { try slot.encodeResumeState($0) }

            try slot.writeFiles(
                directory: directory,
                snapshotURL: url(for: hostID),
                snapshotData: snapshotData,
                resumeURL: resumeURL(for: hostID),
                resumeData: resumeData,
                expectedGeneration: nil
            )
            slot.recordPersisted(snapshot: snapshot, resumeState: resumeState, ifGenerationMatches: generation)
        }
    }

    /// Persists only the v3 resume seed in its dedicated sibling file without
    /// touching or racing with sleeping-host display snapshots.
    public func saveResumeState(_ resumeState: PanesStateResumeSeed, for hostID: RemoteDeviceID) throws {
        try HostSnapshotCacheCoordinator.shared.withSlot(directory: directory, hostID: hostID) { slot in
            let generation = slot.currentGeneration()
            let resumeData = try slot.encodeResumeState(resumeState)

            try slot.writeFiles(
                directory: directory,
                snapshotURL: url(for: hostID),
                snapshotData: nil,
                resumeURL: resumeURL(for: hostID),
                resumeData: resumeData,
                expectedGeneration: nil
            )
            slot.recordPersisted(snapshot: nil, resumeState: resumeState, ifGenerationMatches: generation)
        }
    }

    /// Coalesced background write for high-frequency callers (`RemoteMacsModel`,
    /// `MultiHostFeed`). At most one write runs per host at a time; rapid bursts
    /// replace the pending payload with the newest snapshot, and unchanged
    /// payloads are skipped without encoding or touching disk.
    public func enqueueSave(
        hostID: RemoteDeviceID,
        projects: [SidebarProject],
        rows: [WorktreePanes],
        resumeState: PanesStateResumeSeed? = nil
    ) {
        let slot = HostSnapshotCacheCoordinator.shared.slot(directory: directory, hostID: hostID)
        let snapshot = Snapshot(projects: projects, rows: rows, resumeState: nil)
        slot.enqueue(
            snapshot: snapshot,
            resumeState: resumeState,
            directory: directory,
            snapshotURL: url(for: hostID),
            resumeURL: resumeURL(for: hostID)
        )
    }

    /// Coalesced background write for the host's v3 resume seed.
    public func enqueueSaveResumeState(_ resumeState: PanesStateResumeSeed, for hostID: RemoteDeviceID) {
        let slot = HostSnapshotCacheCoordinator.shared.slot(directory: directory, hostID: hostID)
        slot.enqueue(
            snapshot: nil,
            resumeState: resumeState,
            directory: directory,
            snapshotURL: url(for: hostID),
            resumeURL: resumeURL(for: hostID)
        )
    }

    /// Drops any pending coalesced background writes for `hostID` without
    /// removing files already on disk.
    public func cancelPendingSaves(for hostID: RemoteDeviceID) {
        HostSnapshotCacheCoordinator.shared.slot(directory: directory, hostID: hostID).cancelPending()
    }

    public func load(hostID: RemoteDeviceID) -> Snapshot? {
        guard let data = try? Data(contentsOf: url(for: hostID)),
              var snapshot = try? JSONDecoder.shared.decode(Snapshot.self, from: data) else {
            return nil
        }
        if snapshot.resumeState == nil {
            snapshot.resumeState = loadResumeStateFromSibling(for: hostID)
        }
        return snapshot
    }

    public func loadResumeState(for hostID: RemoteDeviceID) -> PanesStateResumeSeed? {
        if let sibling = loadResumeStateFromSibling(for: hostID) {
            return sibling
        }
        guard let data = try? Data(contentsOf: url(for: hostID)),
              let snapshot = try? JSONDecoder.shared.decode(Snapshot.self, from: data) else {
            return nil
        }
        return snapshot.resumeState
    }

    public func remove(hostID: RemoteDeviceID) {
        HostSnapshotCacheCoordinator.shared.withSlot(directory: directory, hostID: hostID, evictIfIdleAfter: true) { slot in
            slot.remove(snapshotURL: url(for: hostID), resumeURL: resumeURL(for: hostID))
        }
    }

    private func loadResumeStateFromSibling(for hostID: RemoteDeviceID) -> PanesStateResumeSeed? {
        guard let data = try? Data(contentsOf: resumeURL(for: hostID)) else { return nil }
        return try? JSONDecoder.shared.decode(PanesStateResumeSeed.self, from: data)
    }

    // MARK: - Testing Hooks

    func waitForPendingWrites(for hostID: RemoteDeviceID) async {
        let slot = HostSnapshotCacheCoordinator.shared.slot(directory: directory, hostID: hostID)
        await slot.waitUntilIdle()
    }

    func rowsEncodeCountForTesting(for hostID: RemoteDeviceID) -> Int {
        HostSnapshotCacheCoordinator.shared.slot(directory: directory, hostID: hostID).rowsEncodeCount
    }

    func diskWriteCountForTesting(for hostID: RemoteDeviceID) -> Int {
        HostSnapshotCacheCoordinator.shared.slot(directory: directory, hostID: hostID).diskWriteCount
    }

    func withFileLockForTesting<T>(for hostID: RemoteDeviceID, _ body: () throws -> T) rethrows -> T {
        let slot = HostSnapshotCacheCoordinator.shared.slot(directory: directory, hostID: hostID)
        return try slot.withFileLock(body)
    }
}

/// Process-wide registry of per-(directory, hostID) snapshot write slots so
/// separate `HostSnapshotCache` instances pointing at the same directory share
/// row-encoding caches, coalescing state, and per-host file locks without
/// contending across unrelated hosts.
private final class HostSnapshotCacheCoordinator: @unchecked Sendable {
    static let shared = HostSnapshotCacheCoordinator()

    private struct SlotKey: Hashable {
        let directoryPath: String
        let hostID: RemoteDeviceID
    }

    private let registryLock = NIOLock()
    private var slots: [SlotKey: HostSnapshotSlot] = [:]
    private var activeBorrowCounts: [SlotKey: Int] = [:]

    func slot(directory: URL, hostID: RemoteDeviceID) -> HostSnapshotSlot {
        let key = SlotKey(directoryPath: directory.standardizedFileURL.path, hostID: hostID)
        return registryLock.withLock {
            if let existing = slots[key] { return existing }
            let created = HostSnapshotSlot()
            slots[key] = created
            return created
        }
    }

    func withSlot<T>(
        directory: URL,
        hostID: RemoteDeviceID,
        evictIfIdleAfter: Bool = false,
        _ body: (HostSnapshotSlot) throws -> T
    ) rethrows -> T {
        let key = SlotKey(directoryPath: directory.standardizedFileURL.path, hostID: hostID)
        let slot = registryLock.withLock { () -> HostSnapshotSlot in
            activeBorrowCounts[key, default: 0] += 1
            if let existing = slots[key] { return existing }
            let created = HostSnapshotSlot()
            slots[key] = created
            return created
        }
        defer {
            registryLock.withLock {
                let remaining = (activeBorrowCounts[key] ?? 1) - 1
                if remaining <= 0 {
                    activeBorrowCounts.removeValue(forKey: key)
                    if evictIfIdleAfter, let existing = slots[key], existing === slot, existing.isIdle {
                        slots.removeValue(forKey: key)
                    }
                } else {
                    activeBorrowCounts[key] = remaining
                }
            }
        }
        return try body(slot)
    }
}

private final class HostSnapshotSlot: @unchecked Sendable {
    private static let projectsPrefix = Data("{\"projects\":".utf8)
    private static let revisionPrefix = Data("{\"revision\":".utf8)
    private static let rowsField = Data(",\"rows\":".utf8)
    private static let sidebarField = Data(",\"sidebar\":".utf8)
    private static let closingBrace = Data("}".utf8)

    private struct CachedRows {
        let rows: [WorktreePanes]
        let encoded: Data
    }

    /// Held strictly around filesystem operations for this single host; never
    /// held across JSON serialization.
    private let fileLock = NIOLock()
    /// Protects lightweight in-memory state (generation, pending payloads, row cache).
    private let stateLock = NIOLock()

    private var generation: UInt64 = 0
    private var directoryEnsured = false
    private var cachedRows: CachedRows?
    private var lastPersistedSnapshot: HostSnapshotCache.Snapshot?
    private var lastPersistedResume: PanesStateResumeSeed?
    private var pendingSnapshot: HostSnapshotCache.Snapshot?
    private var pendingResume: PanesStateResumeSeed?
    private var isDraining = false
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private var _rowsEncodeCount = 0
    private var _diskWriteCount = 0

    var isIdle: Bool {
        stateLock.withLock { !isDraining && pendingSnapshot == nil && pendingResume == nil }
    }

    var rowsEncodeCount: Int {
        stateLock.withLock { _rowsEncodeCount }
    }

    var diskWriteCount: Int {
        stateLock.withLock { _diskWriteCount }
    }

    func currentGeneration() -> UInt64 {
        stateLock.withLock { generation }
    }

    func withFileLock<T>(_ body: () throws -> T) rethrows -> T {
        try fileLock.withLock(body)
    }

    func encodeSnapshot(_ snapshot: HostSnapshotCache.Snapshot) throws -> Data {
        let projectsData = try JSONEncoder.shared.encode(snapshot.projects)
        let rowsData = try encodedRowsData(for: snapshot.rows)
        var data = Data()
        data.reserveCapacity(Self.projectsPrefix.count + projectsData.count + Self.rowsField.count + rowsData.count + 1)
        data.append(Self.projectsPrefix)
        data.append(projectsData)
        data.append(Self.rowsField)
        data.append(rowsData)
        data.append(Self.closingBrace)
        return data
    }

    func encodeResumeState(_ resumeState: PanesStateResumeSeed) throws -> Data {
        let revisionData = try JSONEncoder.shared.encode(resumeState.revision)
        let rowsData = try encodedRowsData(for: resumeState.rows)
        let sidebarData = try resumeState.sidebar.map { try JSONEncoder.shared.encode($0) }
        var data = Data()
        data.reserveCapacity(
            Self.revisionPrefix.count + revisionData.count
                + Self.rowsField.count + rowsData.count
                + (sidebarData.map { Self.sidebarField.count + $0.count } ?? 0) + 1
        )
        data.append(Self.revisionPrefix)
        data.append(revisionData)
        data.append(Self.rowsField)
        data.append(rowsData)
        if let sidebarData {
            data.append(Self.sidebarField)
            data.append(sidebarData)
        }
        data.append(Self.closingBrace)
        return data
    }

    private func encodedRowsData(for rows: [WorktreePanes]) throws -> Data {
        if let cached = stateLock.withLock({ cachedRows }), cached.rows == rows {
            return cached.encoded
        }
        let encoded = try JSONEncoder.shared.encode(rows)
        stateLock.withLock {
            _rowsEncodeCount += 1
            cachedRows = CachedRows(rows: rows, encoded: encoded)
        }
        return encoded
    }

    func writeFiles(
        directory: URL,
        snapshotURL: URL,
        snapshotData: Data?,
        resumeURL: URL,
        resumeData: Data?,
        expectedGeneration: UInt64?
    ) throws {
        guard snapshotData != nil || resumeData != nil else { return }
        try fileLock.withLock {
            if let expectedGeneration, stateLock.withLock({ generation != expectedGeneration }) {
                return
            }
            let writePayloads: () throws -> Void = {
                if let snapshotData {
                    try PrivateFile.write(snapshotData, to: snapshotURL, createsDirectory: false)
                    self.stateLock.withLock { self._diskWriteCount += 1 }
                }
                if let resumeData {
                    try PrivateFile.write(resumeData, to: resumeURL, createsDirectory: false)
                    self.stateLock.withLock { self._diskWriteCount += 1 }
                }
            }
            if stateLock.withLock({ directoryEnsured }) {
                do {
                    try writePayloads()
                    return
                } catch let error as POSIXError where error.code == .ENOENT {
                    stateLock.withLock { directoryEnsured = false }
                } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                    stateLock.withLock { directoryEnsured = false }
                }
            }
            try PrivateFile.ensureDirectory(at: directory)
            stateLock.withLock { directoryEnsured = true }
            try writePayloads()
        }
    }

    func recordPersisted(
        snapshot: HostSnapshotCache.Snapshot?,
        resumeState: PanesStateResumeSeed?,
        ifGenerationMatches expectedGeneration: UInt64
    ) {
        stateLock.withLock {
            guard generation == expectedGeneration else { return }
            if let snapshot { lastPersistedSnapshot = snapshot }
            if let resumeState { lastPersistedResume = resumeState }
        }
    }

    func enqueue(
        snapshot: HostSnapshotCache.Snapshot?,
        resumeState: PanesStateResumeSeed?,
        directory: URL,
        snapshotURL: URL,
        resumeURL: URL
    ) {
        let shouldStartDrain = stateLock.withLock { () -> Bool in
            // While a drain is in flight, `lastPersisted*` may not match the
            // payload currently being written, so always retain the newest
            // snapshot/resume until `drainLoop` checks against the finished write.
            if let snapshot {
                if pendingSnapshot != nil || isDraining || lastPersistedSnapshot != snapshot {
                    pendingSnapshot = snapshot
                }
            }
            if let resumeState {
                if pendingResume != nil || isDraining || lastPersistedResume != resumeState {
                    pendingResume = resumeState
                }
            }
            guard pendingSnapshot != nil || pendingResume != nil, !isDraining else { return false }
            isDraining = true
            return true
        }
        guard shouldStartDrain else { return }
        Task.detached(priority: .utility) { [self] in
            self.drainLoop(directory: directory, snapshotURL: snapshotURL, resumeURL: resumeURL)
        }
    }

    private func drainLoop(directory: URL, snapshotURL: URL, resumeURL: URL) {
        while true {
            let batch = stateLock.withLock { () -> (UInt64, HostSnapshotCache.Snapshot?, PanesStateResumeSeed?)? in
                let nextSnapshot: HostSnapshotCache.Snapshot?
                if let candidate = pendingSnapshot, candidate != lastPersistedSnapshot {
                    nextSnapshot = candidate
                } else {
                    nextSnapshot = nil
                }
                pendingSnapshot = nil

                let nextResume: PanesStateResumeSeed?
                if let candidate = pendingResume, candidate != lastPersistedResume {
                    nextResume = candidate
                } else {
                    nextResume = nil
                }
                pendingResume = nil

                guard nextSnapshot != nil || nextResume != nil else {
                    isDraining = false
                    return nil
                }
                return (generation, nextSnapshot, nextResume)
            }
            guard let (batchGeneration, nextSnapshot, nextResume) = batch else {
                let waiters = stateLock.withLock { () -> [CheckedContinuation<Void, Never>] in
                    guard !isDraining else { return [] }
                    let current = idleWaiters
                    idleWaiters.removeAll()
                    return current
                }
                for waiter in waiters { waiter.resume() }
                return
            }

            // Encode outside fileLock.
            let snapshotData = nextSnapshot.flatMap { try? encodeSnapshot($0) }
            let resumeData = nextResume.flatMap { try? encodeResumeState($0) }

            do {
                try writeFiles(
                    directory: directory,
                    snapshotURL: snapshotURL,
                    snapshotData: snapshotData,
                    resumeURL: resumeURL,
                    resumeData: resumeData,
                    expectedGeneration: batchGeneration
                )
                recordPersisted(
                    snapshot: snapshotData != nil ? nextSnapshot : nil,
                    resumeState: resumeData != nil ? nextResume : nil,
                    ifGenerationMatches: batchGeneration
                )
            } catch {
                // Leave lastPersisted untouched so a later enqueue retries.
            }
        }
    }

    func cancelPending() {
        stateLock.withLock {
            generation &+= 1
            pendingSnapshot = nil
            pendingResume = nil
        }
    }

    func remove(snapshotURL: URL, resumeURL: URL) {
        stateLock.withLock {
            generation &+= 1
            pendingSnapshot = nil
            pendingResume = nil
            cachedRows = nil
            lastPersistedSnapshot = nil
            lastPersistedResume = nil
            directoryEnsured = false
        }
        fileLock.withLock {
            try? FileManager.default.removeItem(at: snapshotURL)
            try? FileManager.default.removeItem(at: resumeURL)
        }
    }

    func waitUntilIdle() async {
        await withCheckedContinuation { continuation in
            let resumeNow = stateLock.withLock { () -> Bool in
                if !isDraining && pendingSnapshot == nil && pendingResume == nil {
                    return true
                }
                idleWaiters.append(continuation)
                return false
            }
            if resumeNow {
                continuation.resume()
            }
        }
    }
}
