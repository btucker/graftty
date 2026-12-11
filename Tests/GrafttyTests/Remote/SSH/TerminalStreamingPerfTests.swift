import Foundation
@testable import GrafttyHostAgent
import GrafttyKit
import GrafttyProtocol
import NIOCore
import NIOEmbedded
import NIOSSH
import Testing

@Suite("Terminal streaming performance optimizations", .timeLimit(.minutes(1)))
struct TerminalStreamingPerfTests {
    // MARK: - TerminalOutputCoalescer

    @Test func coalescerFlushesLeadingEdgeAndBatchesRapidFollowUps() {
        var coalescer = TerminalOutputCoalescer(
            window: .milliseconds(14),
            recentInputWindow: .milliseconds(80)
        )
        let t0 = ContinuousClock.now

        // Idle stream: first chunk flushes immediately on the leading edge.
        let first = Data("prompt$ ".utf8)
        #expect(coalescer.append(first, now: t0) == .flushNow(first))
        #expect(coalescer.isEmpty)

        // Rapid follow-ups within 14 ms batch together.
        let b1 = Data("spin-1".utf8)
        let b2 = Data("spin-2".utf8)
        let b3 = Data("spin-3".utf8)
        #expect(coalescer.append(b1, now: t0 + .milliseconds(2)) == .buffered)
        #expect(coalescer.append(b2, now: t0 + .milliseconds(5)) == .buffered)
        #expect(coalescer.append(b3, now: t0 + .milliseconds(10)) == .buffered)
        #expect(coalescer.flush(now: t0 + .milliseconds(14)) == b1 + b2 + b3)

        // After being idle >= 14 ms again, the next chunk flushes immediately.
        let afterIdle = Data("idle-again".utf8)
        #expect(coalescer.append(afterIdle, now: t0 + .milliseconds(30)) == .flushNow(afterIdle))
    }

    @Test func coalescerFlushesImmediatelyAfterRecentPTYInput() {
        var coalescer = TerminalOutputCoalescer(
            window: .milliseconds(14),
            recentInputWindow: .milliseconds(80)
        )
        let t0 = ContinuousClock.now
        let keystroke1 = Data("a".utf8)
        let keystroke2 = Data("b".utf8)
        let keystroke3 = Data("c".utf8)

        // First echo flushes immediately.
        #expect(coalescer.append(keystroke1, now: t0 + .milliseconds(1), lastInputInstant: t0) == .flushNow(keystroke1))
        // Rapid follow-up echo within coalesceWindow STILL flushes immediately because PTY input arrived recently.
        #expect(coalescer.append(keystroke2, now: t0 + .milliseconds(5), lastInputInstant: t0 + .milliseconds(4)) == .flushNow(keystroke2))
        // Once recentInputWindow has elapsed since the last input, rapid follow-up bursts coalesce normally.
        let burstStart = t0 + .milliseconds(120)
        #expect(coalescer.append(keystroke3, now: burstStart, lastInputInstant: t0 + .milliseconds(4)) == .flushNow(keystroke3))
        let followUp = Data("burst".utf8)
        #expect(coalescer.append(followUp, now: burstStart + .milliseconds(3), lastInputInstant: t0 + .milliseconds(4)) == .buffered)
    }

    @Test func coalescerZeroWindowPassesThroughEveryChunkImmediately() {
        var coalescer = TerminalOutputCoalescer(window: .zero)
        let t0 = ContinuousClock.now
        for i in 0..<10 {
            let chunk = Data("chunk-\(i)".utf8)
            #expect(coalescer.append(chunk, now: t0) == .flushNow(chunk))
        }
        #expect(coalescer.isEmpty)
    }

    @Test func coalescerPreservesSplitESUAcrossImmediateFlush() {
        var coalescer = TerminalOutputCoalescer(window: .milliseconds(14))
        let t0 = ContinuousClock.now
        // Leading-edge chunk flushes immediately but ends with first 5 bytes of ESU.
        let part1 = Data("lead\u{1b}[?20".utf8)
        let part2 = Data("26l".utf8)
        #expect(coalescer.append(part1, now: t0) == .flushNow(part1))
        // Follow-up arrives within coalesceWindow and completes the split ESU -> must flush immediately.
        #expect(coalescer.append(part2, now: t0 + .milliseconds(2)) == .flushNow(part2))
    }

