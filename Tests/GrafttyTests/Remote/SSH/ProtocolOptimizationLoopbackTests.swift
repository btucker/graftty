#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import GrafttyHostAgent
@testable import GrafttyKit
import GrafttyProtocol
@testable import GrafttyRemoteClient
import Testing

@Suite("ProtocolOptimizationLoopback", .serialized)
struct ProtocolOptimizationLoopbackTests {
    @Test("@spec REMOTE-36.7: When updated peers connect over SSH, they shall negotiate compressed panes-state-v2z with ping/pong keepalives and lightweight resource updates, multiplex concurrent worktree-management-v2 RPCs over one persistent compressed channel, and exchange compressed binary frames on chrome-tabs-v2, agent-chat-v2, and team-v2.", .timeLimit(.minutes(1)))
    func negotiatedV2SubsystemsEndToEnd() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("graftty-opt-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let hostKey = Curve25519.Signing.PrivateKey()
        let clientKey = Curve25519.Signing.PrivateKey()
        let hostPub = try RemoteIdentityPublicKey(rawRepresentation: hostKey.publicKey.rawRepresentation)
        let clientPub = try RemoteIdentityPublicKey(rawRepresentation: clientKey.publicKey.rawRepresentation)
        let hostFP = RemoteIdentityFingerprint(of: hostPub)
        let store = TrustedPeerStore(directory: root)
        let now = Date()
        try store.add(TrustedPeer(
            id: RemoteDeviceID(value: "viewer-mac"),
            kind: .mac,
            publicKey: clientPub,
            displayName: "Viewer Mac",
            capabilities: .init(terminalControl: .allowed, portTunnel: .allowedLoopback, screenView: .disabled, screenControl: .disabled, worktreeManagement: .allowed),
            pairedAt: now,
            lastSeenAt: now
        ))

        actor FeedHub {
            var push: (@Sendable (PanesStatePublication) async -> Void)?
            func install(_ onChange: @escaping @Sendable (PanesStatePublication) async -> Void) { push = onChange }
            func emit(_ msg: PanesStateMessage) async { await push?(PanesStatePublication(msg)) }
        }
        let hub = FeedHub()
        let initialRow = WorktreePanes(
            path: "/repo/wt", displayName: "wt", repoDisplayName: "repo", displayBranch: "main",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil
        )
        let initialResources = HostResourceSnapshot(sampledAt: 1_750_000_000, cpuCount: 8, cpuUtilization: 0.1, diskPath: "/repo", activeWorktrees: 1)

        actor MgmtCounter {
            var count = 0
            func record() -> Int { count += 1; return count }
        }
        let mgmtCounter = MgmtCounter()
        let jpegBytes = Data((0..<(32 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 29 &+ 7) })

        let server = DirectSSHHostServer(
            hostKey: hostKey,
            trustedPeerStore: store,
            streamFactory: { _, _ in LoopbackEchoStream() },
            panesStateSubscribe: { onChange in
                await onChange(PanesStatePublication(.snapshot([initialRow], sidebar: SidebarSnapshot(projects: [], hostResources: initialResources))))
                return .init {}
            },
            panesStateV2Subscribe: { onChange in
                await onChange(PanesStatePublication(.snapshot([initialRow], sidebar: SidebarSnapshot(projects: [], hostResources: initialResources))))
                return .init {}
            },
            panesStateV2CompressedSubscribe: { onChange in
                await hub.install(onChange)
                await onChange(PanesStatePublication(.snapshot([initialRow], sidebar: SidebarSnapshot(projects: [], hostResources: initialResources))))
                return .init {}
            },
            paneControlMutator: { _ in .ok },
            worktreeManagementMutator: { request in
                _ = await mgmtCounter.record()
                switch request {
                case .projectIcon:
                    return .icon(Data(repeating: 0x5A, count: 8192))
                default:
                    return .repositories([])
                }
            },
            chromeTabMutator: { request, _, _ in
                if case .frame(let id, let lastSeq) = request.action, lastSeq == 5 {
                    return ChromeTabResponse(state: ChromeTabState(
                        tabs: [ChromeTab(id: id, title: "Sign In", url: "https://example.com")],
                        selectedTabID: id, frame: nil, frameUnchanged: true
                    ))
                }
                return ChromeTabResponse(state: ChromeTabState(
                    tabs: [ChromeTab(id: "t1", title: "Sign In", url: "https://example.com")],
                    selectedTabID: "t1",
                    frame: ChromeTabFrame(tabID: "t1", jpeg: jpegBytes, sequence: 5, width: 1024, height: 768, viewportID: 1),
                    width: 1024, height: 768, viewportID: 1
                ))
            },
            agentChatOpener: { _, _, _, _ in
                AgentChatConnection(
                    open: {
                        let (s, c) = AsyncStream<AgentChatUpdate>.makeStream()
                        c.finish()
                        return .attached(AgentChatSnapshot(binding: .init(agentID: "a1", assignmentID: "x", conversationID: "c1")), s)
                    },
                    submit: { _ in .accepted },
                    answer: { _, _, _ in true }
                )
            },
            displayOwnershipStore: .init()
        )
        await server.setTeamMessaging(
            handler: { _, payload in payload },
            onConnect: { _, _ in },
            onDisconnect: { _, _ in }
        )

        let client = DirectSSHHostConnection(clientKey: clientKey, expectedHostFingerprint: hostFP)
        do {
            let port = try await server.start(host: "127.0.0.1", port: 0)
            try await client.connect(host: "127.0.0.1", port: port)

            // 1. panes-state-v2z: compressed snapshot + ping/pong + lightweight .resources update
            let panesStore = try await PanesStateSubscription.open(on: client)
            #expect(try await panesStore.waitForFirstSnapshot(timeout: .seconds(5)) == .received)
            #expect(await panesStore.current == [initialRow])
            let updatedResources = HostResourceSnapshot(
                sampledAt: Date().timeIntervalSince1970, cpuCount: 8, cpuUtilization: 0.42,
                diskPath: "/repo", activeWorktrees: 1
            )
            await hub.emit(.resources(updatedResources))
            let deadline = ContinuousClock.now + .seconds(3)
            while await panesStore.resourceObservation?.sample.cpuUtilization != 0.42, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(await panesStore.resourceObservation?.sample.cpuUtilization == 0.42)
            await panesStore.unsubscribe()

            // 2. worktree-management-v2: 8 concurrent RPCs multiplexed over ONE persistent compressed channel
            let responses = try await withThrowingTaskGroup(of: WorktreeManagementResponse.self) { group in
                for i in 0..<8 {
                    group.addTask {
                        try await client.sendWorktreeManagement(.projectIcon(repositoryID: "/repo-\(i)", revision: String(repeating: "a", count: 64)))
                    }
                }
                var out: [WorktreeManagementResponse] = []
                for try await r in group { out.append(r) }
                return out
            }
            #expect(responses.count == 8)
            #expect(await mgmtCounter.count == 8)

            // 3. chrome-tabs-v2: binary JPEG frame + lastSequence frameUnchanged skip
            let chrome = try await client.makeChromeTabClient()
            try await chrome.open()
            let fullReply = try await chrome.send(.init(target: "pane", action: .frame(tabID: "t1")))
            #expect(fullReply.state?.frame?.jpeg == jpegBytes)
            let unchangedReply = try await chrome.send(.init(target: "pane", action: .frame(tabID: "t1", lastSequence: 5)))
            #expect(unchangedReply.state?.frame == nil)
            #expect(unchangedReply.state?.frameUnchanged == true)
            chrome.close()

            // 4. agent-chat-v2: compressed attach
            let chat = try await client.makeAgentChatClient()
            let feed = await chat.open(worktreePath: "/repo/wt", agentID: "a1")
            if case .attached(let snap, _) = feed {
                #expect(snap.binding.conversationID == "c1")
            } else {
                Issue.record("Expected agent-chat-v2 to attach")
            }
            chat.close()

            // 5. team-v2: compressed binary envelope round-trip
            let team = try await client.makeTeamClient(handler: { $0 }, onClose: {})
            try await team.open()
            let teamPayload = Data(String(repeating: #"{"peer":"studio","status":"ready"}"#, count: 20).utf8)
            #expect(try await team.send(teamPayload) == teamPayload)
            team.close()
        } catch {
            await client.close()
            await server.close()
            throw error
        }
        await client.close()
        await server.close()
    }

    @Test("@spec REMOTE-36.8: When peers negotiate terminal-paged-v2, live terminal output shall stream through persistent deflate compression and checkpoints and pages shall transfer in binary-v2 compressed form.", .timeLimit(.minutes(1)))
    func terminalPagedV2StreamingCompressionAndBinaryV2() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("graftty-termv2-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let hostKey = Curve25519.Signing.PrivateKey()
        let clientKey = Curve25519.Signing.PrivateKey()
        let hostPub = try RemoteIdentityPublicKey(rawRepresentation: hostKey.publicKey.rawRepresentation)
        let clientPub = try RemoteIdentityPublicKey(rawRepresentation: clientKey.publicKey.rawRepresentation)
        let hostFP = RemoteIdentityFingerprint(of: hostPub)
        let store = TrustedPeerStore(directory: root)
        let now = Date()
        try store.add(TrustedPeer(
            id: RemoteDeviceID(value: "viewer-mac"),
            kind: .mac,
            publicKey: clientPub,
            displayName: "Viewer Mac",
            capabilities: .init(terminalControl: .allowed, portTunnel: .disabled, screenView: .disabled, screenControl: .disabled, worktreeManagement: .allowed),
            pairedAt: now,
            lastSeenAt: now
        ))

        let readyPayload = Data(String(repeating: "READY_CELL_ROW_0123456789 ", count: 4000).utf8)
        let liveOutput1 = Data(String(repeating: "\u{1b}[32mCompiling GrafttyProtocol.swift...\u{1b}[0m\r\n", count: 60).utf8)
        let liveOutput2 = Data(String(repeating: "\u{1b}[32mCompiling GrafttyRemoteClient.swift...\u{1b}[0m\r\n", count: 60).utf8)

        let server = DirectSSHHostServer(
            hostKey: hostKey,
            trustedPeerStore: store,
            streamFactory: { _, _ in LoopbackEchoStream() },
            pagedFactory: { _, _ in
                LoopbackPagedStream(events: [
                    .checkpoint(.init(incarnation: 1, id: 1, cols: 120, rows: 40, ready: readyPayload, hasPrimaryHistory: false, hasAlternateHistory: false)),
                    .output(liveOutput1),
                    .output(liveOutput2),
                    .ended(0)
                ])
            },
            panesStateSubscribe: { _ in .init {} },
            paneControlMutator: { _ in .ok },
            displayOwnershipStore: .init()
        )

        let client = DirectSSHHostConnection(clientKey: clientKey, expectedHostFingerprint: hostFP)
        do {
            let port = try await server.start(host: "127.0.0.1", port: 0)
            try await client.connect(host: "127.0.0.1", port: port)
            let terminal = try await client.openTerminalSession(sessionName: "s1", preferPaged: true)

            var receivedReady: Data?
            var receivedOutput = Data()
            while true {
                do {
                    let frame = try await terminal.receive()
                    switch frame {
                    case .paged(.checkpoint(let cp)):
                        receivedReady = cp.ready
                    case .binary(let data):
                        receivedOutput.append(data)
                    default:
                        break
                    }
                } catch TerminalSessionClient.ClientError.sessionEnded(let status) {
                    #expect(status == 0)
                    break
                }
            }
            #expect(receivedReady == readyPayload)
            #expect(receivedOutput == liveOutput1 + liveOutput2)
            terminal.close()
        } catch {
            await client.close()
            await server.close()
            throw error
        }
        await client.close()
        await server.close()
    }
}

private final class LoopbackEchoStream: GrafttyKit.TerminalByteStream, @unchecked Sendable {
    let inboundBytes: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    init() {
        let (stream, cont) = AsyncStream<Data>.makeStream()
        self.inboundBytes = stream
        self.continuation = cont
    }
    func send(_ bytes: Data) async throws { continuation.yield(bytes) }
    func resize(cols: Int, rows: Int) async {}
    func close() { continuation.finish() }
}

private final class LoopbackPagedStream: PagedTerminalStream, @unchecked Sendable {
    let events: AsyncStream<PagedTerminalEvent>
    private let continuation: AsyncStream<PagedTerminalEvent>.Continuation
    init(events initial: [PagedTerminalEvent]) {
        let (stream, cont) = AsyncStream<PagedTerminalEvent>.makeStream()
        self.events = stream
        self.continuation = cont
        for e in initial { cont.yield(e) }
    }
    func send(_ bytes: Data) async throws {}
    func resize(cols: Int, rows: Int) async {}
    func requestHistory(_ request: PagedTerminalHistoryRequest) async throws {}
    func requestCheckpoint() async throws {}
    func close() { continuation.finish() }
}
