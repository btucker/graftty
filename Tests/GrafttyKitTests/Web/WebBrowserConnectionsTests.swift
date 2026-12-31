import NIOCore
import NIOEmbedded
import NIOWebSocket
import Testing
@testable import GrafttyKit

struct WebBrowserConnectionsTests {
    @Test func lastDisconnectAndReconnectAreScopedToEachListener() throws {
        let privateWeb = WebBrowserConnections()
        let gateway = WebBrowserConnections()
        let first = EmbeddedChannel()
        let pane = EmbeddedChannel()
        let other = EmbeddedChannel()
        let address = try SocketAddress(ipAddress: "127.0.0.1", port: 443)
        for channel in [first, pane, other] { try channel.connect(to: address).wait() }
        defer { for channel in [first, pane, other] { _ = try? channel.finish(acceptAlreadyClosed: true) } }
        #expect(!privateWeb.isConnected && !gateway.isConnected)
        privateWeb.connected(first)
        privateWeb.connected(pane)
        gateway.connected(other)
        #expect(privateWeb.isConnected && gateway.isConnected)
        try first.close().wait()
        first.embeddedEventLoop.run()
        #expect(privateWeb.isConnected)
        try other.close().wait()
        other.embeddedEventLoop.run()
        #expect(privateWeb.isConnected && !gateway.isConnected)
        try pane.close().wait()
        pane.embeddedEventLoop.run()
        #expect(!privateWeb.isConnected && !gateway.isConnected)
        let reconnect = EmbeddedChannel()
        defer { _ = try? reconnect.finish() }
        try reconnect.connect(to: address).wait()
        gateway.connected(reconnect)
        #expect(gateway.isConnected)
    }

    @Test func missedHeartbeatClearsAbandonedConnections() throws {
        let connections = WebBrowserConnections()
        let channel = EmbeddedChannel()
        defer { _ = try? channel.finish(acceptAlreadyClosed: true) }
        try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 443)).wait()
        try channel.pipeline.syncOperations.addHandler(WebBrowserHeartbeat(approval: nil, presenceOnly: true))
        connections.connected(channel)
        channel.embeddedEventLoop.advanceTime(by: .seconds(20))
        #expect(try channel.readOutbound(as: WebSocketFrame.self)?.opcode == .ping)
        try channel.writeInbound(WebSocketFrame(fin: true, opcode: .pong, data: ByteBuffer()))
        channel.embeddedEventLoop.advanceTime(by: .seconds(20))
        #expect(connections.isConnected)
        channel.embeddedEventLoop.advanceTime(by: .seconds(20))
        #expect(!connections.isConnected)
    }
}