    @Test func coalescerResetClearsIdleBaseline() {
        var coalescer = TerminalOutputCoalescer(window: .milliseconds(14))
        let t0 = ContinuousClock.now
        #expect(coalescer.append(Data("a".utf8), now: t0) == .flushNow(Data("a".utf8)))
        #expect(coalescer.append(Data("b".utf8), now: t0 + .milliseconds(1)) == .buffered)
        coalescer.reset()
        #expect(coalescer.isEmpty)
        // First chunk after reset flushes immediately even within the old window.
        let resumed = Data("resumed".utf8)
        #expect(coalescer.append(resumed, now: t0 + .milliseconds(2)) == .flushNow(resumed))
    }

    // MARK: - TerminalOutputDeltaBuffer circular ring buffer

    @Test func deltaBufferCircularWraparoundAndSplitSliceDeltas() {
        var ring = TerminalOutputDeltaBuffer(incarnation: 7, capacity: 10)
        // Linear growth before first wrap.
        ring.append(Data("012345".utf8))
        #expect(ring.startSeq == 0)
        #expect(ring.currentSeq == 6)
        #expect(ring.bufferedBytes == Data("012345".utf8))

        // Transition across capacity boundary into ring mode.
        ring.append(Data("6789ab".utf8))
        #expect(ring.startSeq == 2)
        #expect(ring.currentSeq == 12)
        #expect(ring.bufferedBytes == Data("23456789ab".utf8))

        // Delta spanning the wrap seam (indices 8..9 + 0..1).
        let acrossSeam = ring.delta(for: TerminalResumeCursor(incarnation: 7, mutationEpoch: 0, lastSeq: 8))
        #expect(acrossSeam == Data("89ab".utf8))

        // Multiple additional wraps.
        ring.append(Data("cdef".utf8))
        ring.append(Data("ghijk".utf8))
        #expect(ring.startSeq == 11)
        #expect(ring.currentSeq == 21)
        #expect(ring.bufferedBytes == Data("bcdefghijk".utf8))
        #expect(ring.delta(for: TerminalResumeCursor(incarnation: 7, mutationEpoch: 0, lastSeq: 11)) == Data("bcdefghijk".utf8))
        #expect(ring.delta(for: TerminalResumeCursor(incarnation: 7, mutationEpoch: 0, lastSeq: 10)) == nil)
        #expect(ring.delta(for: TerminalResumeCursor(incarnation: 7, mutationEpoch: 0, lastSeq: 21)) == Data())

        // Bounded upper seq (upToSeq) and maxBytes cap.
        let bounded = ring.delta(
            for: TerminalResumeCursor(incarnation: 7, mutationEpoch: 0, lastSeq: 13),
            upToSeq: 18,
            maxBytes: 5
        )
        #expect(bounded == Data("defgh".utf8))
        let overCap = ring.delta(
            for: TerminalResumeCursor(incarnation: 7, mutationEpoch: 0, lastSeq: 13),
            upToSeq: 18,
            maxBytes: 4
        )
        #expect(overCap == nil)

        // Single chunk larger than capacity keeps only the tail.
        let huge = Data("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ".utf8)
        ring.append(huge)
        #expect(ring.bufferedBytes == Data("QRSTUVWXYZ".utf8))
        #expect(ring.currentSeq == 21 + UInt64(huge.count))
        #expect(ring.startSeq == ring.currentSeq - 10)

        // Non-zero startIndex Data slice works cleanly.
        let sliced = Data("xx1234yy".utf8)[2..<6]
        ring.append(sliced)
        #expect(ring.bufferedBytes == Data("UVWXYZ1234".utf8))

        // Reset and bumpMutationEpoch keep ring functional.
        ring.bumpMutationEpoch()
        #expect(ring.mutationEpoch == 1)
        #expect(ring.startSeq == 0 && ring.currentSeq == 0 && ring.bufferedBytes.isEmpty)
        ring.append(Data("new".utf8))
        #expect(ring.bufferedBytes == Data("new".utf8))
        #expect(ring.delta(for: TerminalResumeCursor(incarnation: 7, mutationEpoch: 1, lastSeq: 1)) == Data("ew".utf8))
    }

