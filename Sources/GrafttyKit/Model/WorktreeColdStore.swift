import Foundation
import GrafttyProtocol
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

enum WorktreeColdSidecarKey: String, CodingKey {
    case sidecar
}

/// Immutable copy-on-write snapshot for cold per-worktree payloads (`WorktreeBrief`,
/// `[ManagedAgent]`, `WorktreeDrawing`, `WorkspaceLayout<PaneSlotID>`).
/// Sharing the reference keeps `WorktreeEntry` copies and equality checks O(1)
/// and lets `AppState.save` externalize unchanged payloads as tiny UUID references
/// instead of re-encoding them into `state.json` on every save.
final class WorktreeColdSnapshot<Value: Codable & Sendable & Equatable>: Encodable, Sendable, Equatable {
    let revision: UUID
    let value: Value
    let externalize: Bool

    init(_ value: Value, revision: UUID = UUID(), externalize: Bool = true) {
        self.revision = revision
        self.value = value
        self.externalize = externalize
    }

    static func == (lhs: WorktreeColdSnapshot, rhs: WorktreeColdSnapshot) -> Bool {
        lhs === rhs || lhs.value == rhs.value
    }

    func encode(to encoder: Encoder) throws {
        if externalize, let store = encoder.userInfo[WorktreeColdStore.key] as? WorktreeColdStore {
            store.reference(self)
            var container = encoder.container(keyedBy: WorktreeColdSidecarKey.self)
            try container.encode(revision, forKey: .sidecar)
        } else {
            try value.encode(to: encoder)
        }
    }
}

/// Per-load or per-save sidecar context for cold `WorktreeEntry` fields
/// (`brief`, `agents`, `drawing`, and populated `workspaceLayout`).
/// Only `AppState`'s on-disk coder uses references; regular encoders still emit
/// self-contained inline JSON for paired snapshots and tests.
final class WorktreeColdStore {
    static let key = CodingUserInfoKey(rawValue: "graftty.state.cold")!
    private let directory: URL
    private var stagedFiles: [URL] = []
    private var existing: Set<String>?
    private var referenced: [UUID: () throws -> Data] = [:]
    private(set) var readError: (any Error)?
    private(set) var didScanDirectory = false
    private(set) var didFsyncDirectory = false
    private(set) var encodedSidecarCount = 0

    init(in stateDirectory: URL) {
        directory = stateDirectory.appendingPathComponent("worktree-cold", isDirectory: true)
    }

    var referencedRevisions: Set<UUID> { Set(referenced.keys) }

    private func fileURL(for revision: UUID) -> URL {
        directory.appendingPathComponent(revision.uuidString + ".json", isDirectory: false)
    }

    func reference<Value: Codable & Sendable & Equatable>(_ snapshot: WorktreeColdSnapshot<Value>) {
        guard referenced[snapshot.revision] == nil else { return }
        let value = snapshot.value
        referenced[snapshot.revision] = {
            try JSONEncoder.shared.encode(value)
        }
    }

    func read<Value: Decodable>(_ type: Value.Type, revision: UUID) -> Value? {
        do {
            let url = fileURL(for: revision)
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                throw CocoaError(.fileReadNoSuchFile, userInfo: [NSURLErrorKey: url])
            }
            return try JSONDecoder.shared.decode(Value.self, from: data)
        } catch {
            // Keep decoding healthy rows for the UI. AppState fences further
            // saves until it can reload the complete snapshot.
            readError = readError ?? error
            return nil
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

    func stageReferencedFiles(
        knownSyncedRevisions: Set<UUID>? = nil,
        directoryEnsured: inout Bool
    ) throws {
        guard !referenced.isEmpty else { return }
        let missing: [(UUID, () throws -> Data)]
        if let knownSyncedRevisions {
            missing = referenced.compactMap { revision, encode in
                knownSyncedRevisions.contains(revision) ? nil : (revision, encode)
            }
            guard !missing.isEmpty else { return }
        } else {
            let files = try existingFiles()
            missing = referenced.compactMap { revision, encode in
                files.contains(revision.uuidString + ".json") ? nil : (revision, encode)
            }
        }
        if !directoryEnsured {
            try PrivateFile.ensureDirectory(at: directory)
            directoryEnsured = true
        }
        if !missing.isEmpty {
            for (revision, encode) in missing {
                let url = fileURL(for: revision)
                let data = try encode()
                encodedSidecarCount += 1
                stagedFiles.append(url)
                try PrivateFile.write(data, to: url, createsDirectory: false, permissions: 0o600)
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

    func removeSupersededFiles(knownSyncedRevisions: Set<UUID>? = nil) throws {
        if let knownSyncedRevisions {
            for revision in knownSyncedRevisions where referenced[revision] == nil {
                do {
                    try FileManager.default.removeItem(at: fileURL(for: revision))
                } catch let error as CocoaError where error.code == .fileNoSuchFile {
                    // Already gone.
                } catch let error as POSIXError where error.code == .ENOENT {
                    // Already gone.
                }
            }
            return
        }
        let referencedNames = Set(referenced.keys.map { $0.uuidString + ".json" })
        for name in try existingFiles().subtracting(referencedNames) where name.hasSuffix(".json")
            && UUID(uuidString: String(name.dropLast(5))) != nil {
            try FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    func archiveCorruptDirectory(now: Date) throws -> URL? {
        let archive = directory.appendingPathExtension("corrupt.\(Int(now.timeIntervalSince1970 * 1000))")
        do {
            try FileManager.default.moveItem(at: directory, to: archive)
            return archive
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return nil
        }
    }

    func restoreArchivedDirectory(from archive: URL) throws {
        try FileManager.default.moveItem(at: archive, to: directory)
    }
}
