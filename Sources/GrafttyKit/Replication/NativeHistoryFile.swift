import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// File descriptors anchor every lookup below a host-owned provider or replica root.
enum NativeHistoryFile {
    private static func parent(_ url: URL, root: URL, creating: Bool) throws -> FileHandle {
        let prefix = root.standardizedFileURL.path + "/"
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(prefix) else { throw CocoaError(.fileReadInvalidFileName) }
        if creating {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
        var directory = open(root.path, flags)
        guard directory >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        for component in path.dropFirst(prefix.count).split(separator: "/").dropLast() {
            if creating, mkdirat(directory, String(component), 0o700) != 0, errno != EEXIST {
                let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                GrafttyPOSIX.close(directory); throw error
            }
            let next = openat(directory, String(component), flags)
            let error = errno
            GrafttyPOSIX.close(directory)
            guard next >= 0 else { throw POSIXError(.init(rawValue: error) ?? .EIO) }
            directory = next
        }
        return FileHandle(fileDescriptor: directory, closeOnDealloc: true)
    }

    /// List through the opened directory so a renamed or substituted parent cannot redirect enumeration.
    static func entries(in url: URL, under root: URL) throws -> [URL] {
        let handle: FileHandle
        do {
            handle = try parent(url.appendingPathComponent(".entry"), root: root, creating: false)
        } catch let error as POSIXError where error.code == .ENOENT {
            return []
        }
        defer { try? handle.close() }
        let fd = dup(handle.fileDescriptor)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        guard let directory = fdopendir(fd) else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            GrafttyPOSIX.close(fd)
            throw error
        }
        defer { closedir(directory) }
        var entries = [URL]()
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                guard errno == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                return entries.sorted { $0.lastPathComponent < $1.lastPathComponent }
            }
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { buffer in
                String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
            }
            if name != ".", name != ".." { entries.append(url.appendingPathComponent(name)) }
        }
    }

    static func openLog(_ url: URL, under root: URL) throws -> (FileHandle, TeamFileSignature) {
        let parent = try parent(url, root: root, creating: false)
        defer { try? parent.close() }
        var before = stat()
        guard fstatat(parent.fileDescriptor, url.lastPathComponent, &before, AT_SYMLINK_NOFOLLOW) == 0,
              MaterializedFilesystemEntry.isRegularFile(before), before.st_nlink == 1 else {
            throw LinuxHostSetupError.invalidPlan("The native history must be a regular file with a single link.")
        }
        let fd = GrafttyPOSIX.openBeneath(directoryFD: parent.fileDescriptor, relativePath: url.lastPathComponent)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, MaterializedFilesystemEntry.isRegularFile(info), info.st_nlink == 1,
              info.st_ino == before.st_ino, info.st_dev == before.st_dev else {
            throw LinuxHostSetupError.invalidPlan("The native history is not a regular file with a single link.")
        }
        return (file, TeamFileSignature(info))
    }

    static func signature(_ url: URL, under root: URL) throws -> TeamFileSignature {
        let (file, signature) = try openLog(url, under: root)
        try file.close()
        return signature
    }

    static func read(_ url: URL, under root: URL, limit: Int = NativeConversationStore.limit) throws -> Data {
        try capture(url, under: root, limit: limit).0
    }

    static func capture(_ url: URL, under root: URL, limit: Int) throws -> (Data, TeamFileSignature) {
        let (file, signature) = try openLog(url, under: root)
        defer { try? file.close() }
        guard signature.size > 0, signature.size <= limit else {
            throw LinuxHostSetupError.invalidPlan("The native history is empty or exceeds 128 MiB.")
        }
        let data = try file.read(upToCount: Int(signature.size)) ?? Data()
        var after = stat()
        guard data.count == signature.size, fstat(file.fileDescriptor, &after) == 0, TeamFileSignature(after) == signature,
              try Self.signature(url, under: root) == signature else {
            throw LinuxHostSetupError.invalidPlan("The native history changed during capture. Retry the copy.")
        }
        return (data, signature)
    }

    static func remove(_ url: URL, under root: URL) throws {
        let handle = try parent(url, root: root, creating: false)
        defer { try? handle.close() }
        guard unlinkat(handle.fileDescriptor, url.lastPathComponent, 0) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }

    static func exists(_ url: URL, under root: URL) throws -> Bool {
        let handle: FileHandle
        do { handle = try parent(url, root: root, creating: false) }
        catch let error as POSIXError where error.code == .ENOENT { return false }
        defer { try? handle.close() }
        var info = stat()
        if fstatat(handle.fileDescriptor, url.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return false }
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        return true
    }

    static func publish(_ bytes: Data, at url: URL, under root: URL, repairReplica: Bool = false, replacing expected: TeamFileSignature? = nil) throws {
        let parent = try parent(url, root: root, creating: true)
        defer { try? parent.close() }
        let dir = parent.fileDescriptor
        let temporary = ".migration-" + UUID().uuidString
        let fd = openat(dir, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { _ = unlinkat(dir, temporary, 0) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try file.write(contentsOf: bytes)
        try file.synchronize()
        try file.close()
        if let expected {
            var current = stat()
            guard fstatat(dir, url.lastPathComponent, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  MaterializedFilesystemEntry.isRegularFile(current), current.st_nlink == 1, TeamFileSignature(current) == expected else {
                throw LinuxHostSetupError.invalidPlan("The destination conversation changed during handoff. Both copies were preserved.")
            }
            guard renameat(dir, temporary, dir, url.lastPathComponent) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            return
        }
        if linkat(dir, temporary, dir, url.lastPathComponent, 0) == 0 { return }
        guard errno == EEXIST else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        if (try? read(url, under: root)) == bytes { return }
        // Only a digest-addressed replica with newly verified bytes can be repaired.
        // Native runtime files may have a newer writer and are always kept on conflict.
        var info = stat()
        guard repairReplica, fstatat(dir, url.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0,
              MaterializedFilesystemEntry.isRegularFile(info), info.st_nlink == 1 else {
            throw LinuxHostSetupError.invalidPlan("The destination already has a different history. Both copies were preserved.")
        }
        guard renameat(dir, temporary, dir, url.lastPathComponent) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
    }
}
