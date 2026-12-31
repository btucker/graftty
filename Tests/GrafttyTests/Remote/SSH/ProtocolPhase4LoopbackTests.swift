import CryptoKit
import Foundation
import GrafttyHostAgent
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient
import Testing
@testable import Graftty

@Suite("ProtocolPhase4Loopback", .serialized)
struct ProtocolPhase4LoopbackTests {
    @Test("@spec REMOTE-36.33: When a host revokes a peer, it shall evict warm streams registered while closing that peer's transport.")
    func revocationEvictsStreamsParkedDuringClose() async {
        let registry = SSHConnectionRegistry()
        let device = RemoteDeviceID.generate()
        let key = TerminalWarmSessionStore.Key(deviceID: device, sessionName: "fixture")
        let stream = ScriptablePagedStream()
        let hub = TerminalStreamHub(stream: stream)
        await registry.register(deviceID: device) {
            await TerminalWarmSessionStore.shared.registerParked(key: key, hub: hub)
        }
        await registry.revoke(deviceID: device)
        for _ in 0..<100 where !stream.didClose {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(stream.didClose)
        await TerminalWarmSessionStore.shared.evict(deviceID: device)
    }

    private func makeFixtureKeys() throws -> (
        hostKey: Curve25519.Signing.PrivateKey,
        hostFP: RemoteIdentityFingerprint,
        clientKey: Curve25519.Signing.PrivateKey,
        store: TrustedPeerStore,
        tempDir: URL
    ) {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("phase4-loopback-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let hostKey = Curve25519.Signing.PrivateKey()
        let clientKey = Curve25519.Signing.PrivateKey()
        let hostPub = try RemoteIdentityPublicKey(rawRepresentation: hostKey.publicKey.rawRepresentation)
        let clientPub = try RemoteIdentityPublicKey(rawRepresentation: clientKey.publicKey.rawRepresentation)
        let hostFP = RemoteIdentityFingerprint(of: hostPub)
        let store = TrustedPeerStore(directory: tempDir)
        let now = Date()
        try store.add(TrustedPeer(
            id: RemoteDeviceID(value: "viewer-mobile"),
            kind: .mac,
            publicKey: clientPub,
            displayName: "Viewer Mobile",
            capabilities: .init(terminalControl: .allowed, portTunnel: .disabled, screenView: .disabled, screenControl: .disabled, worktreeManagement: .allowed),
            pairedAt: now,
            lastSeenAt: now
        ))
        return (hostKey, hostFP, clientKey, store, tempDir)
    }

    @Test("""
    @spec REMOTE-36.12: Before feeding `WireDeflateStream`, the terminal host shall flush leading-edge and recent-input PTY output immediately, coalesce rapid follow-up writes over a 12–16 ms window (and use a zero coalesce window on relayed streams), and flush immediately upon synchronized-output ESU (`\\x1b[?2026l`), reaching 32 KiB, or hitting an ordering barrier, reducing packet count by at least 5x during high-frequency spinner bursts.
    """)
    func ptyOutputCoalescerBatchesSpinnersAndFlushesOnESUOr32KB() {
        var coalescer = TerminalOutputCoalescer()
        let t0 = ContinuousClock.now
        // 25 rapid spinner updates (~40 B each): first chunk flushes immediately on the leading edge,
        // remaining 24 coalesce into a single batch -> 2 writes instead of 25 (>=5x reduction).
        var immediateFlushes = 0
        for i in 0..<25 {
            let chunk = Data("\r\u{1b}[2KSpinner frame \(i)...".utf8)
            if case .flushNow = coalescer.append(chunk, now: t0) {
                immediateFlushes += 1
            }
        }
        #expect(immediateFlushes == 1)
        let batched = coalescer.flush(now: t0 + .milliseconds(14))
        #expect(batched != nil)
        #expect(batched!.count > 400)

        // Split ESU across chunk boundary triggers immediate flush.
        let part1 = Data("frame-body\u{1b}[?20".utf8)
        let part2 = Data("26l".utf8)
        #expect(coalescer.append(part1, now: t0 + .milliseconds(15)) == .buffered)
        if case .flushNow(let flushed) = coalescer.append(part2, now: t0 + .milliseconds(16)) {
            #expect(flushed == part1 + part2)
        } else {
            Issue.record("expected immediate flush on split ESU")
        }

        // Reaching 32 KiB triggers immediate flush.
        let half = Data(repeating: 0x41, count: 16 * 1024)
        #expect(coalescer.append(half, now: t0 + .milliseconds(17)) == .buffered)
        if case .flushNow(let flushed) = coalescer.append(half, now: t0 + .milliseconds(18)) {
            #expect(flushed.count == 32 * 1024)
        } else {
            Issue.record("expected immediate flush at 32 KiB threshold")
        }
    }

    @Test("""
    @spec REMOTE-36.10: When opening a paged terminal session against a Phase 4 host, the client shall negotiate `terminal-paged-v3@graftty.dev` with a single-RTT `TerminalAttachRequest` carrying session, viewport, credit window, paging encoding, visibility, optional resume cursor, and bundled ownership `.hello`, while falling back transparently to `terminal-paged-v2` / `v1` on older hosts.
    """, .timeLimit(.minutes(1)))
    func singleRTTAttachAndBundledHello() async throws {
        let fx = try makeFixtureKeys()
        defer { try? FileManager.default.removeItem(at: fx.tempDir) }

        let stream = ScriptablePagedStream()
        let ready = Data("READY-V3-SNAPSHOT".utf8)
        stream.yield(.checkpoint(.init(incarnation: 99, id: 1, cols: 100, rows: 35, ready: ready, hasPrimaryHistory: false, hasAlternateHistory: false)))
        stream.yield(.output(Data("hello-from-v3\n".utf8)))

        let server = DirectSSHHostServer(
            hostKey: fx.hostKey,
            trustedPeerStore: fx.store,
            streamFactory: { _, _ in DummyByteStream() },
            pagedFactory: { _, _ in stream },
            panesStateSubscribe: { _ in .init {} },
            paneControlMutator: { _ in .ok },
            displayOwnershipStore: .init()
        )
        let client = DirectSSHHostConnection(clientKey: fx.clientKey, expectedHostFingerprint: fx.hostFP)
        let cleanup = {
            await client.close()
            await server.close()
            try? FileManager.default.removeItem(at: fx.tempDir)
        }
        do {
            let port = try await server.start(host: "127.0.0.1", port: 0)
            try await client.connect(host: "127.0.0.1", port: port)

            let hello = TerminalAttachHello(
                clientID: DisplayClientID("ios-1rtt"),
                kind: .ios,
                role: .interactive,
                visible: true,
                cols: 100,
                rows: 35
            )
            let terminal = try await client.openTerminalSession(
                sessionName: "s-1rtt",
                preferPaged: true,
                initialGrid: try DisplayGrid(cols: 100, rows: 35),
                hello: hello
            )
            #expect(terminal.usesPagedHistory)
            #expect(terminal.supportsPipelinedPaging)
            #expect(terminal.didBundleHello)

            var sawOwnership = false
            var sawReady = false
            var sawOutput = false
            while !(sawOwnership && sawReady && sawOutput) {
                let frame = try await terminal.receive()
                switch frame {
                case .text(let text):
                    if case .ownership = try? WebControlEnvelope.parse(Data(text.utf8)) {
                        sawOwnership = true
                    }
                case .paged(.checkpoint(let cp)):
                    #expect(cp.ready == ready)
                    sawReady = true
                case .binary(let data):
                    if String(decoding: data, as: UTF8.self).contains("hello-from-v3") {
                        sawOutput = true
                    }
                default:
                    break
                }
            }
            #expect(sawOwnership && sawReady && sawOutput)
            terminal.close()
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }

    @Test("""
    @spec REMOTE-36.11: When a client sends `pause` and later sends `resume(incarnation, mutationEpoch, lastSeq)` either on the same channel or across a brief reconnect via `TerminalAttachRequest`, the host shall replay only the missed PTY bytes when `(incarnation, mutationEpoch)` matches within the delta buffer without re-sending a full checkpoint.
    """, .timeLimit(.minutes(1)))
    func pauseResumeInChannelAndAcrossReconnectReplaysOnlyDelta() async throws {
        try await exerciseWarmResume(targetStillRegistered: true)
    }

    @Test("@spec REMOTE-36.34: When a peer resumes a parked terminal, the host shall require the pane or outward relay alias to remain registered.", .timeLimit(.minutes(1)))
    func removedPaneCannotResumeParkedStream() async throws {
        try await exerciseWarmResume(targetStillRegistered: false)
    }

    private func exerciseWarmResume(targetStillRegistered: Bool) async throws {
        await TerminalWarmSessionStore.shared.evictAll()
        let fx = try makeFixtureKeys()

        let stream = ScriptablePagedStream()
        let ready = Data("INITIAL-CHECKPOINT".utf8)
        let server = DirectSSHHostServer(
            hostKey: fx.hostKey,
            trustedPeerStore: fx.store,
            streamFactory: { _, _ in DummyByteStream() },
            pagedFactory: { _, _ in stream },
            validateWarmTarget: { target in
                guard targetStillRegistered else { throw HostRuntimeError.notFound(target) }
            },
            panesStateSubscribe: { _ in .init {} },
            paneControlMutator: { _ in .ok },
            displayOwnershipStore: .init()
        )
        let client = DirectSSHHostConnection(clientKey: fx.clientKey, expectedHostFingerprint: fx.hostFP)
        let cleanup = {
            await client.close()
            await server.close()
            await TerminalWarmSessionStore.shared.evictAll()
            try? FileManager.default.removeItem(at: fx.tempDir)
        }
        do {
            let port = try await server.start(host: "127.0.0.1", port: 0)
            try await client.connect(host: "127.0.0.1", port: port)

            let hello = TerminalAttachHello(
                clientID: DisplayClientID("ios-resume"),
                kind: .ios,
                role: .interactive,
                visible: true,
                cols: 80,
                rows: 24
            )
            let first = try await client.openTerminalSession(sessionName: "s-resume", preferPaged: true, hello: hello)
            stream.yield(.checkpoint(.init(incarnation: 77, id: 1, cols: 80, rows: 24, ready: ready, hasPrimaryHistory: false, hasAlternateHistory: false)))
            stream.yield(.output(Data("AAA\u{1b}[?2026l".utf8)))

            var incarnation: UInt64 = 0
            var mutationEpoch: UInt64 = 0
            var receivedBytes = Data()
            while receivedBytes.count < "AAA\u{1b}[?2026l".utf8.count || incarnation == 0 {
                let frame = try await first.receive()
                switch frame {
                case .text(let text):
                    if case .streamSync(let inc, let epoch, _) = try? WebControlEnvelope.parse(Data(text.utf8)) {
                        incarnation = inc
                        mutationEpoch = epoch
                    }
                case .binary(let data):
                    receivedBytes.append(data)
                default:
                    break
                }
            }
            #expect(incarnation == 77)
            let seqBeforePause = UInt64(receivedBytes.count)

            // 1. In-channel pause -> host buffers delta without sending -> resume replays only missed bytes!
            await first.sendPause()
            try await Task.sleep(for: .milliseconds(50))
            let missedInChannel = Data("DELTA-1".utf8)
            stream.yield(.output(missedInChannel))
            try await Task.sleep(for: .milliseconds(50))
            await first.sendResume(incarnation: incarnation, mutationEpoch: mutationEpoch, lastSeq: seqBeforePause)

            var sawAck = false
            var delta1 = Data()
            while !sawAck || delta1.count < missedInChannel.count {
                let frame = try await first.receive()
                switch frame {
                case .text(let text):
                    if case .resumeAck(let inc, let epoch, let fromSeq, let currentSeq) = try? WebControlEnvelope.parse(Data(text.utf8)) {
                        #expect(inc == incarnation && epoch == mutationEpoch)
                        #expect(fromSeq == seqBeforePause && currentSeq == seqBeforePause + UInt64(missedInChannel.count))
                        sawAck = true
                    }
                case .binary(let data):
                    delta1.append(data)
                case .paged(.checkpoint):
                    Issue.record("in-channel resume must not resend full checkpoint")
                default:
                    break
                }
            }
            #expect(delta1 == missedInChannel)

            // 2. Cross-reconnect warm park: pause + close -> poll parkedCount -> emit DELTA-2 while disconnected -> reconnect!
            let seqBeforeDisconnect = seqBeforePause + UInt64(missedInChannel.count)
            await first.sendPause()
            try await Task.sleep(for: .milliseconds(50))
            first.close()
            for _ in 0..<100 {
                if await TerminalWarmSessionStore.shared.parkedCount > 0 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await TerminalWarmSessionStore.shared.parkedCount == 1)

            let missedWhileBackgrounded = Data("DELTA-2".utf8)
            stream.yield(.output(missedWhileBackgrounded))
            try await Task.sleep(for: .milliseconds(40))

            if !targetStillRegistered {
                await #expect(throws: (any Error).self) {
                    _ = try await client.openTerminalSession(sessionName: "s-resume", preferPaged: true, hello: hello,
                        resume: TerminalResumeCursor(incarnation: incarnation, mutationEpoch: mutationEpoch, lastSeq: seqBeforeDisconnect))
                }
                await cleanup()
                return
            }
            let second = try await client.openTerminalSession(
                sessionName: "s-resume",
                preferPaged: true,
                hello: hello,
                resume: TerminalResumeCursor(incarnation: incarnation, mutationEpoch: mutationEpoch, lastSeq: seqBeforeDisconnect)
            )
            var sawReconnectAck = false
            var delta2 = Data()
            while !sawReconnectAck || delta2.count < missedWhileBackgrounded.count {
                let frame = try await second.receive()
                switch frame {
                case .text(let text):
                    if case .resumeAck(let inc, let epoch, let fromSeq, let currentSeq) = try? WebControlEnvelope.parse(Data(text.utf8)) {
                        #expect(inc == incarnation && epoch == mutationEpoch)
                        #expect(fromSeq == seqBeforeDisconnect && currentSeq == seqBeforeDisconnect + UInt64(missedWhileBackgrounded.count))
                        sawReconnectAck = true
                    }
                case .binary(let data):
                    delta2.append(data)
                case .paged(.checkpoint):
                    Issue.record("warm cross-reconnect resume must not resend full checkpoint")
                default:
                    break
                }
            }
            #expect(delta2 == missedWhileBackgrounded)
            second.close()
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }

    /// The pane's own host still sees a parked relay as shown, because a pause
    /// can be lost when the connection closes right behind it. Only a hidden
    /// report first makes the device's return a new opening there.
    @Test("Reclaiming a parked relay hides it before showing it again", .timeLimit(.minutes(1)))
    func reclaimedRelayIsANewOpeningOnItsHost() async throws {
        await TerminalWarmSessionStore.shared.evictAll()
        let fx = try makeFixtureKeys()
        let relay = RecordingRelayedPagedStream()
        let server = DirectSSHHostServer(
            hostKey: fx.hostKey,
            trustedPeerStore: fx.store,
            streamFactory: { _, _ in DummyByteStream() },
            pagedFactory: { _, _ in relay },
            validateWarmTarget: { _ in },
            panesStateSubscribe: { _ in .init {} },
            paneControlMutator: { _ in .ok },
            displayOwnershipStore: .init()
        )
        let client = DirectSSHHostConnection(clientKey: fx.clientKey, expectedHostFingerprint: fx.hostFP)
        let cleanup = {
            await client.close()
            await server.close()
            await TerminalWarmSessionStore.shared.evictAll()
            try? FileManager.default.removeItem(at: fx.tempDir)
        }
        do {
            let port = try await server.start(host: "127.0.0.1", port: 0)
            try await client.connect(host: "127.0.0.1", port: port)
            let hello = TerminalAttachHello(
                clientID: DisplayClientID("ios-relay"), kind: .ios, role: .interactive, visible: true, cols: 80, rows: 24
            )
            let first = try await client.openTerminalSession(sessionName: "s-relay", preferPaged: true, hello: hello)
            relay.yield(.checkpoint(.init(incarnation: 55, id: 1, cols: 80, rows: 24, ready: Data("READY".utf8),
                                          hasPrimaryHistory: false, hasAlternateHistory: false)))
            var cursor: TerminalResumeCursor?
            while cursor == nil {
                if case .text(let text) = try await first.receive(),
                   case let .streamSync(incarnation, epoch, seq)? = try? WebControlEnvelope.parse(Data(text.utf8)) {
                    cursor = TerminalResumeCursor(incarnation: incarnation, mutationEpoch: epoch, lastSeq: seq)
                }
            }
            await first.closeAfterPause(flushTimeout: .milliseconds(250))
            for _ in 0..<200 where await TerminalWarmSessionStore.shared.parkedCount == 0 {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await TerminalWarmSessionStore.shared.parkedCount == 1)

            let second = try await client.openTerminalSession(
                sessionName: "s-relay", preferPaged: true, hello: hello, resume: cursor
            )
            for _ in 0..<200 where relay.controls.last != "visible" {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(relay.controls == ["hidden", "resume", "visible"])
            second.close()
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }

    @Test("""
    @spec REMOTE-36.14: When `TerminalSessionClient.closeAfterPause(flushTimeout:)` runs immediately before the parent SSH connection closes, the client shall flush `.pause` ahead of channel close within the bounded timeout so the host parks the warm stream in `TerminalWarmSessionStore` and replays only missed delta bytes on reconnect.
    """, .timeLimit(.minutes(1)))
    func closeAfterPauseFlushBeforeImmediateParentCloseParksWarmStream() async throws {
        await TerminalWarmSessionStore.shared.evictAll()
        let fx = try makeFixtureKeys()
        let stream = ScriptablePagedStream()
        let server = DirectSSHHostServer(
            hostKey: fx.hostKey,
            trustedPeerStore: fx.store,
            streamFactory: { _, _ in DummyByteStream() },
            pagedFactory: { _, _ in stream },
            validateWarmTarget: { target in
                guard target == "s-bg-race" else { throw HostRuntimeError.notFound(target) }
            },
            panesStateSubscribe: { _ in .init {} },
            paneControlMutator: { _ in .ok },
            displayOwnershipStore: .init()
        )
        let firstConn = DirectSSHHostConnection(clientKey: fx.clientKey, expectedHostFingerprint: fx.hostFP)
        let secondConn = DirectSSHHostConnection(clientKey: fx.clientKey, expectedHostFingerprint: fx.hostFP)
        let cleanup = {
            await firstConn.close()
            await secondConn.close()
            await server.close()
            await TerminalWarmSessionStore.shared.evictAll()
            try? FileManager.default.removeItem(at: fx.tempDir)
        }
        do {
            let port = try await server.start(host: "127.0.0.1", port: 0)
            try await firstConn.connect(host: "127.0.0.1", port: port)

            let hello = TerminalAttachHello(
                clientID: DisplayClientID("ios-bg-race"),
                kind: .ios,
                role: .interactive,
                visible: true,
                cols: 80,
                rows: 24
            )
            let terminal = try await firstConn.openTerminalSession(
                sessionName: "s-bg-race",
                preferPaged: true,
                hello: hello
            )
            stream.yield(.checkpoint(.init(
                incarnation: 88, id: 1, cols: 80, rows: 24,
                ready: Data("READY".utf8),
                hasPrimaryHistory: false, hasAlternateHistory: false
            )))
            stream.yield(.output(Data("PRE-BG\u{1b}[?2026l".utf8)))

            var incarnation: UInt64 = 0
            var mutationEpoch: UInt64 = 0
            var received = Data()
            while received.count < "PRE-BG\u{1b}[?2026l".utf8.count || incarnation == 0 {
                let frame = try await terminal.receive()
                switch frame {
                case .text(let text):
                    if case .streamSync(let inc, let epoch, _) = try? WebControlEnvelope.parse(Data(text.utf8)) {
                        incarnation = inc
                        mutationEpoch = epoch
                    }
                case .binary(let data):
                    received.append(data)
                default:
                    break
                }
            }
            let seqBeforeBackground = UInt64(received.count)

            // Simulate iOS .background: await bounded pause flush, then IMMEDIATELY
            // tear down the parent SSH transport with zero sleep in between.
            await terminal.closeAfterPause(flushTimeout: .milliseconds(250))
            await firstConn.close()

            for _ in 0..<100 {
                if await TerminalWarmSessionStore.shared.parkedCount > 0 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await TerminalWarmSessionStore.shared.parkedCount == 1)

            let missed = Data("MISSED-IN-BG".utf8)
            stream.yield(.output(missed))
            try await Task.sleep(for: .milliseconds(40))

            // Foreground on a brand new SSH connection and reclaim with delta only.
            try await secondConn.connect(host: "127.0.0.1", port: port)
            let resumed = try await secondConn.openTerminalSession(
                sessionName: "s-bg-race",
                preferPaged: true,
                hello: hello,
                resume: TerminalResumeCursor(
                    incarnation: incarnation,
                    mutationEpoch: mutationEpoch,
                    lastSeq: seqBeforeBackground
                )
            )
            var sawAck = false
            var delta = Data()
            while !sawAck || delta.count < missed.count {
                let frame = try await resumed.receive()
                switch frame {
                case .text(let text):
                    if case .resumeAck(let inc, let epoch, let fromSeq, let currentSeq) = try? WebControlEnvelope.parse(Data(text.utf8)) {
                        #expect(inc == incarnation && epoch == mutationEpoch)
                        #expect(fromSeq == seqBeforeBackground && currentSeq == seqBeforeBackground + UInt64(missed.count))
                        sawAck = true
                    }
                case .binary(let data):
                    delta.append(data)
                case .paged(.checkpoint):
                    Issue.record("reclaimed warm session must not resend full checkpoint")
                default:
                    break
                }
            }
            #expect(delta == missed)
            resumed.close()
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }

    @Test("""
    @spec TERM-12.83: When a terminal client reports `visibility(.hidden)`, the host shall pause live PTY output streaming and replay only missed bytes on returning to `visible`; when `visibility(.preview)` is active, the host shall suppress raw live PTY streaming, throttle updates to delta bytes when missed output is small and fall back to compact viewport checkpoints on overflow or above threshold, and replay missed delta bytes on returning to `visible` before forcing a full checkpoint.
    """, .timeLimit(.minutes(1)))
    func visibilityHiddenPausesAndPreviewThrottlesToCheckpoints() async throws {
        let fx = try makeFixtureKeys()
        let stream = ScriptablePagedStream()
        let server = DirectSSHHostServer(
            hostKey: fx.hostKey,
            trustedPeerStore: fx.store,
            streamFactory: { _, _ in DummyByteStream() },
            pagedFactory: { _, _ in stream },
            panesStateSubscribe: { _ in .init {} },
            paneControlMutator: { _ in .ok },
            displayOwnershipStore: .init()
        )
        let client = DirectSSHHostConnection(clientKey: fx.clientKey, expectedHostFingerprint: fx.hostFP)
        let cleanup = {
            await client.close()
            await server.close()
            try? FileManager.default.removeItem(at: fx.tempDir)
        }
        do {
            let port = try await server.start(host: "127.0.0.1", port: 0)
            try await client.connect(host: "127.0.0.1", port: port)

            let terminal = try await client.openTerminalSession(
                sessionName: "s-vis",
                preferPaged: true,
                visibility: .preview
            )
            // Emit rapid live PTY bursts while in .preview: host must suppress raw live bytes
            // and request a throttled viewport checkpoint instead!
            for i in 0..<10 {
                stream.yield(.output(Data("spinner-\(i)\r\n".utf8)))
            }
            // Wait for the throttled preview checkpoint request to reach the stream.
            for _ in 0..<40 {
                if stream.checkpointRequestCount > 0 { break }
                try await Task.sleep(for: .milliseconds(40))
            }
            #expect(stream.checkpointRequestCount >= 1)
            terminal.close()
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }

    @Test("""
    @spec TERM-12.84: When a client pipelines two or more history page requests in flight on a paged terminal channel, `TerminalSessionHandler` shall forward them in strict FIFO order without dropping concurrent requests and deliver each page back to the client.
    """, .timeLimit(.minutes(1)))
    func serverPipelinesMultipleHistoryRequestsInFIFOOrder() async throws {
        let fx = try makeFixtureKeys()
        let stream = ScriptablePagedStream()
        let server = DirectSSHHostServer(
            hostKey: fx.hostKey,
            trustedPeerStore: fx.store,
            streamFactory: { _, _ in DummyByteStream() },
            pagedFactory: { _, _ in stream },
            panesStateSubscribe: { _ in .init {} },
            paneControlMutator: { _ in .ok },
            displayOwnershipStore: .init()
        )
        let client = DirectSSHHostConnection(clientKey: fx.clientKey, expectedHostFingerprint: fx.hostFP)
        let cleanup = {
            await client.close()
            await server.close()
            try? FileManager.default.removeItem(at: fx.tempDir)
        }
        do {
            let port = try await server.start(host: "127.0.0.1", port: 0)
            try await client.connect(host: "127.0.0.1", port: port)

            let terminal = try await client.openTerminalSession(sessionName: "s-pipe", preferPaged: true)
            let req0 = PagedTerminalHistoryRequest(incarnation: 5, checkpointID: 1, requestID: 1, ordinal: 0, screen: 0)
            let req1 = PagedTerminalHistoryRequest(incarnation: 5, checkpointID: 1, requestID: 2, ordinal: 1, screen: 0)
            let req2 = PagedTerminalHistoryRequest(incarnation: 5, checkpointID: 1, requestID: 3, ordinal: 2, screen: 0)

            // Pipeline 3 concurrent history requests BEFORE any page reply is emitted!
            try await terminal.send(.text(PagedTerminalEnvelope(request: .history(req0)).encoded()))
            try await terminal.send(.text(PagedTerminalEnvelope(request: .history(req1)).encoded()))
            try await terminal.send(.text(PagedTerminalEnvelope(request: .history(req2)).encoded()))

            for _ in 0..<50 {
                if stream.receivedHistoryRequests.count == 3 { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(stream.receivedHistoryRequests.map(\.ordinal) == [0, 1, 2])

            // Respond to all 3 pipelined pages and verify every page arrives on the client.
            for req in [req0, req1, req2] {
                stream.yield(.page(.init(
                    incarnation: req.incarnation,
                    checkpointID: req.checkpointID,
                    requestID: req.requestID,
                    ordinal: req.ordinal,
                    screen: req.screen,
                    data: Data("PAGE-\(req.ordinal)".utf8),
                    complete: req.ordinal == 2
                )))
            }
            var receivedOrdinals: [UInt64] = []
            while receivedOrdinals.count < 3 {
                if case .paged(.page(let page)) = try await terminal.receive() {
                    receivedOrdinals.append(page.ordinal)
                }
            }
            #expect(receivedOrdinals == [0, 1, 2])
            terminal.close()
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }

    @Test("""
    @spec REMOTE-36.13: When a Mac relay forwards compressed `PagedTerminalBinary` checkpoints and pages between peers sharing the same binary paging version, `RelayedPagedTerminalStream` and `TerminalSessionHandler` shall forward the opaque compressed wire bytes without inflating or re-encoding the payload.
    """, .timeLimit(.minutes(1)))
    func zeroCopyPagedTerminalBinaryRelayForwarding() async throws {
        let fx = try makeFixtureKeys()
        defer { try? FileManager.default.removeItem(at: fx.tempDir) }

        let upstreamStream = ScriptablePagedStream()
        let bigReady = Data(String(repeating: "ZERO-COPY-RELAY-CHECKPOINT-ROW ", count: 2000).utf8)
        let checkpoint = PagedTerminalCheckpoint(
            incarnation: 42, id: 7, cols: 120, rows: 40,
            ready: bigReady, hasPrimaryHistory: false, hasAlternateHistory: false
        )
        let expectedWire = try PagedTerminalBinary.encode(.checkpoint(checkpoint), compressed: true)
        let meta = try PagedTerminalBinary.decodeMetadata(expectedWire)
        #expect(meta.isCompressed)
        #expect(meta.checkpointGrid?.cols == 120 && meta.checkpointGrid?.rows == 40)

        // Upstream host (Linux runner / Mac B)
        let upstreamServer = DirectSSHHostServer(
            hostKey: fx.hostKey,
            trustedPeerStore: fx.store,
            streamFactory: { _, _ in DummyByteStream() },
            pagedFactory: { _, _ in upstreamStream },
            panesStateSubscribe: { _ in .init {} },
            paneControlMutator: { _ in .ok },
            displayOwnershipStore: .init()
        )
        let relayUpstreamConn = DirectSSHHostConnection(clientKey: fx.clientKey, expectedHostFingerprint: fx.hostFP)

        // Spy wrapper around the relay's upstream WebSocketClient to capture the exact
        // compressed PagedTerminalBinary wire bytes emitted by upstreamServer and prove
        // Mac A forwards those exact opaque bytes without inflating or re-encoding.
        let spyBox = SpyBox<ForwardingWebSocketSpy>()

        // Relay host (Mac A) using passThroughBinaryPaging: true -> RelayedPagedTerminalStream
        let relayServer = DirectSSHHostServer(
            hostKey: fx.hostKey,
            trustedPeerStore: fx.store,
            streamFactory: { _, _ in DummyByteStream() },
            pagedFactory: { name, grid in
                let downstreamClient = try await relayUpstreamConn.openTerminalSession(
                    sessionName: name,
                    preferPaged: true,
                    initialGrid: grid,
                    passThroughBinaryPaging: true
                )
                let spy = ForwardingWebSocketSpy(base: downstreamClient)
                spyBox.value = spy
                return try RelayedPagedTerminalStream(client: spy)
            },
            panesStateSubscribe: { _ in .init {} },
            paneControlMutator: { _ in .ok },
            displayOwnershipStore: .init()
        )
        let viewerConn = DirectSSHHostConnection(clientKey: fx.clientKey, expectedHostFingerprint: fx.hostFP)
        let cleanup = {
            await viewerConn.close()
            await relayServer.close()
            await relayUpstreamConn.close()
            await upstreamServer.close()
            try? FileManager.default.removeItem(at: fx.tempDir)
        }
        do {
            let upstreamPort = try await upstreamServer.start(host: "127.0.0.1", port: 0)
            try await relayUpstreamConn.connect(host: "127.0.0.1", port: upstreamPort)

            let relayPort = try await relayServer.start(host: "127.0.0.1", port: 0)
            try await viewerConn.connect(host: "127.0.0.1", port: relayPort)

            // Viewer connects with passThroughBinaryPaging to inspect the exact forwarded wire bytes!
            let viewerTerminal = try await viewerConn.openTerminalSession(
                sessionName: "s-relay",
                preferPaged: true,
                passThroughBinaryPaging: true
            )
            upstreamStream.yield(.checkpoint(checkpoint))

            var forwardedWire: Data?
            while forwardedWire == nil {
                if case .rawPaged(let raw) = try await viewerTerminal.receive() {
                    forwardedWire = raw.wire
                }
            }
            let upstreamWire = try #require(spyBox.value?.capturedRawWires.first)
            // Exact byte-for-byte identity with upstreamServer's compressed wire bytes proves
            // zero decode/re-encode occurred through Mac A!
            #expect(forwardedWire == upstreamWire)
            #expect(try PagedTerminalBinary.decode(try #require(forwardedWire)) == .checkpoint(checkpoint))
            viewerTerminal.close()
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }

    @Test("""
    @spec CHROME-3.10: When a client opens `chrome-tabs-v3@graftty.dev`, the host shall push binary JPEG frames (`\\x89GCF`) immediately upon CDP `screencastFrame` arrival with latest-frame-wins backpressure, while older clients and hosts continue to interoperate via `chrome-tabs-v2` / `v1` polling.
    """, .timeLimit(.minutes(1)))
    func chromeTabsV3ServerPushBinaryJPEGOverSSHLoopback() async throws {
        let fx = try makeFixtureKeys()
        defer { try? FileManager.default.removeItem(at: fx.tempDir) }

        final class SinkBox: @unchecked Sendable {
            private let lock = NSLock()
            private var _sink: ChromeTabChannelHandler.FrameSink?
            var sink: ChromeTabChannelHandler.FrameSink? {
                get { lock.withLock { _sink } }
                set { lock.withLock { _sink = newValue } }
            }
        }
        let sinkBox = SinkBox()

        let server = DirectSSHHostServer(
            hostKey: fx.hostKey,
            trustedPeerStore: fx.store,
            streamFactory: { _, _ in DummyByteStream() },
            panesStateSubscribe: { _ in .init {} },
            paneControlMutator: { _ in .ok },
            chromeTabMutator: { _, _, _ in
                ChromeTabResponse(state: ChromeTabState(
                    tabs: [ChromeTab(id: "t1", title: "Home", url: "https://graftty.dev")],
                    selectedTabID: "t1",
                    frame: nil,
                    width: ChromeTabFrame.viewportWidth,
                    height: ChromeTabFrame.viewportHeight,
                    viewportID: 1
                ))
            },
            chromeTabRegisterFrameSink: { _, sink in
                sinkBox.sink = sink
            },
            displayOwnershipStore: .init()
        )
        let client = DirectSSHHostConnection(clientKey: fx.clientKey, expectedHostFingerprint: fx.hostFP)
        let cleanup = {
            await client.close()
            await server.close()
            try? FileManager.default.removeItem(at: fx.tempDir)
        }
        do {
            let port = try await server.start(host: "127.0.0.1", port: 0)
            try await client.connect(host: "127.0.0.1", port: port)

            let chrome = try await client.makeChromeTabClient()
            try await chrome.open()
            let pushedStream = try #require(chrome.pushedFrames, "chrome-tabs-v3 must provide a pushedFrames stream")

            // Regular RPC still works concurrently with push frames.
            let listReply = try await chrome.send(.init(target: "pane-1", action: .list))
            #expect(listReply.state?.selectedTabID == "t1")

            // Wait for sink registration, then simulate CDP screencastFrame arrival.
            for _ in 0..<50 {
                if sinkBox.sink != nil { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let sink = try #require(sinkBox.sink)
            let jpegBytes = Data([0xFF, 0xD8, 0xFF, 0xE0] + Array(repeating: UInt8(0x42), count: 2048) + [0xFF, 0xD9])
            let expected = ChromeTabFrame(
                tabID: "t1",
                jpeg: jpegBytes,
                sequence: 11,
                width: ChromeTabFrame.viewportWidth,
                height: ChromeTabFrame.viewportHeight,
                viewportID: 1
            )
            await sink(expected)

            var iterator = pushedStream.makeAsyncIterator()
            let received = try #require(await iterator.next())
            #expect(received == expected)
            chrome.close()
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }

    @Test("""
    @spec REMOTE-36.35: When a peer sends an in-channel resume cursor behind the host's last sent sequence on an open terminal channel, the host shall clamp replay to the last sent sequence so in-flight bytes are not duplicated, and if the cursor exceeds the last sent sequence, the host shall request a fresh checkpoint or close a non-paged channel.
    """, .timeLimit(.minutes(1)))
    func inChannelResumeClampsLaggingCursorAndRejectsAheadCursor() async throws {
        await TerminalWarmSessionStore.shared.evictAll()
        let fx = try makeFixtureKeys()
        let stream = ScriptablePagedStream()
        let server = DirectSSHHostServer(
            hostKey: fx.hostKey,
            trustedPeerStore: fx.store,
            streamFactory: { _, _ in DummyByteStream() },
            pagedFactory: { _, _ in stream },
            panesStateSubscribe: { _ in .init {} },
            paneControlMutator: { _ in .ok },
            displayOwnershipStore: .init()
        )
        let client = DirectSSHHostConnection(clientKey: fx.clientKey, expectedHostFingerprint: fx.hostFP)
        let cleanup = {
            await client.close()
            await server.close()
            await TerminalWarmSessionStore.shared.evictAll()
            try? FileManager.default.removeItem(at: fx.tempDir)
        }
        do {
            let port = try await server.start(host: "127.0.0.1", port: 0)
            try await client.connect(host: "127.0.0.1", port: port)

            let hello = TerminalAttachHello(
                clientID: DisplayClientID("relay-same-channel"),
                kind: .mac,
                role: .interactive,
                visible: true,
                cols: 80,
                rows: 24
            )
            let channel = try await client.openTerminalSession(sessionName: "s-clamp", preferPaged: true, hello: hello)
            let ready = Data([0x47, 0x54, 0x53, 0x4E, 0x01, 0x00, 0x00, 0x00])
            stream.yield(.checkpoint(.init(
                incarnation: 91, id: 1, cols: 80, rows: 24,
                ready: ready, hasPrimaryHistory: false, hasAlternateHistory: false
            )))
            let deliveredBeforePause = Data("FIRST-".utf8)
            let inFlightBeforePause = Data("INFLIGHT-".utf8)
            let totalBeforePause = deliveredBeforePause + inFlightBeforePause
            // Flush immediately with sync-output-end marker so host writes all bytes before pause.
            let flushMarker = Data("\u{1b}[?2026l".utf8)
            stream.yield(.output(totalBeforePause + flushMarker))

            var incarnation: UInt64 = 0
            var mutationEpoch: UInt64 = 0
            var receivedBeforePause = Data()
            while receivedBeforePause.count < (totalBeforePause + flushMarker).count || incarnation == 0 {
                let frame = try await channel.receive()
                switch frame {
                case .text(let text):
                    if case .streamSync(let inc, let epoch, _) = try? WebControlEnvelope.parse(Data(text.utf8)) {
                        incarnation = inc
                        mutationEpoch = epoch
                    }
                case .binary(let data):
                    receivedBeforePause.append(data)
                default:
                    break
                }
            }
            let lastSentSeq = UInt64(receivedBeforePause.count)
            let laggingCursorSeq = UInt64(deliveredBeforePause.count)
            #expect(laggingCursorSeq < lastSentSeq)

            // 1. Pause, emit new output while paused, then send a lagging in-channel resume cursor
            // (modeling a relay whose parked hub had not yet drained in-flight bytes from upstream).
            await channel.sendPause()
            try await Task.sleep(for: .milliseconds(50))
            let missedWhilePaused = Data("POST-PAUSE".utf8)
            stream.yield(.output(missedWhilePaused))
            try await Task.sleep(for: .milliseconds(50))
            await channel.sendResume(incarnation: incarnation, mutationEpoch: mutationEpoch, lastSeq: laggingCursorSeq)

            var sawAck = false
            var resumedBytes = Data()
            while !sawAck || resumedBytes.count < missedWhilePaused.count {
                let frame = try await channel.receive()
                switch frame {
                case .text(let text):
                    if case .resumeAck(let inc, let epoch, let fromSeq, let currentSeq) = try? WebControlEnvelope.parse(Data(text.utf8)) {
                        #expect(inc == incarnation && epoch == mutationEpoch)
                        #expect(fromSeq == lastSentSeq)
                        #expect(currentSeq == lastSentSeq + UInt64(missedWhilePaused.count))
                        sawAck = true
                    }
                case .binary(let data):
                    resumedBytes.append(data)
                case .paged(.checkpoint):
                    Issue.record("Lagging in-channel resume must clamp to lastSentCursor rather than sending a checkpoint")
                default:
                    break
                }
            }
            #expect(resumedBytes == missedWhilePaused)

            // 2. Ahead/drifted cursor (> lastSentCursor.lastSeq) must NOT silently skip bytes;
            // the host must request a fresh checkpoint instead.
            let currentLastSent = lastSentSeq + UInt64(missedWhilePaused.count)
            await channel.sendPause()
            try await Task.sleep(for: .milliseconds(100))
            stream.yield(.output(Data("NEVER-SKIP-THESE-BYTES".utf8)))
            try await Task.sleep(for: .milliseconds(50))
            await channel.sendResume(incarnation: incarnation, mutationEpoch: mutationEpoch, lastSeq: currentLastSent + 5)

            for _ in 0..<100 where stream.checkpointRequestCount == 0 {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(stream.checkpointRequestCount == 1)
            channel.close()

            // 3. On a non-paged channel, an ahead/drifted in-channel resume cursor closes the channel cleanly.
            let nonPaged = try await client.openTerminalSession(sessionName: "s-clamp-nonpaged", preferPaged: false, hello: hello)
            await nonPaged.sendPause()
            try await Task.sleep(for: .milliseconds(50))
            await nonPaged.sendResume(incarnation: 1, mutationEpoch: 0, lastSeq: 999)
            await #expect(throws: (any Error).self) {
                while true {
                    _ = try await nonPaged.receive()
                }
            }
            nonPaged.close()
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }

    @Test("""
    @spec REMOTE-36.36: When an upstream host sends streamSync after advancing its mutation epoch ahead of a Mac relay, the relay shall adopt the upstream stream cursor and propagate streamSync downstream so subsequent fast-resumes remain aligned.
    """, .timeLimit(.minutes(1)))
    func relayAdoptsUpstreamStreamSyncMutationEpochForFastResume() async throws {
        await TerminalWarmSessionStore.shared.evictAll()
        let fx = try makeFixtureKeys()
        let upstreamStream = ScriptablePagedStream()
        let upstreamServer = DirectSSHHostServer(
            hostKey: fx.hostKey,
            trustedPeerStore: fx.store,
            streamFactory: { _, _ in DummyByteStream() },
            pagedFactory: { _, _ in upstreamStream },
            panesStateSubscribe: { _ in .init {} },
            paneControlMutator: { _ in .ok },
            displayOwnershipStore: .init()
        )
        let relayUpstreamConn = DirectSSHHostConnection(clientKey: fx.clientKey, expectedHostFingerprint: fx.hostFP)
        let pauseSpyBox = SpyBox<ForwardingWebSocketSpy>()
        let relayServer = DirectSSHHostServer(
            hostKey: fx.hostKey,
            trustedPeerStore: fx.store,
            streamFactory: { _, _ in DummyByteStream() },
            pagedFactory: { name, grid in
                let upstreamClient = try await relayUpstreamConn.openTerminalSession(
                    sessionName: name,
                    preferPaged: true,
                    initialGrid: grid,
                    passThroughBinaryPaging: true
                )
                let spy = ForwardingWebSocketSpy(base: upstreamClient)
                pauseSpyBox.value = spy
                return try RelayedPagedTerminalStream(
                    client: spy,
                    initialGrid: grid ?? .daemonFallback
                )
            },
            validateWarmTarget: { _ in },
            panesStateSubscribe: { _ in .init {} },
            paneControlMutator: { _ in .ok },
            displayOwnershipStore: .init()
        )
        let downstreamConn = DirectSSHHostConnection(clientKey: fx.clientKey, expectedHostFingerprint: fx.hostFP)
        let cleanup = {
            await downstreamConn.close()
            await relayServer.close()
            await relayUpstreamConn.close()
            await upstreamServer.close()
            await TerminalWarmSessionStore.shared.evictAll()
            try? FileManager.default.removeItem(at: fx.tempDir)
        }
        do {
            let upstreamPort = try await upstreamServer.start(host: "127.0.0.1", port: 0)
            try await relayUpstreamConn.connect(host: "127.0.0.1", port: upstreamPort)
            let relayPort = try await relayServer.start(host: "127.0.0.1", port: 0)
            try await downstreamConn.connect(host: "127.0.0.1", port: relayPort)

            let hello = TerminalAttachHello(
                clientID: DisplayClientID("ios-relayed-epoch"),
                kind: .ios,
                role: .interactive,
                visible: true,
                cols: 80,
                rows: 24
            )
            let first = try await downstreamConn.openTerminalSession(sessionName: "s-relay-epoch", preferPaged: true, hello: hello)
            let ready = Data([0x47, 0x54, 0x53, 0x4E, 0x01, 0x00, 0x00, 0x00])
            upstreamStream.yield(.checkpoint(.init(
                incarnation: 88, id: 1, cols: 80, rows: 24,
                ready: ready, hasPrimaryHistory: false, hasAlternateHistory: false
            )))
            let chunkA = Data("ALPHA\u{1b}[?2026l".utf8)
            upstreamStream.yield(.output(chunkA))

            var cursor = TerminalResumeCursor(incarnation: 0, mutationEpoch: 0, lastSeq: 0)
            var gotA = Data()
            while gotA.count < chunkA.count || cursor.incarnation == 0 {
                let frame = try await first.receive()
                switch frame {
                case .text(let text):
                    if case .streamSync(let inc, let epoch, let seq) = try? WebControlEnvelope.parse(Data(text.utf8)) {
                        cursor = TerminalResumeCursor(incarnation: inc, mutationEpoch: epoch, lastSeq: seq)
                    }
                case .binary(let data):
                    gotA.append(data)
                default:
                    break
                }
            }
            cursor = TerminalResumeCursor(
                incarnation: cursor.incarnation,
                mutationEpoch: cursor.mutationEpoch,
                lastSeq: cursor.lastSeq + UInt64(gotA.count)
            )
            #expect(cursor.incarnation == 88)
            #expect(cursor.mutationEpoch == 0)

            // Pause downstream so relay parks its hub and pauses upstream.
            await first.sendPause()
            for _ in 0..<200 where (pauseSpyBox.value?.pauseCount ?? 0) == 0 {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect((pauseSpyBox.value?.pauseCount ?? 0) >= 1)
            // Allow upstream's SSH event loop to process the forwarded .pause before yielding .grid.
            try await Task.sleep(for: .milliseconds(100))
            first.close()
            for _ in 0..<100 where await TerminalWarmSessionStore.shared.parkedCount == 0 {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await TerminalWarmSessionStore.shared.parkedCount == 1)

            // Emit a grid change on upstream while paused -> upstream bumps mutationEpoch 0 -> 1 and suppresses .grid.
            upstreamStream.yield(.grid(cols: 90, rows: 30))
            try await Task.sleep(for: .milliseconds(100))

            // Reconnect downstream with (88, 0, seq) -> relay reclaims and sends .resume(88, 0, seq) upstream
            // -> upstream detects epoch mismatch and requests a fresh checkpoint!
            let second = try await downstreamConn.openTerminalSession(
                sessionName: "s-relay-epoch", preferPaged: true, hello: hello, resume: cursor
            )
            for _ in 0..<100 where upstreamStream.checkpointRequestCount == 0 {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(upstreamStream.checkpointRequestCount == 1)

            #expect(pauseSpyBox.value?.visibility == .visible)

            // Upstream delivers replacement checkpoint (epoch 1 -> 2) + output B.
            upstreamStream.yield(.checkpoint(.init(
                incarnation: 88, id: 2, cols: 90, rows: 30,
                ready: ready, hasPrimaryHistory: false, hasAlternateHistory: false
            )))
            let chunkB = Data("BRAVO\u{1b}[?2026l".utf8)
            upstreamStream.yield(.output(chunkB))

            var syncedEpoch: UInt64 = 0
            var gotB = Data()
            while gotB.count < chunkB.count || syncedEpoch < 2 {
                let frame = try await second.receive()
                switch frame {
                case .text(let text):
                    if case .streamSync(let inc, let epoch, _) = try? WebControlEnvelope.parse(Data(text.utf8)),
                       inc == 88 {
                        syncedEpoch = epoch
                    }
                case .binary(let data):
                    gotB.append(data)
                default:
                    break
                }
            }
            #expect(syncedEpoch == 2)
            let cursorAfterB = TerminalResumeCursor(incarnation: 88, mutationEpoch: syncedEpoch, lastSeq: UInt64(gotB.count))

            // Second pause/resume cycle with NO grid change must hit BOTH relay and upstream delta buffers
            // without triggering a second checkpoint on upstream!
            await second.sendPause()
            for _ in 0..<200 where (pauseSpyBox.value?.pauseCount ?? 0) < 2 {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect((pauseSpyBox.value?.pauseCount ?? 0) >= 2)
            try await Task.sleep(for: .milliseconds(100))
            second.close()
            for _ in 0..<100 where await TerminalWarmSessionStore.shared.parkedCount == 0 {
                try await Task.sleep(for: .milliseconds(10))
            }
            let chunkC = Data("CHARLIE\u{1b}[?2026l".utf8)
            upstreamStream.yield(.output(chunkC))
            try await Task.sleep(for: .milliseconds(50))

            let third = try await downstreamConn.openTerminalSession(
                sessionName: "s-relay-epoch", preferPaged: true, hello: hello, resume: cursorAfterB
            )
            var gotC = Data()
            while gotC.count < chunkC.count {
                let frame = try await third.receive()
                switch frame {
                case .binary(let data):
                    gotC.append(data)
                case .paged(.checkpoint):
                    Issue.record("Aligned relay fast-resume must not trigger a replacement checkpoint")
                default:
                    break
                }
            }
            #expect(gotC == chunkC)
            #expect(upstreamStream.checkpointRequestCount == 1)
            third.close()
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }
}

private final class DummyByteStream: GrafttyKit.TerminalByteStream, @unchecked Sendable {
    let inboundBytes: AsyncStream<Data>
    private let cont: AsyncStream<Data>.Continuation
    init() {
        let (s, c) = AsyncStream<Data>.makeStream()
        inboundBytes = s; cont = c
    }
    func send(_ bytes: Data) async throws {}
    func close() async { cont.finish() }
}

/// Records what a relay is told to report to the pane's own host.
private final class RecordingRelayedPagedStream: PagedTerminalStream, TerminalStreamControlForwarding, @unchecked Sendable {
    let events: AsyncStream<PagedTerminalEvent>
    private let continuation: AsyncStream<PagedTerminalEvent>.Continuation
    private let lock = NSLock()
    private var _controls: [String] = []
    /// Without the pause, which may not arrive before the channel closes.
    var controls: [String] { lock.withLock { _controls } }

    init() { (events, continuation) = AsyncStream.makeStream() }

    func yield(_ event: PagedTerminalEvent) { continuation.yield(event) }
    func send(_ bytes: Data) async throws {}
    func requestHistory(_ request: PagedTerminalHistoryRequest) async throws {}
    func requestCheckpoint() async throws {}
    func resize(cols: Int, rows: Int) async {}
    func close() async { continuation.finish() }
    func forwardVisibility(_ visibility: TerminalVisibility) async { lock.withLock { _controls.append(visibility.rawValue) } }
    func forwardPause() async {}
    func forwardResume(incarnation: UInt64, mutationEpoch: UInt64, lastSeq: UInt64) async { lock.withLock { _controls.append("resume") } }
}

private final class ScriptablePagedStream: PagedTerminalStream, @unchecked Sendable {
    let events: AsyncStream<PagedTerminalEvent>
    private let cont: AsyncStream<PagedTerminalEvent>.Continuation
    private let lock = NSLock()
    private var _historyRequests: [PagedTerminalHistoryRequest] = []
    private var _checkpointRequests = 0

    private var closed = false
    var didClose: Bool { lock.withLock { closed } }
    var receivedHistoryRequests: [PagedTerminalHistoryRequest] { lock.withLock { _historyRequests } }
    var checkpointRequestCount: Int { lock.withLock { _checkpointRequests } }

    init() {
        let (s, c) = AsyncStream<PagedTerminalEvent>.makeStream()
        events = s; cont = c
    }

    func yield(_ event: PagedTerminalEvent) { cont.yield(event) }
    func send(_ bytes: Data) async throws {}
    func requestHistory(_ request: PagedTerminalHistoryRequest) async throws {
        lock.withLock { _historyRequests.append(request) }
    }
    func requestCheckpoint() async throws {
        lock.withLock { _checkpointRequests += 1 }
    }
    func close() async { lock.withLock { closed = true }; cont.finish() }
}

private final class SpyBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Value?
    var value: Value? {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}

private final class ForwardingWebSocketSpy: WebSocketClient, @unchecked Sendable {
    private let base: TerminalSessionClient
    private let lock = NSLock()
    private var _capturedRawWires: [Data] = []
    private var _pauseCount = 0
    private var _visibility: TerminalVisibility?
    var visibility: TerminalVisibility? { lock.withLock { _visibility } }

    var capturedRawWires: [Data] { lock.withLock { _capturedRawWires } }
    var pauseCount: Int { lock.withLock { _pauseCount } }

    init(base: TerminalSessionClient) { self.base = base }
    var supportsWebControlTextFrames: Bool { base.supportsWebControlTextFrames }
    var supportsPagedHistory: Bool { base.supportsPagedHistory }
    var supportsPipelinedPaging: Bool { base.supportsPipelinedPaging }
    var didBundleHello: Bool { base.didBundleHello }
    func send(_ frame: WebSocketFrame) async throws { try await base.send(frame) }
    func receive() async throws -> WebSocketFrame {
        let frame = try await base.receive()
        if case .rawPaged(let raw) = frame {
            lock.withLock { _capturedRawWires.append(raw.wire) }
        }
        return frame
    }
    func close() { base.close() }
    func resize(cols: Int, rows: Int) async { await base.resize(cols: cols, rows: rows) }
    func sendHello(clientID: DisplayClientID, kind: DisplayClientKind, role: DisplayClientRole, visible: Bool, cols: Int, rows: Int) async {
        await base.sendHello(clientID: clientID, kind: kind, role: role, visible: visible, cols: cols, rows: rows)
    }
    func takeControl(clientID: DisplayClientID, kind: DisplayClientKind, cols: Int, rows: Int) async {
        await base.takeControl(clientID: clientID, kind: kind, cols: cols, rows: rows)
    }
    func ownerResize(clientID: DisplayClientID, epoch: UInt64, cols: Int, rows: Int) async {
        await base.ownerResize(clientID: clientID, epoch: epoch, cols: cols, rows: rows)
    }
    func sendVisibility(_ visibility: TerminalVisibility) async {
        lock.withLock { _visibility = visibility }
        await base.sendVisibility(visibility)
    }
    func sendPause() async {
        await base.sendPause()
        lock.withLock { _pauseCount += 1 }
    }
    func sendResume(incarnation: UInt64, mutationEpoch: UInt64, lastSeq: UInt64) async {
        await base.sendResume(incarnation: incarnation, mutationEpoch: mutationEpoch, lastSeq: lastSeq)
    }
}
