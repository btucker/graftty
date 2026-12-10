import Foundation
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient
import Testing

extension AWSLiveHostTests {
    /// Without a managed profile, a live worker can negotiate the authenticated
    /// MCP channel. The container probe covers discovery and calls with a grant.
    func exerciseMCPReadiness(connection: DirectSSHHostConnection, worker: RemoteMacConnectionSummary.ID) async throws {
        let broker = MCPProxyBroker(peer: worker, authorize: { _, _ in throw MCPProxyError.unauthorized })
        let channel = try await connection.makeMCPControlClient(handler: { await broker.handle($0) }, onClose: { await broker.close() })
        try await channel.open()
        defer { channel.close() }
        let readiness = try await channel.send(MCPProxyControl.ready)
        try #require(readiness == MCPProxyControl.ready)
        if let file = ProcessInfo.processInfo.environment["GRAFTTY_LIVE_AWS_RESULT"] {
            try Data(#"{"authenticatedMCPChannel":"ready"}"#.utf8).write(to: URL(fileURLWithPath: file + ".mcp"))
        }
    }
}
