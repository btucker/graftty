#if os(macOS)
import Darwin
import Foundation

/// One connection to a helper, as lines.
struct HelperLink: Sendable {
    typealias Open = @Sendable () async throws -> HelperLink

    /// Ends when either side closes.
    let lines: AsyncStream<Data>
    let send: @Sendable (Data) -> Void
    let close: @Sendable () -> Void

    init(lines: AsyncStream<Data>, send: @escaping @Sendable (Data) -> Void, close: @escaping @Sendable () -> Void) {
        self.lines = lines
        self.send = send
        self.close = close
    }

    /// Takes over the descriptor.
    init(descriptor: Int32) {
        let (lines, continuation) = AsyncStream<Data>.makeStream()
        let socket = Socket(descriptor, continuation)
        self.init(lines: lines, send: socket.send, close: socket.close)
    }

    static func open(sessionID: String, stateDirectory: URL) async throws -> HelperLink {
        let path = HelperSocket.path(sessionID: sessionID, stateDirectory: stateDirectory)
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { HelperLink(descriptor: try HelperSocketClient.connect(to: path)) })
            }
        }
    }

    /// Reading and writing have a queue each. Otherwise two sides that both send much would wait for each other.
    private final class Socket: @unchecked Sendable {
        private static let sendTimeout = Duration.seconds(5)

        private let descriptor: Int32
        private let reading = DispatchQueue(label: "com.graftty.helper-link.read")
        private let writing = DispatchQueue(label: "com.graftty.helper-link.write")
        private let source: DispatchSourceRead
        private let lines: AsyncStream<Data>.Continuation
        private var pending = Data()
        private var isClosed = false

        init(_ descriptor: Int32, _ lines: AsyncStream<Data>.Continuation) {
            self.descriptor = descriptor
            self.lines = lines
            source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: reading)
            source.setEventHandler { self.read() }
            source.setCancelHandler { [self] in
                source.setEventHandler(handler: nil)
                lines.finish()
                writing.async {
                    self.isClosed = true
                    Darwin.close(descriptor)
                }
            }
            source.resume()
        }

        @Sendable func close() { source.cancel() }

        @Sendable func send(_ line: Data) {
            writing.async { [self] in
                guard !isClosed else { return }
                do {
                    try (line + [10]).withUnsafeBytes { bytes in
                        guard let base = bytes.assumingMemoryBound(to: UInt8.self).baseAddress else { return }
                        try SocketIO.writeAllSocket(fd: descriptor, bytes: base, count: bytes.count, within: Self.sendTimeout)
                    }
                } catch {
                    source.cancel()
                }
            }
        }

        private func read() {
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            let count = Darwin.recv(descriptor, &buffer, buffer.count, 0)
            if count < 0, [EAGAIN, EINTR].contains(errno) { return }
            guard count > 0 else { return source.cancel() }
            var unread = buffer[..<count]
            while let newline = unread.firstIndex(of: 10) {
                lines.yield(pending + unread[..<newline])
                pending = Data()
                unread = unread[(newline + 1)...]
            }
            pending.append(contentsOf: unread)
        }
    }
}
#endif
