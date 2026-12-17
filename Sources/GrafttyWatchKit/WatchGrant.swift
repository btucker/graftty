#if canImport(CryptoKit)
import CryptoKit
import Foundation

/// Shared only via the paired management channel and an interactive WCSession
/// message. Neither the HTTPS proxy nor a saved inbox needs the grant key.
public struct WatchGrant: Codable, Equatable, Sendable {
    public let hostID: UUID
    public let id: UUID
    public var label: String
    public var enrolledAt: Date = .now
    public let endpoint: URL
    public let expires: Date
    /// Random gateway lookup token, generated independently of the payload key.
    public let route: String?
    private let secret: Data

    public init(hostID: UUID, endpoint: URL, relayed: Bool = false) {
        self.hostID = hostID
        self.id = UUID()
        self.endpoint = endpoint
        route = relayed ? SymmetricKey(size: .bits256).withUnsafeBytes {
            $0.map { String(format: "%02x", $0) }.joined()
        } : nil
        label = endpoint.host ?? "Mac"
        expires = Date.now.addingTimeInterval(24 * 3600)
        secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    public static func validEndpoint(_ url: URL) -> Bool {
        url.scheme == "https" && url.host?.isEmpty == false && url.user == nil && url.password == nil
            && url.query == nil && url.fragment == nil && url.path == "/watch/v1"
    }

    public var usable: Bool { expires > .now && secret.count == 32 && Self.validEndpoint(endpoint) }

    private struct Call: Codable {
        let id: UUID
        let sent: Date
        let request: WatchRequest
    }

    private var key: SymmetricKey { SymmetricKey(data: secret) }
    private var context: String { "graftty.watch.v1.\(id).\(hostID)" + (route.map { ".\($0)" } ?? "") }

    public func seal(_ request: WatchRequest) throws -> (id: UUID, body: Data) {
        guard usable else { throw URLError(.userAuthenticationRequired) }
        _ = try request.encodedForTransfer()
        let call = Call(id: UUID(), sent: .now, request: request)
        let box = try ChaChaPoly.seal(JSONEncoder().encode(call), using: key, authenticating: Data(context.utf8))
        return (call.id, box.combined)
    }

    public func open(_ body: Data, now: Date = .now) throws -> (id: UUID, request: WatchRequest) {
        guard usable, body.count <= 61_000 else { throw URLError(.badServerResponse) }
        let bytes = try ChaChaPoly.open(.init(combined: body), using: key, authenticating: Data(context.utf8))
        let call = try JSONDecoder().decode(Call.self, from: bytes)
        guard abs(call.sent.timeIntervalSince(now)) <= 60 else { throw URLError(.timedOut) }
        _ = try call.request.encodedForTransfer()
        return (call.id, call.request)
    }

    public func reply(_ response: WatchResponse, to requestID: UUID) throws -> Data {
        try ChaChaPoly.seal(JSONEncoder().encode(response), using: key,
                            authenticating: Data("\(context).reply.\(requestID)".utf8)).combined
    }

    public func response(_ data: Data, for requestID: UUID) throws -> WatchResponse {
        let plaintext = try ChaChaPoly.open(.init(combined: data), using: key,
                                           authenticating: Data("\(context).reply.\(requestID)".utf8))
        return try JSONDecoder().decode(WatchResponse.self, from: plaintext)
    }
}

private final class NoWatchRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

extension WatchGrant {
    func post(_ request: WatchRequest) throws -> (id: UUID, request: URLRequest) {
        let call = try seal(request)
        var post = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        post.httpMethod = "POST"
        post.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        post.setValue(id.uuidString, forHTTPHeaderField: "X-Graftty-Grant")
        post.setValue(route, forHTTPHeaderField: "X-Graftty-Route")
        post.httpBody = call.body
        return (call.id, post)
    }

    public func send(_ request: WatchRequest) async throws -> WatchResponse {
        let call = try post(request)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 15
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration, delegate: NoWatchRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: call.request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if http.statusCode == 403 { throw URLError(.userAuthenticationRequired) }
        guard http.statusCode == 200 else { throw URLError(.badServerResponse) }
        var body = Data()
        for try await byte in bytes {
            guard body.count < 160_000 else { throw URLError(.dataLengthExceedsMaximum) }
            body.append(byte)
        }
        return try self.response(body, for: call.id)
    }
}
#endif
