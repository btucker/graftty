import CryptoKit
import Foundation
import GrafttyHostAgent
import GrafttyKit
import GrafttyProtocol
import NIOConcurrencyHelpers
import Testing
@testable import Graftty
@testable import GrafttyRemoteClient

@Suite("@spec REMOTE-36.38: When a Mac viewer opens a direct paged remote terminal session over SSH, the client shall enable RTT-aware adaptive output pacing so control frames do not stall behind a full fixed output window, while relayed pass-through streams retain fixed credit.", .timeLimit(.minutes(1)))
struct AdaptiveTerminalPacingTests {
    @Test func directSSHOpenThreadsAdaptiveOutputWindowFlag() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adaptive-pacing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let hostKey = Curve25519.Signing.PrivateKey()
        let clientKey = Curve25519.Signing.PrivateKey()
        let hostPub = try RemoteIdentityPublicKey(rawRepresentation: hostKey.publicKey.rawRepresentation)
        let clientPub = try RemoteIdentityPublicKey(rawRepresentation: clientKey.publicKey.rawRepresentation)
        let hostFP = RemoteIdentityFingerprint(of: hostPub)
        let store = TrustedPeerStore(directory: tempDir)
        try store.add(TrustedPeer(
            id: RemoteDeviceID(value: "viewer-mac"),
            kind: .mac,
            publicKey: clientPub,
            displayName: "Viewer Mac",
            capabilities: .init(terminalControl: .allowed, portTunnel: .disabled, screenView: .disabled, screenControl: .disabled, worktreeManagement: .allowed),
            pairedAt: Date(),
            lastSeenAt: Date()
        ))

        let server = DirectSSHHostServer(
            hostKey: hostKey,
            trustedPeerStore: store,
            streamFactory: { _, _ in DummyStream() },
            pagedFactory: { _, _ in DummyPagedStream() },
            panesStateSubscribe: { _ in .init {} },
            paneControlMutator: { _ in .ok },
            displayOwnershipStore: .init()
        )
        let client = DirectSSHHostConnection(clientKey: clientKey, expectedHostFingerprint: hostFP)
        do {
            let port = try await server.start(host: "127.0.0.1", port: 0)
            try await client.connect(host: "127.0.0.1", port: port)

            let adaptive = try await client.openTerminalSession(
                sessionName: "direct-mac-viewer",
                preferPaged: true,
                adaptiveOutputWindow: true
            )
            #expect(adaptive.isAdaptiveOutputWindowEnabledForTesting)
            adaptive.close()

            let fixed = try await client.openTerminalSession(
                sessionName: "relayed-passthrough",
                preferPaged: true,
                passThroughBinaryPaging: true
            )
            #expect(!fixed.isAdaptiveOutputWindowEnabledForTesting)
            fixed.close()
        } catch {
            await client.close()
            await server.close()
            throw error
        }
        await client.close()
        await server.close()
    }

    @Test @MainActor func macViewerRequestsAdaptivePacingWhileRelayPassThroughKeepsFixedCredit() async throws {
        let storeDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adaptive-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let recorded = NIOLockedValueBox<[(session: String, adaptive: Bool, passThrough: Bool)]>([])
        let link = RecordingTerminalHostLink { session, adaptive, passThrough in
            recorded.withLockedValue { $0.append((session, adaptive, passThrough)) }
        }
        let remoteMac = RemoteMac(
            id: RemoteDeviceID(value: "remote-mac-1"),
            label: "Studio Mac",
            fingerprint: try RemoteIdentityFingerprint(of: RemoteIdentityPublicKey(rawRepresentation: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)),
            transport: .directSSH,
            directEndpoint: try .init(host: "127.0.0.1", port: 8801)
        )
        let identity = RemoteMacIdentity(remoteMac)
        let registry = RemoteMacConnectionRegistry(factory: { mac, id in
            RemoteMacConnectionRegistry.Entry(
                id: UUID(),
                identity: id,
                remoteMac: mac,
                createdAt: Date(),
                connection: link,
                paneEnvironment: RemoteMacPaneEnvironment(worktreePanesStore: nil, paneControlClient: nil)
            )
        })
        let model = RemoteMacsModel(
            store: RemoteMacStore(storeURL: storeDir.appendingPathComponent("remote-macs.json")),
            connectionRegistry: registry
        )
        _ = try await registry.connect(to: remoteMac)

        _ = try await model.openViewerTerminalSession(
            identity: identity,
            sessionName: "direct-pane",
            initialGrid: try DisplayGrid(cols: 80, rows: 24),
            hello: nil,
            visibility: .visible,
            resume: nil
        )
        _ = try await model.openTerminalSession(
            identity: identity,
            sessionName: "relay-pane",
            preferPaged: true,
            passThroughBinaryPaging: true
        )

        let calls = recorded.withLockedValue { $0 }
        #expect(calls.count == 2)
        #expect(calls[0].session == "direct-pane")
        #expect(calls[0].adaptive == MacPagedTerminalRenderer.isSupported)
        #expect(calls[0].passThrough == false)
        #expect(calls[1].session == "relay-pane")
        #expect(calls[1].adaptive == false)
        #expect(calls[1].passThrough == true)
    }
}

