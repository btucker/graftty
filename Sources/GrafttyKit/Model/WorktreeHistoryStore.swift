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
            try store.stage(self)
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(revision, forKey: .sidecar)
        } else {
            try value.encode(to: encoder)
        }
    }
}

/// Per-load or per-save context. Only AppState's on-disk coder uses references.
/// A regular encoder still produces a self-contained worktree for other devices.
final class WorktreeHistoryStore {
    static let key = CodingUserInfoKey(rawValue: "graftty.state.history")!
    private let directory: URL
    private var existing: Set<String>?
    private var referenced: Set<String> = []
    private(set) var readError: (any Error)?

    init(in stateDirectory: URL) {
        directory = stateDirectory.appendingPathComponent("worktree-history", isDirectory: true)
    }

    private func file(_ revision: UUID) -> JSONFileStore<WorktreeHistory> {
        JSONFileStore(fileURL: directory.appendingPathComponent(revision.uuidString + ".json"), posixPermissions: 0o600)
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
        let names: Set<String>
        do {
            names = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            names = []
        }
        existing = names
        return names
    }

    func stage(_ snapshot: WorktreeHistorySnapshot) throws {
        let store = file(snapshot.revision)
        let name = store.fileURL.lastPathComponent
        guard referenced.insert(name).inserted, try !existingFiles().contains(name) else { return }
        try store.save(snapshot.value)
    }

    func removeSupersededFiles() throws {
        for name in try existingFiles().subtracting(referenced) where name.hasSuffix(".json")
            && UUID(uuidString: String(name.dropLast(5))) != nil {
            try FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    /// Lock the existing state directory itself. Readers can open it on a
    /// read-only volume and several CLI readers can hold a shared lock.
    static func withLock<T>(in directory: URL, writing: Bool, _ body: () throws -> T) throws -> T {
        if writing { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { throw CocoaError(.fileReadNoSuchFile) }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(fd) }
        while flock(fd, writing ? LOCK_EX : LOCK_SH) != 0 {
            if errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        return try body()
    }
}
