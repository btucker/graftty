import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// Where the host writes a file a phone pasted or dropped, so the pane's
/// shell gets a path it can open. Each upload gets its own folder named for
/// its upload ID, so the file keeps its own name and two uploads never
/// collide. Folders are private to the host's user (0700, files 0600): the
/// shell runs as that user, and on Linux the temporary directory is shared.
///
/// Lifetime: a staged file belongs to the shell that received its path,
/// and the host cannot know when that shell is done with it, so an upload
/// stays for ``staleAge`` and is swept when a later upload is staged
/// (IOS-11.32), the rule `TerminalFileStaging` applies on the phone.
public struct HostFileStaging: Sendable {
    public let root: URL
    public let staleAge: TimeInterval

    private let maximumBytes: Int
    private let maximumFiles: Int

    /// A per-user `graftty-paste` folder in the host's temporary directory.
    public static var defaultRoot: URL {
        #if os(Linux)
        if let runtime = ProcessInfo.processInfo.environment["XDG_RUNTIME_DIR"],
           let fd = try? LocalIPC.openOwnedDirectory(runtime) {
            close(fd)
            return URL(fileURLWithPath: runtime).appendingPathComponent("graftty-paste", isDirectory: true)
        }
        return HostConfiguration.defaultStateDirectory().appendingPathComponent("graftty-paste", isDirectory: true)
        #else
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-paste-\(getuid())", isDirectory: true)
        #endif
    }

    public init(root: URL = HostFileStaging.defaultRoot, staleAge: TimeInterval = 24 * 60 * 60,
                maximumBytes: Int = 128 * 1024 * 1024, maximumFiles: Int = 128) {
        self.maximumBytes = maximumBytes
        self.maximumFiles = maximumFiles
        self.root = root
        self.staleAge = staleAge
    }

    public enum StagingError: Error { case untrustedRoot, quotaExceeded }

    /// Writes `data` as `<root>/<id>/<safe name>` and returns its URL.
    public func stage(_ data: Data, named name: String, id: UUID) throws -> URL {
        try stageForPaste(data, named: name, id: id).url
    }

    /// Holding the folder lock keeps eviction from removing a path queued on a transport.
    struct PendingFile: Sendable {
        let url: URL
        let directory: FileHandle
    }

    func stageForPaste(_ data: Data, named name: String, id: UUID) throws -> PendingFile {
        guard data.count <= maximumBytes, maximumFiles > 0 else { throw StagingError.quotaExceeded }
        try prepareRoot()
        let descriptor = try LocalIPC.openOwnedDirectory(root.path)
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        try sweep(reserving: data.count)
        let folder = root.appendingPathComponent(id.uuidString, isDirectory: true)
        guard mkdir(folder.path, 0o700) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let file = folder.appendingPathComponent(Self.safeName(name))
        guard FileManager.default.createFile(atPath: file.path, contents: data,
                                             attributes: [.posixPermissions: 0o600]) else {
            try? FileManager.default.removeItem(at: folder)
            throw CocoaError(.fileWriteUnknown)
        }
        let fd = try LocalIPC.openOwnedDirectory(folder.path)
        let directory = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        return PendingFile(url: file, directory: directory)
    }

    /// IOS-11.31: one path component that cannot leave its folder: the last component
    /// of whatever the phone sent, control characters (C0, DEL, C1, and the
    /// bidi overrides that make a typed path read as another) replaced, a
    /// leading dot replaced so the file is not hidden, and the name cut to
    /// fit a file system's 255-byte limit with its extension kept.
    public static func safeName(_ name: String) -> String {
        let last = name.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? ""
        var cleaned = String(last.unicodeScalars.map { scalar -> Character in
            switch scalar.value {
            case 0..<0x20, 0x7F...0x9F, 0x202A...0x202E, 0x2066...0x2069: "_"
            default: Character(scalar)
            }
        })
        if cleaned.allSatisfy({ $0 == "." }) { return "file" }
        if cleaned.hasPrefix(".") { cleaned = "_" + cleaned.dropFirst() }
        let limit = 255
        guard cleaned.utf8.count > limit else { return cleaned }
        let ext = (cleaned as NSString).pathExtension
        let suffix = ext.isEmpty || ext.utf8.count > 16 ? "" : "." + ext
        var stem = suffix.isEmpty ? cleaned : String(cleaned.dropLast(suffix.count))
        while stem.utf8.count + suffix.utf8.count > limit { stem.removeLast() }
        return stem + suffix
    }

    /// Creates the root as a private folder, or refuses one another user
    /// created or opened up, since its contents are handed to a shell.
    private func prepareRoot() throws {
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        let attributes = try manager.attributesOfItem(atPath: root.path)
        guard (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              attributes[.type] as? FileAttributeType == .typeDirectory else {
            throw StagingError.untrustedRoot
        }
        if let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue, mode & 0o077 != 0 {
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        }
    }

    /// Every managed folder contains one upload. Account for its current file
    /// sizes because the shell can change or remove a file after pasting.
    private func sweep(reserving bytes: Int) throws {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-staleAge)
        var uploads: [(folder: URL, date: Date, bytes: Int, files: Int)] = []
        let folders = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])
        folderLoop: for folder in folders where UUID(uuidString: folder.lastPathComponent) != nil {
            do {
                let attributes = try fm.attributesOfItem(atPath: folder.path)
                let date = attributes[.modificationDate] as? Date ?? .distantPast
                guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                    try fm.removeItem(at: folder)
                    continue
                }
                let files = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
                var size = 0
                for file in files {
                    let values = try fm.attributesOfItem(atPath: file.path)
                    guard values[.type] as? FileAttributeType == .typeRegular,
                          let count = values[.size] as? NSNumber else {
                        try fm.removeItem(at: folder)
                        continue folderLoop
                    }
                    size += count.intValue
                }
                uploads.append((folder, date, size, max(1, files.count)))
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                // Rescan if the folder still exists, so surviving bytes stay accounted for.
                if fm.fileExists(atPath: folder.path) { throw error }
            }
        }
        var retainedBytes = uploads.reduce(0) { $0 + $1.bytes }
        var retainedFiles = uploads.reduce(0) { $0 + $1.files }
        for upload in uploads.sorted(by: { $0.date < $1.date }) {
            guard upload.date < cutoff || retainedBytes > maximumBytes - bytes || retainedFiles >= maximumFiles else { break }
            let fd: Int32
            do { fd = try LocalIPC.openOwnedDirectory(upload.folder.path) }
            catch let error as POSIXError where error.code == .ENOENT { continue }
            defer { close(fd) }
            if flock(fd, LOCK_EX | LOCK_NB) != 0 {
                guard errno == EWOULDBLOCK else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                continue
            }
            try fm.removeItem(at: upload.folder)
            retainedBytes -= upload.bytes
            retainedFiles -= upload.files
        }
        guard retainedBytes <= maximumBytes - bytes, retainedFiles < maximumFiles else { throw StagingError.quotaExceeded }
    }
}
