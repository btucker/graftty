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

/// @spec AGENT-6.329
/// Newline-delimited MCP stdio transport that works whether standard input and
/// output are pipes or Unix sockets.
///
/// Replaces the pinned swift-sdk `StdioTransport`, whose `connect()` traps on
/// Darwin when a descriptor is a socket: it converts the socket's `st_dev`
/// of `-1` to `UInt64`. Claude Code launches stdio MCP servers on a
/// socketpair. This transport leaves descriptor flags untouched. It reads with
/// blocking `read(2)` on a dedicated thread. It writes each whole message with
/// blocking `write(2)` on a serial queue, so a client that stops reading holds
/// neither the actor, which `disconnect()` needs, nor a cancelled sender
/// (AGENT-6.330).
public actor MCPStdioTransport: Transport {
    public nonisolated let logger = StdioTransport().logger
    private let input: Int32
    private let output: Int32
    private let messages = AsyncThrowingStream<Data, Swift.Error>.makeStream()
    private let writer = DispatchQueue(label: "com.graftty.mcp-stdio.writer")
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

    /// Ends the receive stream without waiting for queued writes. A reader
    /// blocked in `read(2)` exits at the peer's EOF or with the process.
    public func disconnect() async {
        isConnected = false
        messages.continuation.finish()
    }

    /// Queues the message behind earlier sends and waits for its write. A
    /// cancelled caller returns at once; its write still completes in order.
    public func send(_ data: Data) async throws {
        guard isConnected else { throw MCPError.transportError(POSIXError(.ENOTCONN)) }
        var line = data
        line.append(UInt8(ascii: "\n"))
        let message = line, output = output, outcome = WriteOutcome()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                outcome.wait(with: continuation)
                writer.async { outcome.finish(Result { try Self.writeLine(message, to: output) }) }
            }
        } onCancel: {
            outcome.finish(.failure(CancellationError()))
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

    private static func writeLine(_ line: Data, to fd: Int32) throws {
        try line.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if written >= 0 {
                    offset += written
                } else if errno == EINTR {
                    continue
                } else if errno == EAGAIN || errno == EWOULDBLOCK {
                    waitUntilReady(fd, events: Int16(POLLOUT))
                } else {
                    throw MCPError.transportError(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
                }
            }
        }
    }

    /// Blocks until a descriptor another process left non-blocking is ready.
    private static func waitUntilReady(_ fd: Int32, events: Int16) {
        var descriptor = pollfd(fd: fd, events: events, revents: 0)
        _ = poll(&descriptor, 1, -1)
    }
}

/// Resumes one send exactly once: when its write ends, or as soon as the
/// sender is cancelled.
private final class WriteOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Swift.Error>?
    private var result: Result<Void, Swift.Error>?

    func wait(with continuation: CheckedContinuation<Void, Swift.Error>) {
        let finished: Result<Void, Swift.Error>? = lock.withLock {
            if result == nil { self.continuation = continuation }
            return result
        }
        if let finished { continuation.resume(with: finished) }
    }

    func finish(_ outcome: Result<Void, Swift.Error>) {
        let waiting: CheckedContinuation<Void, Swift.Error>? = lock.withLock {
            guard result == nil else { return nil }
            result = outcome
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(with: outcome)
    }
}
