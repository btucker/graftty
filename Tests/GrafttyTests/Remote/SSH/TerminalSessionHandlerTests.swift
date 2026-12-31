import Foundation
import GrafttyHostAgent
import GrafttyKit
import GrafttyProtocol
import NIOConcurrencyHelpers
import NIOCore
import NIOEmbedded
import NIOSSH
import XCTest

/// `TerminalSessionHandler` spawns Swift-concurrency `Task`s (to await the
/// injected `streamFactory`, forward inbound bytes, resize, and close the
/// stream) and marshals their results back onto the channel via
/// `loop.execute`. `EmbeddedChannel`/`EmbeddedEventLoop` are single-thread-only,
/// so polling `embeddedEventLoop.run()` from the test thread while those
/// background `Task`s call `loop.execute` is a data race (NIO logs
/// "EmbeddedEventLoop is not thread-safe" and the process intermittently
/// crashes). These tests use `NIOAsyncTestingChannel`, whose loop *is*
/// thread-safe: `waitForOutboundWrite` drives the loop until a deferred write
/// lands, and the side-effect assertions poll thread-safe fakes — no busy-poll
/// of the embedded loop, no race.
final class TerminalSessionHandlerTests: XCTestCase {
    /// @spec REMOTE-9.29: When a paged-v3 terminal receives a control frame before its attach request, the host shall close the child channel.
    func testPagedV3RequiresAttachFirst() async throws {
        let handler = TerminalSessionHandler(streamFactory: { _, _ in throw FactoryError.notFound },
            ownershipStore: .init(), ownershipBroadcaster: .init(), deviceID: .init(value: "viewer"),
            singleRTTAttach: true)
        let channel = try await Self.channel(handler)
        try await sendControlEnvelope(channel, .pause)
        XCTAssertFalse(channel.isActive)
        _ = try? await channel.finish()
    }

    /// @spec REMOTE-9.33: When an SSH terminal hello declares that the client opens links, the host shall record the declaration for the authenticated device in every accepted hello form and shall ignore the client ID that the hello claims.
    func testLinkOpeningDeclarationReachesOwnershipStore() async throws {
        for form in ["bundled", "envelope", "oversized"] {
            let store = SessionDisplayOwnershipStore()
            let handler = TerminalSessionHandler(streamFactory: { _, _ in EchoStream() },
                ownershipStore: store, ownershipBroadcaster: .init(), deviceID: .init(value: "laptop"),
                defaultKind: .mac, singleRTTAttach: true)
            let channel = try await Self.channel(handler)
            let hello = TerminalAttachHello(
                clientID: .init("ssh-another-\(UUID().uuidString)"), kind: .mac, role: .interactive, visible: true,
                cols: form == "oversized" ? 20_000 : 80, rows: 24, opensLinks: true)
            let attach = try TerminalAttachRequest(sessionName: "alpha", cols: 80, rows: 24,
                                                   hello: form == "bundled" ? hello : nil).encoded()
            let packet = try XCTUnwrap(StdErrControlFraming.encode(attach))
            try await channel.writeInbound(SSHChannelData(type: .stdErr, data: .byteBuffer(ByteBuffer(bytes: packet))))
            if form != "bundled" { try await sendControlEnvelope(channel, hello.envelope) }
            try await waitUntil { store.snapshot(sessionName: "alpha").ownerClientID != nil }
            let snapshot = store.snapshot(sessionName: "alpha")
            XCTAssertTrue(snapshot.ownerOpensLinks, form)
            XCTAssertEqual(OpenResourceRouting.destination(paneSessionName: "alpha", belongsToWorktree: true, ownershipStore: store),
                           try .device(XCTUnwrap(snapshot.ownerClientID), fileRecipient: .init(value: "laptop"), controlEpoch: snapshot.epoch), form)
            _ = try? await channel.finish()
        }
    }

    /// @spec REMOTE-9.34: If a paired device may not manage worktrees on the host, then the host shall ignore its declaration that it opens links, so that graftty open never stores an offer the device can't list.
    func testLinkOpeningNeedsPermissionToListOffers() async throws {
        for form in ["bundled", "envelope"] {
            let store = SessionDisplayOwnershipStore()
            let handler = TerminalSessionHandler(streamFactory: { _, _ in EchoStream() },
                ownershipStore: store, ownershipBroadcaster: .init(), deviceID: .init(value: "laptop"),
                defaultKind: .mac, singleRTTAttach: true, canListOffers: { false })
            let channel = try await Self.channel(handler)
            let hello = TerminalAttachHello(clientID: .init("viewer"), kind: .mac, role: .interactive, visible: true,
                                            cols: 80, rows: 24, opensLinks: true)
            let attach = try TerminalAttachRequest(sessionName: "alpha", cols: 80, rows: 24,
                                                   hello: form == "bundled" ? hello : nil).encoded()
            let packet = try XCTUnwrap(StdErrControlFraming.encode(attach))
            try await channel.writeInbound(SSHChannelData(type: .stdErr, data: .byteBuffer(ByteBuffer(bytes: packet))))
            if form != "bundled" { try await sendControlEnvelope(channel, hello.envelope) }
            try await waitUntil { store.snapshot(sessionName: "alpha").ownerClientID != nil }
            XCTAssertFalse(store.snapshot(sessionName: "alpha").ownerOpensLinks, form)
            XCTAssertEqual(OpenResourceRouting.destination(paneSessionName: "alpha", belongsToWorktree: true, ownershipStore: store),
                           .host, form)
            _ = try? await channel.finish()
        }
    }

    /// @spec REMOTE-9.30: While a paged-v3 terminal attach is pending, the host shall accept at most sixteen trailing control frames and one MiB of trailing wire data.
    func testPagedV3TrailingFrameLimits() async throws {
        for testBytes in [false, true] {
            let gate = BlockingSendGate()
            let handler = TerminalSessionHandler(streamFactory: { _, _ in await gate.wait(); return EchoStream() },
                ownershipStore: .init(), ownershipBroadcaster: .init(), deviceID: .init(value: "viewer"),
                singleRTTAttach: true)
            let channel = try await Self.channel(handler)
            let attach = try TerminalAttachRequest(sessionName: "test", cols: 80, rows: 24).encoded()
            var packet = try XCTUnwrap(StdErrControlFraming.encode(attach))
            let payload = Data(repeating: 0, count: testBytes ? (1 << 20) - 4 : 0)
            let frame = try XCTUnwrap(StdErrControlFraming.encode(payload))
            for _ in 0..<(testBytes ? 1 : 16) { packet.append(frame) }
            try await channel.writeInbound(SSHChannelData(type: .stdErr, data: .byteBuffer(ByteBuffer(bytes: packet))))
            XCTAssertTrue(channel.isActive)
            try await sendControlEnvelope(channel, .pause)
            XCTAssertFalse(channel.isActive)
            await gate.release()
            _ = try? await channel.finish()
        }
    }

