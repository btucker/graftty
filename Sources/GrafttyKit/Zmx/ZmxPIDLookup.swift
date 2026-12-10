import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Recovers the inner-shell PID for a zmx session by parsing its
/// daemon log. The zmx daemon writes one
///
///     [<ts>] [info] (default): pty spawned session=<name> pid=<N>
///
/// line per spawn to `<ZMX_DIR>/logs/<session>.log`; the most recent
/// match is the live PID. Backs the right-click "Move to current
/// worktree" menu (PWD-1.1), which needs the inner-shell PID to ask
/// the kernel for its cwd.
public enum ZmxPIDLookup {

    public static func shellPID(
        fromLogContents contents: String,
        sessionName: String
    ) -> Int32? {
        // Reverse order → first match is newest spawn.
        for line in contents.split(separator: "\n", omittingEmptySubsequences: true).reversed() {
            guard line.contains("pty spawned"),
                  line.contains("session=\(sessionName)"),
                  let pid = parsePID(from: line)
            else { continue }
            return pid
        }
        return nil
    }

    /// Nil on missing/unreadable log — caller skips the poll for that pane.
    ///
    /// zmx rotates each session's `<session>.log` to `<session>.log.old`
    /// once it reaches its size threshold (~5MB). The `pty spawned` line
    /// that `shellPID(fromLogContents:sessionName:)` parses can therefore
    /// live in the rotated file while the post-rotation `.log` is still
    /// too fresh to contain one. We look in the current log first (so a
    /// post-rotation respawn supersedes stale PIDs in `.log.old`) and
    /// fall back to the rotated file only when the current log has no
    /// matching line — otherwise the PID-based cwd lookup (PWD-1.1)
    /// stays silent for the remaining lifetime of every long-lived
    /// session, which is exactly how this bug manifested in practice.
    public static func shellPID(logFile: URL, sessionName: String) -> Int32? {
        if let contents = try? String(contentsOf: logFile, encoding: .utf8),
           let pid = shellPID(fromLogContents: contents, sessionName: sessionName) {
            return pid
        }
        let rotated = rotatedLogURL(for: logFile)
        guard let contents = try? String(contentsOf: rotated, encoding: .utf8) else {
            return nil
        }
        return shellPID(fromLogContents: contents, sessionName: sessionName)
    }

    /// Compute the rotated sibling path (`<name>.log` → `<name>.log.old`).
    /// Extracted so the fallback path is testable without hardcoding the
    /// suffix at the call site.
    static func rotatedLogURL(for logFile: URL) -> URL {
        logFile.deletingLastPathComponent()
            .appendingPathComponent(logFile.lastPathComponent + ".old")
    }

    private static func parsePID<S: StringProtocol>(from line: S) -> Int32? {
        guard let range = line.range(of: "pid=") else { return nil }
        let digits = line[range.upperBound...].prefix(while: \.isNumber)
        return Int32(digits)
    }

    /// Caches parsed shell PIDs keyed by session name and opened file identity
    /// (`fstat`) so periodic polls avoid re-reading multi-megabyte daemon logs.
    /// Only complete newline-terminated lines advance `scannedOffset`, so a
    /// partial write straddling a poll boundary is re-read cleanly on the next poll.
    final class LogPIDCache: @unchecked Sendable {
        private struct Entry {
            let device: UInt64
            let inode: UInt64
            let size: Int64
            let scannedOffset: Int64
            let mtimeSeconds: Int
            let mtimeNanoseconds: Int
            let pid: Int32?
        }

        private let lock = NSLock()
        private var entries: [String: Entry] = [:]
        private var fullReads = 0

        var fullReadCountForTesting: Int { lock.withLock { fullReads } }

