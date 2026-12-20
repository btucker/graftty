import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Calls on an `agy` language server. Bodies are JSON objects as bytes, so
/// they cross actors as plain `Data`.
protocol AntigravityRPC: Sendable {
    func call(_ method: String, _ body: Data) async throws -> Data
    /// A server-streaming call. Each element is one message's JSON. The
    /// stream finishes when the server ends it and throws on a stream error.
    func stream(_ method: String, _ body: Data) -> AsyncThrowingStream<Data, Error>
}

extension AntigravityRPC {
    func call(_ method: String, _ body: [String: Any]) async throws -> [String: Any] {
        let reply = try await call(method, try JSONSerialization.data(withJSONObject: body))
        guard let object = try JSONSerialization.jsonObject(with: reply) as? [String: Any] else {
            throw AntigravityAgentClientError.invalidResponse
        }
        return object
    }
}

enum AntigravityRPCError: Error, Equatable {
    case streamEnded(String)
}

/// Reaches the Connect-RPC server an `agy` process runs on a loopback port.
final class AntigravityHTTPRPC: AntigravityRPC {
    let port: Int
    let token: String
    let pid: Int32
    let processStart: Int64
    private let session = AntigravityAgentClient.loopbackSession(resourceTimeout: 24 * 60 * 60)

    init(port: Int, token: String, pid: Int32, processStart: Int64) {
        self.port = port
        self.token = token
        self.pid = pid
        self.processStart = processStart
    }

    deinit { session.invalidateAndCancel() }

    func call(_ method: String, _ body: Data) async throws -> Data {
        var request = try request(method, contentType: "application/json")
        request.timeoutInterval = 15
        request.httpBody = body
        try verifyServer()
        let (data, response) = try await session.data(for: request)
        try Self.validate(response, body: data)
        return data
    }

    func stream(_ method: String, _ body: Data) -> AsyncThrowingStream<Data, Error> {
        let request: URLRequest
        do {
            var streaming = try self.request(method, contentType: "application/connect+json")
            streaming.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
            // A followed conversation can stay quiet for a long time.
            streaming.timeoutInterval = 24 * 60 * 60
            streaming.httpBody = ConnectEnvelope.encode(body)
            request = streaming
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
        return AsyncThrowingStream { continuation in
            let delegate = ConnectStreamDelegate(continuation: continuation)
            // The attention monitor returns only the stream. Keep its temporary
            // client alive through verification, then the delegate owns the session.
            let startTask = Task.detached(priority: .utility) {
                do {
                    try self.verifyServer()
                    guard !Task.isCancelled else {
                        delegate.cancel()
                        return
                    }
                    delegate.start(request: request)
                } catch {
                    delegate.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                startTask.cancel()
                delegate.cancel()
            }
        }
    }

    private func request(_ method: String, contentType: String) throws -> URLRequest {
        #if os(Linux)
        guard AntigravityAgentClient.permitsDirectLoopback(environment: ProcessInfo.processInfo.environment) else {
            throw AntigravityAgentClientError.invalidResponse
        }
        #endif
        guard let url = URL(string: "http://127.0.0.1:\(port)/\(AntigravityAgentClient.service)/\(method)") else {
            throw AntigravityAgentClientError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(token, forHTTPHeaderField: AntigravityAgentClient.tokenHeader)
        return request
    }

    private static func validate(_ response: URLResponse, body: Data) throws {
        guard let http = response as? HTTPURLResponse else { throw AntigravityAgentClientError.invalidResponse }
        guard http.statusCode == 200 else {
            throw AntigravityAgentClientError.http(
                status: http.statusCode, body: String(String(decoding: body, as: UTF8.self).prefix(200))
            )
        }
    }

    private func verifyServer() throws {
        guard AntigravityServerBinder.ownsLoopbackPort(port, pid: pid, start: processStart) else {
            throw AgentChatHostError.missingCredential
        }
    }
}

/// Chunked Connect-RPC stream reader backed by `URLSessionDataDelegate` so
/// streaming works identically on macOS and Linux (`FoundationNetworking`).
private final class ConnectStreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private var decoder = ConnectEnvelope.Decoder()
    private var session: URLSession?
    private var dataTask: URLSessionDataTask?
    private var checkedStatus = false
    private var finished = false

    init(continuation: AsyncThrowingStream<Data, Error>.Continuation) {
        self.continuation = continuation
    }

    func start(request: URLRequest) {
        let taskToResume: URLSessionDataTask? = lock.withLock {
            guard !finished else { return nil }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.connectionProxyDictionary = [:]
            configuration.timeoutIntervalForResource = 24 * 60 * 60
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
            let task = session.dataTask(with: request)
            self.session = session
            self.dataTask = task
            return task
        }
        taskToResume?.resume()
    }

    func cancel() {
        let (task, session): (URLSessionDataTask?, URLSession?) = lock.withLock {
            finished = true
            let pair = (dataTask, self.session)
            dataTask = nil
            self.session = nil
            return pair
        }
        task?.cancel()
        session?.invalidateAndCancel()
    }

    func finish(throwing error: Error? = nil) {
        let (shouldFinish, task, session): (Bool, URLSessionDataTask?, URLSession?) = lock.withLock {
            guard !finished else { return (false, nil, nil) }
            finished = true
            let pair = (dataTask, self.session)
            dataTask = nil
            self.session = nil
            return (true, pair.0, pair.1)
        }
        guard shouldFinish else { return }
        if let error {
            continuation.finish(throwing: error)
        } else {
            continuation.finish()
        }
        task?.cancel()
        session?.invalidateAndCancel()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        enum Action {
            case ignore
            case fail(Error)
            case emit([Data], end: (Bool, String?))
        }
        let action: Action = lock.withLock {
            guard !finished else { return .ignore }
            if !checkedStatus {
                checkedStatus = true
                if let http = dataTask.response as? HTTPURLResponse, http.statusCode != 200 {
                    return .fail(AntigravityAgentClientError.http(
                        status: http.statusCode,
                        body: String(String(decoding: data, as: UTF8.self).prefix(200))
                    ))
                }
            }
            var messages: [Data] = []
            for frame in decoder.feed(data) {
                switch frame {
                case .message(let json):
                    messages.append(json)
                case .end(let error):
                    return .emit(messages, end: (true, error))
                }
            }
            return .emit(messages, end: (false, nil))
        }
        switch action {
        case .ignore:
            return
        case .fail(let error):
            finish(throwing: error)
        case .emit(let messages, let end):
            for message in messages {
                continuation.yield(message)
            }
            if end.0 {
                finish(throwing: end.1.map(AntigravityRPCError.streamEnded))
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let httpError: Error? = lock.withLock {
            guard !finished else { return nil }
            if !checkedStatus {
                checkedStatus = true
                if let http = task.response as? HTTPURLResponse, http.statusCode != 200 {
                    return AntigravityAgentClientError.http(status: http.statusCode, body: "")
                }
            }
            return nil
        }
        finish(throwing: httpError ?? error)
    }
}