    /// @spec TERM-12.62: When an SSH client requests binary-v1 paging before attachment, the host shall encode checkpoints and pages as binary while retaining JSON for clients that omit or request an unsupported encoding.
    func testBinaryPagingNegotiation() async throws {
        for encoding in [nil, "binary-v1", "future-version"] as [String?] {
            let stream = TestPagedStream()
            let checkpoint = PagedTerminalEvent.checkpoint(.init(incarnation: 1, id: 2, cols: 80, rows: 24,
                ready: Data(repeating: 255, count: 8192), hasPrimaryHistory: true, hasAlternateHistory: false))
            let page = PagedTerminalEvent.page(.init(incarnation: 1, checkpointID: 2, requestID: 3,
                ordinal: 0, screen: 0, data: Data([0, 255, 128]), complete: true))
            let channel = try await Self.channel(TerminalSessionHandler(
                streamFactory: { _, _ in throw FactoryError.notFound }, pagedFactory: { _, _ in stream },
                ownershipStore: SessionDisplayOwnershipStore(), ownershipBroadcaster: DisplayOwnershipBroadcaster(),
                deviceID: RemoteDeviceID(value: "binary-test")))
            let deadline = Task {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                try? await channel.close().get()
            }
            defer { deadline.cancel() }
            do {
                if let encoding { try await sendEnvRequest(channel, name: PagedTerminalBinary.environmentName, value: encoding) }
                try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "alpha")
                try await sendPtyRequest(channel, term: "xterm", cols: 80, rows: 24)
                try await sendShellRequest(channel)
                for event in [checkpoint, page, .grid(cols: 90, rows: 30)] {
                    stream.continuation.yield(event)
                    let frame = try await channel.waitForOutboundWrite(as: SSHChannelData.self)
                    XCTAssertEqual(frame.type, .stdErr)
                    guard case .byteBuffer(let bytes) = frame.data else { throw WaitTimedOut() }
                    var decoder = StdErrControlFraming.Decoder()
                    decoder.append(bytes.readableBytesView)
                    let payload = try XCTUnwrap(decoder.drain().frames.first)
                    let expectedBinary = encoding == "binary-v1" && event != .grid(cols: 90, rows: 30)
                    XCTAssertEqual(PagedTerminalBinary.isBinary(payload), expectedBinary)
                    let decoded = PagedTerminalBinary.isBinary(payload)
                        ? try PagedTerminalBinary.decode(payload)
                        : try PagedTerminalEnvelope.parse(String(decoding: payload, as: UTF8.self)).event
                    XCTAssertEqual(decoded, event)
                }
            } catch {
                _ = try? await channel.finish()
                throw error
            }
            _ = try? await channel.finish()
        }
    }

    /// @spec SSH-1.6: While forwarding terminal output over SSH, the host shall await each write of at most 16 KiB before sending the next, preserving byte and control-event order so other terminal channels can run between writes.
    func testOutputIsPacedInBoundedWrites() async throws {
        for paged in [false, true] {
            let stream = EchoStream()
            let pagedStream = TestPagedStream()
            let gate = TerminalOutputWriteGate()
            let capture = OutboundEventCapture()
            let handler = TerminalSessionHandler(
                streamFactory: { _, _ in stream },
                pagedFactory: paged ? { @Sendable _, _ in pagedStream } : nil,
                ownershipStore: SessionDisplayOwnershipStore(),
                ownershipBroadcaster: DisplayOwnershipBroadcaster(),
                deviceID: RemoteDeviceID(value: "paced-output"))
            let channel = try await Self.channel(capture, gate, handler)
            // NIO's outbound wait ignores cancellation. Close the channel
            // on timeout so a missing final slice fails instead of hanging.
            let deadline = Task {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                try? await channel.eventLoop.submit { gate.failPendingWrites() }.get()
                try? await channel.close().get()
            }
            defer { deadline.cancel() }
            do {
                try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "alpha")
                try await sendPtyRequest(channel, term: "xterm", cols: 80, rows: 24)
                try await sendShellRequest(channel)
                try await waitUntil { capture.successCount >= 3 }
                let output = Data((0..<(40 * 1024)).map { UInt8($0 % 251) })
                if paged {
                    pagedStream.continuation.yield(.output(output))
                    pagedStream.continuation.yield(.grid(cols: 100, rows: 30))
                } else { try await stream.send(output) }
                try await waitUntil { gate.chunks.withLockedValue { !$0.isEmpty } }
                let first = gate.chunks.withLockedValue { $0 }
                XCTAssertEqual(first.count, 1)
                XCTAssertEqual(first.first?.count, 16 * 1024)
                var received = Data()
                while received.count < output.count {
                    let chunk = try await channel.waitForOutboundWrite(as: SSHChannelData.self)
                    guard case .byteBuffer(let bytes) = chunk.data else { throw WaitTimedOut() }
                    XCTAssertEqual(chunk.type, .channel)
                    XCTAssertLessThanOrEqual(bytes.readableBytes, 16 * 1024)
                    received.append(contentsOf: bytes.readableBytesView)
                    try await channel.eventLoop.submit { gate.releaseNext() }.get()
                }
                XCTAssertEqual(received, output)
                if paged {
                    let grid = try await channel.waitForOutboundWrite(as: SSHChannelData.self)
                    XCTAssertEqual(grid.type, .stdErr)
                    guard case .byteBuffer(let bytes) = grid.data else { throw WaitTimedOut() }
                    var decoder = StdErrControlFraming.Decoder()
                    decoder.append(Data(bytes.readableBytesView))
                    let (frames, _) = decoder.drain()
                    let text = String(decoding: try XCTUnwrap(frames.first), as: UTF8.self)
                    XCTAssertEqual(try PagedTerminalEnvelope.parse(text).event, .grid(cols: 100, rows: 30))
                }
            } catch {
                try? await channel.eventLoop.submit { gate.failPendingWrites() }.get()
                _ = try? await channel.finish()
                throw error
            }
            _ = try? await channel.finish()
        }
    }

    /// @spec REMOTE-9.11: When an SSH terminal's source grid arrives before its ownership hello, the host shall announce that source grid after the hello enables the control carrier.
    func testSourceGridBeforeLateHelloIsReannounced() async throws {
        let stream = SizeReportingStream(initialSize: (120, 67))
        let capture = OutboundEventCapture()
        let channel = try await Self.channel(capture, Self.makeHandler(streamFactory: { _, _ in stream }))
        try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "alpha")
        try await sendPtyRequest(channel, term: "xterm", cols: 80, rows: 24)
        try await sendShellRequest(channel)
        try await waitUntil { stream.onPTYSize != nil && capture.successCount >= 3 }
        try await channel.eventLoop.submit {}.get()
        try await sendControlEnvelope(channel, .hello(clientID: DisplayClientID("preview"), kind: .ios,
            role: .preview, visible: false, cols: 108, rows: 177))
        try await channel.eventLoop.submit {}.get()
        var decoder = StdErrControlFraming.Decoder()
        var grids: [DisplayGrid] = []
        while let frame = try await channel.readOutbound(as: SSHChannelData.self) {
            guard frame.type == .stdErr, case var .byteBuffer(buffer) = frame.data else { continue }
            decoder.append(buffer.readBytes(length: buffer.readableBytes) ?? [])
            for payload in decoder.drain().0 {
                if case let .grid(cols, rows) = try WebControlEnvelope.parse(payload) {
                    grids.append(try DisplayGrid(cols: cols, rows: rows))
                }
            }
        }
        XCTAssertEqual(grids, [try DisplayGrid(cols: 120, rows: 67)])
        _ = try? await channel.finish()
    }

    /// @spec REMOTE-9.10: When an SSH attachment reports its source grid, the host shall not replace that grid with the attaching client's initial PTY request.
    func testReportedSourceGridDoesNotReceiveClientPTYFallback() async throws {
        let stream = SizeReportingStream(initialSize: (120, 67))
        let capture = OutboundEventCapture()
        let handler = Self.makeHandler(streamFactory: { _, _ in
            try await Task.sleep(for: .milliseconds(100))
            return stream
        })
        let channel = try await Self.channel(capture, handler)
        try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "alpha")
        try await sendPtyRequest(channel, term: "xterm", cols: 80, rows: 24)
        try await sendShellRequest(channel)
        try await sendControlEnvelope(channel, .hello(clientID: DisplayClientID("preview"), kind: .ios,
            role: .preview, visible: false, cols: 108, rows: 177))
        try await waitUntil { capture.successCount >= 3 }
        while true {
            let envelope = try await nextOutboundEnvelope(channel)
            if case let .grid(cols, rows) = envelope {
                XCTAssertEqual(cols, 120)
                XCTAssertEqual(rows, 67)
                if cols == 120, rows == 67 { break }
            }
        }
        _ = try? await channel.finish()
    }


    /// @spec TERM-12.12: When a client negotiates paged terminal attachment, the host shall send the current-screen checkpoint before an ownership hello, preserve live VT byte ordering, and send older history only in response to a bounded history request.
    func testPagedCheckpointBeforeHelloAndHistoryOnDemand() async throws {
        let paged = TestPagedStream()
        let checkpoint = PagedTerminalCheckpoint(incarnation: 1, id: 2, cols: 80, rows: 24,
            ready: Data("GHOSTSNP".utf8), hasPrimaryHistory: true, hasAlternateHistory: false)
        paged.continuation.yield(.checkpoint(checkpoint))
        paged.continuation.yield(.output(Data("live-without-history".utf8)))
        let handler = TerminalSessionHandler(
            streamFactory: { _, _ in throw FactoryError.notFound }, pagedFactory: { _, _ in paged },
            ownershipStore: SessionDisplayOwnershipStore(), ownershipBroadcaster: DisplayOwnershipBroadcaster(),
            deviceID: RemoteDeviceID(value: "paged-test"))
        let channel = try await Self.channel(handler)
        try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "alpha")
        try await sendPtyRequest(channel, term: "xterm", cols: 40, rows: 12)
        try await sendShellRequest(channel)
        let first = try await channel.waitForOutboundWrite(as: SSHChannelData.self)
        XCTAssertEqual(first.type, .stdErr)
        if case .byteBuffer(let buffer) = first.data {
            var decoder = StdErrControlFraming.Decoder()
            decoder.append(Data(buffer.readableBytesView))
            let (frames, _) = decoder.drain()
            XCTAssertEqual(frames.count, 1)
            XCTAssertEqual(try PagedTerminalEnvelope.parse(String(decoding: frames[0], as: UTF8.self)).event, .checkpoint(checkpoint))
        } else { XCTFail("Missing checkpoint bytes") }
        let live = try await channel.waitForOutboundWrite(as: SSHChannelData.self)
        XCTAssertEqual(live.type, .channel)
        if case .byteBuffer(let bytes) = live.data { XCTAssertEqual(String(decoding: bytes.readableBytesView, as: UTF8.self), "live-without-history") }
        XCTAssertTrue(paged.requests.withLockedValue { $0.isEmpty })
        let request = PagedTerminalHistoryRequest(incarnation: 1, checkpointID: 2, requestID: 3, ordinal: 0, screen: 0)
        let encoded = try PagedTerminalEnvelope(request: .history(request)).encoded()
        let framed = try XCTUnwrap(StdErrControlFraming.encode(encoded))
        try await channel.writeInbound(SSHChannelData(type: .stdErr, data: .byteBuffer(ByteBuffer(bytes: framed))))
        try await waitUntil { paged.requests.withLockedValue { $0 == [request] } }
        // Retrying while the first request is pending must keep live output usable.
        try await channel.writeInbound(SSHChannelData(type: .stdErr, data: .byteBuffer(ByteBuffer(bytes: framed))))
        paged.continuation.yield(.output(Data("live-during-retry".utf8)))
        let retryLive = try await channel.waitForOutboundWrite(as: SSHChannelData.self)
        XCTAssertEqual(retryLive.type, .channel)
        XCTAssertTrue(channel.isActive)
        XCTAssertEqual(paged.requests.withLockedValue { $0.count }, 1)
        _ = try? await channel.finish()
    }

    func testCheckpointRecoveryQueuesOnceBehindPendingHistory() async throws {
        let paged = TestPagedStream()
        let capture = OutboundEventCapture()
        let handler = TerminalSessionHandler(
            streamFactory: { _, _ in throw FactoryError.notFound }, pagedFactory: { _, _ in paged },
            ownershipStore: SessionDisplayOwnershipStore(), ownershipBroadcaster: DisplayOwnershipBroadcaster(),
            deviceID: RemoteDeviceID(value: "paged-recovery"))
        let channel = try await Self.channel(capture, handler)
        try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "alpha")
        try await sendPtyRequest(channel, term: "xterm", cols: 80, rows: 24)
        try await sendShellRequest(channel)
        try await waitUntil { capture.successCount >= 3 }
        let request = PagedTerminalHistoryRequest(incarnation: 1, checkpointID: 2, requestID: 3, ordinal: 0, screen: 0)
        for control in [PagedTerminalRequest.history(request), .checkpoint, .checkpoint] {
            let text = try PagedTerminalEnvelope(request: control).encoded()
            let frame = try XCTUnwrap(StdErrControlFraming.encode(text))
            try await channel.writeInbound(SSHChannelData(type: .stdErr, data: .byteBuffer(ByteBuffer(bytes: frame))))
        }
        try await waitUntil { paged.requests.withLockedValue { $0.count == 1 } }
        XCTAssertEqual(paged.checkpointRequests.withLockedValue { $0 }, 0)
        paged.continuation.yield(.unavailable(.init(request: request, reason: .expired)))
        _ = try await channel.waitForOutboundWrite(as: SSHChannelData.self)
        try await waitUntil { paged.checkpointRequests.withLockedValue { $0 == 1 } }
        XCTAssertTrue(channel.isActive)
        _ = try? await channel.finish()
    }

    func testPagedStreamFailureClosesWithoutProcessExitStatus() async throws {
        try await verifyPagedTermination(explicitExit: false)
    }

    func testPagedExplicitProcessExitPreservesExitStatus() async throws {
        try await verifyPagedTermination(explicitExit: true)
    }

    private func verifyPagedTermination(explicitExit: Bool) async throws {
        let paged = TestPagedStream()
        let capture = OutboundEventCapture()
        let handler = TerminalSessionHandler(
            streamFactory: { _, _ in throw FactoryError.notFound }, pagedFactory: { _, _ in paged },
            ownershipStore: SessionDisplayOwnershipStore(), ownershipBroadcaster: DisplayOwnershipBroadcaster(),
            deviceID: RemoteDeviceID(value: "paged-termination"))
        let channel = try await Self.channel(capture, handler)
        try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "alpha")
        try await sendPtyRequest(channel, term: "xterm", cols: 80, rows: 24)
        try await sendShellRequest(channel)
        try await waitUntil { capture.successCount >= 3 }
        if explicitExit { paged.continuation.yield(.ended(1)) }
        paged.continuation.finish()
        try await waitUntil { !channel.isActive }
        XCTAssertFalse(capture.sawExitStatus0)
        XCTAssertEqual(capture.sawExitStatus1, explicitExit)
        _ = try? await channel.finish()
    }

    // MARK: - env + pty + shell -> attach

    /// @spec REMOTE-9.27: When an SSH terminal attachment starts, the host shall pass the attached display owner's grid to the terminal factory, or the requesting client's PTY grid when there is no owner, before the factory can create a zmx session.
    func testFactoryReceivesControllingClientGridBeforeStartup() async throws {
        for paged in [false, true] {
            for hasOwner in [false, true] {
                let received = NIOLockedValueBox<[DisplayGrid?]>([])
                let store = SessionDisplayOwnershipStore()
                let ownerGrid = try DisplayGrid(cols: 117, rows: 43)
                if hasOwner {
                    _ = store.attachClient(sessionName: "alpha", clientID: .init("owner"), kind: .mac,
                        role: .interactive, visible: true, grid: ownerGrid)
                }
                let handler = TerminalSessionHandler(
                    streamFactory: { _, grid in
                        received.withLockedValue { $0.append(grid) }
                        return EchoStream()
                    },
                    pagedFactory: paged ? { @Sendable _, grid in
                        received.withLockedValue { $0.append(grid) }
                        return TestPagedStream()
                    } : nil,
                    ownershipStore: store, ownershipBroadcaster: .init(), deviceID: .init(value: "startup"))
                let channel = try await Self.channel(handler)
                try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "alpha")
                try await sendPtyRequest(channel, term: "xterm-256color", cols: 73, rows: 29)
                try await sendShellRequest(channel)
                try await waitUntil { !received.withLockedValue { $0.isEmpty } }
                XCTAssertEqual(received.withLockedValue { $0 }, [hasOwner ? ownerGrid : try DisplayGrid(cols: 73, rows: 29)])
                _ = try? await channel.finish()
            }
        }
    }

    func testShellCallsStreamFactoryWithEnvSessionName() async throws {
        let factory = RecordingStreamFactory(returning: .success(EchoStream()))
        let handler = Self.makeHandler(streamFactory: factory.callable)
        let channel = try await Self.channel(handler)

        try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "alpha")
        try await sendPtyRequest(channel, term: "xterm-256color", cols: 80, rows: 24)
        try await sendShellRequest(channel)

        // Let the Task spawned by attach() run and call the factory.
        try await waitUntil { factory.received.count > 0 }

        XCTAssertEqual(factory.received, ["alpha"])
        _ = try? await channel.finish()
    }

    /// @spec SSH-1.24: If an SSH client repeats a shell request on a terminal channel that is attaching or attached, then the host shall refuse the repeat and keep the one existing attachment.
    func testRepeatedShellRequestIsRefusedWithoutSecondAttach() async throws {
        for repeatWhileAttaching in [false, true] {
            let gate = BlockingSendGate()
            let received = NIOLockedValueBox<[String]>([])
            let stream = ClosableStream()
            let capture = OutboundEventCapture()
            let handler = Self.makeHandler(streamFactory: { name, _ in
                received.withLockedValue { $0.append(name) }
                if repeatWhileAttaching { await gate.wait() }
                return stream
            })
            let channel = try await Self.channel(capture, handler)

            try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "alpha")
            try await sendPtyRequest(channel, term: "xterm", cols: 80, rows: 24)
            try await sendShellRequest(channel)
            if repeatWhileAttaching {
                await gate.waitUntilArrived()
            } else {
                try await waitUntil { capture.successCount >= 3 }
            }
            try await sendShellRequest(channel)
            try await waitUntil { capture.failureCount >= 1 }
            await gate.release()
            try await waitUntil { capture.successCount >= 3 }

            XCTAssertEqual(received.withLockedValue { $0 }, ["alpha"], "repeatWhileAttaching=\(repeatWhileAttaching)")
            XCTAssertEqual(capture.failureCount, 1)
            XCTAssertTrue(channel.isActive)
            XCTAssertFalse(stream.didClose)
            _ = try? await channel.finish()
        }
    }

    func testShellWithoutEnvSessionNameRejected() async throws {
        let factory = RecordingStreamFactory(returning: .success(EchoStream()))
        let handler = Self.makeHandler(streamFactory: factory.callable)
        let channel = try await Self.channel(handler)

        try await sendPtyRequest(channel, term: "xterm", cols: 80, rows: 24)
        try await sendShellRequest(channel)
        // The handler closes the channel synchronously (no async involved).
        await channel.testingEventLoop.run()

        XCTAssertTrue(factory.received.isEmpty)
        XCTAssertFalse(channel.isActive)
    }

    // MARK: - bytes round-trip

    func testBytesRoundTripThroughStream() async throws {
        let stream = EchoStream()
        let factory = RecordingStreamFactory(returning: .success(stream))
        let capture = OutboundEventCapture()
        let handler = Self.makeHandler(streamFactory: factory.callable)
        let channel = try await Self.channel(capture, handler)

        try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "alpha")
        try await sendPtyRequest(channel, term: "xterm", cols: 80, rows: 24)
        try await sendShellRequest(channel)
        // Wait until attach installs the stream. env + pty acks fire before
        // attach; the shell ack (3rd success) fires from the same loop.execute
        // that sets `stream`, so `successCount >= 3` means the stream is
        // installed and inbound bytes won't be dropped by `guard stream != nil`.
        try await waitUntil { capture.successCount >= 3 }

        let bytes = ByteBuffer(string: "hello\n")
        try await channel.writeInbound(SSHChannelData(type: .channel, data: .byteBuffer(bytes)))

        // EchoStream.send() yields the bytes back via inboundBytes;
        // startInboundForwarding's Task calls loop.execute to writeAndFlush.
        // waitForOutboundWrite drives the loop until that write lands.
        let outbound = try await channel.waitForOutboundWrite(as: SSHChannelData.self)
        var echoed: String?
        if case let .byteBuffer(buf) = outbound.data {
            echoed = buf.getString(at: 0, length: buf.readableBytes)
        }

        XCTAssertEqual(echoed, "hello\n")
        _ = try? await channel.finish()
    }

    /// @spec REMOTE-9.8: If an SSH terminal's PTY input consumer stalls until the bounded write queue is full, the host shall close that terminal channel rather than retain input without limit or silently drop terminal bytes.
    func testStalledPTYWriterClosesChannelWhenBoundedQueueFills() async throws {
        let stream = BlockingSendStream()
        let factory = RecordingStreamFactory(returning: .success(stream))
        let capture = OutboundEventCapture()
        let handler = Self.makeHandler(streamFactory: factory.callable)
        let channel = try await Self.channel(capture, handler)

        try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "alpha")
        try await sendPtyRequest(channel, term: "xterm", cols: 80, rows: 24)
        try await sendShellRequest(channel)
        try await waitUntil { capture.successCount >= 3 }

        try await channel.writeInbound(SSHChannelData(
            type: .channel,
            data: .byteBuffer(ByteBuffer(bytes: [0]))
        ))
        await stream.waitUntilSendBlocked()

        // One chunk is blocked in send(); 256 more fit in the bounded FIFO.
        // The next chunk must close the channel instead of growing the queue.
        for byte in 0..<257 {
            try await channel.writeInbound(SSHChannelData(
                type: .channel,
                data: .byteBuffer(ByteBuffer(bytes: [UInt8(truncatingIfNeeded: byte)]))
            ))
        }

        try await waitUntil { !channel.isActive }
        await stream.releaseSend()
    }

    // MARK: - window-change

    func testWindowChangeForwardsToStream() async throws {
        let stream = RecordingResizeStream()
        let factory = RecordingStreamFactory(returning: .success(stream))
        let capture = OutboundEventCapture()
        let handler = Self.makeHandler(streamFactory: factory.callable)
        let channel = try await Self.channel(capture, handler)

        try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "alpha")
        try await sendPtyRequest(channel, term: "xterm", cols: 80, rows: 24)
        try await sendShellRequest(channel)
        // Wait until attach installs the stream (shell ack = 3rd success) so
        // window-change is forwarded rather than dropped pre-attach.
        try await waitUntil { capture.successCount >= 3 }

        let event = SSHChannelRequestEvent.WindowChangeRequest(
            terminalCharacterWidth: 120,
            terminalRowHeight: 40,
            terminalPixelWidth: 0,
            terminalPixelHeight: 0
        )
        try await fireUserInboundEvent(channel, event)

        // resize is called from a Task; poll until it completes.
        try await waitUntil { stream.lastResize != nil }

        XCTAssertEqual(stream.lastResize?.cols, 120)
        XCTAssertEqual(stream.lastResize?.rows, 40)
        _ = try? await channel.finish()
    }

    // MARK: - close

    func testChannelCloseClosesStream() async throws {
        let stream = ClosableStream()
        let factory = RecordingStreamFactory(returning: .success(stream))
        let capture = OutboundEventCapture()
        let handler = Self.makeHandler(streamFactory: factory.callable)
        let channel = try await Self.channel(capture, handler)

        try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "alpha")
        try await sendPtyRequest(channel, term: "xterm", cols: 80, rows: 24)
        try await sendShellRequest(channel)
        // Wait until attach installs the stream (shell ack = 3rd success) so
        // channelInactive has a stream to close.
        try await waitUntil { capture.successCount >= 3 }

        _ = try? await channel.finish()
        // close() is called from a Task in channelInactive; poll until done.
        try await waitUntil { stream.didClose }

        XCTAssertTrue(stream.didClose)
    }

    // MARK: - channelInactive race with factory

    /// Channel that closes while streamFactory is awaiting must not leak
    /// the freshly-obtained stream — channelInactive racing the factory
    /// completion previously left stream un-closed.
    func testChannelInactiveDuringFactoryAwaitClosesStream() async throws {
        let stream = ClosableStream()
        // Slow factory so we can fire channelInactive before it returns.
        let delayedFactory: @Sendable (String, DisplayGrid?) async throws -> any TerminalByteStream = { _, _ in
            try await Task.sleep(for: .milliseconds(100))
            return stream
        }
        let handler = Self.makeHandler(streamFactory: delayedFactory)
        let channel = try await Self.channel(handler)

        try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "alpha")
        try await sendPtyRequest(channel, term: "xterm", cols: 80, rows: 24)
        try await sendShellRequest(channel)
        // Fire channelInactive while the factory is still sleeping.
        _ = try? await channel.finish()

        // Poll until the factory completes, loop.execute fires, and stream.close() is called.
        try await waitUntil(timeout: 3.0) { stream.didClose }

        XCTAssertTrue(stream.didClose, "stream from factory must be closed when channel is already inactive")
    }

    // MARK: - streamFactory throws

    func testStreamFactoryThrowsSendsExitStatusAndCloses() async throws {
        let factory = RecordingStreamFactory(returning: .failure(FactoryError.notFound))
        // Install a capture handler head-ward of TerminalSessionHandler so it
        // can record user outbound events (triggerUserOutboundEvent goes
        // head-ward through the pipeline).
        let capture = OutboundEventCapture()
        let handler = Self.makeHandler(streamFactory: factory.callable)
        let channel = try await Self.channel(capture, handler)

        try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "missing")
        try await sendPtyRequest(channel, term: "xterm", cols: 80, rows: 24)
        try await sendShellRequest(channel)

        // The factory throws, then loop.execute fires exit-status + close.
        try await waitUntil { capture.sawExitStatus1 }

        XCTAssertTrue(capture.sawExitStatus1, "expected exit-status: 1 after factory throw")
    }

    // MARK: - REMOTE-9: display ownership on SSH terminals

    /// @spec REMOTE-9.1: When an SSH terminal session attaches via the control carrier, the host shall register the client in the display-ownership store with a display kind derived from the authenticated peer type and with the authenticated device identity.
    /// @spec OWN-1.10: When an authenticated visible interactive SSH client sends hello on opening a worktree with no explicit controller, the host shall acknowledge its automatic leadership and accept terminal input without a Take Control request.
    func testAttachRegistersMacClientWithAuthenticatedKindAndDeviceIdentity() async throws {
        let received = NIOLockedValueBox<[Data]>([])
        let stream = EchoStream(onInput: { data in received.withLockedValue { $0.append(data) } })
        let factory = RecordingStreamFactory(returning: .success(stream))
        let store = SessionDisplayOwnershipStore()
        let broadcaster = DisplayOwnershipBroadcaster()
        let capture = OutboundEventCapture()
        let handler = Self.makeHandler(
            streamFactory: factory.callable,
            ownershipStore: store,
            ownershipBroadcaster: broadcaster,
            deviceID: RemoteDeviceID(value: "device-42"),
            defaultKind: .mac
        )
        let channel = try await Self.channel(capture, handler)

        try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "alpha")
        try await sendPtyRequest(channel, term: "xterm", cols: 80, rows: 24)
        try await sendShellRequest(channel)
        try await waitUntil { capture.successCount >= 3 }

        // The protocol-reported `kind: .web` must lose to the authenticated
        // peer's transport kind — mirrors the web bridge's
        // `requestDefaultKindWinsOverSpoofedFrameKind` guarantee.
        try await sendControlEnvelope(channel, .hello(
            clientID: DisplayClientID("ipad-1"),
            kind: .web,
            role: .interactive,
            visible: true,
            cols: 80,
            rows: 24
        ))

        try await waitUntil { store.snapshot(sessionName: "alpha").ownerClientID != nil }

        let snapshot = store.snapshot(sessionName: "alpha")
        XCTAssertEqual(snapshot.ownerKind, .mac)
        let ownerID = try XCTUnwrap(snapshot.ownerClientID?.rawValue)
        XCTAssertTrue(
            ownerID.hasPrefix("ssh-device-42-"),
            "expected clientID to embed the authenticated device identity, got \(ownerID)"
        )

        let envelope = try await nextOutboundEnvelope(channel)
        guard case let .ownership(owner) = envelope else { return XCTFail("Missing ownership snapshot") }
        XCTAssertEqual(owner.ownerClientID, DisplayClientID("ipad-1"))
        let input = Data("automatic-input".utf8)
        try await channel.writeInbound(SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(bytes: input))))
        try await waitUntil { received.withLockedValue { $0 == [input] } }
        _ = try? await channel.finish()
    }

    /// @spec REMOTE-9.2: While an SSH terminal client is not the display owner, the host shall discard its terminal input bytes and rebroadcast the current ownership snapshot.
    /// @spec SSH-1.7: When SSH terminal input passes the display-owner gate, the host shall preserve its authorization through the ordered PTY writer while keeping legacy input and rejected follower input outside that authorized path.
    func testNonOwnerBytesAreDiscardedAndSnapshotIsRebroadcast() async throws {
        let authorized = NIOLockedValueBox<[Data]>([])
        let stream = EchoStream(onOwnerInput: { bytes in authorized.withLockedValue { $0.append(bytes) } })
        let factory = RecordingStreamFactory(returning: .success(stream))
        let store = SessionDisplayOwnershipStore()
        let activeLeader = DisplayClientID("active-mac")
        _ = store.attachClient(sessionName: "alpha", clientID: activeLeader, kind: .mac,
                               role: .interactive, visible: true, grid: .daemonFallback)
        _ = store.claimOwner(sessionName: "alpha", clientID: activeLeader, kind: .mac, grid: .daemonFallback)
        let broadcaster = DisplayOwnershipBroadcaster()
        let capture = OutboundEventCapture()
        let handler = Self.makeHandler(
            streamFactory: factory.callable,
            ownershipStore: store,
            ownershipBroadcaster: broadcaster,
            deviceID: RemoteDeviceID(value: "device-1")
        )
        let channel = try await Self.channel(capture, handler)

        try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "alpha")
        try await sendPtyRequest(channel, term: "xterm", cols: 80, rows: 24)
        try await sendShellRequest(channel)
        try await waitUntil { capture.successCount >= 3 }

        let legacy = Data("legacy".utf8)
        try await channel.writeInbound(SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(bytes: legacy))))
        _ = try await channel.waitForOutboundWrite(as: SSHChannelData.self)
        XCTAssertTrue(authorized.withLockedValue { $0.isEmpty })

        try await sendControlEnvelope(channel, .hello(
            clientID: DisplayClientID("ipad-1"),
            kind: .ios,
            role: .interactive,
            visible: true,
            cols: 80,
            rows: 24
        ))
        // Drain the ownership envelope produced by the attach itself
        // before exercising the byte-send-while-not-owner path below.
        _ = try await nextOutboundEnvelope(channel)
        let helloGrid = try await nextOutboundEnvelope(channel)
        XCTAssertEqual(helloGrid, .grid(cols: 80, rows: 24))

        let bytes = ByteBuffer(string: "should-not-reach-the-pty")
        try await channel.writeInbound(SSHChannelData(type: .channel, data: .byteBuffer(bytes)))

        let envelope = try await nextOutboundEnvelope(channel)
        guard case let .ownership(snapshot) = envelope else {
            XCTFail("expected an ownership envelope, got \(envelope)")
            return
        }
        XCTAssertEqual(snapshot.ownerClientID, activeLeader, "the attached Mac keeps leadership")

        // No echoed `.channel` frame should ever appear — the bytes were
        // discarded before reaching `EchoStream`/the PTY.
        let leftover = try await channel.readOutbound(as: SSHChannelData.self)
        XCTAssertNil(leftover, "non-owner bytes must not reach the PTY")
        XCTAssertTrue(authorized.withLockedValue { $0.isEmpty })

        try await sendControlEnvelope(channel, .takeControl(clientID: DisplayClientID("ipad-1"),
            kind: .ios, cols: 80, rows: 24))
        _ = try await nextOutboundEnvelope(channel)
        let mouse = Data("\u{1b}[<64;24;23M".utf8)
        let key = Data("x".utf8)
        for input in [mouse, key] {
            try await channel.writeInbound(SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(bytes: input))))
        }
        try await waitUntil { authorized.withLockedValue { $0.count == 2 } }
        XCTAssertEqual(authorized.withLockedValue { $0 }, [mouse, key])

        _ = try? await channel.finish()
    }

    /// @spec REMOTE-9.3: When an SSH terminal client issues a take-control request, the host shall apply the same owner-eligibility rules as the web transport.
    func testTakeControlAppliesSameEligibilityRulesAsWebTransport() async throws {
        let stream = EchoStream()
        let factory = RecordingStreamFactory(returning: .success(stream))
        let store = SessionDisplayOwnershipStore()
        let broadcaster = DisplayOwnershipBroadcaster()
        let capture = OutboundEventCapture()
        let handler = Self.makeHandler(
            streamFactory: factory.callable,
            ownershipStore: store,
            ownershipBroadcaster: broadcaster,
            deviceID: RemoteDeviceID(value: "device-2")
        )
        let channel = try await Self.channel(capture, handler)

        try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "alpha")
        try await sendPtyRequest(channel, term: "xterm", cols: 80, rows: 24)
        try await sendShellRequest(channel)
        try await waitUntil { capture.successCount >= 3 }

        // `visible: false` is not owner-eligible (`AttachedClient.isOwnerEligible`)
        // — the exact same rule `SessionDisplayOwnershipStore.claimOwner`
        // enforces for the `/ws` web transport.
        try await sendControlEnvelope(channel, .hello(
            clientID: DisplayClientID("ipad-1"),
            kind: .ios,
            role: .interactive,
            visible: false,
            cols: 80,
            rows: 24
        ))
        _ = try await nextOutboundEnvelope(channel)
        let helloGrid = try await nextOutboundEnvelope(channel)
        XCTAssertEqual(helloGrid, .grid(cols: 80, rows: 24))

        try await sendControlEnvelope(channel, .takeControl(
            clientID: DisplayClientID("ipad-1"),
            kind: .ios,
            cols: 80,
            rows: 24
        ))

        let envelope = try await nextOutboundEnvelope(channel)
        guard case let .ownership(snapshot) = envelope else {
            XCTFail("expected an ownership envelope, got \(envelope)")
            return
        }
        XCTAssertNil(
            snapshot.ownerClientID,
            "an invisible client must not be granted ownership, mirroring the web transport's eligibility gate"
        )

        _ = try? await channel.finish()
    }

    /// @spec REMOTE-9.4: When the PTY size changes, the host shall push grid and ownership envelopes to SSH terminal clients over the control carrier.
    func testPTYSizeChangePushesGridAndOwnershipEnvelopes() async throws {
        let stream = SizeReportingStream()
        let factory = RecordingStreamFactory(returning: .success(stream))
        let store = SessionDisplayOwnershipStore()
        let broadcaster = DisplayOwnershipBroadcaster()
        let capture = OutboundEventCapture()
        let handler = Self.makeHandler(
            streamFactory: factory.callable,
            ownershipStore: store,
            ownershipBroadcaster: broadcaster,
            deviceID: RemoteDeviceID(value: "device-9")
        )
        let channel = try await Self.channel(capture, handler)

        try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "alpha")
        try await sendPtyRequest(channel, term: "xterm", cols: 80, rows: 24)
        try await sendShellRequest(channel)
        try await waitUntil { capture.successCount >= 3 }

        try await sendControlEnvelope(channel, .hello(
            clientID: DisplayClientID("ipad-1"),
            kind: .ios,
            role: .preview,
            visible: true,
            cols: 80,
            rows: 24
        ))

        try await waitUntil { stream.onPTYSize != nil }
        stream.onPTYSize?(120, 40)

        var sawGrid = false
        var sawOwnershipWithNewGrid = false
        let deadline = Date().addingTimeInterval(2.0)
        while !(sawGrid && sawOwnershipWithNewGrid) {
            if Date() >= deadline {
                XCTFail("timed out waiting for grid + ownership envelopes reflecting the new PTY size")
                break
            }
            let envelope = try await nextOutboundEnvelope(channel)
            switch envelope {
            case let .grid(cols, rows) where cols == 120 && rows == 40:
                sawGrid = true
            case let .ownership(snapshot) where snapshot.grid == (try DisplayGrid(cols: 120, rows: 40)):
                sawOwnershipWithNewGrid = true
            default:
                break
            }
        }

        XCTAssertTrue(sawGrid, "expected a `.grid` envelope reflecting the new PTY size")
        XCTAssertTrue(sawOwnershipWithNewGrid, "expected an `.ownership` envelope reflecting the new PTY size")

        _ = try? await channel.finish()
    }

    /// A `.hello` that arrives while the async `streamFactory` is still
    /// resolving (i.e. before `attach` installs the stream/coordinator)
    /// must be buffered and processed once attach completes — not
    /// silently dropped, which would leave the client permanently stuck
    /// in the ungated legacy mode with no way to ever take control.
    func testHelloArrivingBeforeAttachCompletesIsBufferedNotDropped() async throws {
        let stream = EchoStream()
        // Delayed factory so the hello can arrive mid-attach.
        let delayedFactory: @Sendable (String, DisplayGrid?) async throws -> any TerminalByteStream = { _, _ in
            try await Task.sleep(for: .milliseconds(100))
            return stream
        }
        let store = SessionDisplayOwnershipStore()
        let broadcaster = DisplayOwnershipBroadcaster()
        let capture = OutboundEventCapture()
        let handler = Self.makeHandler(
            streamFactory: delayedFactory,
            ownershipStore: store,
            ownershipBroadcaster: broadcaster,
            deviceID: RemoteDeviceID(value: "device-early")
        )
        let channel = try await Self.channel(capture, handler)

        try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "alpha")
        try await sendPtyRequest(channel, term: "xterm", cols: 80, rows: 24)
        try await sendShellRequest(channel)
        // Send hello IMMEDIATELY — before the factory's 100ms sleep elapses.
        try await sendControlEnvelope(channel, .hello(
            clientID: DisplayClientID("ipad-1"),
            kind: .ios,
            role: .interactive,
            visible: true,
            cols: 80,
            rows: 24
        ))

        // Now wait for attach to complete (shell ack is the 3rd success).
        try await waitUntil(timeout: 3.0) { capture.successCount >= 3 }

        try await sendControlEnvelope(channel, .takeControl(
            clientID: DisplayClientID("ipad-1"),
            kind: .ios,
            cols: 80,
            rows: 24
        ))

        try await waitUntil { store.snapshot(sessionName: "alpha").ownerClientID != nil }
        XCTAssertNotNil(
            store.snapshot(sessionName: "alpha").ownerClientID,
            "hello buffered during attach must activate the control carrier; takeControl must then succeed"
        )

        _ = try? await channel.finish()
    }

    /// A `.stdErr` frame header claiming an absurd length must not cause
    /// the host to buffer toward gigabytes — the control carrier is
    /// abandoned (poisoned) for that channel, and terminal bytes keep
    /// flowing untouched.
    func testOversizedControlFrameHeaderPoisonsCarrierButTerminalBytesStillFlow() async throws {
        let stream = EchoStream()
        let factory = RecordingStreamFactory(returning: .success(stream))
        let capture = OutboundEventCapture()
        let handler = Self.makeHandler(streamFactory: factory.callable)
        let channel = try await Self.channel(capture, handler)

        try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "alpha")
        try await sendPtyRequest(channel, term: "xterm", cols: 80, rows: 24)
        try await sendShellRequest(channel)
        try await waitUntil { capture.successCount >= 3 }

        // Header claims a ~4GB frame; only a few junk bytes follow.
        let oversized: [UInt8] = [0xff, 0xff, 0xff, 0xf0, 0x41, 0x42, 0x43]
        try await channel.writeInbound(
            SSHChannelData(type: .stdErr, data: .byteBuffer(ByteBuffer(bytes: oversized)))
        )

        // A hello after the poisoned header must NOT activate the carrier.
        try await sendControlEnvelope(channel, .hello(
            clientID: DisplayClientID("ipad-1"),
            kind: .ios,
            role: .interactive,
            visible: true,
            cols: 80,
            rows: 24
        ))

        // Terminal bytes still flow exactly as legacy.
        let bytes = ByteBuffer(string: "still-works\n")
        try await channel.writeInbound(SSHChannelData(type: .channel, data: .byteBuffer(bytes)))
        let outbound = try await channel.waitForOutboundWrite(as: SSHChannelData.self)
        XCTAssertEqual(outbound.type, .channel)
        var echoed: String?
        if case let .byteBuffer(buf) = outbound.data {
            echoed = buf.getString(at: 0, length: buf.readableBytes)
        }
        XCTAssertEqual(echoed, "still-works\n")

        // No `.stdErr` envelope may be emitted after poisoning.
        let leftover = try await channel.readOutbound(as: SSHChannelData.self)
        XCTAssertNil(leftover, "poisoned carrier must stay silent on .stdErr")

        _ = try? await channel.finish()
    }

    /// A client that has already sent `.hello` (proving it understands the
    /// control carrier) is receiving grid/ownership envelopes and having
    /// its `.channel` bytes owner-gated. If a subsequent `.stdErr` frame
    /// poisons the carrier, silently abandoning it (the pre-hello
    /// behavior) would strand the client: its outbound takeControl/resize
    /// can never be parsed again, and — if it isn't the owner — its
    /// keystrokes are discarded too, with no error and no way to recover
    /// short of a manual reconnect. The fix closes the channel instead so
    /// the client observes a disconnect and can reconnect.
    func testPostHelloOversizedControlFrameClosesChannel() async throws {
        let stream = ClosableStream()
        let factory = RecordingStreamFactory(returning: .success(stream))
        let capture = OutboundEventCapture()
        let handler = Self.makeHandler(streamFactory: factory.callable)
        let channel = try await Self.channel(capture, handler)

        try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "alpha")
        try await sendPtyRequest(channel, term: "xterm", cols: 80, rows: 24)
        try await sendShellRequest(channel)
        try await waitUntil { capture.successCount >= 3 }

        // Prove protocol awareness first, as a well-behaved client does.
        try await sendControlEnvelope(channel, .hello(
            clientID: DisplayClientID("ipad-1"),
            kind: .ios,
            role: .interactive,
            visible: true,
            cols: 80,
            rows: 24
        ))
        _ = try await nextOutboundEnvelope(channel)

        // A framing-unrecoverable `.stdErr` header arrives after hello.
        let oversized: [UInt8] = [0xff, 0xff, 0xff, 0xf0, 0x41, 0x42, 0x43]
        try await channel.writeInbound(
            SSHChannelData(type: .stdErr, data: .byteBuffer(ByteBuffer(bytes: oversized)))
        )

        try await waitUntil { !channel.isActive }
        // channelInactive's cleanup (detach()/stream.close()) must have run
        // exactly once as a result of that close, not zero or more times.
        try await waitUntil { stream.didClose }
        XCTAssertEqual(stream.closeCount, 1, "cleanup must run exactly once")

        _ = try? await channel.finish()
    }

    /// While an SSH client is attached via the control carrier but is
    /// NOT the display owner, an SSH-level `window-change` must not
    /// resize the shared PTY (same owner gate the web transport applies
    /// to its legacy `resize` frames). Pre-hello, window-change keeps
    /// its historical direct-resize behavior.
    func testWindowChangeAfterHelloIsOwnerGated() async throws {
        let stream = RecordingResizeStream()
        let factory = RecordingStreamFactory(returning: .success(stream))
        let store = SessionDisplayOwnershipStore()
        let broadcaster = DisplayOwnershipBroadcaster()
        let capture = OutboundEventCapture()
        let handler = Self.makeHandler(
            streamFactory: factory.callable,
            ownershipStore: store,
            ownershipBroadcaster: broadcaster,
            deviceID: RemoteDeviceID(value: "device-wc")
        )
        let channel = try await Self.channel(capture, handler)

        try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "alpha")
        try await sendPtyRequest(channel, term: "xterm", cols: 80, rows: 24)
        try await sendShellRequest(channel)
        try await waitUntil { capture.successCount >= 3 }

        // Attach as an owner-INELIGIBLE client (invisible).
        try await sendControlEnvelope(channel, .hello(
            clientID: DisplayClientID("ipad-1"),
            kind: .ios,
            role: .interactive,
            visible: false,
            cols: 80,
            rows: 24
        ))
        _ = try await nextOutboundEnvelope(channel)

        let event = SSHChannelRequestEvent.WindowChangeRequest(
            terminalCharacterWidth: 200,
            terminalRowHeight: 50,
            terminalPixelWidth: 0,
            terminalPixelHeight: 0
        )
        try await fireUserInboundEvent(channel, event)

        // Give any (incorrect) resize Task time to land, then assert none did.
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(
            stream.lastResize,
            "a non-owner's window-change must not reach the PTY once the control carrier is active"
        )

        _ = try? await channel.finish()
    }

    /// Positive-path counterpart to `testWindowChangeAfterHelloIsOwnerGated`:
    /// an OWNER's window-change must still reach the PTY once the control
    /// carrier is active. Nothing else in this file asserts the ACCEPTED
    /// path actually resizes the PTY — every other window-change test
    /// covers either the pre-hello legacy path or a rejected (non-owner)
    /// resize.
    func testWindowChangeAfterHelloReachesPTYForOwner() async throws {
        let stream = RecordingResizeStream()
        let factory = RecordingStreamFactory(returning: .success(stream))
        let store = SessionDisplayOwnershipStore()
        let broadcaster = DisplayOwnershipBroadcaster()
        let capture = OutboundEventCapture()
        let handler = Self.makeHandler(
            streamFactory: factory.callable,
            ownershipStore: store,
            ownershipBroadcaster: broadcaster,
            deviceID: RemoteDeviceID(value: "device-owner-wc")
        )
        let channel = try await Self.channel(capture, handler)

        try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "alpha")
        try await sendPtyRequest(channel, term: "xterm", cols: 80, rows: 24)
        try await sendShellRequest(channel)
        try await waitUntil { capture.successCount >= 3 }

        // Attach as an owner-ELIGIBLE client (visible) and take control.
        try await sendControlEnvelope(channel, .hello(
            clientID: DisplayClientID("ipad-1"),
            kind: .ios,
            role: .interactive,
            visible: true,
            cols: 80,
            rows: 24
        ))
        _ = try await nextOutboundEnvelope(channel)
        try await sendControlEnvelope(channel, .takeControl(
            clientID: DisplayClientID("ipad-1"),
            kind: .ios,
            cols: 80,
            rows: 24
        ))
        _ = try await nextOutboundEnvelope(channel)
        try await waitUntil { store.snapshot(sessionName: "alpha").ownerClientID != nil }

        let event = SSHChannelRequestEvent.WindowChangeRequest(
            terminalCharacterWidth: 132,
            terminalRowHeight: 43,
            terminalPixelWidth: 0,
            terminalPixelHeight: 0
        )
        try await fireUserInboundEvent(channel, event)

        // Taking control itself applies the client's current 80x24 grid.
        // Wait for the later window-change value rather than merely the
        // first resize, or a slower runner can observe that legitimate
        // take-control resize and fail before the async stream fake records
        // the 132x43 update.
        try await waitUntil {
            stream.lastResize?.cols == 132 &&
                stream.lastResize?.rows == 43
        }
        XCTAssertEqual(stream.lastResize?.cols, 132)
        XCTAssertEqual(stream.lastResize?.rows, 43)

        _ = try? await channel.finish()
    }

    /// REMOTE-9.12 transport wiring: an owner resize carrying pixels reaches
    /// a `TerminalSyncResizing` stream's `resize(windowSize:)` with both the
    /// grid and the pixel size, so the attach PTY reports the client's real
    /// pixel geometry.
    func testOwnerResizePixelsReachSyncResizingStream() async throws {
        let stream = RecordingWindowSizeStream()
        let factory = RecordingStreamFactory(returning: .success(stream))
        let store = SessionDisplayOwnershipStore()
        let capture = OutboundEventCapture()
        let handler = Self.makeHandler(
            streamFactory: factory.callable,
            ownershipStore: store,
            deviceID: RemoteDeviceID(value: "device-owner-pixels")
        )
        let channel = try await Self.channel(capture, handler)

        try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "alpha")
        try await sendPtyRequest(channel, term: "xterm", cols: 80, rows: 24)
        try await sendShellRequest(channel)
        try await waitUntil { capture.successCount >= 3 }

        let phone = DisplayClientID("phone-1")
        try await sendControlEnvelope(channel, .hello(
            clientID: phone, kind: .ios, role: .interactive, visible: true, cols: 80, rows: 24
        ))
        _ = try await nextOutboundEnvelope(channel)
        try await sendControlEnvelope(channel, .takeControl(clientID: phone, kind: .ios, cols: 80, rows: 24))
        _ = try await nextOutboundEnvelope(channel)
        try await waitUntil { store.snapshot(sessionName: "alpha").ownerClientID != nil }
        let epoch = store.snapshot(sessionName: "alpha").epoch

        try await sendControlEnvelope(channel, .ownerResize(
            clientID: phone, epoch: epoch, cols: 50, rows: 40, xpixel: 1150, ypixel: 1880
        ))
        let expected = PtyProcess.WindowSize(cols: 50, rows: 40, xpixel: 1150, ypixel: 1880)
        try await waitUntil { stream.windowSizes.last == expected }
        XCTAssertEqual(stream.windowSizes.last, expected)

        _ = try? await channel.finish()
    }

    /// A relay applies sizes and visibility on the pane's own host. That host
    /// rejects a size that overtakes the report that the pane is shown, and an
    /// older size that lands last would stay.
    func testRelayedSizesKeepTheirOrderWithVisibility() async throws {
        let stream = RecordingRelayStream()
        let store = SessionDisplayOwnershipStore()
        let capture = OutboundEventCapture()
        let handler = Self.makeHandler(
            streamFactory: RecordingStreamFactory(returning: .success(stream)).callable, ownershipStore: store
        )
        let channel = try await Self.channel(capture, handler)
        try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "alpha")
        try await sendPtyRequest(channel, term: "xterm", cols: 80, rows: 24)
        try await sendShellRequest(channel)
        try await waitUntil { capture.successCount >= 3 }
        let phone = DisplayClientID("phone-1")
        try await sendControlEnvelope(channel, .hello(
            clientID: phone, kind: .ios, role: .interactive, visible: true, cols: 80, rows: 24
        ))
        let epoch = store.snapshot(sessionName: "alpha").epoch

        try await sendControlEnvelope(channel, .visibility(.hidden))
        try await sendControlEnvelope(channel, .visibility(.visible))
        for cols: UInt16 in [100, 120] {
            try await sendControlEnvelope(channel, .ownerResize(clientID: phone, epoch: epoch, cols: cols, rows: 30))
        }
        try await waitUntil { stream.applied.count == 4 }
        XCTAssertEqual(stream.applied, ["hidden", "visible", "100x30", "120x30"])
        _ = try? await channel.finish()
    }

    /// A grid dimension that fits `UInt16` but exceeds
    /// `WebControlEnvelope.maxGridDimension` must be clamped before it
    /// reaches `SessionDisplayOwnershipStore` — `DisplayGrid` itself only
    /// checks `> 0`, so an unclamped over-cap grid would enter the store
    /// and get broadcast in an `.ownership` envelope that
    /// `WebControlEnvelope.parse` then rejects for EVERY client on the
    /// session (its `.ownership` decode path enforces the same cap),
    /// freezing every follower's view until a valid resize/restart.
    func testWindowChangeAboveGridCapIsClampedAndOwnershipStaysParseable() async throws {
        let stream = RecordingResizeStream()
        let factory = RecordingStreamFactory(returning: .success(stream))
        let store = SessionDisplayOwnershipStore()
        let broadcaster = DisplayOwnershipBroadcaster()
        let capture = OutboundEventCapture()
        let handler = Self.makeHandler(
            streamFactory: factory.callable,
            ownershipStore: store,
            ownershipBroadcaster: broadcaster,
            deviceID: RemoteDeviceID(value: "device-cap")
        )
        let channel = try await Self.channel(capture, handler)

        try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "alpha")
        try await sendPtyRequest(channel, term: "xterm", cols: 80, rows: 24)
        try await sendShellRequest(channel)
        try await waitUntil { capture.successCount >= 3 }

        try await sendControlEnvelope(channel, .hello(
            clientID: DisplayClientID("ipad-1"),
            kind: .ios,
            role: .interactive,
            visible: true,
            cols: 80,
            rows: 24
        ))
        _ = try await nextOutboundEnvelope(channel)
        try await sendControlEnvelope(channel, .takeControl(
            clientID: DisplayClientID("ipad-1"),
            kind: .ios,
            cols: 80,
            rows: 24
        ))
        _ = try await nextOutboundEnvelope(channel)
        try await waitUntil { store.snapshot(sessionName: "alpha").ownerClientID != nil }

        // 20_000 fits UInt16 (< 65_536) but is well above the 10_000 cap.
        let event = SSHChannelRequestEvent.WindowChangeRequest(
            terminalCharacterWidth: 20_000,
            terminalRowHeight: 50,
            terminalPixelWidth: 0,
            terminalPixelHeight: 0
        )
        try await fireUserInboundEvent(channel, event)

        try await waitUntil { stream.lastResize != nil }
        let clampedCols = try XCTUnwrap(stream.lastResize?.cols)
        XCTAssertLessThanOrEqual(clampedCols, WebControlEnvelope.maxGridDimension)

        let storeGrid = store.snapshot(sessionName: "alpha").grid
        XCTAssertLessThanOrEqual(Int(storeGrid.cols), WebControlEnvelope.maxGridDimension)

        // The resulting `.ownership` broadcast must still parse — this is
        // the actual failure mode: an unclamped grid in the store poisons
        // every subsequent `.ownership` envelope for every client.
        let payload = try await drainNextStdErrPayload(channel)
        let envelope = try WebControlEnvelope.parse(payload)
        guard case let .ownership(snapshot) = envelope else {
            XCTFail("expected an ownership envelope reflecting the clamped resize, got \(envelope)")
            return
        }
        XCTAssertLessThanOrEqual(Int(snapshot.grid.cols), WebControlEnvelope.maxGridDimension)

        _ = try? await channel.finish()
    }

    /// A structurally-valid `.hello` — parses as JSON, `type == "hello"`,
    /// every other field present — whose declared grid exceeds
    /// `WebControlEnvelope.maxGridDimension` is rejected outright by
    /// `WebControlEnvelope.parse` (`.invalidDimension`). Because
    /// `drainControlFrames` swallows any parse failure with `try?`, and
    /// only a successfully-parsed `.hello` ever flips `receivedHello`,
    /// that would otherwise permanently strand an otherwise
    /// carrier-capable client: every future frame from it keeps failing
    /// to parse (the grid doesn't change), so it can never attach, never
    /// take control, and its keystrokes vanish into the pre-hello ungated
    /// path forever with no error surfaced. A lenient fallback must detect
    /// the hello shape and clamp the grid instead of dropping the frame.
    func testOversizedGridHelloStillAttachesViaLenientFallback() async throws {
        let stream = EchoStream()
        let factory = RecordingStreamFactory(returning: .success(stream))
        let store = SessionDisplayOwnershipStore()
        let broadcaster = DisplayOwnershipBroadcaster()
        let capture = OutboundEventCapture()
        let handler = Self.makeHandler(
            streamFactory: factory.callable,
            ownershipStore: store,
            ownershipBroadcaster: broadcaster,
            deviceID: RemoteDeviceID(value: "device-lenient")
        )
        let channel = try await Self.channel(capture, handler)

        try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "alpha")
        try await sendPtyRequest(channel, term: "xterm", cols: 80, rows: 24)
        try await sendShellRequest(channel)
        try await waitUntil { capture.successCount >= 3 }

        // WebControlEnvelope.parse rejects this outright — the grid is
        // out of range but every other field is well-formed.
        try await sendControlEnvelope(channel, .hello(
            clientID: DisplayClientID("ipad-1"),
            kind: .ios,
            role: .interactive,
            visible: true,
            cols: 20_000,
            rows: 50
        ))
        try await sendControlEnvelope(channel, .takeControl(
            clientID: DisplayClientID("ipad-1"),
            kind: .ios,
            cols: 80,
            rows: 24
        ))

        try await waitUntil(timeout: 3.0) { store.snapshot(sessionName: "alpha").ownerClientID != nil }
        XCTAssertNotNil(
            store.snapshot(sessionName: "alpha").ownerClientID,
            "an oversized-grid hello must not permanently strand the client — a lenient hello " +
            "fallback should flip receivedHello and let a subsequent takeControl succeed"
        )

        _ = try? await channel.finish()
    }

    /// When the engine's `inboundBytes` finishes on its own (child EOF) —
    /// not because the handler called `close()` — the channel must close
    /// so `channelInactive`'s cleanup (coordinator detach, `stream.close()`)
    /// still runs. Before the fix, `startInboundForwarding`'s `for await`
    /// loop simply returned, leaving the channel open and the ownership
    /// store permanently authorizing input from a closed attachment.
    /// The device retains leadership, but the closed channel must lose input access.
    func testInboundStreamFinishingOnItsOwnClosesChannelAndDetachesCoordinator() async throws {
        let stream = FinishableStream()
        let factory = RecordingStreamFactory(returning: .success(stream))
        let store = SessionDisplayOwnershipStore()
        let broadcaster = DisplayOwnershipBroadcaster()
        let capture = OutboundEventCapture()
        let handler = Self.makeHandler(
            streamFactory: factory.callable,
            ownershipStore: store,
            ownershipBroadcaster: broadcaster,
            deviceID: RemoteDeviceID(value: "device-eof")
        )
        let channel = try await Self.channel(capture, handler)

        try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "alpha")
        try await sendPtyRequest(channel, term: "xterm", cols: 80, rows: 24)
        try await sendShellRequest(channel)
        try await waitUntil { capture.successCount >= 3 }

        try await sendControlEnvelope(channel, .hello(
            clientID: DisplayClientID("ipad-1"),
            kind: .ios,
            role: .interactive,
            visible: true,
            cols: 80,
            rows: 24
        ))
        _ = try await nextOutboundEnvelope(channel)
        try await sendControlEnvelope(channel, .takeControl(
            clientID: DisplayClientID("ipad-1"),
            kind: .ios,
            cols: 80,
            rows: 24
        ))
        _ = try await nextOutboundEnvelope(channel)
        try await waitUntil { store.snapshot(sessionName: "alpha").ownerClientID != nil }

        let retainedOwner = try XCTUnwrap(store.snapshot(sessionName: "alpha").ownerClientID)
        // Simulate the underlying child process exiting on its own —
        // ZmxAttachEngine's reader thread finishes `inboundBytes` on EOF
        // even when the caller never calls `close()`.
        stream.finishInboundForTesting()

        try await waitUntil(timeout: 3.0) { !channel.isActive }
        try await waitUntil { !store.isAttachedOwner(sessionName: "alpha", clientID: retainedOwner) }
        XCTAssertEqual(store.snapshot(sessionName: "alpha").ownerClientID, retainedOwner)

        XCTAssertTrue(
            capture.sawExitStatus0,
            "natural terminal EOF must be identified to the client as exit-status: 0"
        )
        XCTAssertFalse(channel.isActive, "channel must close when the engine's byte stream ends on its own")
        XCTAssertFalse(store.isAttachedOwner(sessionName: "alpha", clientID: retainedOwner),
                       "coordinator must detach and lose input access once the channel closes")

        _ = try? await channel.finish()
    }

    /// A legacy client (no `.hello` — today's `TerminalSessionClient` on
    /// the mobile side) must see byte flow exactly as before REMOTE-9,
    /// and must never be sent a `.stdErr` control frame, which it would
    /// misinterpret as terminal bytes and corrupt its display.
    func testLegacyClientWithoutHelloNeverReceivesStdErrFrames() async throws {
        let stream = EchoStream()
        let factory = RecordingStreamFactory(returning: .success(stream))
        let capture = OutboundEventCapture()
        let handler = Self.makeHandler(streamFactory: factory.callable)
        let channel = try await Self.channel(capture, handler)

        try await sendEnvRequest(channel, name: "GRAFTTY_SESSION", value: "alpha")
        try await sendPtyRequest(channel, term: "xterm", cols: 80, rows: 24)
        try await sendShellRequest(channel)
        try await waitUntil { capture.successCount >= 3 }

        let bytes = ByteBuffer(string: "legacy-bytes\n")
        try await channel.writeInbound(SSHChannelData(type: .channel, data: .byteBuffer(bytes)))

        let outbound = try await channel.waitForOutboundWrite(as: SSHChannelData.self)
        XCTAssertEqual(outbound.type, .channel, "a legacy client must only ever see `.channel` bytes echoed back")
        var echoed: String?
        if case let .byteBuffer(buf) = outbound.data {
            echoed = buf.getString(at: 0, length: buf.readableBytes)
        }
        XCTAssertEqual(echoed, "legacy-bytes\n")

        let leftover = try await channel.readOutbound(as: SSHChannelData.self)
        XCTAssertNil(leftover, "no `.stdErr` control envelope should ever be emitted to a legacy client")

        _ = try? await channel.finish()
    }

    // MARK: - helpers

    /// A `NIOAsyncTestingChannel` with `handlers` installed (in order, head-ward
    /// first) on its thread-safe loop, then connected so it is active — the safe
    /// substitute for `EmbeddedChannel` when the handler bounces through Swift
    /// concurrency. Connecting makes the channel active so `channelInactive`
    /// fires on close.
    private static func channel(_ handlers: NIOCore.ChannelHandler...) async throws -> NIOAsyncTestingChannel {
        let channel = NIOAsyncTestingChannel()
        for handler in handlers {
            try await channel.pipeline.addHandler(handler).get()
        }
        try await channel.connect(to: SocketAddress(unixDomainSocketPath: "graftty-test")).get()
        return channel
    }

    /// Builds a `TerminalSessionHandler` with fresh REMOTE-9 dependencies
    /// by default, so tests that don't care about ownership (everything
    /// pre-dating REMOTE-9, plus the explicit legacy-path test) don't
    /// need to construct their own store/broadcaster/deviceID.
    private static func makeHandler(
        streamFactory: @escaping @Sendable (String, DisplayGrid?) async throws -> TerminalByteStream,
        ownershipStore: SessionDisplayOwnershipStore = SessionDisplayOwnershipStore(),
        ownershipBroadcaster: DisplayOwnershipBroadcaster = DisplayOwnershipBroadcaster(),
        deviceID: RemoteDeviceID = RemoteDeviceID(value: "test-device"),
        defaultKind: DisplayClientKind = .ios
    ) -> TerminalSessionHandler {
        TerminalSessionHandler(
            streamFactory: streamFactory,
            ownershipStore: ownershipStore,
            ownershipBroadcaster: ownershipBroadcaster,
            deviceID: deviceID,
            defaultKind: defaultKind
        )
    }

    /// Sends `envelope` inbound as a length-prefixed `.stdErr` frame,
    /// using the shared `StdErrControlFraming` codec — the same wire
    /// shape `TerminalSessionHandler`/`TerminalSessionClient` produce.
    private func sendControlEnvelope(_ channel: NIOAsyncTestingChannel, _ envelope: WebControlEnvelope) async throws {
        let framed = StdErrControlFraming.encode(envelope.encoded()) ?? []
        let buffer = ByteBuffer(bytes: framed)
        try await channel.writeInbound(SSHChannelData(type: .stdErr, data: .byteBuffer(buffer)))
    }

    /// Drains outbound `SSHChannelData` (both `.channel` and `.stdErr`
    /// frames share one outbound queue) until a complete `.stdErr`
    /// control frame decodes to a `WebControlEnvelope`, then returns it.
    /// `.channel` frames encountered along the way (byte echoes) are
    /// skipped. Reassembles the length-prefix framing across multiple
    /// `.stdErr` chunks via the shared `StdErrControlFraming.Decoder`,
    /// mirroring `TerminalSessionHandler.ingestStdErr`.
    private func nextOutboundEnvelope(_ channel: NIOAsyncTestingChannel) async throws -> WebControlEnvelope {
        var decoder = StdErrControlFraming.Decoder()
        while true {
            let (frames, _) = decoder.drain()
            for payload in frames {
                if let envelope = try? WebControlEnvelope.parse(payload) {
                    return envelope
                }
            }
            // `waitForOutboundWrite` (rather than a `readOutbound` poll
            // loop) actually waits for a deferred write to land — see the
            // type-level doc comment on why `NIOAsyncTestingChannel` is
            // used here instead of `EmbeddedChannel`.
            let frame = try await channel.waitForOutboundWrite(as: SSHChannelData.self)
            guard case let .byteBuffer(buf) = frame.data else { continue }
            var view = buf
            guard let bytes = view.readBytes(length: view.readableBytes) else { continue }
            if frame.type == .stdErr {
                decoder.append(bytes)
            }
        }
    }

    /// Drains outbound `SSHChannelData` until a complete `.stdErr` control
    /// frame is available, returning its RAW payload without attempting to
    /// parse it — unlike `nextOutboundEnvelope`, which silently skips (and
    /// keeps waiting past) any frame that fails to parse. That's fine for
    /// tests that only care about frames that DO parse, but a caller that
    /// wants to assert on a parse failure needs the raw bytes, and doing
    /// so via `nextOutboundEnvelope`'s loop would hang forever on
    /// `waitForOutboundWrite` (no internal timeout — see `waitUntil`'s
    /// doc) once no further frame ever arrives. Races
    /// `waitForOutboundWrite` (which, per that type's doc, actually drives
    /// the thread-safe testing loop — a plain `readOutbound` poll does
    /// not) against a bounded timeout so a parse failure surfaces as an
    /// ordinary test failure instead.
    private func drainNextStdErrPayload(
        _ channel: NIOAsyncTestingChannel,
        timeout: TimeInterval = 2.0
    ) async throws -> Data {
        var decoder = StdErrControlFraming.Decoder()
        while true {
            let (frames, _) = decoder.drain()
            if let payload = frames.first {
                return payload
            }
            let frame = try await withBoundedTimeout(timeout) {
                try await channel.waitForOutboundWrite(as: SSHChannelData.self)
            }
            guard case let .byteBuffer(buf) = frame.data else { continue }
            var view = buf
            guard let bytes = view.readBytes(length: view.readableBytes) else { continue }
            if frame.type == .stdErr {
                decoder.append(bytes)
            }
        }
    }

    /// Races `operation` against a `timeout`-second deadline, throwing
    /// `WaitTimedOut` if the deadline wins. Exists so a helper built on an
    /// inherently un-timed-out NIO async testing API (`waitForOutboundWrite`
    /// has none — see its doc comment on `waitUntil`) can still fail fast
    /// instead of hanging the whole test run.
    private func withBoundedTimeout<T: Sendable>(
        _ timeout: TimeInterval,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: .seconds(timeout))
                throw WaitTimedOut()
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    private func sendEnvRequest(_ channel: NIOAsyncTestingChannel, name: String, value: String) async throws {
        let event = SSHChannelRequestEvent.EnvironmentRequest(
            wantReply: true,
            name: name,
            value: value
        )
        try await fireUserInboundEvent(channel, event)
    }

    private func sendPtyRequest(_ channel: NIOAsyncTestingChannel, term: String, cols: Int, rows: Int) async throws {
        let event = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: true,
            term: term,
            terminalCharacterWidth: cols,
            terminalRowHeight: rows,
            terminalPixelWidth: 0,
            terminalPixelHeight: 0,
            terminalModes: SSHTerminalModes([:])
        )
        try await fireUserInboundEvent(channel, event)
    }

    private func sendShellRequest(_ channel: NIOAsyncTestingChannel) async throws {
        let event = SSHChannelRequestEvent.ShellRequest(wantReply: true)
        try await fireUserInboundEvent(channel, event)
    }

    /// Fires a user inbound event through the pipeline on the channel's loop.
    /// (`NIOAsyncTestingChannel` requires pipeline operations to run on the
    /// event loop; `executeInContext` provides that.)
    private func fireUserInboundEvent(_ channel: NIOAsyncTestingChannel, _ event: some Sendable) async throws {
        try await channel.testingEventLoop.executeInContext {
            channel.pipeline.fireUserInboundEventTriggered(event)
        }
    }

    /// Polls `condition` until it returns true or the deadline is reached,
    /// suspending briefly between checks so the background `Task`s spawned by
    /// the handler (and their `loop.execute` callbacks, which self-run on the
    /// thread-safe testing loop) can make progress. Unlike the old embedded-loop
    /// busy-poll, this never touches the loop from off-thread, so there is no
    /// data race.
    private func waitUntil(
        timeout: TimeInterval = 2.0,
        _ condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            // Fail fast on timeout rather than returning silently — otherwise a
            // missed barrier falls through to `waitForOutboundWrite`, which has
            // no internal timeout and would hang the whole run.
            if Date() >= deadline {
                throw WaitTimedOut()
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}

private struct WaitTimedOut: Error, CustomStringConvertible {
    var description: String { "waitUntil timed out" }
}

// MARK: - Outbound event capture handler

/// Installed head-ward of `TerminalSessionHandler` to intercept
/// user outbound events (which `triggerUserOutboundEvent` propagates
/// toward the head of the pipeline).
private final class OutboundEventCapture: ChannelOutboundHandler, @unchecked Sendable {
    typealias OutboundIn = Any
    typealias OutboundOut = Any

    private let lock = NIOLock()
    private var _sawExitStatus0 = false
    private var _sawExitStatus1 = false
    private var _successCount = 0
    private var _failureCount = 0

    /// Count of `ChannelFailureEvent`s the handler has emitted.
    var failureCount: Int {
        lock.withLock { _failureCount }
    }

    var sawExitStatus0: Bool {
        lock.withLock { _sawExitStatus0 }
    }

    var sawExitStatus1: Bool {
        lock.withLock { _sawExitStatus1 }
    }

    /// Count of `ChannelSuccessEvent`s the handler has emitted. The env-req and
    /// pty-req acks fire *synchronously* (before attach), while the shell-req
    /// ack fires from the same `loop.execute` block that installs the stream —
    /// so it is the LAST of the three and reaching that count is the reliable
    /// "attach complete" signal. A prior `sawSuccess` bool tripped on the env
    /// ack, letting bytes/window-change race ahead of stream install (dropped
    /// by the handler's `guard stream != nil`).
    var successCount: Int {
        lock.withLock { _successCount }
    }

    func triggerUserOutboundEvent(context: ChannelHandlerContext, event: Any, promise: EventLoopPromise<Void>?) {
        if let exitStatus = event as? SSHChannelRequestEvent.ExitStatus {
            if exitStatus.exitStatus == 0 {
                lock.withLock { _sawExitStatus0 = true }
            } else if exitStatus.exitStatus == 1 {
                lock.withLock { _sawExitStatus1 = true }
            }
        }
        if event is ChannelSuccessEvent {
            lock.withLock { _successCount += 1 }
        }
        if event is ChannelFailureEvent {
            lock.withLock { _failureCount += 1 }
        }
        context.triggerUserOutboundEvent(event, promise: promise)
    }
}

// MARK: - Test fakes

private enum FactoryError: Error { case notFound }

private final class TerminalOutputWriteGate: ChannelOutboundHandler, @unchecked Sendable {
    typealias OutboundIn = SSHChannelData
    let chunks = NIOLockedValueBox<[Data]>([])
    private var pending: [EventLoopPromise<Void>] = []

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let chunk = unwrapOutboundIn(data)
        if chunk.type == .channel, case .byteBuffer(let bytes) = chunk.data {
            chunks.withLockedValue { $0.append(Data(bytes.readableBytesView)) }
            if let promise { pending.append(promise) }
            context.write(data, promise: nil)
        } else {
            context.write(data, promise: promise)
        }
    }

    func releaseNext() {
        if !pending.isEmpty { pending.removeFirst().succeed(()) }
    }

    func failPendingWrites() {
        for promise in pending { promise.fail(ChannelError.ioOnClosedChannel) }
        pending.removeAll()
    }
}

