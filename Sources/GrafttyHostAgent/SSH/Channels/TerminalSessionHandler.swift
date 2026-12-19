import Foundation
import GrafttyKit
import GrafttyProtocol
import NIOCore
import NIOSSH

/// Server-side SSH channel handler for graftty's terminal session
/// channel. Installs on an inbound SSH session child channel and:
///
///   1. Collects `env GRAFTTY_SESSION=<name>` and `pty-req` channel
///      requests as they arrive.
///   2. On `shell`, calls the injected `streamFactory(name)` to obtain
///      a `TerminalByteStream` (which in production wraps a
///      `Process` spawning `zmx attach <name>`).
///   3. Bridges bytes both ways: inbound `SSHChannelData` -> `stream.send`;
///      `stream.inboundBytes` -> outbound `SSHChannelData`.
///   4. Forwards `window-change` channel requests to `stream.resize`.
///   5. On channel close, calls `stream.close()` — which terminates the
///      `zmx attach` Process. The user's shell survives because it
///      runs in the zmx daemon, attached/detached transparently.
///   6. If `streamFactory` throws, sends `exit-status: 1` and closes
///      the channel.
///
/// REMOTE-9: display ownership rides the SAME session channel as
/// terminal bytes, multiplexed by `SSHChannelData.type` — `.channel`
/// carries raw PTY bytes (unchanged), `.stdErr` carries
/// length-prefixed (`<u32 BE length><UTF-8 JSON>`) `WebControlEnvelope`
/// frames. This can't be delegated to the `LengthPrefixedFraming`
/// pipeline handlers the subsystem channels use (`SubsystemDispatcher`)
/// because those convert *every* `SSHChannelData` on the channel to
/// `ByteBuffer` indiscriminately — correct for a subsystem channel that
/// carries exactly one data type, wrong here where `.channel` and
/// `.stdErr` must stay distinct streams on one channel. Framing is done
/// inline instead (`ingestStdErr`, backed by the shared
/// `StdErrControlFraming` codec) using the same 4-byte-BE-length wire
/// shape.
///
/// **Legacy-client gating.** Today's mobile `TerminalSessionClient`
/// treats every inbound `SSHChannelData` as terminal bytes regardless of
/// `.type` — it has no notion of `.stdErr` control frames. Emitting an
/// ownership envelope to such a client would corrupt its terminal
/// output. Since a legacy client never sends `.stdErr` data either, this
/// handler uses "have we ever received a `.hello` envelope" as the
/// protocol-version signal: `receivedHello == false` reproduces exactly
/// pre-REMOTE-9 behavior (inbound `.channel` bytes go straight to
/// `stream.send`, ungated; `sendText` is a silent no-op so no `.stdErr`
/// frame is ever queued). Only after a `.hello` arrives does the
/// `TerminalAttachCoordinator`'s owner-gated path activate for both
/// directions.
///
/// Concurrency: `@unchecked Sendable` because all mutable state
/// (`envSessionName`, `attachment`, `inboundForwardingTask`,
/// `coordinator`, `stdErrDecoder`, `stdErrPoisoned`,
/// `ptyGrid`, `ptyWriteContinuation`) is accessed exclusively on the
/// channel's event loop. NIO guarantees `channelRead`, `userInboundEventTriggered`, and
/// `channelInactive` all run on that loop; `loop.execute` callbacks in
/// `attach` also run there. `_receivedHello` is the one exception — see
/// `helloLock`.
public final class TerminalSessionHandler: ChannelInboundHandler, @unchecked Sendable {
    public typealias InboundIn = SSHChannelData
    public typealias OutboundOut = SSHChannelData

    private let streamFactory: @Sendable (String, DisplayGrid?) async throws -> TerminalByteStream
    private let validateWarmTarget: WarmSessionTargetValidator?
    private let pagedFactory: PagedTerminalStreamFactory?
    /// Nil unless the client negotiated an output window before `shell`.
    private var outputCredit: TerminalOutputCreditGate?
    private var usesBinaryPaging = false
    private var usesCompressedPaging = false
    private var compressedOutput: Bool
    private let singleRTTAttach: Bool
    private let coalesceWindow: Duration
    private let previewRefreshInterval: Duration
    private let canPark: @Sendable () -> Bool
    private let warmSessionStore: TerminalWarmSessionStore?
    private var initialVisibility: TerminalVisibility = .visible
    private var pendingAttachHello: WebControlEnvelope?
    private var pendingResumeCursor: TerminalResumeCursor?
    private var preAttachWireBytes = 0
    private var pendingPreAttachFrames: [Data] = []
    private var streamHub: TerminalStreamHub?
    private var activeSessionName: String?
    /// Maximum concurrent history page requests allowed in flight per channel.
    public static let maxInFlightHistoryRequests = 4
    private var inFlightHistoryRequests: [PagedTerminalHistoryRequest] = []
    private var checkpointInFlight = false
    private var pendingCheckpointAfterHistory = false
    private var pagingRequestContinuation: AsyncStream<PagedTerminalRequest>.Continuation?
    private var pagingRequestTask: Task<Void, Never>?
    private var forwardCommandContinuation: AsyncStream<ForwardCommand>.Continuation?
    private var outputBackpressureGate: OutputBackpressureGate?
    private enum RelayControlCommand: Sendable {
        case visibility(TerminalVisibility)
        case pause
        case resume(TerminalResumeCursor)
    }
    private var relayControlContinuation: AsyncStream<RelayControlCommand>.Continuation?
    private var relayControlTask: Task<Void, Never>?
    /// Maximum missed byte delta sent on a paged `.preview` tick before falling
    /// back to a fresh viewport `.checkpoint`.
    private static let previewDeltaThresholdBytes = 16 * 1024
    /// Event-loop-only flag tracking whether the client paused before disconnect
    /// so `channelInactive` can park the warm `TerminalStreamHub`.
    private var isPausedForPark = false
    private let inputInstantLock = NSLock()
    private var _lastPTYInputInstant: ContinuousClock.Instant?
    private var lastPTYInputInstant: ContinuousClock.Instant? {
        get { inputInstantLock.lock(); defer { inputInstantLock.unlock() }; return _lastPTYInputInstant }
        set { inputInstantLock.lock(); defer { inputInstantLock.unlock() }; _lastPTYInputInstant = newValue }
    }
    private let ownershipStore: SessionDisplayOwnershipStore
    private let ownershipBroadcaster: DisplayOwnershipBroadcaster
    private let deviceID: RemoteDeviceID
    private let defaultKind: DisplayClientKind
    private var envSessionName: String?
    /// Captured from `pty-req`'s cols/rows (REMOTE-9.4) — fed through
    /// `coordinator.handlePTYSize` once immediately after attach so
    /// session-wide ownership observers see the client's real terminal
    /// size as soon as possible, rather than waiting on
    /// `ZmxAttachEngine`'s 250ms size-poll cadence.
    private var ptyGrid: DisplayGrid?
    /// The channel's one attachment, from first request to teardown.
    private enum Attachment {
        /// Gathering `env` and `pty-req` options; `shell` has not arrived.
        case collecting
        /// `shell` was accepted and the stream factory is resolving.
        case attaching
        /// Terminal bytes flow to and from this stream.
        case attached(any TerminalIO)
        /// The channel went inactive. Terminal.
        case closed
    }
    private var attachment = Attachment.collecting
    private var stream: (any TerminalIO)? {
        if case .attached(let stream) = attachment { return stream }
        return nil
    }
    private var isCollecting: Bool {
        if case .collecting = attachment { return true }
        return false
    }
    private var isShuttingDown: Bool {
        if case .closed = attachment { return true }
        return false
    }
    private var coordinator: TerminalAttachCoordinator?
    private var inboundForwardingTask: Task<Void, Never>?
    /// REMOTE-9 protocol-version gate — see the type doc comment. Guarded
    /// by `helloLock` (rather than relying on event-loop exclusivity like
    /// the rest of this handler's state) because `sendText` reads it from
    /// `TerminalAttachCoordinator`'s broadcaster-fan-out path, which can
    /// fire from a different SSH connection's event loop when another
    /// client on the same session mutates the shared ownership store.
    private let helloLock = NSLock()
    private var _receivedHello = false
    private var receivedHello: Bool {
        get { helloLock.lock(); defer { helloLock.unlock() }; return _receivedHello }
        set { helloLock.lock(); defer { helloLock.unlock() }; _receivedHello = newValue }
    }
    /// Accumulates/drains the `.stdErr` control carrier's
    /// `<u32 BE length><UTF-8 JSON>` frames — see
    /// `StdErrControlFraming` for the wire format and cap this shares
    /// with `TerminalSessionClient`/`InboundRelay` on the client side.
    private var stdErrDecoder = StdErrControlFraming.Decoder()
    /// Set when a `.stdErr` frame header claims a length above
    /// `StdErrControlFraming.maxFrameLength`. Framing is unrecoverable at
    /// that point (we can't tell where the next frame starts), so all
    /// further `.stdErr` bytes are dropped and nothing is ever emitted on
    /// `.stdErr` again. Pre-hello, that's the whole story: the client
    /// behaves like a legacy client from then on and terminal bytes keep
    /// flowing untouched. Post-hello, abandoning the carrier alone would
    /// silently strand a live client (see `poisonStdErr`), so the
    /// channel is also closed.
    private var stdErrPoisoned = false

