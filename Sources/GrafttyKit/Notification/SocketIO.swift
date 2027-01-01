import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Loop-and-retry write helper for file descriptors: loops on partial
/// writes, retries on EINTR, throws on other errors.
public enum SocketIO {

    public struct CappedRead: Sendable, Equatable {
        public let data: Data
        public let exceededCap: Bool
        /// The errno from the read that terminated collection, or `nil` when
        /// the peer ended the stream normally. Preserving this distinction
        /// prevents immediate EOF from masquerading as an idle timeout.
        public let readError: Int32?

        public init(
            data: Data,
            exceededCap: Bool,
            readError: Int32? = nil
        ) {
            self.data = data
            self.exceededCap = exceededCap
            self.readError = readError
        }
    }

    public enum WriteError: Error, Equatable {
        case writeFailed(errno: Int32)
    }

    public static func writeAll(
        fd: Int32,
        bytes: UnsafePointer<UInt8>,
        count: Int
    ) throws {
        var offset = 0
        while offset < count {
            let n = GrafttyPOSIX.write(fd, bytes.advanced(by: offset), count - offset)
            if n < 0 {
                if errno == EINTR { continue }
                throw WriteError.writeFailed(errno: errno)
            }
            if n == 0 {
                // Zero without an error is unusual on sockets, but
                // treat as EPIPE-equivalent rather than spinning
                // indefinitely.
                throw WriteError.writeFailed(errno: EPIPE)
            }
            offset += n
        }
    }

    /// Bounds a socket write even when the platform ignores SO_SNDTIMEO.
    /// The time that the machine sleeps doesn't count.
    static func writeAllSocket<C: Clock>(
        fd: Int32, bytes: UnsafePointer<UInt8>, count: Int, within limit: Duration, clock: C = SuspendingClock()
    ) throws where C.Duration == Duration {
        let deadline = clock.now.advanced(by: limit)
        // macOS ignores MSG_DONTWAIT when it sends.
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw WriteError.writeFailed(errno: errno) }
        defer { _ = fcntl(fd, F_SETFL, flags) }
        var offset = 0
        while offset < count {
            guard clock.now < deadline else { throw WriteError.writeFailed(errno: ETIMEDOUT) }
            let sent = GrafttyPOSIX.send(fd, bytes.advanced(by: offset), count - offset, Int32(MSG_DONTWAIT))
            if sent > 0 {
                offset += sent
            } else if sent == 0 {
                throw WriteError.writeFailed(errno: EPIPE)
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                try waitForSocketWrite(fd, deadline: deadline, clock: clock)
            } else if errno != EINTR {
                throw WriteError.writeFailed(errno: errno)
            }
        }
    }

    private static func waitForSocketWrite<C: Clock>(_ fd: Int32, deadline: C.Instant, clock: C) throws where C.Duration == Duration {
        while true {
            let remaining = clock.now.duration(to: deadline)
            guard remaining > .zero else { throw WriteError.writeFailed(errno: ETIMEDOUT) }
            let duration = min(remaining, .seconds(60)).components
            let fractionalMilliseconds = (duration.attoseconds + 999_999_999_999_999) / 1_000_000_000_000_000
            let timeout = Int32(duration.seconds * 1_000 + fractionalMilliseconds)
            var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let result = GrafttyPOSIX.poll(&descriptor, 1, timeout)
            if result > 0 {
                guard descriptor.revents & Int16(POLLOUT) != 0 else { throw WriteError.writeFailed(errno: EPIPE) }
                return
            }
            if result < 0, errno != EINTR { throw WriteError.writeFailed(errno: errno) }
        }
    }

    /// Convenience wrapper that writes the UTF-8 bytes of a `String`
    /// (without a trailing terminator).
    public static func writeAll(fd: Int32, string: String) throws {
        let bytes = Array(string.utf8)
        try bytes.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            try writeAll(fd: fd, bytes: base, count: buf.count)
        }
    }

    /// Read from `fd` until EOF or accumulated bytes reach `cap`.
    /// Never returns more than `cap` bytes. `SO_RCVTIMEO` bounds time
    /// per chunk; `cap` bounds total bytes so a misbehaving or compromised
    /// peer can't OOM the reader by flooding faster than the idle timeout
    /// fires. Call `readCapped` when truncation must be distinguished from
    /// an exact-size response.
    public static func readAll(fd: Int32, cap: Int) -> Data {
        readUpTo(fd: fd, limit: cap).data
    }

    /// Reads at most `cap` bytes into the returned payload, plus one probe
    /// byte used only to distinguish an exact-size response from a response
    /// truncated at the safety limit. This lets callers report a size error
    /// instead of handing partial JSON to a decoder.
    /// `onBlankLine` runs once if a blank line arrives before anything else.
    public static func readCapped(fd: Int32, cap: Int, onBlankLine: (() -> Void)? = nil) -> CappedRead {
        guard cap >= 0 else { return CappedRead(data: Data(), exceededCap: false) }
        let probeLimit = cap == Int.max ? cap : cap + 1
        let read = readUpTo(fd: fd, limit: probeLimit, onBlankLine: onBlankLine)
        var buffer = read.data
        let exceededCap = buffer.count > cap
        if exceededCap {
            buffer.removeSubrange(cap..<buffer.count)
        }
        return CappedRead(
            data: buffer,
            exceededCap: exceededCap,
            readError: read.readError
        )
    }

    private static func readUpTo(
        fd: Int32,
        limit: Int,
        onBlankLine: (() -> Void)? = nil
    ) -> (data: Data, readError: Int32?) {
        guard limit > 0 else { return (Data(), nil) }
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while buffer.count < limit {
            let toRead = min(chunk.count, limit - buffer.count)
            let n = GrafttyPOSIX.read(fd, &chunk, toRead)
            if n < 0 {
                if errno == EINTR { continue }
                return (buffer, errno)
            }
            if n == 0 { break }
            let isFirst = buffer.isEmpty
            buffer.append(contentsOf: chunk[0..<n])
            if isFirst, buffer.allSatisfy({ $0 == UInt8(ascii: "\n") }) { onBlankLine?() }
        }
        return (buffer, nil)
    }
}
