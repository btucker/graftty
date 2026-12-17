import Foundation
import GrafttyProtocol
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Sharing this immutable value keeps worktree copies cheap and preserves
/// the history seen by a snapshot that is already being written.
final class WorktreeHistorySnapshot: Codable, Sendable, Equatable {
    let revision: UUID
    let value: WorktreeHistory

    init(_ value: WorktreeHistory) {
        self.value = value
        revision = UUID()
    }

    static func == (lhs: WorktreeHistorySnapshot, rhs: WorktreeHistorySnapshot) -> Bool {
        lhs === rhs || lhs.value == rhs.value
    }

    private enum CodingKeys: String, CodingKey { case sidecar }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let store = decoder.userInfo[WorktreeHistoryStore.key] as? WorktreeHistoryStore,
           let id = try container.decodeIfPresent(UUID.self, forKey: .sidecar) {
            revision = id
            value = store.read(id)
        } else {
            revision = UUID()
            value = try WorktreeHistory(from: decoder)
        }
    }

    func encode(to encoder: Encoder) throws {
        if let store = encoder.userInfo[WorktreeHistoryStore.key] as? WorktreeHistoryStore {
            store.reference(self)
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(revision, forKey: .sidecar)
        } else {
            try value.encode(to: encoder)
        }
    }
}

/// Tracks history revisions already synced to disk on a serial writer
/// (such as `AppStatePersister`'s queue) so steady-state saves skip
/// directory enumeration and `fsync(worktree-history/)` (PERSIST-2.16).
final class WorktreeHistorySyncCache: @unchecked Sendable {
    private let lock = NSLock()
    private var syncedRevisions: Set<UUID>?
    private var syncedColdRevisions: Set<UUID>?
    private var stateDirectoryEnsured = false
    private var historyDirectoryEnsured = false
    private var coldDirectoryEnsured = false
    private var scans = 0
    private var fsyncs = 0
    private var coldScans = 0
    private var coldFsyncs = 0
    private var coldEncodes = 0

    var directoryScanCount: Int { lock.withLock { scans } }
    var directoryFsyncCount: Int { lock.withLock { fsyncs } }
    var coldDirectoryScanCount: Int { lock.withLock { coldScans } }
    var coldDirectoryFsyncCount: Int { lock.withLock { coldFsyncs } }
    var coldEncodedSidecarCount: Int { lock.withLock { coldEncodes } }

    func snapshot() -> (
        revisions: Set<UUID>?,
        coldRevisions: Set<UUID>?,
        stateDirectoryEnsured: Bool,
        historyDirectoryEnsured: Bool,
        coldDirectoryEnsured: Bool
    ) {
        lock.withLock {
            (syncedRevisions, syncedColdRevisions, stateDirectoryEnsured, historyDirectoryEnsured, coldDirectoryEnsured)
        }
    }

    func recordStateDirectoryEnsured() {
        lock.withLock { stateDirectoryEnsured = true }
    }

    func recordSuccess(
        revisions: Set<UUID>,
        coldRevisions: Set<UUID>,
        historyDirectoryEnsured: Bool,
        coldDirectoryEnsured: Bool,
        didScan: Bool,
        didFsync: Bool,
        didScanCold: Bool,
        didFsyncCold: Bool,
        coldEncodedSidecars: Int
    ) {
        lock.withLock {
            self.syncedRevisions = revisions
            self.syncedColdRevisions = coldRevisions
            self.historyDirectoryEnsured = historyDirectoryEnsured
            self.coldDirectoryEnsured = coldDirectoryEnsured
            if didScan { self.scans += 1 }
            if didFsync { self.fsyncs += 1 }
            if didScanCold { self.coldScans += 1 }
            if didFsyncCold { self.coldFsyncs += 1 }
            self.coldEncodes += coldEncodedSidecars
        }
    }

    func invalidate() {
        lock.withLock {
            syncedRevisions = nil
            syncedColdRevisions = nil
            stateDirectoryEnsured = false
            historyDirectoryEnsured = false
            coldDirectoryEnsured = false
        }
    }
}

/// Per-load or per-save context. Only AppState's on-disk coder uses references.
/// A regular encoder still produces a self-contained worktree for other devices.
final class WorktreeHistoryStore {
    static let key = CodingUserInfoKey(rawValue: "graftty.state.history")!
    private let directory: URL
    private var stagedFiles: [URL] = []
    private var existing: Set<String>?
    private var referenced: [UUID: WorktreeHistorySnapshot] = [:]
    private(set) var readError: (any Error)?
    private(set) var didScanDirectory = false
    private(set) var didFsyncDirectory = false

    init(in stateDirectory: URL) {
        directory = stateDirectory.appendingPathComponent("worktree-history", isDirectory: true)
    }

    var referencedRevisions: Set<UUID> { Set(referenced.keys) }

    private func file(_ revision: UUID, createsDirectory: Bool = true) -> JSONFileStore<WorktreeHistory> {
        JSONFileStore(
            fileURL: directory.appendingPathComponent(revision.uuidString + ".json"),
            createsDirectory: createsDirectory,
            posixPermissions: 0o600
        )
    }

