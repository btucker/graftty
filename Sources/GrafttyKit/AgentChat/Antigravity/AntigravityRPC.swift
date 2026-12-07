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

#if os(macOS)
/// Reaches the Connect-RPC server an `agy` process runs on a loopback port.
struct AntigravityHTTPRPC: AntigravityRPC {
    let port: Int
    let token: String

    func call(_ method: String, _ body: Data) async throws -> Data {
        var request = try request(method, contentType: "application/json")
        request.timeoutInterval = 15
        request.httpBody = body
        let (data, response) = try await Self.session.data(for: request)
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
            let task = Task {
                do {
                    let (bytes, response) = try await Self.session.bytes(for: request)
                    if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                        throw AntigravityAgentClientError.http(status: http.statusCode, body: "")
                    }
                    var decoder = ConnectEnvelope.Decoder()
                    for try await byte in bytes {
                        // URLSession buffers the reads; the decoder keeps a partial frame.
                        for frame in decoder.feed(Data([byte])) {
                            switch frame {
                            case .message(let json): continuation.yield(json)
                            case .end(let error):
                                if let error { throw AntigravityRPCError.streamEnded(error) }
                                continuation.finish()
                                return
                            }
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func request(_ method: String, contentType: String) throws -> URLRequest {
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

    /// No cache, cookies, or proxy: the only peer is a loopback server.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForResource = 24 * 60 * 60
        return URLSession(configuration: configuration)
    }()
}
#endif
