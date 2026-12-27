#if os(macOS)
import Foundation

/// A lasting connection to the registered Codex app-server socket.
final class CodexAppServerSocketTransport: CodexChatTransport, @unchecked Sendable {
    private let connection: CodexAppServerWebSocketConnection
    private let sendQueue = DispatchQueue(label: "graftty.codex-chat.send")
    private let stream: AsyncThrowingStream<String, Error>
    private let continuation: AsyncThrowingStream<String, Error>.Continuation
    private let sendTimeout: TimeInterval
    private let server: (pid: Int32, start: Int64)?

    var serverIsRunning: Bool {
        guard let server else { return false }
        return ProcessIdentityReader.startTimeMicroseconds(ofPID: server.pid) == server.start
    }

    init(socketPath: String, timeout: TimeInterval = 5) throws {
        sendTimeout = timeout
        let deadline = Date().addingTimeInterval(timeout)
        connection = try CodexAppServerWebSocketConnection(socketPath: socketPath, deadline: deadline)
        try connection.performHandshake(deadline: deadline)
        server = connection.peerProcessID.flatMap { pid in
            ProcessIdentityReader.startTimeMicroseconds(ofPID: pid).map { (pid, $0) }
        }
        (stream, continuation) = AsyncThrowingStream<String, Error>.makeStream()
        let reader = Thread { [connection, continuation] in
            do {
                while true {
                    continuation.yield(try connection.readText(deadline: .distantFuture))
                }
            } catch {
                continuation.finish(throwing: error)
            }
        }
        reader.name = "graftty.codex-chat.read"
        reader.start()
    }

    func send(_ text: String) async throws {
        try await withCheckedThrowingContinuation { (resume: CheckedContinuation<Void, Error>) in
            sendQueue.async { [connection, sendTimeout] in
                resume.resume(with: Result {
                    try connection.sendText(text, deadline: Date().addingTimeInterval(sendTimeout))
                })
            }
        }
    }

    func messages() -> AsyncThrowingStream<String, Error> { stream }

    func close() async { connection.disconnect() }

    deinit { connection.disconnect() }
}
#endif
