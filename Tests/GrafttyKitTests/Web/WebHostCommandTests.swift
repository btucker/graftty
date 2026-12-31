import Foundation
import GrafttyProtocol
import NIOCore
import NIOEmbedded
import NIOWebSocket
import Testing
@testable import GrafttyKit

@Suite("WebServer - host commands")
struct WebHostCommandTests {
    @Test("@spec WEB-10.1: When a browser sends a host command that manages devices, transfers files between hosts, or administers the host, the application shall refuse it with 403 without running it.")
    func refusesCommandsThatAreNotForBrowsers() {
        let refused: [WorktreeManagementRequest] = [
            .watchAccess(hostID: nil), .tailcatEndpoint, .wakeOnLAN, .listRemoteMacConnections,
            .openResource(worktreeID: "/r/wt", request: .list),
            .renameByAddress(address: "mac/r/wt", name: "n"),
        ]
        for request in refused { #expect(!request.isAvailableToBrowsers, "\(request)") }

        let occurrence = SidebarAttentionOccurrence(timestamp: nil, text: "Claude stopped", source: .agentStop)
        let allowed: [WorktreeManagementRequest] = [
            .open(worktreeID: "/r/wt"), .rename(worktreeID: "/r/wt", name: "n"), .delete(worktreeID: "/r/wt", force: false), .deletionPreview(worktreeID: "/r/wt"),
            .answerRequest(worktreeID: "/r/wt", paneID: "p", occurrence: occurrence, text: "Yes"),
            .acknowledgeOccurrence(worktreeID: "/r/wt", paneID: nil, occurrence: occurrence),
            .addAgent(worktreeID: "/r/wt", provider: "claude", operationID: UUID()),
            .worktreeIcon(worktreeID: "/r/wt", revision: "r", preferSVG: true),
        ]
        for request in allowed { #expect(request.isAvailableToBrowsers, "\(request)") }
    }

    @Test func webSocketTargetsNameAPaneOrChat() {
        #expect(WebServer.webSocketTarget(in: "/ws?session=a") == .terminal("a"))
        #expect(WebServer.webSocketTarget(in: "/ws/chat") == .chat)
        for target in ["/ws/chat/x", "/ws/chat?x=1", "/ws/other", "/ws"] {
            #expect(WebServer.webSocketTarget(in: target) == nil, "\(target)")
        }
    }

    @Test("@spec WEB-10.4: When a browser opens agent chat, the application shall carry chat messages as WebSocket text frames using the same messages, limits and ordering as a paired device.")
    func chatSpeaksThePairedDeviceProtocolInTextFrames() async throws {
        let binding = AgentChatBinding(agentID: "claude-1", assignmentID: "A", conversationID: "C")
        let channel = NIOAsyncTestingChannel()
        try await channel.pipeline.addHandlers([
            WebSocketTextCodec(),
            AgentChatChannelHandler(deviceID: .init(value: "web")) { _, path, agent, _ in
                AgentChatConnection(
                    open: {
                        guard path == "/r/wt", agent == "claude-1" else { return .unavailable("wrong tab") }
                        let (stream, continuation) = AsyncStream<AgentChatUpdate>.makeStream()
                        continuation.yield(.init(sequence: 1, event: .turnState(.active)))
                        return .attached(AgentChatSnapshot(binding: binding), stream)
                    },
                    submit: { _ in .accepted }, answer: { _, _, _ in true })
            },
        ])
        let open = try JSONEncoder().encode(AgentChatClientMessage.open(worktreePath: "/r/wt", agentID: "claude-1"))
        try await channel.writeInbound(WebSocketFrame(fin: true, opcode: .text, data: ByteBuffer(bytes: open)))

        var received: [AgentChatServerMessage] = []
        for _ in 0..<2 {
            let frame = try await channel.waitForOutboundWrite(as: WebSocketFrame.self)
            #expect(frame.opcode == .text)
            received.append(try JSONDecoder().decode(AgentChatServerMessage.self, from: Data(frame.data.readableBytesView)))
        }
        #expect(received == [.snapshot(AgentChatSnapshot(binding: binding)), .update(.init(sequence: 1, event: .turnState(.active)))])

        try await channel.writeInbound(WebSocketFrame(fin: true, opcode: .ping, data: ByteBuffer(string: "hi")))
        let pong = try await channel.waitForOutboundWrite(as: WebSocketFrame.self)
        #expect(pong.opcode == .pong)
        #expect(String(buffer: pong.data) == "hi")

        try await channel.writeInbound(WebSocketFrame(fin: true, opcode: .connectionClose, data: ByteBuffer()))
        try await channel.closeFuture.get()
    }
}

#if os(macOS)
@Suite("WebServer - host command endpoints", .serialized)
struct WebHostCommandEndpointTests {
    private actor Calls {
        var management: [WorktreeManagementRequest] = []
        var pane: [PaneControlRequest] = []
        func add(_ request: WorktreeManagementRequest) { management.append(request) }
        func add(_ request: PaneControlRequest) { pane.append(request) }
    }

    private static func withServer(_ config: WebServer.Config, _ body: (Int) async throws -> Void) async throws {
        let server = WebServer(config: config, auth: .init(isAllowed: { _ in true }),
                               bindAddresses: ["127.0.0.1"], tlsProvider: try makeTestTLSProvider())
        try await server.startAsync()
        guard case let .listening(_, port) = server.status else { throw NSError(domain: "test", code: 1) }
        do { try await body(port) } catch { await server.stopAsync(); throw error }
        await server.stopAsync()
    }

    private static func post(_ path: String, port: Int, _ body: Data) async throws -> (Int, Data) {
        var request = fixtureJSONPost(to: URL(string: "https://localhost:\(port)\(path)")!)
        request.httpBody = body
        let (data, response) = try await trustAllData(for: request)
        return ((response as! HTTPURLResponse).statusCode, data)
    }

    private static func config(
        management: (@Sendable (WorktreeManagementRequest) async -> WorktreeManagementResponse)? = nil,
        pane: (@Sendable (PaneControlRequest) async -> PaneControlResponse)? = nil,
        chat: AgentChatChannelHandler.Opener? = nil
    ) -> WebServer.Config {
        .init(port: 0, zmxExecutable: URL(fileURLWithPath: "/dev/null"), zmxDir: URL(fileURLWithPath: "/tmp"),
              worktreeManager: management, paneController: pane, agentChatOpener: chat)
    }

    @Test("@spec WEB-10.2: When a browser posts a worktree command to /host/worktree-management, the application shall run it through the paired-device worktree handler and return that handler's response.")
    func worktreeCommands() async throws {
        if skipInCI() { return }
        let calls = Calls()
        let config = Self.config(management: { request in
            await calls.add(request)
            return .error(code: "invalid-pin", message: "no", forceAllowed: false, shortStatus: nil)
        })
        try await Self.withServer(config) { port in
            let rename = WorktreeManagementRequest.rename(worktreeID: "/r/wt", name: "n")
            let (status, data) = try await Self.post("/host/worktree-management", port: port, JSONEncoder().encode(rename))
            #expect(status == 200)
            #expect(try JSONDecoder().decode(WorktreeManagementResponse.self, from: data)
                == .error(code: "invalid-pin", message: "no", forceAllowed: false, shortStatus: nil))
            let (refused, _) = try await Self.post("/host/worktree-management", port: port,
                                                   JSONEncoder().encode(WorktreeManagementRequest.wakeOnLAN))
            #expect(refused == 403)
            #expect(await calls.management == [rename])
        }
        try await Self.withServer(Self.config()) { port in
            let (status, _) = try await Self.post("/host/worktree-management", port: port,
                                                  JSONEncoder().encode(WorktreeManagementRequest.open(worktreeID: "/r")))
            #expect(status == 503)
        }
    }

    @Test("@spec WEB-10.3: When a browser posts a pane command to /host/pane-control, the application shall run it through the paired-device pane handler and return that handler's response.")
    func paneCommands() async throws {
        if skipInCI() { return }
        let calls = Calls()
        let config = Self.config(pane: { request in
            await calls.add(request)
            return .splitCreated(sessionName: "new")
        })
        try await Self.withServer(config) { port in
            let split = PaneControlRequest.split(target: "a", direction: .right)
            let (status, data) = try await Self.post("/host/pane-control", port: port, JSONEncoder().encode(split))
            #expect(status == 200)
            #expect(try JSONDecoder().decode(PaneControlResponse.self, from: data) == .splitCreated(sessionName: "new"))
            #expect(await calls.pane == [split])
        }
    }

    @Test func chatUpgradesOnlyWithACredential() async throws {
        if skipInCI() { return }
        let config = Self.config(chat: { _, _, _, _ in
            AgentChatConnection(open: { .unavailable("Chat ended") }, submit: { _ in .rejected(.ended) }, answer: { _, _, _ in false })
        })
        try await Self.withServer(config) { port in
            var request = try await fixtureWebSocketRequest(port: port, sessionName: "unused")
            request.url = URL(string: "wss://localhost:\(port)/ws/chat")!
            let open = String(decoding: try JSONEncoder().encode(AgentChatClientMessage.open(worktreePath: "/r", agentID: "a")), as: UTF8.self)
            let authorized = request
            try await withTrustAllSession { session in
                let socket = session.webSocketTask(with: authorized)
                socket.resume()
                try await socket.send(.string(open))
                guard case .string(let text) = try await socket.receive() else { Issue.record("expected text"); return }
                #expect(try JSONDecoder().decode(AgentChatServerMessage.self, from: Data(text.utf8)) == .unavailable(reason: "Chat ended"))
                socket.cancel(with: .normalClosure, reason: nil)

                var anonymous = authorized
                anonymous.setValue("graftty", forHTTPHeaderField: "Sec-WebSocket-Protocol")
                let refused = session.webSocketTask(with: anonymous)
                refused.resume()
                await #expect(throws: (any Error).self) {
                    try await refused.send(.string(open))
                    _ = try await refused.receive()
                }
            }
        }
    }
}
#endif