    /// FIFO pipe for PTY writes. Both byte paths (pre-hello legacy and
    /// the coordinator's owner-gated `write` seam) yield into this
    /// stream from the channel's event loop, and a single consumer task
    /// (`ptyWriterTask`) awaits `stream.send` sequentially — spawning an
    /// independent `Task` per chunk (the previous shape) provides no
    /// FIFO guarantee between tasks, so a fast burst of keystrokes could
    /// reach the PTY out of order. The stream is bounded: if a stalled PTY
    /// cannot keep up, the channel closes instead of retaining attacker-
    /// controlled input without limit.
    private struct PTYWrite: Sendable {
        let data: Data
        let ownerAuthorized: Bool
    }
    private var ptyWriteContinuation: AsyncStream<PTYWrite>.Continuation?
    private var ptyWriterTask: Task<Void, Never>?
    private static let maxPendingPTYWriteChunks = 256

    public init(
        streamFactory: @escaping @Sendable (String, DisplayGrid?) async throws -> TerminalByteStream,
        pagedFactory: PagedTerminalStreamFactory? = nil,
        validateWarmTarget: WarmSessionTargetValidator? = nil,
        ownershipStore: SessionDisplayOwnershipStore,
        ownershipBroadcaster: DisplayOwnershipBroadcaster,
        deviceID: RemoteDeviceID,
        defaultKind: DisplayClientKind = .ios,
        compressedOutput: Bool = false,
        singleRTTAttach: Bool = false,
        coalesceWindow: Duration = TerminalOutputCoalescer.defaultWindow,
        previewRefreshInterval: Duration = .milliseconds(600),
        warmSessionStore: TerminalWarmSessionStore? = .shared,
        canPark: @escaping @Sendable () -> Bool = { true }
    ) {
        self.streamFactory = streamFactory
        self.pagedFactory = pagedFactory
        self.validateWarmTarget = validateWarmTarget
        self.ownershipStore = ownershipStore
        self.ownershipBroadcaster = ownershipBroadcaster
        self.deviceID = deviceID
        self.defaultKind = defaultKind
        self.compressedOutput = compressedOutput
        self.singleRTTAttach = singleRTTAttach
        self.coalesceWindow = coalesceWindow
        self.previewRefreshInterval = previewRefreshInterval
        self.warmSessionStore = warmSessionStore
        self.canPark = canPark
    }

    public func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let channelData = unwrapInboundIn(data)
        guard case let .byteBuffer(buf) = channelData.data else { return }
        var view = buf
        guard let bytes = view.readBytes(length: view.readableBytes) else { return }

