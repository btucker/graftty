import Foundation
import GrafttyKit
import GrafttyTestSupport
import MCP
import Testing

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

@Suite("@spec AGENT-6.329: When an MCP client launches `graftty mcp` or `graftty remote mcp` with a Unix socket as its standard input and output, the application shall serve MCP stdio JSON-RPC over that socket rather than terminate before answering initialize.")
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

        let line = try await Self.readLine(client)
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

    fileprivate static func socketPair() throws -> (Int32, Int32) {
        var fds: [Int32] = [0, 0]
        #if canImport(Glibc)
            let type = Int32(SOCK_STREAM.rawValue)
        #else
            let type = SOCK_STREAM
        #endif
        guard socketpair(AF_UNIX, type, 0, &fds) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        return (fds[0], fds[1])
    }

    fileprivate static func writeAll(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                guard written > 0 else { throw POSIXError(.EIO) }
                offset += written
            }
        }
    }

    fileprivate static func readLine(_ fd: Int32) async throws -> Data {
        try await runOnNewThread {
            var line = Data()
            var byte: UInt8 = 0
            while read(fd, &byte, 1) == 1 {
                if byte == UInt8(ascii: "\n") { return line }
                line.append(byte)
            }
            throw POSIXError(.EIO)
        }
    }
}

@Suite("@spec AGENT-6.330: If an MCP client stops reading while `graftty mcp` or `graftty remote mcp bridge` writes a reply, then the application shall finish disconnecting and cancelling that write without waiting for the client to read it.")
struct MCPStdioTransportParkedWriteTests {
    @Test(.timeLimit(.minutes(1)))
    func disconnectAndCancellationDoNotWaitForTheClient() async throws {
        let (client, server) = try MCPStdioTransportTests.socketPair()
        defer { close(client); close(server) }
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let transport = MCPStdioTransport(input: server, output: server)
        try await transport.connect()

        // Far larger than the socket buffers, so the write parks until the client reads.
        let reply = Data(repeating: UInt8(ascii: "x"), count: 4 << 20)
        let send = Task { try await transport.send(reply) }
        let replyStarted = await runOnNewThread {
            var readable = pollfd(fd: client, events: Int16(POLLIN), revents: 0)
            return poll(&readable, 1, 5_000) == 1
        }
        try #require(replyStarted)

        let disconnect = Task { await transport.disconnect() }
        #expect(await Self.finishes(within: .seconds(5)) { await disconnect.value })
        send.cancel()
        #expect(await Self.finishes(within: .seconds(5)) { _ = try? await send.value })

        // Release the parked write by reading it. Closing the client would raise SIGPIPE.
        await runOnNewThread {
            var remaining = reply.count + 1
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while remaining > 0 {
                let count = buffer.withUnsafeMutableBytes { read(client, $0.baseAddress, min($0.count, remaining)) }
                guard count > 0 else { break }
                remaining -= count
            }
        }
        _ = try? await send.value
        await disconnect.value
    }

    /// Reports whether `body` returns within `limit`, without waiting for it afterwards.
    private static func finishes(
        within limit: Duration,
        _ body: @escaping @Sendable () async -> Void
    ) async -> Bool {
        let finished = Finished()
        Task {
            await body()
            finished.set()
        }
        let deadline = ContinuousClock.now + limit
        while !finished.value, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return finished.value
    }

    private final class Finished: @unchecked Sendable {
        private let lock = NSLock()
        private var isSet = false
        var value: Bool { lock.withLock { isSet } }
        func set() { lock.withLock { isSet = true } }
    }
}

@Suite("@spec AGENT-6.387: When an MCP client's initialize request advertises experimental capabilities with structured values, as Codex does, the application shall complete the handshake rather than reject the request.")
struct MCPExperimentalCapabilityTests {
    @Test(.timeLimit(.minutes(1)), arguments: [
        #"{"experimental":{"codex/sandbox-state-meta":{}}}"#,
        #"{"experimental":{"client/feature":{"version":"1.0.0","levels":[1,2]}},"elicitation":{"form":{}}}"#,
        #"{"experimental":{"client/feature":"enabled"}}"#,
    ])
    func initializeAcceptsExperimentalCapabilities(capabilities: String) async throws {
        let (client, server) = try MCPStdioTransportTests.socketPair()
        let mcpServer = GrafttyMCPServer(
            callerIdentity: .capture(environment: [:], workingDirectory: "/repo"),
            dependencies: .init(send: { _ in .ok })
        )
        let serverTask = Task { try await mcpServer.run(transport: MCPStdioTransport(input: server, output: server)) }

        let request = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":"#
            + capabilities + #","clientInfo":{"name":"codex-mcp-client","version":"1"}}}"# + "\n"
        try MCPStdioTransportTests.writeAll(client, Data(request.utf8))
        let line = try await MCPStdioTransportTests.readLine(client)
        let reply = try #require(JSONSerialization.jsonObject(with: line) as? [String: Any])
        #expect(reply["error"] == nil)
        #expect((reply["result"] as? [String: Any])?["serverInfo"] != nil)

        close(client)
        try await serverTask.value
        close(server)
    }
}
