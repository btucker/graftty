import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

enum LocalIPC {
    static func runtimeDirectory(environment: [String: String]) -> URL {
        #if os(Linux)
        let runtime = environment["XDG_RUNTIME_DIR"]
        #else
        let runtime: String? = {
            let size = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
            guard size > 0 else { return nil }
            var buffer = [CChar](repeating: 0, count: size)
            guard confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, size) == size else { return nil }
            return String(cString: buffer)
        }()
        #endif
        if let runtime, runtime.hasPrefix("/"), let fd = try? openOwnedDirectory(URL(fileURLWithPath: runtime).path) {
            close(fd)
            return URL(fileURLWithPath: runtime, isDirectory: true).appendingPathComponent("graftty", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".graftty-runtime", isDirectory: true)
    }

    /// Opens and checks the directory itself so callers can open children
    /// relative to the same directory they verified.
    static func openOwnedDirectory(_ path: String, disallowedMode: mode_t = 0o077) throws -> Int32 {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw POSIXError(.EINVAL) }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw posixError() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & disallowedMode == 0 else {
            close(fd)
            throw POSIXError(.EACCES)
        }
        return fd
    }

    static func readRegularFile(
        directoryFD: Int32,
        name: String,
        limit: Int,
        privateMode: Bool = false
    ) throws -> Data {
        guard !name.utf8.contains(0) else { throw POSIXError(.EINVAL) }
        let fd = GrafttyPOSIX.openBeneath(directoryFD: directoryFD, relativePath: name)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_size >= 0, info.st_size <= limit,
              !privateMode || info.st_mode & 0o077 == 0 else {
            throw POSIXError(.EACCES)
        }
        let result = SocketIO.readCapped(fd: fd, cap: limit)
        if let error = result.readError { throw posixError(error) }
        guard !result.exceededCap else { throw POSIXError(.EFBIG) }
        return result.data
    }

    static func unixAddress(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        let bytes = Array(path.utf8) + [0]
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count <= capacity else {
            throw SocketServerError.socketPathTooLong(bytes: bytes.count - 1, maxBytes: capacity - 1)
        }
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw POSIXError(.EINVAL) }
        address.sun_family = sa_family_t(AF_UNIX)
        #if canImport(Darwin)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        #endif
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return address
    }

    static func makeUnixListener(path: String, backlog: Int32, replaceNonSocket: Bool = false) throws -> Int32 {
        var address = try unixAddress(path)
        let parent = try openOwnedDirectory((path as NSString).deletingLastPathComponent)
        defer { close(parent) }

        let fd = socket(AF_UNIX, GrafttyPOSIX.streamSocket, 0)
        guard fd >= 0 else { throw SocketServerError.socketCreationFailed }
        var bound = false
        do {
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, GrafttyPOSIX.configureNoSigPipe(fd) == 0 else { throw posixError() }
            let flags = fcntl(fd, F_GETFL)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw posixError() }

            let name = (path as NSString).lastPathComponent
            if !replaceNonSocket {
                var existing = stat()
                if fstatat(parent, name, &existing, AT_SYMLINK_NOFOLLOW) == 0,
                   existing.st_mode & S_IFMT != S_IFSOCK {
                    throw POSIXError(.EEXIST)
                }
            }
            if unlinkat(parent, name, 0) != 0, errno != ENOENT { throw posixError() }
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard result == 0 else { throw SocketServerError.bindFailed(errno: errno) }
            bound = true
            guard fchmodat(parent, name, 0o600, AT_SYMLINK_NOFOLLOW) == 0 else { throw posixError() }
            guard listen(fd, backlog) == 0 else { throw SocketServerError.listenFailed(errno: errno) }
            return fd
        } catch {
            close(fd)
            if bound { unlinkat(parent, (path as NSString).lastPathComponent, 0) }
            throw error
        }
    }

    static func posixError(_ code: Int32 = errno) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}