    // MARK: - TerminalSessionHandler optimizations

    @Test func relayedPagedStreamUsesZeroCoalesceWindow() async throws {
        let relayed = FakeRelayedPagedStream()
        // Use an absurdly long coalesceWindow (10s) to prove relayed streams override it to .zero.
        let handler = TerminalSessionHandler(
            streamFactory: { _, _ in throw TestError.unused },
            pagedFactory: { _, _ in relayed },
            ownershipStore: SessionDisplayOwnershipStore(),
            ownershipBroadcaster: DisplayOwnershipBroadcaster(),
            deviceID: RemoteDeviceID(value: "relay-zero"),
            coalesceWindow: .seconds(10),
            warmSessionStore: nil
        )
        let (channel, capture) = try await makeChannel(handler)
        defer { Task { _ = try? await channel.finish() } }
        try await attachShell(channel, capture: capture)

        relayed.yield(.event(.output(Data("first".utf8))))
        relayed.yield(.event(.output(Data("second".utf8))))

        let out1 = try await waitForChannelBytes(channel)
        let out2 = try await waitForChannelBytes(channel)
        #expect(out1 + out2 == Data("firstsecond".utf8))
    }

    @Test func recentPTYInputBypassesCoalesceWindowForKeystrokeEcho() async throws {
        let stream = EchoByteStream()
        // Use a 10s coalesce window: only leading-edge + recent-input immediate flush
        // allows back-to-back keystroke echoes to arrive immediately without waiting 10s.
        let handler = TerminalSessionHandler(
            streamFactory: { _, _ in stream },
            ownershipStore: SessionDisplayOwnershipStore(),
            ownershipBroadcaster: DisplayOwnershipBroadcaster(),
            deviceID: RemoteDeviceID(value: "echo-immediate"),
            coalesceWindow: .seconds(10),
            warmSessionStore: nil
        )
        let (channel, capture) = try await makeChannel(handler)
        defer { Task { _ = try? await channel.finish() } }
        try await attachShell(channel, capture: capture)

        for key in ["a", "b", "c"] {
            try await channel.writeInbound(SSHChannelData(
                type: .channel,
                data: .byteBuffer(ByteBuffer(string: key))
            ))
            let echoed = try await waitForChannelBytes(channel)
            #expect(String(decoding: echoed, as: UTF8.self) == key)
        }
    }

