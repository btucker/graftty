import Foundation
import Logging
import MCP

/// Drops `capabilities.experimental` from a client's initialize request before
/// the pinned swift-sdk decodes it.
///
/// That SDK types the field as `[String: String]`, but MCP allows any object.
/// Codex sends object values, so the SDK rejected its handshake and Codex got
/// no Graftty tools. Graftty reads no experimental capability. Remove this
/// wrapper once the pinned SDK includes the fix for
/// modelcontextprotocol/swift-sdk#287.
actor MCPInitializeCompatibilityTransport: Transport {
    nonisolated let logger = StdioTransport().logger
    private let base: any Transport

    init(_ base: any Transport) {
        self.base = base
    }

    func connect() async throws { try await base.connect() }
    func disconnect() async { await base.disconnect() }
    func send(_ data: Data) async throws { try await base.send(data) }

    func receive() -> AsyncThrowingStream<Data, Swift.Error> {
        let base = base
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await message in await base.receive() {
                        continuation.yield(Self.withoutExperimentalCapabilities(message))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Returns every message other than an affected initialize request unchanged.
    static func withoutExperimentalCapabilities(_ message: Data) -> Data {
        guard message.range(of: Data(#""experimental""#.utf8)) != nil,
              var request = try? JSONSerialization.jsonObject(with: message) as? [String: Any],
              request["method"] as? String == "initialize",
              var params = request["params"] as? [String: Any],
              var capabilities = params["capabilities"] as? [String: Any],
              capabilities.removeValue(forKey: "experimental") != nil else { return message }
        params["capabilities"] = capabilities
        request["params"] = params
        return (try? JSONSerialization.data(withJSONObject: request)) ?? message
    }
}
