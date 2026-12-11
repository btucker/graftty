import Foundation
import GrafttyProtocol
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public struct HostFileError: LocalizedError {
    public let errorDescription: String?
    public init(_ message: String) { errorDescription = message }
}

/// One instance per SSH subsystem channel, or per CLI invocation for local I/O.
public actor HostFileSessions {
    private final class Destination {
        let directory: FileHandle
        let name: String
        let temporaryName = ".graftty-copy-" + UUID().uuidString
        let handle: FileHandle
        private let original: TeamFileSignature?
        private let finalMode: mode_t
        private var committed = false

        init(path: String, filename: String) throws {
            guard !filename.isEmpty, ![".", ".."].contains(filename),
                  !filename.contains("/"), !filename.utf8.contains(0) else {
                throw HostFileError("Invalid source filename.")
            }
            var info = stat()
            let isDirectory = stat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
            let parent: String
            if isDirectory {
                parent = path
                name = filename
            } else {
                guard !path.hasSuffix("/") else { throw HostFileError("Destination directory does not exist: " + path) }
                parent = (path as NSString).deletingLastPathComponent
                name = (path as NSString).lastPathComponent
            }
            let dir = open(parent, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard dir >= 0 else { throw LocalIPC.posixError() }
            directory = FileHandle(fileDescriptor: dir, closeOnDealloc: true)
            if fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                guard (info.st_mode & S_IFMT) == S_IFREG else {
                    throw HostFileError("Destination must be a regular file or directory.")
                }
                guard faccessat(dir, name, W_OK, 0) == 0 else { throw LocalIPC.posixError() }
                original = TeamFileSignature(info)
                finalMode = info.st_mode & 0o777
            } else {
                guard errno == ENOENT else { throw LocalIPC.posixError() }
                original = nil
                finalMode = 0o600
            }
            let fd = openat(dir, temporaryName, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw LocalIPC.posixError() }
            handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }

        func commit() throws {
            let dir = directory.fileDescriptor
            var current = stat()
            let exists = fstatat(dir, name, &current, AT_SYMLINK_NOFOLLOW) == 0
            guard exists || errno == ENOENT else { throw LocalIPC.posixError() }
            guard (exists ? TeamFileSignature(current) : nil) == original else {
                throw HostFileError("Destination changed during the copy.")
            }
            guard fchmod(handle.fileDescriptor, finalMode) == 0 else { throw LocalIPC.posixError() }
            try handle.close()
            guard renameat(dir, temporaryName, dir, name) == 0 else { throw LocalIPC.posixError() }
            committed = true
        }

        deinit {
            if !committed { _ = unlinkat(directory.fileDescriptor, temporaryName, 0) }
        }
    }

    private enum File {
        case source(FileHandle)
        case destination(Destination)
    }

    private struct Session {
        let file: File
        let size: Int64
        var offset: Int64 = 0
        var lastUsed = ContinuousClock.now
    }

    private var sessions: [UUID: Session] = [:]
    private var expiry: Task<Void, Never>?
    private let baseDirectory: String

    public init(baseDirectory: String = NSHomeDirectory()) { self.baseDirectory = baseDirectory }

    private func path(_ value: String) throws -> String {
        guard !value.isEmpty, !value.utf8.contains(0) else { throw HostFileError("Invalid file path.") }
        return value.hasPrefix("/") ? value : baseDirectory + "/" + value
    }

    private func store(_ file: File, size: Int64) -> UUID {
        let id = UUID()
        sessions[id] = Session(file: file, size: size)
        if expiry == nil {
            expiry = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(60)) } catch { return }
                    guard await self?.expireIdleSessions() == false else { return }
                }
            }
        }
        return id
    }

    private func expireIdleSessions() -> Bool {
        sessions = sessions.filter { $0.value.lastUsed.duration(to: .now) < .seconds(300) }
        if sessions.isEmpty { expiry = nil }
        return sessions.isEmpty
    }

    deinit { expiry?.cancel() }

    public func handle(_ request: HostFileRequest) throws -> HostFileReply {
        switch request {
        case .openSource(let value):
            guard sessions.count < 16 else { throw HostFileError("Too many open file transfers.") }
            let fd = open(try path(value), O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw LocalIPC.posixError() }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw LocalIPC.posixError() }
            guard (info.st_mode & S_IFMT) == S_IFREG else { throw HostFileError("Source must be a regular file.") }
            let size = Int64(info.st_size)
            return .source(store(.source(handle), size: size), size: size)
        case let .openDestination(value, filename, size):
            guard sessions.count < 16, size >= 0 else { throw HostFileError("Invalid size or too many open file transfers.") }
            let destination = try Destination(path: path(value), filename: filename)
            return .destination(store(.destination(destination), size: size))
        case let .read(id, offset):
            guard let session = sessions[id], case .source(let handle) = session.file,
                  offset == session.offset, offset < session.size else { throw invalidSession }
            let count = Int(min(Int64(HostFileRequest.chunkSize), session.size - offset))
            let bytes = try handle.read(upToCount: count) ?? Data()
            guard !bytes.isEmpty else { throw HostFileError("Source was truncated during the copy.") }
            sessions[id]?.offset += Int64(bytes.count)
            sessions[id]?.lastUsed = .now
            return .bytes(bytes)
        case let .append(id, offset, bytes):
            guard let session = sessions[id], case .destination(let destination) = session.file,
                  offset == session.offset, !bytes.isEmpty, bytes.count <= HostFileRequest.chunkSize,
                  Int64(bytes.count) <= session.size - offset else { throw invalidSession }
            do { try destination.handle.write(contentsOf: bytes) } catch { sessions[id] = nil; throw error }
            sessions[id]?.offset += Int64(bytes.count)
            sessions[id]?.lastUsed = .now
            return .ok
        case .commit(let id):
            guard let session = sessions[id], case .destination(let destination) = session.file,
                  session.offset == session.size else { throw invalidSession }
            defer { sessions[id] = nil }
            try destination.commit()
            return .ok
        case .close(let id):
            sessions[id] = nil
            return .ok
        }
    }

    private var invalidSession: HostFileError { HostFileError("File transfer expired or received an invalid chunk.") }
}