    @Test func pagedPreviewTickUsesDeltaForSmallOutputAndCheckpointAboveThreshold() async throws {
        let paged = ScriptablePagedTestStream()
        let handler = TerminalSessionHandler(
            streamFactory: { _, _ in throw TestError.unused },
            pagedFactory: { _, _ in paged },
            ownershipStore: SessionDisplayOwnershipStore(),
            ownershipBroadcaster: DisplayOwnershipBroadcaster(),
            deviceID: RemoteDeviceID(value: "preview-delta"),
            previewRefreshInterval: .milliseconds(40),
            warmSessionStore: nil
        )
        let (channel, capture) = try await makeChannel(handler)
        defer { Task { _ = try? await channel.finish() } }
        try await attachShell(channel, capture: capture)

        // Seed an initial checkpoint so the hub delta buffer has a live incarnation.
        let checkpoint = PagedTerminalCheckpoint(
            incarnation: 11, id: 1, cols: 80, rows: 24,
            ready: Data("READY".utf8), hasPrimaryHistory: false, hasAlternateHistory: false
        )
        paged.yield(.checkpoint(checkpoint))
        let cpFrame = try await channel.waitForOutboundWrite(as: SSHChannelData.self)
        #expect(cpFrame.type == .stdErr)

        // Switch to .preview visibility.
        try await sendControl(channel, .visibility(.preview))
        try await Task.sleep(for: .milliseconds(20))

        // 1. Small burst (< 16 KiB) in .preview: previewTick delivers delta bytes, NOT a checkpoint request.
        let smallBurst = Data("spinner-a\r\nspinner-b\r\n".utf8)
        paged.yield(.output(smallBurst))
        let previewDelta = try await waitForChannelBytes(channel)
        #expect(previewDelta == smallBurst)
        #expect(paged.checkpointRequestCount == 0)

        // 2. Another small output in .preview, then transition .preview -> .visible:
        //    must replay only the missed delta without forcing a full checkpoint!
        let beforeVisible = Data("just-before-visible".utf8)
        paged.yield(.output(beforeVisible))
        try await Task.sleep(for: .milliseconds(10))
        try await sendControl(channel, .visibility(.visible))
        let catchup = try await waitForChannelBytes(channel)
        #expect(catchup == beforeVisible)
        #expect(paged.checkpointRequestCount == 0)

        // 3. Back to .preview and emit > 16 KiB: previewTick must fall back to requesting a checkpoint.
        try await sendControl(channel, .visibility(.preview))
        try await Task.sleep(for: .milliseconds(20))
        paged.yield(.output(Data(repeating: 0x58, count: 20 * 1024)))
        for _ in 0..<40 {
            if paged.checkpointRequestCount >= 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(paged.checkpointRequestCount == 1)
    }

    @Test func pagedGridDuringPreviewTriggersCheckpointInsteadOfDroppingPreGridOutput() async throws {
        let paged = ScriptablePagedTestStream()
        let handler = TerminalSessionHandler(
            streamFactory: { _, _ in throw TestError.unused },
            pagedFactory: { _, _ in paged },
            ownershipStore: SessionDisplayOwnershipStore(),
            ownershipBroadcaster: DisplayOwnershipBroadcaster(),
            deviceID: RemoteDeviceID(value: "preview-grid"),
            previewRefreshInterval: .seconds(10),
            warmSessionStore: nil
        )
        let (channel, capture) = try await makeChannel(handler)
        defer { Task { _ = try? await channel.finish() } }
        try await attachShell(channel, capture: capture)

        let checkpoint = PagedTerminalCheckpoint(
            incarnation: 22, id: 1, cols: 80, rows: 24,
            ready: Data("READY".utf8), hasPrimaryHistory: false, hasAlternateHistory: false
        )
        paged.yield(.checkpoint(checkpoint))
        _ = try await channel.waitForOutboundWrite(as: SSHChannelData.self)

        // Enter .preview, emit output (held until previewTick), then resize (.grid).
        try await sendControl(channel, .visibility(.preview))
        try await Task.sleep(for: .milliseconds(20))
        paged.yield(.output(Data("pre-resize-output".utf8)))
        paged.yield(.grid(cols: 120, rows: 40))
        try await Task.sleep(for: .milliseconds(20))

        // Transitioning .preview -> .visible must request a fresh checkpoint so pre-resize output is not lost.
        try await sendControl(channel, .visibility(.visible))
        for _ in 0..<40 {
            if paged.checkpointRequestCount >= 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(paged.checkpointRequestCount == 1)
    }

    @Test func relayedInChannelResumeForwardsPostDeltaCursorUpstream() async throws {
        let relayed = FakeRelayedPagedStream()
        let handler = TerminalSessionHandler(
            streamFactory: { _, _ in throw TestError.unused },
            pagedFactory: { _, _ in relayed },
            ownershipStore: SessionDisplayOwnershipStore(),
            ownershipBroadcaster: DisplayOwnershipBroadcaster(),
            deviceID: RemoteDeviceID(value: "relay-resume"),
            warmSessionStore: nil
        )
        let (channel, capture) = try await makeChannel(handler)
        defer { Task { _ = try? await channel.finish() } }
        try await attachShell(channel, capture: capture)

        let cp = PagedTerminalCheckpoint(
            incarnation: 33, id: 1, cols: 80, rows: 24,
            ready: Data("READY".utf8), hasPrimaryHistory: false, hasAlternateHistory: false
        )
        relayed.yield(.event(.checkpoint(cp)))
        _ = try await channel.waitForOutboundWrite(as: SSHChannelData.self)

        // Send initial 5 bytes while visible (seq = 5).
        relayed.yield(.event(.output(Data("12345".utf8))))
        #expect(try await waitForChannelBytes(channel) == Data("12345".utf8))

        // Pause, then receive 4 in-flight bytes from upstream while paused (relay seq = 9).
        try await sendControl(channel, .pause)
        try await Task.sleep(for: .milliseconds(20))
        relayed.yield(.event(.output(Data("6789".utf8))))
        try await Task.sleep(for: .milliseconds(20))

        // Downstream resumes from seq 5: relay replays "6789" and must forward seq 9 upstream, NOT seq 5!
        try await sendControl(channel, .resume(incarnation: 33, mutationEpoch: 0, lastSeq: 5))
        #expect(try await waitForChannelBytes(channel) == Data("6789".utf8))
        for _ in 0..<40 {
            if !relayed.forwardedResumes.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(relayed.forwardedResumes == [TerminalResumeCursor(incarnation: 33, mutationEpoch: 0, lastSeq: 9)])
    }

    @Test func compressedWriteOutputRoundTripsSmallAndMultiChunkPayloads() async throws {
        let paged = ScriptablePagedTestStream()
        let handler = TerminalSessionHandler(
            streamFactory: { _, _ in throw TestError.unused },
            pagedFactory: { _, _ in paged },
            ownershipStore: SessionDisplayOwnershipStore(),
            ownershipBroadcaster: DisplayOwnershipBroadcaster(),
            deviceID: RemoteDeviceID(value: "deflate-slices"),
            compressedOutput: true,
            coalesceWindow: .zero,
            warmSessionStore: nil
        )
        let (channel, capture) = try await makeChannel(handler)
        defer { Task { _ = try? await channel.finish() } }
        try await attachShell(channel, capture: capture)

        let small = Data("small-zero-copy-payload\r\n".utf8)
        let large = Data((0..<(70 * 1024)).map { UInt8($0 % 251) })
        paged.yield(.output(small))
        paged.yield(.output(large))

        let inflate = try WireInflateStream()
        var decoded = Data()
        let expected = small + large
        while decoded.count < expected.count {
            let chunk = try await waitForChannelBytes(channel)
            decoded.append(try inflate.decompress(chunk))
        }
        #expect(decoded == expected)
    }

    // MARK: - Helpers

    private enum TestError: Error { case unused, unexpectedFrame, attachTimedOut }

    private final class SuccessCaptureHandler: ChannelOutboundHandler, @unchecked Sendable {
        typealias OutboundIn = SSHChannelData
        typealias OutboundOut = SSHChannelData
        private let lock = NSLock()
        private var _successCount = 0
        var successCount: Int { lock.withLock { _successCount } }

        func triggerUserOutboundEvent(context: ChannelHandlerContext, event: Any, promise: EventLoopPromise<Void>?) {
            if event is ChannelSuccessEvent {
                lock.withLock { _successCount += 1 }
            }
            context.triggerUserOutboundEvent(event, promise: promise)
        }
    }

    private func makeChannel(_ handler: TerminalSessionHandler) async throws -> (NIOAsyncTestingChannel, SuccessCaptureHandler) {
        let channel = NIOAsyncTestingChannel()
        let capture = SuccessCaptureHandler()
        try await channel.pipeline.addHandlers([capture, handler]).get()
        return (channel, capture)
    }

    private func attachShell(_ channel: NIOAsyncTestingChannel, capture: SuccessCaptureHandler) async throws {
        let env = SSHChannelRequestEvent.EnvironmentRequest(wantReply: true, name: "GRAFTTY_SESSION", value: "perf")
        let pty = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: true, term: "xterm",
            terminalCharacterWidth: 80, terminalRowHeight: 24,
            terminalPixelWidth: 0, terminalPixelHeight: 0,
            terminalModes: .init([:])
        )
        let shell = SSHChannelRequestEvent.ShellRequest(wantReply: true)
        try await channel.eventLoop.submit {
            channel.pipeline.fireUserInboundEventTriggered(env)
            channel.pipeline.fireUserInboundEventTriggered(pty)
            channel.pipeline.fireUserInboundEventTriggered(shell)
        }.get()
        let deadline = ContinuousClock.now + .seconds(5)
        while capture.successCount < 3 {
            if ContinuousClock.now >= deadline { throw TestError.attachTimedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func sendControl(_ channel: NIOAsyncTestingChannel, _ envelope: WebControlEnvelope) async throws {
        let framed = try #require(StdErrControlFraming.encode(envelope.encoded()))
        try await channel.writeInbound(SSHChannelData(type: .stdErr, data: .byteBuffer(ByteBuffer(bytes: framed))))
    }

    private func waitForChannelBytes(_ channel: NIOAsyncTestingChannel) async throws -> Data {
        while true {
            let frame = try await channel.waitForOutboundWrite(as: SSHChannelData.self)
            guard frame.type == .channel else { continue }
            guard case .byteBuffer(let buf) = frame.data else { throw TestError.unexpectedFrame }
            return Data(buf.readableBytesView)
        }
    }
}

private final class EchoByteStream: GrafttyKit.TerminalByteStream, @unchecked Sendable {
    let inboundBytes: AsyncStream<Data>
    private let cont: AsyncStream<Data>.Continuation

    init() {
        let (s, c) = AsyncStream<Data>.makeStream()
        inboundBytes = s
        cont = c
    }

    func send(_ bytes: Data) async throws { cont.yield(bytes) }
    func close() async { cont.finish() }
}

private final class ScriptablePagedTestStream: PagedTerminalStream, @unchecked Sendable {
    let events: AsyncStream<PagedTerminalEvent>
    private let cont: AsyncStream<PagedTerminalEvent>.Continuation
    private let lock = NSLock()
    private var _checkpointRequests = 0

    var checkpointRequestCount: Int { lock.withLock { _checkpointRequests } }

    init() {
        let (s, c) = AsyncStream<PagedTerminalEvent>.makeStream()
        events = s
        cont = c
    }

    func yield(_ event: PagedTerminalEvent) { cont.yield(event) }
    func send(_ bytes: Data) async throws {}
    func requestHistory(_ request: PagedTerminalHistoryRequest) async throws {}
    func requestCheckpoint() async throws { lock.withLock { _checkpointRequests += 1 } }
    func close() async { cont.finish() }
}

private final class FakeRelayedPagedStream:
    PagedTerminalRawForwardingStream,
    TerminalStreamControlForwarding,
    @unchecked Sendable
{
    let events: AsyncStream<PagedTerminalEvent>
    let relayItems: AsyncStream<PagedTerminalRelayItem>
    private let eventCont: AsyncStream<PagedTerminalEvent>.Continuation
    private let relayCont: AsyncStream<PagedTerminalRelayItem>.Continuation
    private let lock = NSLock()
    private var _forwardedResumes: [TerminalResumeCursor] = []

    var forwardedResumes: [TerminalResumeCursor] { lock.withLock { _forwardedResumes } }

    init() {
        let (es, ec) = AsyncStream<PagedTerminalEvent>.makeStream()
        let (rs, rc) = AsyncStream<PagedTerminalRelayItem>.makeStream()
        events = es
        eventCont = ec
        relayItems = rs
        relayCont = rc
    }

    func yield(_ item: PagedTerminalRelayItem) { relayCont.yield(item) }
    func send(_ bytes: Data) async throws {}
    func requestHistory(_ request: PagedTerminalHistoryRequest) async throws {}
    func requestCheckpoint() async throws {}
    func forwardVisibility(_ visibility: TerminalVisibility) async {}
    func forwardPause() async {}
    func forwardResume(incarnation: UInt64, mutationEpoch: UInt64, lastSeq: UInt64) async {
        lock.withLock {
            _forwardedResumes.append(TerminalResumeCursor(incarnation: incarnation, mutationEpoch: mutationEpoch, lastSeq: lastSeq))
        }
    }
    func close() async {
        eventCont.finish()
        relayCont.finish()
    }
}
