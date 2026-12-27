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

@Suite("@spec REMOTE-36.39: When GrafttyMobile receives terminal output over SSH, the client shall enable RTT-aware adaptive output pacing with completion-driven credit, acknowledging each output chunk only after Ghostty finishes parsing it (or immediately without distorting parse timing when no surface is attached or a checkpoint supersedes queued output), while keeping control and history-page frames decoupled from parser backpressure.", .timeLimit(.minutes(1)))
struct DeferredAdaptiveOutputPacingTests {
    @Test func deferredCompletionWithholdsCreditAdaptsWindowAndKeepsControlDecoupled() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("deferred-pacing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let hostKey = Curve25519.Signing.PrivateKey()
        let clientKey = Curve25519.Signing.PrivateKey()
        let hostPub = try RemoteIdentityPublicKey(rawRepresentation: hostKey.publicKey.rawRepresentation)
        let clientPub = try RemoteIdentityPublicKey(rawRepresentation: clientKey.publicKey.rawRepresentation)
        let hostFP = RemoteIdentityFingerprint(of: hostPub)
        let store = TrustedPeerStore(directory: tempDir)
        try store.add(TrustedPeer(
            id: RemoteDeviceID(value: "viewer-ios"),
            kind: .iphone,
            publicKey: clientPub,
            displayName: "Viewer iPhone",
            capabilities: .init(terminalControl: .allowed, portTunnel: .disabled, screenView: .disabled, screenControl: .disabled, worktreeManagement: .allowed),
            pairedAt: Date(),
            lastSeenAt: Date()
        ))

        let stream = BurstPagedStream()
        let attachIndex = NIOLockedValueBox(0)
        let server = DirectSSHHostServer(
            hostKey: hostKey,
            trustedPeerStore: store,
            streamFactory: { _, _ in DummyStream() },
            pagedFactory: { _, _ in
                let idx = attachIndex.withLockedValue { count -> Int in
                    defer { count += 1 }
                    return count
                }
                return idx == 0 ? stream : DummyPagedStream()
            },
            panesStateSubscribe: { _ in .init {} },
            paneControlMutator: { _ in .ok },
            displayOwnershipStore: .init()
        )
        let client = DirectSSHHostConnection(clientKey: clientKey, expectedHostFingerprint: hostFP)
        do {
            let port = try await server.start(host: "127.0.0.1", port: 0)
            try await client.connect(host: "127.0.0.1", port: port)

            let terminal = try await client.openTerminalSession(
                sessionName: "mobile-pane",
                preferPaged: true,
                hello: TerminalAttachHello(
                    clientID: DisplayClientID("ios-1"),
                    kind: .ios,
                    role: .interactive,
                    visible: true,
                    cols: 80,
                    rows: 24
                ),
                adaptiveOutputWindow: true,
                deferOutputConsumption: true
            )
            defer { terminal.close() }
            #expect(terminal.isAdaptiveOutputWindowEnabledForTesting)
            #expect(terminal.isDeferredOutputConsumptionEnabledForTesting)

            // Drain initial checkpoint + hello/ownership control frames.
            var sawCheckpoint = false
            while !sawCheckpoint {
                let frame = try await terminal.receive()
                if case .paged(.checkpoint) = frame { sawCheckpoint = true }
            }

            // Produce 2 MiB of output (2x the 1 MiB credit window) without acknowledging consumption yet.
            let chunk = Data(repeating: 0x41, count: 64 * 1024)
            let totalBytes = 2 * TerminalOutputCredit.clientWindowBytes
            for _ in 0..<(totalBytes / chunk.count) {
                stream.yield(.output(chunk))
            }

            // Receive up to the 1 MiB credit ceiling without calling acknowledgeOutputConsumed.
            var receivedUnacknowledged = 0
            while receivedUnacknowledged < TerminalOutputCredit.clientWindowBytes {
                let frame = try await terminal.receive()
                if case .binary(let data) = frame {
                    receivedUnacknowledged += data.count
                }
            }
            #expect(receivedUnacknowledged == TerminalOutputCredit.clientWindowBytes)

            // Even while all 1 MiB of output is unacknowledged (holding the host's
            // credit gate), out-of-band control frames (e.g. a sibling's takeover
            // broadcast on `.stdErr`) must still flow through `receive()` without stalling.
            let sibling = try await client.openTerminalSession(
                sessionName: "mobile-pane",
                preferPaged: true,
                hello: TerminalAttachHello(
                    clientID: DisplayClientID("sibling-mac"),
                    kind: .mac,
                    role: .interactive,
                    visible: true,
                    cols: 92,
                    rows: 30
                )
            )
            defer { sibling.close() }
            await sibling.takeControl(
                clientID: DisplayClientID("sibling-mac"),
                kind: .mac,
                cols: 92,
                rows: 30
            )
            var sawOwnership = false
            while !sawOwnership {
                let frame = try await terminal.receive()
                if case .text(let text) = frame,
                   case .ownership(let snapshot)? = try? WebControlEnvelope.parse(Data(text.utf8)),
                   snapshot.grid.cols == 92, snapshot.grid.rows == 30 {
                    sawOwnership = true
                }
            }
            #expect(sawOwnership)

            // Report slow parsing (2 MiB/s): 256 KiB in 125 ms -> adaptive window drops to 128 KiB.
            terminal.acknowledgeOutputConsumed(bytes: 256 * 1024, processingNanoseconds: 125_000_000)
            #expect(terminal.outputWindowForTesting == 128 * 1024)

            // Detached surface / checkpoint discard (nil timing) advances credit without distorting window.
            terminal.acknowledgeOutputConsumed(
                bytes: receivedUnacknowledged - 256 * 1024,
                processingNanoseconds: nil
            )
            #expect(terminal.outputWindowForTesting == 128 * 1024)

            // Host now resumes streaming the second MiB; acknowledge fast parsing to restore full 1 MiB window.
            var remaining = totalBytes - receivedUnacknowledged
            while remaining > 0 {
                let frame = try await terminal.receive()
                if case .binary(let data) = frame {
                    remaining -= data.count
                    terminal.acknowledgeOutputConsumed(bytes: data.count, processingNanoseconds: 1_000)
                }
            }
            #expect(terminal.outputWindowForTesting == TerminalOutputCredit.clientWindowBytes)

            // Over-acknowledgement clamps safely and never breaks subsequent delivery.
            terminal.acknowledgeOutputConsumed(bytes: 10 * 1024 * 1024, processingNanoseconds: nil)
            stream.yield(.output(Data("after-clamp".utf8)))
            var tail = Data()
            while tail.count < "after-clamp".utf8.count {
                let frame = try await terminal.receive()
                if case .binary(let data) = frame {
                    tail.append(data)
                    terminal.acknowledgeOutputConsumed(bytes: data.count, processingNanoseconds: 1_000)
                }
            }
            #expect(tail == Data("after-clamp".utf8))
        } catch {
            await client.close()
            await server.close()
            throw error
        }
        await client.close()
        await server.close()
    }
}

private final class BurstPagedStream: PagedTerminalStream, @unchecked Sendable {
    let events: AsyncStream<PagedTerminalEvent>
    private let continuation: AsyncStream<PagedTerminalEvent>.Continuation

    init() {
        var cont: AsyncStream<PagedTerminalEvent>.Continuation!
        events = AsyncStream { cont = $0 }
        continuation = cont
        cont.yield(.checkpoint(.init(
            incarnation: 7,
            id: 1,
            cols: 80,
            rows: 24,
            ready: Data("READY".utf8),
            hasPrimaryHistory: false,
            hasAlternateHistory: false
        )))
    }

    func yield(_ event: PagedTerminalEvent) { continuation.yield(event) }
    func send(_ bytes: Data) async throws {}
    func resize(cols: Int, rows: Int) async {}
    func requestHistory(_ request: PagedTerminalHistoryRequest) async throws {}
    func requestCheckpoint() async throws {}
    func close() async { continuation.finish() }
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
