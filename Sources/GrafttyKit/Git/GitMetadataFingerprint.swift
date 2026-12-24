import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// What `git worktree list` depends on for each linked worktree. Git also keeps
/// each worktree's index, reflog and lock files here, and those change far more
/// often than the list does.
struct WorktreeRegistrationFingerprint: Equatable, Sendable {
    private struct Registration: Hashable, Sendable {
        let gitdir: TeamFileSignature?
        let head: TeamFileSignature?
        let locked: TeamFileSignature?
        /// Reftable repositories keep `HEAD` and its reflog here.
        let refTable: TeamFileSignature?
    }

    /// Not keyed by name: Linux allows two names that Swift considers equal.
    private let registrations: Set<Registration>

    /// `directory` is the common Git directory's `worktrees`.
    init(directory: String) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        registrations = Set(names.map { name in
            let path = directory + "/" + name
            return Registration(gitdir: TeamFileSignature(path: path + "/gitdir"),
                head: TeamFileSignature(path: path + "/HEAD"), locked: TeamFileSignature(path: path + "/locked"),
                refTable: TeamFileSignature(path: path + "/reftable/tables.list"))
        })
    }
}

/// Detects loose-ref changes from directories alone. Git writes a ref by
/// renaming a lock file over it, and creates and deletes refs in place, so each
/// change alters its directory's modification time.
struct RefDirectoryFingerprint: Sendable {
    private struct Directory: Equatable, Sendable {
        let path: String
        let signature: TeamFileSignature?
        /// Entry names and file numbers. Replacing a ref changes its number.
        let entries: Int
    }

    private let root: String
    /// Not keyed by path: Linux allows two names that Swift considers equal.
    private var directories: [Directory] = []
    /// A directory changed so recently that its next change could carry the
    /// same timestamp.
    private var isRecent = false

    var directoryCount: Int { directories.count }

    init(root: String) {
        self.root = root
        scan()
    }

    /// Returns whether a ref changed since the last call. Lists the tree again
    /// only when one did, or did just before the last scan.
    mutating func refresh() -> Bool {
        let changed = directories.contains { TeamFileSignature(path: $0.path) != $0.signature }
        guard changed || isRecent else { return false }
        let previous = directories
        scan()
        return changed || directories != previous
    }

    private mutating func scan() {
        // Some volumes keep times to the nearest two seconds.
        let now = Int64(Date().timeIntervalSince1970)
        directories = []
        isRecent = false
        var pending = [root]
        while let path = pending.popLast() {
            // Sign before listing, so a change during the listing is seen next time.
            let signature = TeamFileSignature(path: path)
            let (entries, subdirectories) = Self.list(path)
            directories.append(Directory(path: path, signature: signature, entries: entries))
            if let signature, abs(now - signature.modificationSeconds) <= 2 { isRecent = true }
            pending += subdirectories
        }
    }

    /// Uses the directory entry's own type, so thousands of refs need no stat.
    private static func list(_ path: String) -> (entries: Int, subdirectories: [String]) {
        guard let directory = opendir(path) else { return (0, []) }
        defer { closedir(directory) }
        guard let nameOffset = MemoryLayout<dirent>.offset(of: \.d_name) else { return (0, []) }
        var entries = Hasher()
        var subdirectories: [String] = []
        while let entry = readdir(directory) {
            let nameBytes = UnsafeRawPointer(entry).advanced(by: nameOffset).assumingMemoryBound(to: CChar.self)
            entries.combine(bytes: UnsafeRawBufferPointer(start: nameBytes, count: strlen(nameBytes)))
            entries.combine(UInt64(entry.pointee.d_ino))
            let type = Int32(entry.pointee.d_type)
            guard type == Int32(DT_DIR) || type == Int32(DT_UNKNOWN) else { continue }
            let name = String(cString: nameBytes)
            guard name != ".", name != ".." else { continue }
            let child = path + "/" + name
            if type == Int32(DT_UNKNOWN) {
                var info = stat()
                guard lstat(child, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { continue }
            }
            subdirectories.append(child)
        }
        return (entries.finalize(), subdirectories)
    }
}