        func shellPID(logFile: URL, sessionName: String) -> Int32? {
            let fd = GrafttyPOSIX.open(logFile.path, O_RDONLY | O_CLOEXEC)
            guard fd >= 0 else {
                lock.withLock { _ = entries.removeValue(forKey: sessionName) }
                return ZmxPIDLookup.shellPID(logFile: logFile, sessionName: sessionName)
            }
            defer { _ = GrafttyPOSIX.close(fd) }
            guard let identity = Self.fileIdentity(fd: fd) else {
                lock.withLock { _ = entries.removeValue(forKey: sessionName) }
                return ZmxPIDLookup.shellPID(logFile: logFile, sessionName: sessionName)
            }

            let cached = lock.withLock { entries[sessionName] }
            if let cached, cached.device == identity.device, cached.inode == identity.inode {
                if cached.size == identity.size,
                   cached.mtimeSeconds == identity.mtimeSeconds,
                   cached.mtimeNanoseconds == identity.mtimeNanoseconds {
                    return cached.pid
                }
                if identity.size >= cached.scannedOffset,
                   let data = Self.readBytes(fd: fd, fromOffset: cached.scannedOffset) {
                    let (completeText, consumedBytes) = Self.completeLinesPrefix(of: data)
                    let fullText = String(decoding: data, as: UTF8.self)
                    let updatedPID = ZmxPIDLookup.shellPID(fromLogContents: completeText, sessionName: sessionName)
                        ?? ZmxPIDLookup.shellPID(fromLogContents: fullText, sessionName: sessionName)
                        ?? cached.pid
                    let nextScanned = cached.scannedOffset + Int64(consumedBytes)
                    let finalSize = cached.scannedOffset + Int64(data.count)
                    let next = Entry(device: identity.device, inode: identity.inode,
                                     size: max(identity.size, finalSize),
                                     scannedOffset: nextScanned,
                                     mtimeSeconds: identity.mtimeSeconds, mtimeNanoseconds: identity.mtimeNanoseconds,
                                     pid: updatedPID)
                    lock.withLock { entries[sessionName] = next }
                    return updatedPID
                }
            }

            lock.withLock { fullReads += 1 }
            guard let data = Self.readBytes(fd: fd, fromOffset: 0) else {
                return ZmxPIDLookup.shellPID(logFile: logFile, sessionName: sessionName)
            }
            let (_, consumedBytes) = Self.completeLinesPrefix(of: data)
            let contents = String(decoding: data, as: UTF8.self)
            var pid = ZmxPIDLookup.shellPID(fromLogContents: contents, sessionName: sessionName)
            if pid == nil {
                let rotated = ZmxPIDLookup.rotatedLogURL(for: logFile)
                if let rotatedContents = try? String(contentsOf: rotated, encoding: .utf8) {
                    pid = ZmxPIDLookup.shellPID(fromLogContents: rotatedContents, sessionName: sessionName)
                }
            }
            let next = Entry(device: identity.device, inode: identity.inode,
                             size: max(identity.size, Int64(data.count)),
                             scannedOffset: Int64(consumedBytes),
                             mtimeSeconds: identity.mtimeSeconds, mtimeNanoseconds: identity.mtimeNanoseconds,
                             pid: pid)
            lock.withLock { entries[sessionName] = next }
            return pid
        }

        func retain(sessions: Set<String>) {
            lock.withLock {
                entries = entries.filter { sessions.contains($0.key) }
            }
        }

        func removeAll() {
            lock.withLock { entries.removeAll() }
        }

        private struct FileIdentity {
            let device: UInt64
            let inode: UInt64
            let size: Int64
            let mtimeSeconds: Int
            let mtimeNanoseconds: Int
        }

        private static func fileIdentity(fd: Int32) -> FileIdentity? {
            var info = stat()
            guard fstat(fd, &info) == 0 else { return nil }
            #if canImport(Darwin)
            let mtime = info.st_mtimespec
            #else
            let mtime = info.st_mtim
            #endif
            return FileIdentity(device: UInt64(info.st_dev), inode: UInt64(info.st_ino),
                                size: Int64(info.st_size),
                                mtimeSeconds: Int(mtime.tv_sec), mtimeNanoseconds: Int(mtime.tv_nsec))
        }

        private static func readBytes(fd: Int32, fromOffset offset: Int64) -> Data? {
            guard offset >= 0, lseek(fd, off_t(offset), SEEK_SET) == off_t(offset) else { return nil }
            var result = Data()
            var buffer = [UInt8](repeating: 0, count: 16_384)
            while true {
                let n = buffer.withUnsafeMutableBytes { GrafttyPOSIX.read(fd, $0.baseAddress, $0.count) }
                if n < 0 {
                    if errno == EINTR { continue }
                    return nil
                }
                if n == 0 { break }
                result.append(contentsOf: buffer[0..<n])
            }
            return result
        }

        private static func completeLinesPrefix(of data: Data) -> (String, Int) {
            guard let lastNewline = data.lastIndex(of: 0x0A) else { return ("", 0) }
            let end = data.distance(from: data.startIndex, to: lastNewline) + 1
            return (String(decoding: data.prefix(end), as: UTF8.self), end)
        }
    }
}