    func read(_ revision: UUID) -> WorktreeHistory {
        do {
            let store = file(revision)
            guard let value = try store.load() else {
                throw CocoaError(.fileReadNoSuchFile, userInfo: [NSURLErrorKey: store.fileURL])
            }
            return value
        } catch {
            // Keep decoding healthy rows for the UI. AppState fences further
            // saves until it can reload the complete snapshot.
            readError = readError ?? error
            return WorktreeHistory()
        }
    }

    private func existingFiles() throws -> Set<String> {
        if let existing { return existing }
        didScanDirectory = true
        var names = Set<String>()
        guard let dir = opendir(directory.path) else {
            if errno == ENOENT {
                existing = names
                return names
            }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { closedir(dir) }
        guard let nameOffset = MemoryLayout<dirent>.offset(of: \.d_name) else {
            existing = names
            return names
        }
        while true {
            errno = 0
            guard let entry = readdir(dir) else {
                if errno != 0 {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                break
            }
            let name = String(cString: UnsafeRawPointer(entry).advanced(by: nameOffset).assumingMemoryBound(to: CChar.self))
            if name != "." && name != ".." {
                names.insert(name)
            }
        }
        existing = names
        return names
    }

    func reference(_ snapshot: WorktreeHistorySnapshot) {
        referenced[snapshot.revision] = snapshot
    }

    /// Finish encoding the manifest before writing any new files. Publish the
    /// manifest only once every referenced sidecar is durable.
    func stageReferencedFiles(
        knownSyncedRevisions: Set<UUID>? = nil,
        historyDirectoryEnsured: inout Bool
    ) throws {
        guard !referenced.isEmpty else { return }
        let missing: [WorktreeHistorySnapshot]
        if let knownSyncedRevisions {
            missing = referenced.compactMap { revision, snapshot in
                knownSyncedRevisions.contains(revision) ? nil : snapshot
            }
            guard !missing.isEmpty else { return }
        } else {
            let files = try existingFiles()
            missing = referenced.compactMap { revision, snapshot in
                files.contains(revision.uuidString + ".json") ? nil : snapshot
            }
        }
        if !historyDirectoryEnsured {
            try PrivateFile.ensureDirectory(at: directory)
            historyDirectoryEnsured = true
        }
        if !missing.isEmpty {
            for snapshot in missing {
                let store = file(snapshot.revision, createsDirectory: false)
                stagedFiles.append(store.fileURL)
                try store.save(snapshot.value)
            }
            return
        }
        // A previous staging attempt may have renamed a file and then failed
        // its directory fsync. A successful new write above syncs all entries.
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        didFsyncDirectory = true
        guard fsync(fd) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// JSONFileStore can throw after publication. Keep staged files when the
    /// manifest is visible or its contents cannot be checked. Otherwise roll
    /// back only files that were absent when this transaction began.
    func discardUnpublishedFiles(manifest: Data, at url: URL) {
        guard !stagedFiles.isEmpty else { return }
        do {
            if try Data(contentsOf: url) == manifest { return }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // No manifest was published.
        } catch {
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return }
        }
        for url in stagedFiles { try? FileManager.default.removeItem(at: url) }
    }

    /// A malformed manifest cannot tell us which histories or cold sidecars are
    /// recoverable. Archive both sidecar directories before a fresh state can
    /// prune revisions.
    func backUpCorruptManifest(_ file: JSONFileStore<AppState>, now: Date) throws {
        let stateDirectory = file.fileURL.deletingLastPathComponent()
        let cold = WorktreeColdStore(in: stateDirectory)
        let archive = directory.appendingPathExtension("corrupt.\(Int(now.timeIntervalSince1970 * 1000))")
        let manager = FileManager.default
        var archivedHistory = false
        do {
            try manager.moveItem(at: directory, to: archive)
            archivedHistory = true
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            // No history directory to archive.
        }
        let archivedCold: URL?
        do {
            archivedCold = try cold.archiveCorruptDirectory(now: now)
        } catch {
            if archivedHistory { try? manager.moveItem(at: archive, to: directory) }
            throw error
        }
        do {
            _ = try file.moveAsideCorruptFile(now: now)
        } catch {
            if let archivedCold { try? cold.restoreArchivedDirectory(from: archivedCold) }
            if archivedHistory { try? manager.moveItem(at: archive, to: directory) }
            throw error
        }
    }

    func removeSupersededFiles(knownSyncedRevisions: Set<UUID>? = nil) throws {
        if let knownSyncedRevisions {
            for revision in knownSyncedRevisions where referenced[revision] == nil {
                try file(revision, createsDirectory: false).remove()
            }
            return
        }
        let referencedNames = Set(referenced.keys.map { $0.uuidString + ".json" })
        for name in try existingFiles().subtracting(referencedNames) where name.hasSuffix(".json")
            && UUID(uuidString: String(name.dropLast(5))) != nil {
            try FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    /// Lock the existing state directory itself. Readers can open it on a
    /// read-only volume and several CLI readers can hold a shared lock.
    static func withLock<T>(in directory: URL, exclusive: Bool, _ body: () throws -> T) throws -> T {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { throw CocoaError(.fileReadNoSuchFile) }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(fd) }
        while flock(fd, exclusive ? LOCK_EX : LOCK_SH) != 0 {
            if errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        return try body()
    }
}