        switch channelData.type {
        case .stdErr:
            // Accumulated even before attach completes: a client may
            // send its `.hello` right behind pty-req/shell without
            // waiting for the shell ack, while `streamFactory` is still
            // resolving. Dropping it here would leave the client
            // permanently stuck in legacy mode (only a `.hello` flips
            // `receivedHello`, and this was its one). `ingestStdErr`
            // buffers raw bytes; frames drain once the coordinator
            // exists (`installCoordinator` calls `drainControlFrames`).
            ingestStdErr(Data(bytes), channel: context.channel)

        default:
            guard stream != nil else {
                // Bytes arrived before `shell` completed attach; drop
                // them. Real clients never do this — SSH state machine
                // prevents shell-before-data — but be defensive.
                return
            }
            let payload = Data(bytes)
            if receivedHello, let coordinator {
                // REMOTE-9.2: owner-gated once the client has opted into
                // the control carrier.
                coordinator.handleBinary(payload)
            } else {
                // Pre-hello: exactly today's behavior, ungated.
                enqueuePTYWrite(payload, channel: context.channel)
            }
        }
    }

    public func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case let envEvent as SSHChannelRequestEvent.EnvironmentRequest:
            if envEvent.name == TerminalOutputCredit.environmentName, isCollecting,
               let window = TerminalOutputCredit.parseWindow(envEvent.value) {
                outputCredit = TerminalOutputCreditGate(windowBytes: window)
            }
            if envEvent.name == "GRAFTTY_SESSION" {
                envSessionName = envEvent.value
            }
            if envEvent.name == PagedTerminalBinary.environmentName, isCollecting, pagedFactory != nil {
                if envEvent.value == PagedTerminalBinary.encodingNameV2 {
                    usesBinaryPaging = true
                    usesCompressedPaging = true
                } else if envEvent.value == PagedTerminalBinary.encodingName {
                    usesBinaryPaging = true
                    usesCompressedPaging = false
                } else {
                    usesBinaryPaging = false
                    usesCompressedPaging = false
                }
            }
            // Acknowledge the env request if a reply was requested.
            // (Other env names are accepted silently — no-op.)
            if envEvent.wantReply {
                context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
            }

        case let ptyEvent as SSHChannelRequestEvent.PseudoTerminalRequest:
            // Accept any pty-req. Capture cols/rows (REMOTE-9.4) as the
            // client's requested initial grid — used once attach
            // completes to seed an early size signal; the client
            // re-sends window-change after shell completes for any
            // subsequent resize.
            // REMOTE-9 grid-cap coherence: clamp to
            // WebControlEnvelope.maxGridDimension (not just UInt16's
            // range) — an unclamped grid here would seed `ptyGrid`,
            // which `installCoordinator` feeds straight into the shared
            // ownership store via `handlePTYSize`. `DisplayGrid` itself
            // has no upper bound, so an over-cap grid would enter the
            // store and poison every subsequent `.ownership` broadcast
            // for every client on the session (`WebControlEnvelope.parse`
            // rejects any grid above the cap).
            ptyGrid = try? DisplayGrid(
                cols: WebControlEnvelope.clampedGridDimension(ptyEvent.terminalCharacterWidth),
                rows: WebControlEnvelope.clampedGridDimension(ptyEvent.terminalRowHeight)
            )
            if ptyEvent.wantReply {
                context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
            }

        case let shellEvent as SSHChannelRequestEvent.ShellRequest:
            guard isCollecting, !singleRTTAttach else {
                // SSH-1.24: a channel attaches once. A second attach would
                // replace the stream and coordinator without releasing them.
                if shellEvent.wantReply {
                    context.triggerUserOutboundEvent(ChannelFailureEvent(), promise: nil)
                }
                return
            }
            guard let name = envSessionName else {
                // No GRAFTTY_SESSION env — we have nothing to attach to.
                if shellEvent.wantReply {
                    context.triggerUserOutboundEvent(ChannelFailureEvent(), promise: nil)
                }
                context.close(promise: nil)
                return
            }
            attachment = .attaching
            attach(context: context, sessionName: name, wantReply: shellEvent.wantReply)

        case let winEvent as SSHChannelRequestEvent.WindowChangeRequest:
            guard let snapshot = stream else { return }
            let cols = winEvent.terminalCharacterWidth
            let rows = winEvent.terminalRowHeight
            if receivedHello, let coordinator {
                // Once the control carrier is active, an SSH-level
                // window-change goes through the same owner gate the
                // web transport applies to its legacy `resize` frames
                // (REMOTE-9.3) — a follower's window drag must not
                // stomp the shared PTY. Zero/invalid dimensions are
                // ignored (a 0-col resize is meaningless and the grid
                // type rejects it).
                guard
                    let gridCols = UInt16(exactly: cols), gridCols > 0,
                    let gridRows = UInt16(exactly: rows), gridRows > 0
                else { return }
                // Clamp (don't reject) to the shared cap — see the
                // pty-req handler's comment on why an unclamped grid here
                // would poison every client's `.ownership` broadcast.
                coordinator.handleControl(.resize(
                    cols: WebControlEnvelope.clampedGridDimension(Int(gridCols)),
                    rows: WebControlEnvelope.clampedGridDimension(Int(gridRows))
                ))
            } else {
                // Pre-hello (legacy client): historical direct resize.
                // Same FIFO reasoning as the owner-gated seam above — call
                // synchronously when the concrete stream supports it
                // (`TerminalSyncResizing`); this handler already runs on
                // the event loop (`userInboundEventTriggered`). Falls back
                // to the `Task`-wrapped async path for streams that only
                // implement the protocol's `async` resize (test fakes).
                if let syncResizing = snapshot as? TerminalSyncResizing {
                    syncResizing.resize(cols: UInt16(clamping: cols), rows: UInt16(clamping: rows))
                } else {
                    Task { [snapshot] in
                        await snapshot.resize(cols: cols, rows: rows)
                    }
                }
            }

        default:
            // Other channel-request events (exec, signal, exit-*) are
            // not used by graftty's iPad client; ignore.
            break
        }
    }

    public func channelInactive(context: ChannelHandlerContext) {
        let snapshot = stream
        let hub = streamHub
        streamHub = nil
        let sessionName = activeSessionName
        attachment = .closed

        // Transition a paused warm hub into parked mode SYNCHRONOUSLY before
        // tearing down the forwarding queue so zero stream items can drop in
        // transit between channelInactive and warm-store registration.
        var parkedWarmHub: (TerminalWarmSessionStore, TerminalWarmSessionStore.Key, TerminalStreamHub)?
        if isPausedForPark, validateWarmTarget != nil, let hub, let store = warmSessionStore, let sessionName, hub.park() {
            parkedWarmHub = (store, TerminalWarmSessionStore.Key(deviceID: deviceID, sessionName: sessionName), hub)
        }

        outputCredit?.close()
        outputBackpressureGate?.cancel()
        outputBackpressureGate = nil
        forwardCommandContinuation?.finish()
        forwardCommandContinuation = nil
        inboundForwardingTask?.cancel()
        inboundForwardingTask = nil
        relayControlContinuation?.finish()
        relayControlContinuation = nil
        relayControlTask?.cancel()
        relayControlTask = nil
        pagingRequestContinuation?.finish()
        pagingRequestContinuation = nil
        pagingRequestTask?.cancel()
        pagingRequestTask = nil
        ptyWriteContinuation?.finish()
        ptyWriteContinuation = nil
        ptyWriterTask?.cancel()
        ptyWriterTask = nil
        // REMOTE-9.1: detach synchronously so the ownership store and any
        // other session subscribers learn this client is gone before the
        // channel finishes tearing down. `detach()` is idempotent and
        // internally locked — safe to call unconditionally.
        let coordinatorSnapshot = coordinator
        coordinator = nil
        coordinatorSnapshot?.detach()

        if let (store, key, warmHub) = parkedWarmHub {
            Task { [canPark] in
                await store.registerParkedIfAuthorized(key: key, hub: warmHub, canPark: canPark)
            }
        } else if let hub {
            hub.close()
        } else {
            Task { [snapshot] in
                await snapshot?.close()
            }
        }
        context.fireChannelInactive()
    }

    private func attach(
        context: ChannelHandlerContext,
        sessionName: String,
        wantReply: Bool,
        sendAttachAck: Bool = false
    ) {
        attachOnChannel(
            channel: context.channel,
            loop: context.eventLoop,
            pipeline: context.pipeline,
            sessionName: sessionName,
            wantReply: wantReply,
            sendAttachAck: sendAttachAck
        )
    }

    /// Creates the FIFO write pipe and its single consumer task — the
    /// only path by which inbound bytes reach `stream.send`, preserving
    /// wire order end-to-end (see `ptyWriteContinuation`).
    private func startPTYWriter(stream: any TerminalIO) {
        var continuation: AsyncStream<PTYWrite>.Continuation!
        let pipe = AsyncStream<PTYWrite>(
            bufferingPolicy: .bufferingOldest(Self.maxPendingPTYWriteChunks)
        ) { continuation = $0 }
        ptyWriteContinuation = continuation
        ptyWriterTask = Task {
            for await chunk in pipe {
                guard !Task.isCancelled else { return }
                if chunk.ownerAuthorized { try? await stream.sendOwnerInput(chunk.data) }
                else { try? await stream.send(chunk.data) }
            }
        }
    }

    private func enqueuePTYWrite(_ data: Data, channel: Channel, ownerAuthorized: Bool = false) {
        guard let continuation = ptyWriteContinuation else { return }
        if !data.isEmpty {
            lastPTYInputInstant = .now
        }
        switch continuation.yield(PTYWrite(data: data, ownerAuthorized: ownerAuthorized)) {
        case .enqueued:
            return
        case .dropped:
            // Terminal input is not safely lossy. Tear down this attachment
            // rather than silently corrupting a paste/command or retaining
            // an unbounded backlog behind a stalled zmx process.
            continuation.finish()
            ptyWriteContinuation = nil
            ptyWriterTask?.cancel()
            channel.close(promise: nil)
        case .terminated:
            return
        @unknown default:
            channel.close(promise: nil)
        }
    }

    /// Builds the `TerminalAttachCoordinator` for this attach and wires
    /// its seams. Called once, from the `loop.execute` block in `attach`
    /// that marks the attachment `.attached` — so `self.coordinator` is available
    /// before any inbound bytes/control frames can be dispatched.
    private func installCoordinator(
        sessionName: String,
        stream: any TerminalIO,
        channel: Channel,
        loop: EventLoop
    ) {
        // REMOTE-9.1: clientID embeds the authenticated device identity
        // so ownership-store entries are attributable to a real paired
        // device, not just an opaque per-channel UUID. The UUID suffix is
        // the FULL 36-character `uuidString` (not an 8-char prefix) — the
        // store keys attached clients by clientID, and truncating to 32
        // bits of entropy widens the window for two concurrent SSH
        // attaches from the same device to collide and cross-contaminate
        // each other's channel. `/ws`'s equivalent path uses the full
        // UUID for the same reason.
        let clientID = DisplayClientID("ssh-\(deviceID.value)-\(UUID().uuidString)")
        let coordinator = TerminalAttachCoordinator(
            sessionName: sessionName,
            clientID: clientID,
            defaultKind: defaultKind,
            ownerIdentity: "ssh-device:\(deviceID.value)",
            ownershipStore: ownershipStore,
            broadcaster: ownershipBroadcaster,
            sendText: { [weak self] payload in
                // Legacy gate: stay silent until this client has proven
                // (via `.hello`) that it understands `.stdErr` control
                // frames. See the type doc comment.
                guard let self, self.receivedHello else { return }
                guard let framed = StdErrControlFraming.encode(payload) else { return }
                loop.execute {
                    var buffer = channel.allocator.buffer(capacity: framed.count)
                    buffer.writeBytes(framed)
                    let data = SSHChannelData(type: .stdErr, data: .byteBuffer(buffer))
                    channel.writeAndFlush(data, promise: nil)
                }
            },
            resize: { [weak self] windowSize in
                // This closure runs synchronously on the channel's event
                // loop (via `handleControl`, from `channelRead` or
                // `drainControlFrames`) — the same loop that serializes
                // `ptyWriteContinuation` writes. Calling a
                // `TerminalSyncResizing` conformer (`ZmxAttachEngine` in
                // production) directly here preserves that ordering;
                // spawning a `Task` per call (the previous shape, still
                // used as a fallback below for streams — test fakes —
                // that only implement the protocol's `async` resize) gave
                // no FIFO guarantee against a concurrently-queued PTY
                // write, exactly the hazard `ptyWriteContinuation`'s doc
                // comment describes.
                guard let self else { return }
                // REMOTE-9.12: the window size carries the owner's pixel
                // size (ownerResize only); zero pixels mean unspecified.
                if let syncResizing = self.stream as? TerminalSyncResizing {
                    try? syncResizing.resize(windowSize: windowSize)
                } else {
                    let snapshot = self.stream
                    Task { [snapshot] in
                        await snapshot?.resize(cols: Int(windowSize.cols), rows: Int(windowSize.rows))
                    }
                }
            },
            write: { [weak self] data in
                // Ordinary input and the image commit continuation both
                // run on this event loop, preserving the FIFO enqueue.
                self?.enqueuePTYWrite(data, channel: channel, ownerAuthorized: true)
            },
            followDisplayGrid: { [weak self, ownershipStore] snapshot in
                loop.execute {
                    guard ownershipStore.snapshot(sessionName: sessionName).grid == snapshot.grid,
                          let engine = self?.stream as? TerminalSyncResizing else { return }
                    engine.resize(cols: snapshot.grid.cols, rows: snapshot.grid.rows)
                }
            },
            supportsImagePaste: stream.usesHostClipboard,
            fileStaging: stream.sharesHostFileSystem ? HostFileStaging() : nil,
            dispatchImageCommit: { action in loop.execute(action) }
        )
        self.coordinator = coordinator

        if let sizeReporting = stream as? TerminalSizeReporting {
            sizeReporting.onPTYSize = { [weak self] cols, rows in
                // May run off the event loop (see `TerminalSizeReporting`
                // doc); marshal onto the channel's loop before touching
                // the coordinator.
                loop.execute { [weak self] in
                    self?.coordinator?.handlePTYSize(cols: cols, rows: rows)
                }
            }
        }

        // Apply bundled hello from single-RTT AttachRequest before draining any
        // queued control frames so ownership is established in the same RTT.
        if let attachHello = pendingAttachHello {
            pendingAttachHello = nil
            receivedHello = true
            coordinator.handleControl(attachHello)
        }

        // Drain any control frames that arrived while the factory was
        // resolving (a client may send `.hello` without waiting for the
        // shell ack) — BEFORE the initial grid push, so a buffered hello
        // activates the carrier first and the grid push below actually
        // reaches the client.
        drainControlFrames(channel: channel)

        // A size-reporting source may be a relayed terminal. The client's
        // pty-req describes its own display, not the replay's source grid.
        if pagedFactory == nil, !(stream is any TerminalSizeReporting), let ptyGrid {
            coordinator.handlePTYSize(cols: ptyGrid.cols, rows: ptyGrid.rows)
        }
    }

    private enum ForwardCommand: Sendable {
        case pagedItem(PagedTerminalRelayItem, TerminalResumeCursor)
        case rawBytes(Data)
        case streamFinished
        case coalesceTimeout(UInt64)
        case previewTick
        case setVisibility(TerminalVisibility)
        case pause
        case resume(TerminalResumeCursor)
    }

    private func startPagingRequestWriter(stream: any PagedTerminalStream, channel: Channel) {
        var continuation: AsyncStream<PagedTerminalRequest>.Continuation!
        let queue = AsyncStream<PagedTerminalRequest>(bufferingPolicy: .bufferingOldest(64)) {
            continuation = $0
        }
        pagingRequestContinuation = continuation
        pagingRequestTask = Task {
            for await request in queue {
                guard !Task.isCancelled else { return }
                do {
                    switch request {
                    case .history(let history): try await stream.requestHistory(history)
                    case .checkpoint: try await stream.requestCheckpoint()
                    }
                } catch {
                    channel.close(promise: nil)
                    return
                }
            }
        }
    }

    private func startRelayControlWriter(stream: any TerminalStreamControlForwarding) {
        var continuation: AsyncStream<RelayControlCommand>.Continuation!
        let queue = AsyncStream<RelayControlCommand>(bufferingPolicy: .bufferingOldest(64)) {
            continuation = $0
        }
        relayControlContinuation = continuation
        relayControlTask = Task {
            for await command in queue {
                guard !Task.isCancelled else { return }
                switch command {
                case .visibility(let mode):
                    await stream.forwardVisibility(mode)
                case .pause:
                    await stream.forwardPause()
                case .resume(let cursor):
                    await stream.forwardResume(
                        incarnation: cursor.incarnation,
                        mutationEpoch: cursor.mutationEpoch,
                        lastSeq: cursor.lastSeq
                    )
                }
            }
        }
    }

    private func startInboundForwarding(
        stream: any TerminalIO,
        hub: TerminalStreamHub?,
        reclaimed: TerminalWarmSessionStore.ReclaimedSession?,
        commandStream: AsyncStream<ForwardCommand>,
        continuation: AsyncStream<ForwardCommand>.Continuation,
        backpressureGate: OutputBackpressureGate,
        channel: Channel,
        loop: EventLoop
    ) {
        if let paged = stream as? any PagedTerminalStream, let hub {
            startPagedForwarding(
                stream: paged,
                hub: hub,
                reclaimed: reclaimed,
                commandStream: commandStream,
                continuation: continuation,
                backpressureGate: backpressureGate,
                channel: channel,
                loop: loop
            )
            return
        }
        guard let byteStream = stream as? any TerminalByteStream else {
            channel.close(promise: nil)
            return
        }
        let credit = outputCredit
        let isRelayedStream = stream is any TerminalStreamControlForwarding
        let effectiveCoalesceWindow: Duration = isRelayedStream ? .zero : self.coalesceWindow
        let previewRefreshInterval = self.previewRefreshInterval
        let startVisibility = self.initialVisibility
        let relayControl = self.relayControlContinuation

        let readerTask = Task {
            for await chunk in byteStream.inboundBytes {
                guard !Task.isCancelled else { return }
                await backpressureGate.acquire(chunk.count)
                guard !Task.isCancelled else { return }
                continuation.yield(.rawBytes(chunk))
            }
            continuation.yield(.streamFinished)
        }

        inboundForwardingTask = Task { [weak self] in
            defer {
                backpressureGate.cancel()
                readerTask.cancel()
            }
            var coalescer = TerminalOutputCoalescer(window: effectiveCoalesceWindow)
            var coalesceTimer: Task<Void, Never>?
            var coalesceGen: UInt64 = 0
            var previewTimer: Task<Void, Never>?
            var previewDirty = false
            var visibility = startVisibility
            var paused = false
            var deltaBuffer = TerminalOutputDeltaBuffer(incarnation: UInt64.random(in: 1...UInt64.max))
            var lastSentSeq: UInt64 = 0
            var lastSentEpoch: UInt64 = 0
            defer {
                coalesceTimer?.cancel()
                previewTimer?.cancel()
            }

            func cancelCoalesceTimer() {
                coalesceTimer?.cancel()
                coalesceTimer = nil
            }
            func scheduleCoalesceTimer() {
                guard coalesceTimer == nil else { return }
                coalesceGen &+= 1
                let gen = coalesceGen
                coalesceTimer = Task {
                    try? await Task.sleep(for: effectiveCoalesceWindow)
                    guard !Task.isCancelled else { return }
                    continuation.yield(.coalesceTimeout(gen))
                }
            }
            func schedulePreviewTimer() {
                guard previewTimer == nil else { return }
                previewTimer = Task {
                    try? await Task.sleep(for: previewRefreshInterval)
                    guard !Task.isCancelled else { return }
                    continuation.yield(.previewTick)
                }
            }
            func flushCoalesced() async throws {
                cancelCoalesceTimer()
                if let batch = coalescer.flush(now: .now) {
                    try await Self.writeOutput(batch, to: channel, credit: credit)
                    lastSentSeq = deltaBuffer.currentSeq
                    lastSentEpoch = deltaBuffer.mutationEpoch
                }
            }

            do {
                for await command in commandStream {
                    guard !Task.isCancelled else { return }
                    switch command {
                    case .rawBytes(let chunk):
                        defer { backpressureGate.release(chunk.count) }
                        deltaBuffer.append(chunk)
                        if paused || visibility == .hidden {
                            continue
                        }
                        if visibility == .preview {
                            previewDirty = true
                            schedulePreviewTimer()
                            continue
                        }
                        if effectiveCoalesceWindow <= .zero {
                            try await Self.writeOutput(chunk, to: channel, credit: credit)
                            lastSentSeq = deltaBuffer.currentSeq
                            lastSentEpoch = deltaBuffer.mutationEpoch
                        } else {
                            switch coalescer.append(chunk, now: .now, lastInputInstant: self?.lastPTYInputInstant) {
                            case .flushNow(let batch):
                                cancelCoalesceTimer()
                                try await Self.writeOutput(batch, to: channel, credit: credit)
                                lastSentSeq = deltaBuffer.currentSeq
                                lastSentEpoch = deltaBuffer.mutationEpoch
                            case .buffered:
                                scheduleCoalesceTimer()
                            }
                        }
                    case .coalesceTimeout(let gen):
                        guard gen == coalesceGen else { continue }
                        coalesceTimer = nil
                        if !paused, visibility == .visible {
                            try await flushCoalesced()
                        }
                    case .previewTick:
                        previewTimer = nil
                        guard !paused, visibility == .preview, previewDirty else { continue }
                        previewDirty = false
                        let cursor = TerminalResumeCursor(
                            incarnation: deltaBuffer.incarnation,
                            mutationEpoch: lastSentEpoch,
                            lastSeq: lastSentSeq
                        )
                        if let delta = deltaBuffer.delta(for: cursor) {
                            if !delta.isEmpty {
                                try await Self.writeOutput(delta, to: channel, credit: credit)
                            }
                            lastSentSeq = deltaBuffer.currentSeq
                            lastSentEpoch = deltaBuffer.mutationEpoch
                        } else {
                            // Overflowed > 256 KiB between preview ticks: send retained tail
                            // so the preview tile advances instead of freezing permanently.
                            let tail = deltaBuffer.bufferedBytes
                            if !tail.isEmpty {
                                try await Self.writeOutput(tail, to: channel, credit: credit)
                            }
                            lastSentSeq = deltaBuffer.currentSeq
                            lastSentEpoch = deltaBuffer.mutationEpoch
                        }
                    case .setVisibility(let nextMode):
                        let previous = visibility
                        visibility = nextMode
                        if nextMode == .hidden || nextMode == .preview {
                            cancelCoalesceTimer()
                            coalescer.reset()
                            if nextMode == .hidden {
                                previewTimer?.cancel()
                                previewTimer = nil
                                previewDirty = false
                            } else if !paused,
                                      lastSentSeq != deltaBuffer.currentSeq || lastSentEpoch != deltaBuffer.mutationEpoch {
                                previewDirty = true
                                schedulePreviewTimer()
                            }
                        } else if !paused, previous != .visible {
                            previewTimer?.cancel()
                            previewTimer = nil
                            previewDirty = false
                            let cursor = TerminalResumeCursor(
                                incarnation: deltaBuffer.incarnation,
                                mutationEpoch: lastSentEpoch,
                                lastSeq: lastSentSeq
                            )
                            if let delta = deltaBuffer.delta(for: cursor) {
                                if !delta.isEmpty {
                                    try await Self.writeOutput(delta, to: channel, credit: credit)
                                }
                                lastSentSeq = deltaBuffer.currentSeq
                                lastSentEpoch = deltaBuffer.mutationEpoch
                            } else {
                                // Non-paged delta overflowed while hidden/preview: close so
                                // the client reconnects cleanly with a fresh replay.
                                channel.close(promise: nil)
                                return
                            }
                        }
                    case .pause:
                        paused = true
                        cancelCoalesceTimer()
                        coalescer.reset()
                        previewTimer?.cancel()
                        previewTimer = nil
                    case .resume(let cursor):
                        paused = false
                        visibility = .visible
                        previewTimer?.cancel()
                        previewTimer = nil
                        previewDirty = false
                        // On an open channel, bytes up to lastSentSeq were already written
                        // ahead of this resume. Clamp lagging cursors to lastSentSeq so
                        // in-flight bytes are never duplicated, and close on ahead cursors.
                        let sameChannelCursorMatch = deltaBuffer.incarnation != 0
                            && cursor.incarnation == deltaBuffer.incarnation
                            && cursor.mutationEpoch == lastSentEpoch
                            && cursor.lastSeq <= lastSentSeq
                        let effectiveCursor = TerminalResumeCursor(
                            incarnation: deltaBuffer.incarnation,
                            mutationEpoch: lastSentEpoch,
                            lastSeq: lastSentSeq
                        )
                        if sameChannelCursorMatch, let delta = deltaBuffer.delta(for: effectiveCursor) {
                            if self?.receivedHello == true {
                                try await Self.writeControlEnvelope(
                                    .resumeAck(
                                        incarnation: deltaBuffer.incarnation,
                                        mutationEpoch: deltaBuffer.mutationEpoch,
                                        fromSeq: effectiveCursor.lastSeq,
                                        currentSeq: deltaBuffer.currentSeq
                                    ),
                                    to: channel
                                )
                            }
                            if !delta.isEmpty {
                                try await Self.writeOutput(delta, to: channel, credit: credit)
                            }
                            lastSentSeq = deltaBuffer.currentSeq
                            lastSentEpoch = deltaBuffer.mutationEpoch
                            relayControl?.yield(.resume(deltaBuffer.cursor))
                        } else {
                            // Non-paged cursor missed or drifted: close so client reconnects cleanly.
                            channel.close(promise: nil)
                            return
                        }
                    case .pagedItem:
                        break
                    case .streamFinished:
                        if !paused, visibility == .visible {
                            try await flushCoalesced()
                        }
                        loop.execute { [weak self] in
                            guard let self, !self.isShuttingDown else { return }
                            let exit = SSHChannelRequestEvent.ExitStatus(exitStatus: 0)
                            let sent = loop.makePromise(of: Void.self)
                            sent.futureResult.whenComplete { _ in
                                channel.close(promise: nil)
                            }
                            channel.pipeline.triggerUserOutboundEvent(exit, promise: sent)
                        }
                        return
                    }
                }
            } catch {
                channel.close(promise: nil)
                return
            }
        }
    }

    private static func writeControlEnvelope(_ envelope: WebControlEnvelope, to channel: Channel) async throws {
        guard let framed = StdErrControlFraming.encode(envelope.encoded()) else { return }
        let data = SSHChannelData(type: .stdErr, data: .byteBuffer(channel.allocator.buffer(bytes: framed)))
        try await channel.writeAndFlush(data).get()
    }

    private static func writeOutput(
        _ bytes: Data,
        to channel: Channel,
        credit: TerminalOutputCreditGate?,
        deflate: WireDeflateStream? = nil
    ) async throws {
        // Limit how much one terminal hands to SSH at once. Awaiting each
        // slice lets sibling channels send keystroke echoes between writes
        // instead of queuing behind a complete redraw or replay.
        // Credit tracks uncompressed bytes to match client receive buffer budgets.
        if let deflate {
            guard !bytes.isEmpty else { return }
            var offset = bytes.startIndex
            let end = bytes.endIndex
            while offset < end {
                try Task.checkCancellation()
                // Compress up to 32 KiB per Z_SYNC_FLUSH to preserve coalescing
                // ratio while still chunking outbound SSH packets to <= 16 KiB.
                let chunkLen = min(end - offset, TerminalOutputCoalescer.defaultMaxBatchBytes)
                let slice: Data = if offset == bytes.startIndex && chunkLen == bytes.count {
                    bytes
                } else {
                    bytes[offset..<(offset + chunkLen)]
                }
                offset += chunkLen
                try await credit?.reserve(slice.count)
                let compressed = try deflate.compress(slice)
                guard !compressed.isEmpty else { continue }
                var wire = channel.allocator.buffer(bytes: compressed)
                while wire.readableBytes > 0 {
                    try Task.checkCancellation()
                    let packet = wire.readSlice(length: min(wire.readableBytes, 16 * 1024))!
                    let data = SSHChannelData(type: .channel, data: .byteBuffer(packet))
                    try await channel.writeAndFlush(data).get()
                }
            }
            return
        }
        var buffer = channel.allocator.buffer(bytes: bytes)
        while buffer.readableBytes > 0 {
            try Task.checkCancellation()
            let slice = buffer.readSlice(length: min(buffer.readableBytes, 16 * 1024))!
            try await credit?.reserve(slice.readableBytes)
            let data = SSHChannelData(type: .channel, data: .byteBuffer(slice))
            try await channel.writeAndFlush(data).get()
        }
    }

    private func startPagedForwarding(
        stream: any PagedTerminalStream,
        hub: TerminalStreamHub,
        reclaimed: TerminalWarmSessionStore.ReclaimedSession?,
        commandStream: AsyncStream<ForwardCommand>,
        continuation: AsyncStream<ForwardCommand>.Continuation,
        backpressureGate: OutputBackpressureGate,
        channel: Channel,
        loop: EventLoop
    ) {
        let credit = outputCredit
        let binaryPaging = usesBinaryPaging
        let compressedPaging = usesCompressedPaging
        let isRelayedStream = (stream is any PagedTerminalRawForwardingStream) || (stream is any TerminalStreamControlForwarding)
        let effectiveCoalesceWindow: Duration = isRelayedStream ? .zero : self.coalesceWindow
        let previewRefreshInterval = self.previewRefreshInterval
        let startVisibility = self.initialVisibility
        let relayControl = self.relayControlContinuation
        let deflate: WireDeflateStream?
        if compressedOutput {
            do {
                deflate = try WireDeflateStream()
            } catch {
                channel.close(promise: nil)
                return
            }
        } else {
            deflate = nil
        }

        if reclaimed == nil {
            hub.attach(backpressureGate: backpressureGate) { event in
                switch event {
                case .item(let item, let cursor): continuation.yield(.pagedItem(item, cursor))
                case .finished: continuation.yield(.streamFinished)
                }
            }
        }

        inboundForwardingTask = Task { [weak self] in
            defer { backpressureGate.cancel() }
            var coalescer = TerminalOutputCoalescer(window: effectiveCoalesceWindow)
            var coalesceTimer: Task<Void, Never>?
            var coalesceGen: UInt64 = 0
            var previewTimer: Task<Void, Never>?
            var previewDirty = false
            var visibility = startVisibility
            var paused = false
            var lastSentCursor = reclaimed?.cursor ?? TerminalResumeCursor(incarnation: 0, mutationEpoch: 0, lastSeq: 0)
            var latestCursor = lastSentCursor
            defer {
                coalesceTimer?.cancel()
                previewTimer?.cancel()
            }

            func cancelCoalesceTimer() {
                coalesceTimer?.cancel()
                coalesceTimer = nil
            }
            func scheduleCoalesceTimer() {
                guard coalesceTimer == nil else { return }
                coalesceGen &+= 1
                let gen = coalesceGen
                coalesceTimer = Task {
                    try? await Task.sleep(for: effectiveCoalesceWindow)
                    guard !Task.isCancelled else { return }
                    continuation.yield(.coalesceTimeout(gen))
                }
            }
            func schedulePreviewTimer() {
                guard previewTimer == nil else { return }
                previewTimer = Task {
                    try? await Task.sleep(for: previewRefreshInterval)
                    guard !Task.isCancelled else { return }
                    continuation.yield(.previewTick)
                }
            }
            func flushCoalesced() async throws {
                cancelCoalesceTimer()
                if let batch = coalescer.flush(now: .now) {
                    try await Self.writeOutput(batch, to: channel, credit: credit, deflate: deflate)
                    lastSentCursor = latestCursor
                }
            }
            func emitStreamSyncIfAllowed(cursor: TerminalResumeCursor) async throws {
                guard self?.receivedHello == true, cursor.incarnation != 0 else { return }
                try await Self.writeControlEnvelope(
                    .streamSync(
                        incarnation: cursor.incarnation,
                        mutationEpoch: cursor.mutationEpoch,
                        seq: cursor.lastSeq
                    ),
                    to: channel
                )
            }
            func sendEventFrame(_ event: PagedTerminalEvent, cursor: TerminalResumeCursor) async throws {
                let payload: Data
                switch event {
                case .checkpoint where binaryPaging, .page where binaryPaging:
                    payload = try PagedTerminalBinary.encode(event, compressed: compressedPaging)
                default:
                    payload = try PagedTerminalEnvelope(event: event).encodedData()
                }
                guard let framed = StdErrControlFraming.encode(payload) else {
                    throw PagedTerminalEnvelope.Error.tooLarge
                }
                try await loop.submit { [weak self] in
                    self?.pagingReplyArrived(event, channel: channel)
                }.get()
                let data = SSHChannelData(type: .stdErr, data: .byteBuffer(channel.allocator.buffer(bytes: framed)))
                try await channel.writeAndFlush(data).get()
                if case .checkpoint = event {
                    lastSentCursor = cursor
                    try await emitStreamSyncIfAllowed(cursor: cursor)
                } else if case .grid(let cols, let rows) = event {
                    lastSentCursor = cursor
                    try await loop.submit { [weak self] in
                        self?.coordinator?.handlePTYSize(cols: cols, rows: rows)
                    }.get()
                    try await emitStreamSyncIfAllowed(cursor: cursor)
                }
            }

            do {
                if let reclaimed {
                    let fromSeq = reclaimed.cursor.lastSeq &- UInt64(reclaimed.delta.count)
                    try await Self.writeControlEnvelope(
                        .resumeAck(
                            incarnation: reclaimed.cursor.incarnation,
                            mutationEpoch: reclaimed.cursor.mutationEpoch,
                            fromSeq: fromSeq,
                            currentSeq: reclaimed.cursor.lastSeq
                        ),
                        to: channel
                    )
                    if !reclaimed.delta.isEmpty {
                        try await Self.writeOutput(reclaimed.delta, to: channel, credit: credit, deflate: deflate)
                    }
                    for pending in reclaimed.pendingEvents {
                        try await sendEventFrame(pending, cursor: latestCursor)
                    }
                    lastSentCursor = latestCursor
                }

                for await command in commandStream {
                    guard !Task.isCancelled else { return }
                    switch command {
                    case .pagedItem(.event(let event), let itemCursor):
                        switch event {
                        case .output(let bytes):
                            defer { backpressureGate.release(bytes.count) }
                            latestCursor = itemCursor
                            if paused || visibility == .hidden {
                                continue
                            }
                            if visibility == .preview {
                                previewDirty = true
                                schedulePreviewTimer()
                                continue
                            }
                            if effectiveCoalesceWindow <= .zero {
                                try await Self.writeOutput(bytes, to: channel, credit: credit, deflate: deflate)
                                lastSentCursor = latestCursor
                            } else {
                                switch coalescer.append(bytes, now: .now, lastInputInstant: self?.lastPTYInputInstant) {
                                case .flushNow(let batch):
                                    cancelCoalesceTimer()
                                    try await Self.writeOutput(batch, to: channel, credit: credit, deflate: deflate)
                                    lastSentCursor = latestCursor
                                case .buffered:
                                    scheduleCoalesceTimer()
                                }
                            }
                        case .grid(let cols, let rows):
                            if paused || visibility != .visible {
                                // Advance latestCursor without advancing lastSentCursor so returning
                                // to visible/resumed (or firing a preview tick) sees the epoch mismatch
                                // and requests a fresh checkpoint instead of dropping pre-grid output.
                                latestCursor = itemCursor
                                try await loop.submit { [weak self] in
                                    self?.coordinator?.handlePTYSize(cols: cols, rows: rows)
                                }.get()
                                if !paused, visibility == .preview {
                                    previewDirty = true
                                    schedulePreviewTimer()
                                }
                                continue
                            }
                            try await flushCoalesced()
                            latestCursor = itemCursor
                            try await sendEventFrame(event, cursor: itemCursor)
                        case .checkpoint, .page, .unavailable:
                            if !paused, visibility == .visible {
                                try await flushCoalesced()
                            }
                            latestCursor = itemCursor
                            try await sendEventFrame(event, cursor: itemCursor)
                        case .ended(let status):
                            if !paused, visibility == .visible {
                                try await flushCoalesced()
                            }
                            latestCursor = itemCursor
                            try await channel.triggerUserOutboundEvent(SSHChannelRequestEvent.ExitStatus(exitStatus: Int(status))).get()
                            channel.close(promise: nil)
                            return
                        }
                    case .pagedItem(.rawBinary(let rawFrame), let itemCursor):
                        if !paused, visibility == .visible {
                            try await flushCoalesced()
                        }
                        latestCursor = itemCursor
                        if rawFrame.matches(binaryPaging: binaryPaging, compressedPaging: compressedPaging) {
                            // Zero-copy relay forwarding: write pre-encoded binary
                            // checkpoint/page directly without inflate or re-deflate.
                            guard let framed = StdErrControlFraming.encode(rawFrame.wire) else {
                                throw PagedTerminalEnvelope.Error.tooLarge
                            }
                            try await loop.submit { [weak self] in
                                self?.pagingReplyArrived(rawFrame.metadata.event, channel: channel)
                            }.get()
                            let data = SSHChannelData(type: .stdErr, data: .byteBuffer(channel.allocator.buffer(bytes: framed)))
                            try await channel.writeAndFlush(data).get()
                            if case .checkpoint = rawFrame.metadata.event {
                                lastSentCursor = itemCursor
                                try await emitStreamSyncIfAllowed(cursor: itemCursor)
                            }
                        } else {
                            // Version mismatch fallback: lazily decode and re-encode for older peer.
                            let decoded = try rawFrame.decodeEvent()
                            try await sendEventFrame(decoded, cursor: itemCursor)
                        }
                    case .pagedItem(.streamSync, let itemCursor):
                        guard lastSentCursor == latestCursor else {
                            latestCursor = itemCursor
                            continue
                        }
                        latestCursor = itemCursor
                        lastSentCursor = itemCursor
                        try await emitStreamSyncIfAllowed(cursor: itemCursor)
                    case .coalesceTimeout(let gen):
                        guard gen == coalesceGen else { continue }
                        coalesceTimer = nil
                        if !paused, visibility == .visible {
                            try await flushCoalesced()
                        }
                    case .previewTick:
                        previewTimer = nil
                        guard !paused, visibility == .preview, previewDirty else { continue }
                        previewDirty = false
                        if let delta = hub.delta(
                            for: lastSentCursor,
                            upTo: latestCursor,
                            maxBytes: Self.previewDeltaThresholdBytes
                        ) {
                            if !delta.isEmpty {
                                try await Self.writeOutput(delta, to: channel, credit: credit, deflate: deflate)
                            }
                            lastSentCursor = latestCursor
                        } else {
                            try await loop.submit { [weak self] in
                                self?.handlePagingRequest(.checkpoint, channel: channel)
                            }.get()
                        }
                    case .setVisibility(let nextMode):
                        let previous = visibility
                        visibility = nextMode
                        if nextMode == .hidden || nextMode == .preview {
                            cancelCoalesceTimer()
                            coalescer.reset()
                            if nextMode == .hidden {
                                previewTimer?.cancel()
                                previewTimer = nil
                                previewDirty = false
                            } else if !paused, lastSentCursor != latestCursor {
                                previewDirty = true
                                schedulePreviewTimer()
                            }
                        } else if !paused, previous != .visible {
                            previewTimer?.cancel()
                            previewTimer = nil
                            previewDirty = false
                            if let delta = hub.delta(for: lastSentCursor, upTo: latestCursor) {
                                if !delta.isEmpty {
                                    try await Self.writeOutput(delta, to: channel, credit: credit, deflate: deflate)
                                }
                                lastSentCursor = latestCursor
                            } else {
                                try await loop.submit { [weak self] in
                                    self?.handlePagingRequest(.checkpoint, channel: channel)
                                }.get()
                            }
                        }
                    case .pause:
                        paused = true
                        cancelCoalesceTimer()
                        coalescer.reset()
                        previewTimer?.cancel()
                        previewTimer = nil
                    case .resume(let cursor):
                        paused = false
                        visibility = .visible
                        previewTimer?.cancel()
                        previewTimer = nil
                        previewDirty = false
                        // On an open channel, bytes up to lastSentCursor were already written
                        // ahead of this resume. Clamp lagging cursors to lastSentCursor so
                        // in-flight bytes are never duplicated, and reject ahead cursors
                        // (which indicate sequence drift) with a fresh checkpoint.
                        let sameChannelCursorMatch = lastSentCursor.incarnation != 0
                            && cursor.incarnation == lastSentCursor.incarnation
                            && cursor.mutationEpoch == lastSentCursor.mutationEpoch
                            && cursor.lastSeq <= lastSentCursor.lastSeq
                        if sameChannelCursorMatch, let delta = hub.delta(for: lastSentCursor, upTo: latestCursor) {
                            if self?.receivedHello == true {
                                try await Self.writeControlEnvelope(
                                    .resumeAck(
                                        incarnation: latestCursor.incarnation,
                                        mutationEpoch: latestCursor.mutationEpoch,
                                        fromSeq: lastSentCursor.lastSeq,
                                        currentSeq: latestCursor.lastSeq
                                    ),
                                    to: channel
                                )
                            }
                            if !delta.isEmpty {
                                try await Self.writeOutput(delta, to: channel, credit: credit, deflate: deflate)
                            }
                            lastSentCursor = latestCursor
                            // Forward the relay's post-delta cursor upstream so bytes already
                            // buffered and delivered by this relay are not replayed a second time.
                            relayControl?.yield(.resume(latestCursor))
                        } else {
                            relayControl?.yield(.resume(latestCursor.incarnation != 0 ? latestCursor : cursor))
                            try await loop.submit { [weak self] in
                                self?.handlePagingRequest(.checkpoint, channel: channel)
                            }.get()
                        }
                    case .rawBytes:
                        break
                    case .streamFinished:
                        if !paused, visibility == .visible {
                            try await flushCoalesced()
                        }
                        channel.close(promise: nil)
                        return
                    }
                }
            } catch { }
            channel.close(promise: nil)
        }
    }

    private func pagingReplyArrived(_ event: PagedTerminalEvent, channel: Channel) {
        switch event {
        case .checkpoint:
            checkpointInFlight = false
        case .page(let page):
            if let idx = inFlightHistoryRequests.firstIndex(of: page.request) {
                inFlightHistoryRequests.remove(at: idx)
            } else if !inFlightHistoryRequests.isEmpty {
                inFlightHistoryRequests.removeFirst()
            }
            if inFlightHistoryRequests.isEmpty, pendingCheckpointAfterHistory {
                pendingCheckpointAfterHistory = false
                handlePagingRequest(.checkpoint, channel: channel)
            }
        case .unavailable(let failure):
            if let idx = inFlightHistoryRequests.firstIndex(of: failure.request) {
                inFlightHistoryRequests.remove(at: idx)
            } else if !inFlightHistoryRequests.isEmpty {
                inFlightHistoryRequests.removeFirst()
            }
            if inFlightHistoryRequests.isEmpty, pendingCheckpointAfterHistory {
                pendingCheckpointAfterHistory = false
                handlePagingRequest(.checkpoint, channel: channel)
            }
        default:
            break
        }
    }

    private func handlePagingRequest(_ request: PagedTerminalRequest, channel: Channel) {
        guard let continuation = pagingRequestContinuation else { return }
        switch request {
        case .history(let historyReq):
            guard !checkpointInFlight,
                  inFlightHistoryRequests.count < Self.maxInFlightHistoryRequests,
                  !inFlightHistoryRequests.contains(historyReq) else {
                return
            }
            inFlightHistoryRequests.append(historyReq)
        case .checkpoint:
            guard !checkpointInFlight else { return }
            if !inFlightHistoryRequests.isEmpty {
                pendingCheckpointAfterHistory = true
                return
            }
            checkpointInFlight = true
        }
        switch continuation.yield(request) {
        case .enqueued:
            break
        case .dropped, .terminated:
            channel.close(promise: nil)
        @unknown default:
            channel.close(promise: nil)
        }
    }

    // MARK: - `.stdErr` control-frame framing (REMOTE-9)

    /// Accumulates inbound `.stdErr` bytes, then drains complete frames
    /// if the coordinator exists. On `terminal-paged-v3` (`singleRTTAttach`),
    /// processes the initial `TerminalAttachRequest` frame immediately while
    /// `.collecting` so attach + hello + visibility + resume complete in 1 RTT.
    private func ingestStdErr(_ data: Data, channel: Channel) {
        guard !stdErrPoisoned else { return }
        stdErrDecoder.append(data)
        if singleRTTAttach, coordinator == nil {
            preAttachWireBytes += data.count
            let (frames, oversized) = stdErrDecoder.drain()
            guard !oversized else {
                poisonStdErr(channel: channel)
                return
            }
            var trailing = frames[...]
            var request: TerminalAttachRequest?
            if isCollecting, let first = trailing.popFirst() {
                guard let attach = TerminalAttachRequest.decode(first) else {
                    poisonStdErr(channel: channel)
                    return
                }
                request = attach
                preAttachWireBytes -= first.count + 4
            }
            // A fragmented attach can itself occupy one complete frame. Once
            // decoded, charge only trailing frames, including partial wire data.
            let byteLimit = isCollecting && request == nil ? Int(StdErrControlFraming.maxFrameLength) + 4 : 1 << 20
            guard preAttachWireBytes <= byteLimit, trailing.count <= 16 - pendingPreAttachFrames.count else {
                poisonStdErr(channel: channel)
                return
            }
            pendingPreAttachFrames.append(contentsOf: trailing)
            if let request { applyAttachRequest(request, channel: channel) }
        } else if coordinator != nil {
            drainControlFrames(channel: channel)
        }
        if stdErrDecoder.isOverAccumulated {
            poisonStdErr(channel: channel)
        }
    }

    private func applyAttachRequest(_ request: TerminalAttachRequest, channel: Channel) {
        envSessionName = request.sessionName
        compressedOutput = compressedOutput && request.compressedOutput
        if let window = request.outputWindow, let parsed = TerminalOutputCredit.parseWindow(String(window)) {
            outputCredit = TerminalOutputCreditGate(windowBytes: parsed)
        }
        if pagedFactory != nil {
            if request.pagingEncoding == PagedTerminalBinary.encodingNameV2 {
                usesBinaryPaging = true
                usesCompressedPaging = true
            } else if request.pagingEncoding == PagedTerminalBinary.encodingName {
                usesBinaryPaging = true
                usesCompressedPaging = false
            } else {
                usesBinaryPaging = false
                usesCompressedPaging = false
            }
        }
        if request.cols > 0, request.rows > 0 {
            ptyGrid = try? DisplayGrid(
                cols: WebControlEnvelope.clampedGridDimension(Int(request.cols)),
                rows: WebControlEnvelope.clampedGridDimension(Int(request.rows))
            )
        }
        initialVisibility = request.visibility ?? .visible
        pendingResumeCursor = request.resume
        if let hello = request.hello, hello.cols > 0, hello.rows > 0 {
            let clamped = WebControlEnvelope.hello(
                clientID: hello.clientID,
                kind: hello.kind,
                role: hello.role,
                visible: hello.visible,
                cols: WebControlEnvelope.clampedGridDimension(Int(hello.cols)),
                rows: WebControlEnvelope.clampedGridDimension(Int(hello.rows))
            )
            pendingAttachHello = clamped
        }
        attachment = .attaching
        let loop = channel.eventLoop
        let pipeline = channel.pipeline
        attachOnChannel(channel: channel, loop: loop, pipeline: pipeline, sessionName: request.sessionName, wantReply: false, sendAttachAck: true)
    }

    private func attachOnChannel(
        channel: Channel,
        loop: EventLoop,
        pipeline: ChannelPipeline,
        sessionName: String,
        wantReply: Bool,
        sendAttachAck: Bool
    ) {
        guard ZmxAttachEngine.isValidSessionName(sessionName), canPark() else {
            if wantReply { pipeline.triggerUserOutboundEvent(ChannelFailureEvent(), promise: nil) }
            channel.close(promise: nil)
            return
        }
        let factory = streamFactory
        let pagedFactory = pagedFactory
        let ownership = ownershipStore.snapshot(sessionName: sessionName)
        let initialGrid = ownership.ownerClientID == nil ? ptyGrid : ownership.grid
        let resumeCursor = pendingResumeCursor
        pendingResumeCursor = nil
        let validateWarmTarget = self.validateWarmTarget
        let warmStore = warmSessionStore
        let deviceID = self.deviceID
        activeSessionName = sessionName

        Task { [weak self] in
            do {
                var reclaimed: TerminalWarmSessionStore.ReclaimedSession?
                var preparedForwardContinuation: AsyncStream<ForwardCommand>.Continuation?
                var preparedForwardStream: AsyncStream<ForwardCommand>?
                let backpressureGate = OutputBackpressureGate()

                if let resumeCursor, let warmStore, let validateWarmTarget, pagedFactory != nil {
                    try await validateWarmTarget(sessionName)
                    let (streamPipe, cont) = AsyncStream<ForwardCommand>.makeStream()
                    let key = TerminalWarmSessionStore.Key(deviceID: deviceID, sessionName: sessionName)
                    if let claimed = await warmStore.claim(key: key, cursor: resumeCursor, backpressureGate: backpressureGate, handler: { event in
                        switch event {
                        case .item(let item, let cursor): cont.yield(.pagedItem(item, cursor))
                        case .finished: cont.yield(.streamFinished)
                        }
                    }) {
                        reclaimed = claimed
                        preparedForwardContinuation = cont
                        preparedForwardStream = streamPipe
                    }
                }

                let stream: any TerminalIO
                let hub: TerminalStreamHub?
                if let reclaimed {
                    stream = reclaimed.hub.stream
                    hub = reclaimed.hub
                } else if let pagedFactory {
                    let paged = try await pagedFactory(sessionName, initialGrid)
                    stream = paged
                    hub = TerminalStreamHub(stream: paged)
                } else {
                    stream = try await factory(sessionName, initialGrid)
                    hub = nil
                }

                loop.execute { [weak self] in
                    guard let self else {
                        if let hub { hub.close() } else { Task { await stream.close() } }
                        return
                    }
                    guard case .attaching = self.attachment else {
                        if let hub { hub.close() } else { Task { await stream.close() } }
                        return
                    }
                    guard self.canPark() else {
                        if let hub { hub.close() } else { Task { await stream.close() } }
                        channel.close(promise: nil)
                        return
                    }
                    self.attachment = .attached(stream)
                    self.streamHub = hub
                    self.startPTYWriter(stream: stream)
                    if let paged = stream as? any PagedTerminalStream {
                        self.startPagingRequestWriter(stream: paged, channel: channel)
                    }
                    if let relay = stream as? any TerminalStreamControlForwarding {
                        self.startRelayControlWriter(stream: relay)
                        if let reclaimed {
                            // Forward the relay's advanced cursor so bytes already buffered
                            // and replayed from this relay's hub are not duplicated by upstream.
                            self.relayControlContinuation?.yield(.resume(reclaimed.cursor))
                        } else if self.initialVisibility != .visible {
                            self.relayControlContinuation?.yield(.visibility(self.initialVisibility))
                        }
                    }
                    let commandStream: AsyncStream<ForwardCommand>
                    let commandContinuation: AsyncStream<ForwardCommand>.Continuation
                    if let preparedForwardStream, let preparedForwardContinuation {
                        commandStream = preparedForwardStream
                        commandContinuation = preparedForwardContinuation
                    } else {
                        let pair = AsyncStream<ForwardCommand>.makeStream()
                        commandStream = pair.stream
                        commandContinuation = pair.continuation
                    }
                    // Install forwardCommandContinuation BEFORE installCoordinator/drainControlFrames
                    // so pre-attach visibility/pause/resume envelopes are never dropped.
                    self.forwardCommandContinuation = commandContinuation
                    self.outputBackpressureGate = backpressureGate
                    if wantReply {
                        pipeline.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
                    }
                    if sendAttachAck, let framed = StdErrControlFraming.encode(TerminalAttachRequest.encodeAck()) {
                        var buffer = channel.allocator.buffer(capacity: framed.count)
                        buffer.writeBytes(framed)
                        let data = SSHChannelData(type: .stdErr, data: .byteBuffer(buffer))
                        channel.writeAndFlush(data, promise: nil)
                    }
                    self.installCoordinator(
                        sessionName: sessionName,
                        stream: stream,
                        channel: channel,
                        loop: loop
                    )
                    self.startInboundForwarding(
                        stream: stream,
                        hub: hub,
                        reclaimed: reclaimed,
                        commandStream: commandStream,
                        continuation: commandContinuation,
                        backpressureGate: backpressureGate,
                        channel: channel,
                        loop: loop
                    )
                }
            } catch {
                loop.execute {
                    if wantReply {
                        pipeline.triggerUserOutboundEvent(ChannelFailureEvent(), promise: nil)
                    }
                    let exit = SSHChannelRequestEvent.ExitStatus(exitStatus: 1)
                    pipeline.triggerUserOutboundEvent(exit, promise: nil)
                    channel.close(promise: nil)
                }
            }
        }
    }

    private func drainControlFrames(channel: Channel) {
        let (drained, oversized) = stdErrDecoder.drain()
        var frames: [Data] = []
        if !pendingPreAttachFrames.isEmpty {
            frames = pendingPreAttachFrames
            pendingPreAttachFrames.removeAll()
        }
        frames.append(contentsOf: drained)
        for payload in frames {
            if let total = TerminalOutputCredit.parseConsumed(payload) {
                outputCredit?.acknowledge(consumed: total)
                continue
            }
            if pagedFactory != nil,
               PagedTerminalEnvelope.looksLikePagingFrame(payload),
               let paging = try? PagedTerminalEnvelope.parse(payload),
               let request = paging.request {
                handlePagingRequest(request, channel: channel)
                continue
            }
            guard let envelope = try? WebControlEnvelope.parse(payload) else {
                if !receivedHello, let lenientHello = Self.parseLenientHello(payload) {
                    receivedHello = true
                    coordinator?.handleControl(lenientHello)
                }
                continue
            }
            switch envelope {
            case .visibility(let mode):
                forwardCommandContinuation?.yield(.setVisibility(mode))
                relayControlContinuation?.yield(.visibility(mode))
                continue
            case .pause:
                isPausedForPark = true
                forwardCommandContinuation?.yield(.pause)
                relayControlContinuation?.yield(.pause)
                continue
            case let .resume(incarnation, mutationEpoch, lastSeq):
                isPausedForPark = false
                let cursor = TerminalResumeCursor(
                    incarnation: incarnation,
                    mutationEpoch: mutationEpoch,
                    lastSeq: lastSeq
                )
                forwardCommandContinuation?.yield(.resume(cursor))
                continue
            case .hello:
                receivedHello = true
            default:
                break
            }
            guard receivedHello else { continue }
            coordinator?.handleControl(envelope)
        }
        if oversized {
            poisonStdErr(channel: channel)
        }
    }

    /// Marks the `.stdErr` carrier as unrecoverably framed (see
    /// `stdErrPoisoned`) and, if this client had already proven protocol
    /// awareness via `.hello`, closes the channel.
    ///
    /// Pre-hello, closing would be gratuitous: `sendText` is still a
    /// silent no-op and inbound `.channel` bytes still flow ungated
    /// (`receivedHello == false`), so a poisoned pre-hello carrier leaves
    /// the client behaving exactly like a legacy (pre-REMOTE-9) one —
    /// nothing is stranded, just no ownership features.
    ///
    /// Post-hello, the owner-gated path is active on both directions:
    /// silently abandoning the carrier would leave the client receiving
    /// grid/ownership envelopes while its own takeControl/resize requests
    /// can never be parsed again, and — if it isn't the owner — its
    /// keystrokes are discarded too. That's a silent, unrecoverable brick.
    /// Closing the channel instead surfaces a disconnect the client can
    /// react to (reconnect), and drives the existing `channelInactive`
    /// path to run `detach()`/`stream.close()` cleanup exactly once.
    private func poisonStdErr(channel: Channel) {
        stdErrPoisoned = true
        stdErrDecoder.reset()
        pendingPreAttachFrames.removeAll()
        if singleRTTAttach, coordinator == nil { attachment = .closed }
        guard receivedHello || pagedFactory != nil || singleRTTAttach else { return }
        channel.close(promise: nil)
    }

    /// Lenient fallback for a `.hello` envelope that is structurally valid
    /// (well-formed JSON, `type == "hello"`, every other field present)
    /// but whose declared grid exceeds `WebControlEnvelope.maxGridDimension`
    /// — the one condition `WebControlEnvelope.parse` rejects outright via
    /// `.invalidDimension` that this handler can safely recover from by
    /// clamping instead. Deliberately narrow: any OTHER malformation
    /// (missing/invalid clientID, kind, role, visible, or a non-positive
    /// grid dimension) returns `nil` and the frame is dropped exactly as
    /// before — those shapes were never the reported failure mode, and
    /// synthesizing defaults for them risks attaching a client under
    /// fabricated identity instead of surfacing the malformed frame.
    private static func parseLenientHello(_ payload: Data) -> WebControlEnvelope? {
        guard
            let json = try? JSONSerialization.jsonObject(with: payload),
            let dict = json as? [String: Any],
            dict["type"] as? String == "hello",
            let clientIDRaw = dict["clientID"] as? String,
            let kindRaw = dict["kind"] as? String,
            let kind = DisplayClientKind(rawValue: kindRaw),
            let roleRaw = dict["role"] as? String,
            let role = DisplayClientRole(rawValue: roleRaw),
            let visible = dict["visible"] as? Bool,
            let cols = dict["cols"] as? Int, cols > 0,
            let rows = dict["rows"] as? Int, rows > 0
        else { return nil }
        return .hello(
            clientID: DisplayClientID(clientIDRaw),
            kind: kind,
            role: role,
            visible: visible,
            cols: WebControlEnvelope.clampedGridDimension(cols),
            rows: WebControlEnvelope.clampedGridDimension(rows)
        )
    }
}

private extension TerminalWarmSessionStore {
    // Check and insert in the same actor turn as peer eviction.
    func registerParkedIfAuthorized(key: Key, hub: TerminalStreamHub, canPark: @Sendable () -> Bool) {
        guard canPark() else { hub.close(); return }
        registerParked(key: key, hub: hub)
    }
}
