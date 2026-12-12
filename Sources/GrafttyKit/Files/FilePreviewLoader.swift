import Foundation
import GrafttyProtocol
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Reads regular files without decoding or restricting Quick Look's supported types.
public enum FilePreviewLoader {
    public static let maximumFiles = 20
    public static let maximumTotalBytes = 50 * 1024 * 1024

    public struct Snapshot: Sendable {
        public let filename: String
        public let bytes: Data
        public let webURL: URL?
        public let executable: Bool
        public init(filename: String, bytes: Data, executable: Bool = false) {
            self.webURL = nil
            self.filename = filename
            self.bytes = bytes
            self.executable = executable
        }

        public init(webURL: URL) throws {
            guard WorktreePreviewItem.webURL(webURL.absoluteString) != nil else { throw Failure.unreadable }
            self.webURL = webURL
            filename = webURL.host(percentEncoded: true) ?? "Web preview"
            bytes = Data()
            executable = false
        }
    }

    public enum Failure: LocalizedError {
        case unreadable, outsideWorktree, tooLarge, invalidCollection
        public var errorDescription: String? {
            switch self {
            case .outsideWorktree: "Save the file inside the originating worktree and outside Graftty or SSH private state."
            case .unreadable: "Choose readable regular files."
            case .tooLarge: "Previews are limited to 20 MB per file and 50 MB total."
            case .invalidCollection: "Choose between 1 and 20 files to preview."
            }
        }
    }

    /// Pins the root across atomic saves and live reloads. A later path lookup cannot
    /// redirect a read through a replaced parent directory or final symlink.
    public final class Scope: Sendable {
        private let directory: FileHandle
        private let prefix: String
        private let excluded: [String]

        public init(worktree: String, excluding privateDirectories: [URL] = []) throws {
            guard worktree.hasPrefix("/"), !worktree.utf8.contains(0) else { throw Failure.unreadable }
            let root = URL(fileURLWithPath: worktree)
            let physical = try Self.physical(root.deletingLastPathComponent())
                .appendingPathComponent(root.lastPathComponent)
            guard physical.path != "/" else { throw Failure.unreadable }
            let fs = GrafttyPOSIX.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard fs >= 0 else { throw Failure.unreadable }
            defer { GrafttyPOSIX.close(fs) }
            let fd = GrafttyPOSIX.openBeneath(directoryFD: fs, relativePath: String(physical.path.dropFirst()))
            guard fd >= 0 else { throw Failure.unreadable }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
                GrafttyPOSIX.close(fd)
                throw Failure.unreadable
            }
            directory = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            prefix = physical.path + "/"
            excluded = (privateDirectories + [AppState.defaultDirectory,
                        HostConfiguration.defaultStateDirectory(),
                        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")])
                .map { ((try? Self.physical($0)) ?? $0.standardizedFileURL).path.lowercased() + "/" }
        }

        private static func physical(_ url: URL) throws -> URL {
            guard let path = realpath(url.path, nil) else { throw Failure.unreadable }
            defer { free(path) }
            return URL(fileURLWithPath: String(cString: path))
        }

        public func snapshots(_ urls: [URL]) throws -> [Snapshot] {
            try FilePreviewLoader.snapshots(urls) { url in
                if !url.isFileURL { return try Snapshot(webURL: url) }
                guard !url.path.utf8.contains(0) else { throw Failure.unreadable }
                let path = try Self.physical(url).path
                guard path.hasPrefix(prefix), !excluded.contains(where: path.lowercased().hasPrefix) else {
                    throw Failure.outsideWorktree
                }
                let fd = GrafttyPOSIX.openBeneath(directoryFD: directory.fileDescriptor,
                                                  relativePath: String(path.dropFirst(prefix.count)))
                return try FilePreviewLoader.snapshot(url, descriptor: fd, confined: true)
            }
        }
    }

    public static func snapshots(_ urls: [URL]) throws -> [Snapshot] {
        try snapshots(urls, read: snapshot)
    }

    private static func snapshots(_ urls: [URL], read: (URL) throws -> Snapshot) throws -> [Snapshot] {
        guard (1...maximumFiles).contains(urls.count) else { throw Failure.invalidCollection }
        var total = 0
        return try urls.map { url in
            let snapshot = try read(url)
            total += snapshot.bytes.count
            guard total <= maximumTotalBytes else { throw Failure.tooLarge }
            return snapshot
        }
    }

    /// Shares the bounded, nonblocking regular-file read with graftty open.
    public static func snapshot(_ url: URL) throws -> Snapshot {
        guard url.isFileURL else { throw Failure.unreadable }
        let fd = GrafttyPOSIX.open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        return try snapshot(url, descriptor: fd, confined: false)
    }

    private static func snapshot(_ url: URL, descriptor fd: Int32, confined: Bool) throws -> Snapshot {
        guard fd >= 0 else { throw Failure.unreadable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        return try snapshot(handle, filename: url.lastPathComponent, confined: confined)
    }

    static func snapshot(_ handle: FileHandle, filename: String, confined: Bool = false) throws -> Snapshot {
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              !confined || info.st_nlink == 1 else { throw Failure.unreadable }
        guard info.st_size <= RemoteOpenOffer.maxBytes else { throw Failure.tooLarge }
        let bytes = try handle.read(upToCount: RemoteOpenOffer.maxBytes + 1) ?? Data()
        guard bytes.count <= RemoteOpenOffer.maxBytes else { throw Failure.tooLarge }
        return Snapshot(filename: filename, bytes: bytes, executable: info.st_mode & 0o111 != 0)
    }
}
