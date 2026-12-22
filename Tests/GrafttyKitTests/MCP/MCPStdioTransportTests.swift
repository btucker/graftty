import Foundation
import GrafttyKit
import MCP
import Testing

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

@Suite("@spec AGENT-6.326: When an MCP client launches `graftty mcp` or `graftty remote mcp` with a Unix socket as its standard input and output, the application shall serve MCP stdio JSON-RPC over that socket rather than terminate before answering initialize.")
struct MCPStdioTransportTests {
    @Test(.timeLimit(.minutes(1)))
    func initializeRoundTripsOverSocketpair() async throws {
        let (client, server) = try Self.socketPair()
        let transport = MCPStdioTransport(input: server, output: server)
        let mcpServer = GrafttyMCPServer(
            callerIdentity: .capture(environment: [:], workingDirectory: "/repo"),
            dependencies: .init(send: { _ in .ok })
        )
        let serverTask = Task { try await mcpServer.run(transport: transport) }

        let request = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"# + "\n"
        try Self.writeAll(client, Data(request.utf8))

        let line = try Self.readLine(client)
        let reply = try #require(JSONSerialization.jsonObject(with: line) as? [String: Any])
        #expect(reply["id"] as? Int == 1)
        let result = try #require(reply["result"] as? [String: Any])
        let serverInfo = try #require(result["serverInfo"] as? [String: Any])
        #expect(serverInfo["name"] as? String == "graftty")

        // The client hanging up ends the server, and only then is the server end closed.
        close(client)
        try await serverTask.value
        close(server)
    }

    @Test(.timeLimit(.minutes(1)))
    func peerCloseEndsTheReceiveStream() async throws {
        let (client, server) = try Self.socketPair()
        defer { close(server) }
        let transport = MCPStdioTransport(input: server, output: server)
        try await transport.connect()

        try Self.writeAll(client, Data("{\"a\":1}\n{\"b\":2}".utf8))
        close(client)

        var messages: [String] = []
        for try await message in transport.receive() {
            messages.append(String(decoding: message, as: UTF8.self))
        }
        #expect(messages == ["{\"a\":1}"])
        await transport.disconnect()
    }

    private static func socketPair() throws -> (Int32, Int32) {
        var fds: [Int32] = [0, 0]
        #if canImport(Glibc)
            let type = Int32(SOCK_STREAM.rawValue)
        #else
            let type = SOCK_STREAM
        #endif
        guard socketpair(AF_UNIX, type, 0, &fds) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        return (fds[0], fds[1])
    }

    private static func writeAll(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                guard written > 0 else { throw POSIXError(.EIO) }
                offset += written
            }
        }
    }

    private static func readLine(_ fd: Int32) throws -> Data {
        var line = Data()
        var byte: UInt8 = 0
        while read(fd, &byte, 1) == 1 {
            if byte == UInt8(ascii: "\n") { return line }
            line.append(byte)
        }
        throw POSIXError(.EIO)
    }
}