private final class RecordingStreamFactory: @unchecked Sendable {
    private let lock = NIOLock()
    private var _received: [String] = []
    private let result: Result<any TerminalByteStream, Error>

    var received: [String] { lock.withLock { _received } }

    init(returning result: Result<any TerminalByteStream, Error>) {
        self.result = result
    }

    var callable: @Sendable (String, DisplayGrid?) async throws -> any TerminalByteStream {
        return { [self] name, _ in
            self.lock.withLock { self._received.append(name) }
            return try self.result.get()
        }
    }
}

/// Echoes inbound bytes straight back to the caller via inboundBytes.
private final class EchoStream: TerminalByteStream, @unchecked Sendable {
    private let continuation: AsyncStream<Data>.Continuation
    let inboundBytes: AsyncStream<Data>
    private let onInput: @Sendable (Data) -> Void
    private let onOwnerInput: @Sendable (Data) -> Void

    init(onOwnerInput: @escaping @Sendable (Data) -> Void = { _ in },
         onInput: @escaping @Sendable (Data) -> Void = { _ in }) {
        self.onInput = onInput
        self.onOwnerInput = onOwnerInput
        var cont: AsyncStream<Data>.Continuation!
        self.inboundBytes = AsyncStream { c in cont = c }
        self.continuation = cont
    }

