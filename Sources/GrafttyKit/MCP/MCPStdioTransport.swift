import Foundation
import Logging
import MCP

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#elseif canImport(Musl)
    import Musl
#endif

/// @spec AGENT-6.326
/// Newline-delimited MCP stdio transport that works whether standard input and
/// output are pipes or Unix sockets.
///
/// Replaces the pinned swift-sdk `StdioTransport`, whose `connect()` traps on
/// Darwin when a descriptor is a socket: it converts the socket's `st_dev`
/// of `-1` to `UInt64`. Claude Code launches stdio MCP servers on a
/// socketpair. This transport leaves descriptor flags untouched. It reads with
/// blocking `read(2)` on a dedicated thread and writes with blocking `write(2)`.
public actor MCPStdioTransport: Transport {
    public nonisolated let logger = StdioTransport().logger
    private let input: Int32
    private let output: Int32
    private let messages = AsyncThrowingStream<Data, Swift.Error>.makeStream()
    private var isConnected = false

    public init(input: Int32 = STDIN_FILENO, output: Int32 = STDOUT_FILENO) {
        self.input = input
        self.output = output
    }

    public func connect() async throws {
        guard !isConnected else { return }
        isConnected = true
        let input = input, continuation = messages.continuation
        Thread.detachNewThread {
            Self.readLines(from: input, into: continuation)
        }
    }

    /// Ends the receive stream. A reader blocked in `read(2)` exits at the
    /// peer's EOF or with the process.
    public func disconnect() async {
        isConnected = false
        messages.continuation.finish()
    }

    public func send(_ data: Data) async throws {
        guard isConnected else { throw MCPError.transportError(POSIXError(.ENOTCONN)) }
        var line = data
        line.append(UInt8(ascii: "\n"))
        try line.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(output, buffer.baseAddress! + offset, buffer.count - offset)
                if written >= 0 {
                    offset += written
                } else if errno == EINTR {
                    continue
                } else if errno == EAGAIN || errno == EWOULDBLOCK {
                    Self.waitUntilReady(output, events: Int16(POLLOUT))
                } else {
                    throw MCPError.transportError(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
                }
            }
        }
    }

    public nonisolated func receive() -> AsyncThrowingStream<Data, Swift.Error> {
        messages.stream
    }

    private static func readLines(
        from fd: Int32,
        into continuation: AsyncThrowingStream<Data, Swift.Error>.Continuation
    ) {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var pending = Data()
        while true {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                pending.append(contentsOf: buffer[..<count])
                while let newline = pending.firstIndex(of: UInt8(ascii: "\n")) {
                    let message = pending[pending.startIndex..<newline]
                    pending = pending[(newline + 1)...]
                    if !message.isEmpty { continuation.yield(Data(message)) }
                }
            } else if count < 0 && errno == EINTR {
                continue
            } else if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                waitUntilReady(fd, events: Int16(POLLIN))
            } else {
                break
            }
        }
        continuation.finish()
    }

    /// Blocks until a descriptor another process left non-blocking is ready.
    private static func waitUntilReady(_ fd: Int32, events: Int16) {
        var descriptor = pollfd(fd: fd, events: events, revents: 0)
        _ = poll(&descriptor, 1, -1)
    }
}