private final class DummyStream: GrafttyKit.TerminalByteStream, @unchecked Sendable {
    let inboundBytes: AsyncStream<Data> = AsyncStream { _ in }
    func send(_ bytes: Data) async throws {}
    func resize(cols: Int, rows: Int) async {}
    func close() async {}
}

private final class DummyPagedStream: PagedTerminalStream, @unchecked Sendable {
    let events: AsyncStream<PagedTerminalEvent>
    private let continuation: AsyncStream<PagedTerminalEvent>.Continuation

    init() {
        var cont: AsyncStream<PagedTerminalEvent>.Continuation!
        events = AsyncStream { cont = $0 }
        continuation = cont
        cont.yield(.checkpoint(.init(
            incarnation: 1,
            id: 1,
            cols: 80,
            rows: 24,
            ready: Data("READY".utf8),
            hasPrimaryHistory: false,
            hasAlternateHistory: false
        )))
    }

    func send(_ bytes: Data) async throws {}
    func resize(cols: Int, rows: Int) async {}
    func requestHistory(_ request: PagedTerminalHistoryRequest) async throws {}
    func requestCheckpoint() async throws {}
    func close() async { continuation.finish() }
}

private final class RecordingTerminalHostLink: RemoteHostLinkFake, @unchecked Sendable {
    let onOpen: @Sendable (String, Bool, Bool) -> Void
    var state: RemoteHostConnectionState { .connected }

    init(onOpen: @escaping @Sendable (String, Bool, Bool) -> Void) {
        self.onOpen = onOpen
    }

    func setOnStateChange(_ handler: (@Sendable (RemoteHostConnectionState) -> Void)?) async {}
    func makePanesStateDriver(originAware: Bool) async throws -> any PanesStateSubscriptionDriver {
        throw RemoteHostLinkChannelUnavailable()
    }
    func makePaneControlDriver() async throws -> any PaneControlChannelDriver { throw RemoteHostLinkChannelUnavailable() }
    func openTerminalClient(sessionName: String, preferPaged: Bool) async throws -> any WebSocketClient & Sendable {
        onOpen(sessionName, false, false)
        return StubWebSocketClient()
    }
    func openTerminalClient(
        sessionName: String,
        preferPaged: Bool,
        initialGrid: DisplayGrid?,
        hello: TerminalAttachHello?,
        visibility: TerminalVisibility?,
        resume: TerminalResumeCursor?,
        passThroughBinaryPaging: Bool,
        adaptiveOutputWindow: Bool
    ) async throws -> any WebSocketClient & Sendable {
        onOpen(sessionName, adaptiveOutputWindow, passThroughBinaryPaging)
        return StubWebSocketClient()
    }
    func close() async {}
}

private final class StubWebSocketClient: WebSocketClient, @unchecked Sendable {
    func receive() async throws -> WebSocketFrame { throw CancellationError() }
    func send(_ frame: WebSocketFrame) async throws {}
    func resize(cols: Int, rows: Int) async {}
    func close() {}
}