    func send(_ bytes: Data) async throws {
        onInput(bytes)
        continuation.yield(bytes)
    }

    func sendOwnerInput(_ bytes: Data) async throws {
        onOwnerInput(bytes)
        try await send(bytes)
    }

    func close() async {
        continuation.finish()
    }
}

private actor BlockingSendGate {
    private var hasArrived = false
    private var isReleased = false
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        hasArrived = true
        let arrivals = arrivalWaiters
        arrivalWaiters.removeAll()
        for waiter in arrivals {
            waiter.resume()
        }
        guard !isReleased else { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilArrived() async {
        guard !hasArrived else { return }
        await withCheckedContinuation { arrivalWaiters.append($0) }
    }

    func release() {
        isReleased = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }
}

private final class BlockingSendStream: TerminalByteStream, @unchecked Sendable {
    private let continuation: AsyncStream<Data>.Continuation
    private let gate = BlockingSendGate()
    let inboundBytes: AsyncStream<Data>

    init() {
        var cont: AsyncStream<Data>.Continuation!
        inboundBytes = AsyncStream { cont = $0 }
        continuation = cont
    }

    func send(_ bytes: Data) async throws {
        await gate.wait()
    }

    func close() async {
        continuation.finish()
        await gate.release()
    }

    func waitUntilSendBlocked() async {
        await gate.waitUntilArrived()
    }

    func releaseSend() async {
        await gate.release()
    }
}

/// Lets a test simulate the underlying process exiting on its own (child
/// EOF) by finishing `inboundBytes` directly — without the handler ever
/// calling `close()`. Mirrors `ZmxAttachEngine`'s reader-thread EOF path
/// (`dispatchExit` calls `continuation.finish()` even when the caller
/// never calls `close()`).
private final class FinishableStream: TerminalByteStream, @unchecked Sendable {
    private let continuation: AsyncStream<Data>.Continuation
    let inboundBytes: AsyncStream<Data>

    init() {
        var cont: AsyncStream<Data>.Continuation!
        self.inboundBytes = AsyncStream { c in cont = c }
        self.continuation = cont
    }

    func send(_ bytes: Data) async throws {}

    func close() async {
        continuation.finish()
    }

    func finishInboundForTesting() {
        continuation.finish()
    }
}

/// Records resize calls without echoing bytes.
private final class RecordingResizeStream: TerminalByteStream, @unchecked Sendable {
    private let continuation: AsyncStream<Data>.Continuation
    let inboundBytes: AsyncStream<Data>
    private let lock = NIOLock()
    private var _lastResize: (cols: Int, rows: Int)?

    var lastResize: (cols: Int, rows: Int)? { lock.withLock { _lastResize } }

    init() {
        var cont: AsyncStream<Data>.Continuation!
        self.inboundBytes = AsyncStream { c in cont = c }
        self.continuation = cont
    }

    func send(_ bytes: Data) async throws {}
    func close() async { continuation.finish() }

    func resize(cols: Int, rows: Int) async {
        lock.withLock { _lastResize = (cols, rows) }
    }
}

/// Records what a relay applies on the pane's own host, where each visibility
/// report takes a moment to send.
private final class RecordingRelayStream: TerminalByteStream, TerminalStreamControlForwarding, @unchecked Sendable {
    private let continuation: AsyncStream<Data>.Continuation
    let inboundBytes: AsyncStream<Data>
    private let lock = NIOLock()
    private var _applied: [String] = []
    var applied: [String] { lock.withLock { _applied } }

    init() { (inboundBytes, continuation) = AsyncStream.makeStream() }

    func send(_ bytes: Data) async throws {}
    func close() async { continuation.finish() }
    func resize(cols: Int, rows: Int) async { lock.withLock { _applied.append("\(cols)x\(rows)") } }
    func forwardVisibility(_ visibility: TerminalVisibility) async {
        try? await Task.sleep(for: .milliseconds(20))
        lock.withLock { _applied.append(visibility.rawValue) }
    }
    func forwardPause() async {}
    func forwardResume(incarnation: UInt64, mutationEpoch: UInt64, lastSeq: UInt64) async {}
}

/// Records close calls.
private final class ClosableStream: TerminalByteStream, @unchecked Sendable {
    private let continuation: AsyncStream<Data>.Continuation
    let inboundBytes: AsyncStream<Data>
    private let lock = NIOLock()
    private var _didClose = false
    private var _closeCount = 0

    var didClose: Bool { lock.withLock { _didClose } }
    var closeCount: Int { lock.withLock { _closeCount } }

    init() {
        var cont: AsyncStream<Data>.Continuation!
        self.inboundBytes = AsyncStream { c in cont = c }
        self.continuation = cont
    }

    func send(_ bytes: Data) async throws {}

    func close() async {
        lock.withLock {
            _didClose = true
            _closeCount += 1
        }
        continuation.finish()
    }
}

/// `TerminalByteStream` + `TerminalSizeReporting` fake standing in for
/// `ZmxAttachEngine`'s size-poller callback. Tests invoke `onPTYSize`
/// directly to simulate a PTY resize (REMOTE-9.4) rather than driving a
/// real PTY.
private final class SizeReportingStream: TerminalByteStream, TerminalSizeReporting, @unchecked Sendable {
    private let continuation: AsyncStream<Data>.Continuation
    let inboundBytes: AsyncStream<Data>
    private let lock = NIOLock()
    private var _onPTYSize: ((UInt16, UInt16) -> Void)?
    private let initialSize: (UInt16, UInt16)?

    /// `TerminalSessionHandler.installCoordinator` sets this from the
    /// channel's event loop; the test reads/invokes it from the test's
    /// own task — lock-guarded so both sides see a consistent value.
    var onPTYSize: ((UInt16, UInt16) -> Void)? {
        get { lock.withLock { _onPTYSize } }
        set {
            lock.withLock { _onPTYSize = newValue }
            if let initialSize { newValue?(initialSize.0, initialSize.1) }
        }
    }

    init(initialSize: (UInt16, UInt16)? = nil) {
        self.initialSize = initialSize
        var cont: AsyncStream<Data>.Continuation!
        self.inboundBytes = AsyncStream { c in cont = c }
        self.continuation = cont
    }

    func send(_ bytes: Data) async throws {}
    func close() async { continuation.finish() }
}

private final class TestPagedStream: PagedTerminalStream, @unchecked Sendable {
    let events: AsyncStream<PagedTerminalEvent>
    let continuation: AsyncStream<PagedTerminalEvent>.Continuation
    let requests = NIOLockedValueBox<[PagedTerminalHistoryRequest]>([])
    let checkpointRequests = NIOLockedValueBox(0)
    var usesHostClipboard: Bool { false }
    init() {
        let pair = AsyncStream<PagedTerminalEvent>.makeStream()
        events = pair.stream
        continuation = pair.continuation
    }
    func requestHistory(_ request: PagedTerminalHistoryRequest) async throws { requests.withLockedValue { $0.append(request) } }
    func requestCheckpoint() async throws { checkpointRequests.withLockedValue { $0 += 1 } }
    func send(_ bytes: Data) async throws {}
    func resize(cols: Int, rows: Int) async {}
    func close() async { continuation.finish() }
}

/// Records `TerminalSyncResizing` window sizes (grid plus pixels).
private final class RecordingWindowSizeStream: TerminalByteStream, TerminalSyncResizing, @unchecked Sendable {
    private let continuation: AsyncStream<Data>.Continuation
    let inboundBytes: AsyncStream<Data>
    private let lock = NIOLock()
    private var _windowSizes: [PtyProcess.WindowSize] = []

    var windowSizes: [PtyProcess.WindowSize] { lock.withLock { _windowSizes } }

    init() {
        var cont: AsyncStream<Data>.Continuation!
        self.inboundBytes = AsyncStream { c in cont = c }
        self.continuation = cont
    }

    func send(_ bytes: Data) async throws {}
    func close() async { continuation.finish() }
    func resize(cols: Int, rows: Int) async {}

    func resize(cols: UInt16, rows: UInt16) {
        lock.withLock { _windowSizes.append(PtyProcess.WindowSize(cols: cols, rows: rows)) }
    }

    func resize(windowSize: PtyProcess.WindowSize) throws {
        lock.withLock { _windowSizes.append(windowSize) }
    }
}
