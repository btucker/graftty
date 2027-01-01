import Foundation
import GrafttyProtocol
import NIOCore
import NIOConcurrencyHelpers
import NIOSSH

/// Client-side `WebSocketClient` conformer that carries graftty terminal
/// I/O over an SSH session child channel.
///
/// Lifecycle:
///   1. `connect()` opens an SSH child channel of type `.session` via
///      the parent `NIOSSHHandler`, sends `env GRAFTTY_SESSION=<name>`,
///      `pty-req`, `shell`. Resolves when shell is accepted.
///   2. `send(.binary(data))` writes the bytes as `SSHChannelData` to
///      the channel.
///   3. `receive()` returns the next frame from an internal buffer
///      (populated by the inbound handler): `.binary` for `.channel`
///      terminal bytes, `.text` for a decoded `.stdErr` control
///      envelope (see REMOTE-9 below).
///   4. `resize(cols:rows:)` sends an SSH `window-change` channel
///      request. Kept unconditionally (not gated on ownership) — it's
///      what makes the PTY actually resize server-side for legacy
///      (pre-`.hello`) servers, and is harmless once the control
///      carrier is active (the server owner-gates it the same way it
///      gates the web transport's legacy `resize` frame).
///   5. `close()` closes the SSH child channel; the server-side handler
///      sees `channelInactive` and tears down the stream.
///
/// REMOTE-9 / `supportsWebControlTextFrames = true`: display ownership
/// (`hello`/`takeControl`/`ownerResize`) rides the SAME session channel
/// as terminal bytes, multiplexed by `SSHChannelData.type` exactly like
/// `GrafttyHostAgent`'s `TerminalSessionHandler` — `.channel` carries
/// raw PTY bytes (unchanged), `.stdErr` carries length-prefixed
/// (`<u32 BE length><UTF-8 JSON>`) `WebControlEnvelope` frames in both
/// directions. `sendHello`/`takeControl`/`ownerResize` encode+frame+write
/// a `.stdErr` frame; `InboundRelay` deframes inbound `.stdErr` bytes and
/// surfaces each complete envelope's JSON as `WebSocketFrame.text(_:)`,
/// which `SessionClient.handleTextFrame` consumes unmodified — the same
/// contract the web-control `/ws` transport uses.
/// Optional capability for `WebSocketClient` transports that can flush a
/// `.pause` control frame ahead of channel close and resolve when the write
/// completes (or a bounded deadline expires), preventing parent SSH teardown
/// from racing ahead of `.pause`.
public protocol PauseFlushingWebSocketClient: WebSocketClient {
    func beginCloseAfterPause() -> @Sendable (_ flushTimeout: Duration) async -> Void
}

public extension PauseFlushingWebSocketClient {
    func closeAfterPause(
        flushTimeout: Duration = TerminalSessionClient.defaultPauseFlushTimeout
    ) async {
        await beginCloseAfterPause()(flushTimeout)
    }
}

public final class TerminalSessionClient: PauseFlushingWebSocketClient, @unchecked Sendable {
    public static let defaultPauseFlushTimeout: Duration = .milliseconds(200)
    public enum ClientError: Error, Sendable {
        case notConnected
        case pagingUnsupported
        case channelClosed
        case receiveBufferOverflow
        /// The remote PTY process reached EOF and deliberately closed the
        /// SSH child channel. This is not a retryable transport failure.
        case sessionEnded(exitStatus: Int)
        case openFailed(any Error)
    }

    private let parentChannel: Channel
    private let parentHandler: NIOSSHHandler
    private let sessionName: String
    private let lock = NIOLock()
    private var childChannel: Channel?
    private var openingChannel: Channel?
    private var openingWaiter: SSHReplyWaiter<Channel>?
    private var attachAckWaiter: SSHReplyWaiter<Void>?
    // REMOTE-9.17: reads stop above the high mark, which closes the SSH window
    // and pauses the host. Each channel grants a 16 MiB window (REMOTE-9.26). A read hands
    // over everything it holds and re-grants that window, and a close hands
    // over whatever filled it next, so a conforming peer stays below two
    // windows plus these marks. A control frame costs over 32 bytes of window,
    // so only a peer ignoring flow control overflows either budget.
    private static let readHighWater = 4 * 1024 * 1024
    private static let readLowWater = 1024 * 1024
    static let receiveByteLimit = 2 * SSHChannelWindow.receiveWindowBytes + 2 * readHighWater
    private var receiveBuffer = TerminalReceiveBuffer(byteLimit: receiveByteLimit, frameLimit: receiveByteLimit / 32)
    private var parkedReads: [Channel] = []
    /// Nil keeps this client on SSH flow control alone.
    private let outputWindowBytes: Int?
    private var outputPacing: TerminalOutputPacing?
    private let useBinaryPaging: Bool
    private let passThroughBinaryPaging: Bool
    private let deferOutputConsumption: Bool
    /// Times the SSH round trip and the consumer for output pacing.
    private let uptimeNanoseconds: @Sendable () -> UInt64
    private var deliveredOutputBytes: UInt64 = 0
    private var consumedOutputBytes: UInt64 = 0
    private var acknowledgedOutputBytes: UInt64 = 0
    /// NIOSSH delivers channel requests ahead of data it still holds, so an
    /// exit status takes effect only when the child closes, which hands over
    /// everything it held (REMOTE-9.18).
    private var pendingExit: ClientError?
    private var pendingReceivers: [(id: UUID, continuation: CheckedContinuation<WebSocketFrame, Error>)] = []
    var bufferedByteCountForTesting: Int { lock.withLock { receiveBuffer.byteCount } }
    var pendingReceiverCountForTesting: Int { lock.withLock { pendingReceivers.count } }
    var outputWindowForTesting: Int? { lock.withLock { outputPacing?.windowBytes } }
    var isAdaptiveOutputWindowEnabledForTesting: Bool { lock.withLock { outputPacing?.adaptive == true } }
    var isDeferredOutputConsumptionEnabledForTesting: Bool { deferOutputConsumption }
    private var didFailReceive: (any Error)?
    private var closed = false
    private var closedByCaller = false

    public var supportsWebControlTextFrames: Bool { true }
    public private(set) var usesPagedHistory = false
    public private(set) var supportsPipelinedPaging = false
    public private(set) var didBundleHello = false
    public var supportsPagedHistory: Bool { usesPagedHistory }

    /// Adaptive output credit adjusts the effective window using the measured
    /// SSH round trip and consumer processing cadence (`REMOTE-9.23`,
    /// `REMOTE-36.27`). Serial receivers (Mac) measure completion at the next
    /// `receive()` call; decoupled receivers (Mobile) pass
    /// `deferOutputConsumption: true` and report parser completion via
    /// `acknowledgeOutputConsumed(bytes:processingNanoseconds:)` (`REMOTE-36.39`).
    /// Relayed pass-through streams retain fixed credit by default.
    public convenience init(parentChannel: Channel, parentHandler: NIOSSHHandler, sessionName: String,
                outputWindowBytes: Int? = TerminalOutputCredit.clientWindowBytes,
                useBinaryPaging: Bool = true, adaptiveOutputWindow: Bool = false,
                deferOutputConsumption: Bool = false,
                passThroughBinaryPaging: Bool = false) {
        self.init(parentChannel: parentChannel, parentHandler: parentHandler, sessionName: sessionName,
                  outputWindowBytes: outputWindowBytes, useBinaryPaging: useBinaryPaging,
                  adaptiveOutputWindow: adaptiveOutputWindow, deferOutputConsumption: deferOutputConsumption,
                  passThroughBinaryPaging: passThroughBinaryPaging,
                  uptimeNanoseconds: { DispatchTime.now().uptimeNanoseconds })
    }

    /// Takes the clock, so a test can decide how fast its consumer is.
    init(parentChannel: Channel, parentHandler: NIOSSHHandler, sessionName: String,
         outputWindowBytes: Int?, useBinaryPaging: Bool = true, adaptiveOutputWindow: Bool,
         deferOutputConsumption: Bool, passThroughBinaryPaging: Bool = false,
         uptimeNanoseconds: @escaping @Sendable () -> UInt64) {
        self.uptimeNanoseconds = uptimeNanoseconds
        self.parentChannel = parentChannel
        self.parentHandler = parentHandler
        self.sessionName = sessionName
        self.outputWindowBytes = outputWindowBytes.flatMap { TerminalOutputCredit.parseWindow(String($0)) }
        outputPacing = self.outputWindowBytes.map { TerminalOutputPacing(windowBytes: $0, adaptive: adaptiveOutputWindow) }
        self.useBinaryPaging = useBinaryPaging
        self.deferOutputConsumption = deferOutputConsumption
        self.passThroughBinaryPaging = passThroughBinaryPaging
    }

    /// Opens the SSH session child channel and completes attach negotiation.
    /// When `singleRTT` is true, sends `terminal-paged-v3@graftty.dev` and a
    /// single `TerminalAttachRequest` frame in one round trip (combining
    /// subsystem, session, viewport, credit window, capabilities, visibility,
    /// resume cursor, and optional ownership `.hello`).
    public func connect(
        paged: Bool = false,
        compressedOutput: Bool = false,
        singleRTT: Bool = false,
        initialGrid: DisplayGrid? = nil,
        hello: TerminalAttachHello? = nil,
        visibility: TerminalVisibility? = nil,
        resume: TerminalResumeCursor? = nil
    ) async throws {
        try await withTaskCancellationHandler {
            do {
                try await connectChild(
                    paged: paged,
                    compressedOutput: compressedOutput,
                    singleRTT: singleRTT,
                    initialGrid: initialGrid,
                    hello: hello,
                    visibility: visibility,
                    resume: resume
                )
                try Task.checkCancellation()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                throw error
            }
        } onCancel: {
            self.close()
        }
    }

    private func connectChild(
        paged: Bool,
        compressedOutput: Bool,
        singleRTT: Bool,
        initialGrid: DisplayGrid?,
        hello: TerminalAttachHello?,
        visibility: TerminalVisibility?,
        resume: TerminalResumeCursor?
    ) async throws {
        let waiter = SSHReplyWaiter<Channel>()
        let shouldOpen = lock.withLock {
            guard !closed else { return false }
            openingWaiter = waiter
            return true
        }
        guard shouldOpen else { throw ClientError.channelClosed }
        defer {
            lock.withLock {
                if openingWaiter === waiter { openingWaiter = nil }
            }
        }
        let child: Channel
        let openingStarted = uptimeNanoseconds()
        do {
            let passThrough = passThroughBinaryPaging
            child = try await openChildChannel(
                parentChannel: parentChannel,
                parentHandler: parentHandler,
                waiter: waiter
            ) { [weak self] child, _ in
                guard let self else { return child.eventLoop.makeFailedFuture(ClientError.channelClosed) }
                let accepted = self.lock.withLock {
                    guard !self.closed else { return false }
                    self.openingChannel = child
                    return true
                }
                guard accepted else { return child.eventLoop.makeFailedFuture(ClientError.channelClosed) }
                child.closeFuture.whenComplete { [weak self] _ in self?.handleChildClose() }
                return InboundRelay.install(
                    on: child,
                    owner: self,
                    compressedOutput: paged && compressedOutput,
                    passThroughBinaryPaging: passThrough
                )
            }
        } catch {
            throw ClientError.openFailed(error)
        }

        // SSH child open already exchanges a request and confirmation.
        let roundTrip = Duration.nanoseconds(uptimeNanoseconds() - openingStarted)
        let openingAccepted = lock.withLock {
            guard !closed else { return false }
            outputPacing?.recordRoundTrip(roundTrip)
            openingChannel = child
            return true
        }
        guard openingAccepted else { child.close(promise: nil); throw ClientError.channelClosed }
        defer {
            lock.withLock {
                if openingChannel === child { openingChannel = nil }
            }
        }

        if paged && singleRTT {
            let ackWaiter = SSHReplyWaiter<Void>()
            lock.withLock { attachAckWaiter = ackWaiter }
            defer {
                lock.withLock {
                    if attachAckWaiter === ackWaiter { attachAckWaiter = nil }
                }
            }
            let grid = initialGrid ?? .daemonFallback
            let encoding = useBinaryPaging
                ? (compressedOutput ? PagedTerminalBinary.encodingNameV2 : PagedTerminalBinary.encodingName)
                : "json"
            let attachRequest = TerminalAttachRequest(
                sessionName: sessionName,
                cols: grid.cols,
                rows: grid.rows,
                outputWindow: outputWindowBytes,
                pagingEncoding: encoding,
                compressedOutput: compressedOutput,
                visibility: visibility,
                resume: resume,
                hello: hello
            )
            do {
                let subsystemWaiter = SSHSubsystemReplyWaiter()
                try await child.pipeline.addHandler(SubsystemAckRelay(
                    waiter: subsystemWaiter, rejected: ClientError.pagingUnsupported, closed: ClientError.channelClosed
                ))
                let reqBytes = try attachRequest.encoded()
                guard let framed = StdErrControlFraming.encode(reqBytes) else {
                    throw PagedTerminalEnvelope.Error.tooLarge
                }
                // Pipeline subsystem request + AttachRequest in one flight (1 RTT).
                // Await subsystemWaiter before checking writePromise so an older
                // host that rejects `terminal-paged-v3` always surfaces
                // `ClientError.pagingUnsupported` rather than a racing write error.
                let writePromise = child.eventLoop.makePromise(of: Void.self)
                try await subsystemWaiter.wait(
                    timeout: RemoteLinkDeadlines.childChannelOpen,
                    timeoutError: ClientError.channelClosed,
                    onAbort: { child.close(promise: nil) },
                    start: {
                        child.eventLoop.execute {
                            let subsystemEvent = SSHChannelRequestEvent.SubsystemRequest(
                                subsystem: SSHChannelTypeNames.terminalPagedV3,
                                wantReply: true
                            )
                            child.triggerUserOutboundEvent(subsystemEvent, promise: nil)
                            let attachData = SSHChannelData(type: .stdErr, data: .byteBuffer(child.allocator.buffer(bytes: framed)))
                            child.writeAndFlush(attachData, promise: writePromise)
                        }
                    }
                )
                try await writePromise.futureResult.get()
                try await ackWaiter.wait(
                    timeout: RemoteLinkDeadlines.childChannelOpen,
                    timeoutError: ClientError.channelClosed,
                    onAbort: { child.close(promise: nil) },
                    start: {}
                )
            } catch {
                child.close(promise: nil)
                throw error
            }

            usesPagedHistory = true
            supportsPipelinedPaging = true
            didBundleHello = (hello != nil)
            guard lock.withLock({ acceptOpenedChildLocked(child) }) else {
                child.close(promise: nil)
                throw ClientError.channelClosed
            }
            return
        }

        if paged {
            do {
                try await requestPagedSubsystem(
                    compressedOutput ? SSHChannelTypeNames.terminalPagedV2 : SSHChannelTypeNames.terminalPaged,
                    on: child
                )
            } catch {
                child.close(promise: nil)
                throw error
            }
        }

        // env and pty don't need replies — server always accepts them and
        // we don't need to sequence on their ChannelSuccessEvents.
        // Only the shell reply is meaningful: it arrives after the async
        // streamFactory(name) completes on the server side.
        do {
            if let outputWindowBytes {
                try await Self.sendEnv(channel: child, name: TerminalOutputCredit.environmentName, value: String(outputWindowBytes))
            }
            if paged && useBinaryPaging {
                let encoding = compressedOutput ? PagedTerminalBinary.encodingNameV2 : PagedTerminalBinary.encodingName
                try await Self.sendEnv(channel: child, name: PagedTerminalBinary.environmentName, value: encoding)
            }
            try await Self.sendEnv(channel: child, name: "GRAFTTY_SESSION", value: sessionName)
            let grid = initialGrid ?? .daemonFallback
            try await Self.sendPty(channel: child, term: "xterm-256color", cols: Int(grid.cols), rows: Int(grid.rows))
        } catch {
            child.close(promise: nil)
            throw error
        }

        // Install the shell-ack waiter BEFORE sending shell so we don't
        // miss the server's ChannelSuccessEvent reply. Env/pty replies
        // have already been flushed above; the pipeline only sees the
        // shell reply from this point on.
        let ackPromise = child.eventLoop.makePromise(of: Void.self)
        do {
            try await child.pipeline.addHandler(ShellAckWaiter(promise: ackPromise))
        } catch {
            // A destroyed pipeline rejects installation without calling
            // handlerRemoved, so the uninstalled waiter cannot fail its promise.
            ackPromise.fail(error)
            child.close(promise: nil)
            throw error
        }

        do {
            try await Self.sendShell(channel: child)
            // Wait for the server's attach to complete — TerminalSessionHandler
            // fires ChannelSuccessEvent only after streamFactory(name) resolves.
            try await ackPromise.futureResult.get()
        } catch {
            // Close the orphaned child channel and re-throw.
            child.close(promise: nil)
            if paged, case ClientError.openFailed(let cause) = error, cause is ShellRejectedError {
                throw ClientError.pagingUnsupported
            }
            throw error
        }

        usesPagedHistory = paged
        guard lock.withLock({ acceptOpenedChildLocked(child) }) else {
            child.close(promise: nil)
            throw ClientError.channelClosed
        }
    }

    private func acceptOpenedChildLocked(_ child: Channel) -> Bool {
        if !closed {
            childChannel = child
            if openingChannel === child { openingChannel = nil }
            return true
        }
        // If the remote session exited cleanly right after attach succeeded,
        // keep the buffered output and exit status for receive() rather than
        // failing open() with .channelClosed.
        if !closedByCaller, let error = didFailReceive as? ClientError, case .sessionEnded = error {
            if openingChannel === child { openingChannel = nil }
            return true
        }
        return false
    }

    private func requestPagedSubsystem(_ subsystem: String, on child: Channel) async throws {
        let waiter = SSHSubsystemReplyWaiter()
        try await child.pipeline.addHandler(SubsystemAckRelay(
            waiter: waiter, rejected: ClientError.pagingUnsupported, closed: ClientError.channelClosed
        ))
        try await requestSubsystem(
            subsystem, on: child, waiter: waiter,
            timeout: RemoteLinkDeadlines.childChannelOpen, timeoutError: ClientError.channelClosed
        )
    }

    public func send(_ frame: WebSocketFrame) async throws {
        switch frame {
        case .binary(let data):
            let child = lock.withLock { childChannel }
            guard let child else { throw ClientError.notConnected }
            let buffer = child.allocator.buffer(bytes: data)
            let channelData = SSHChannelData(type: .channel, data: .byteBuffer(buffer))
            try await child.writeAndFlush(channelData).get()
        case .text(let payload):
            // Route through the same `.stdErr` control carrier `receive()`
            // surfaces `.text` from — the `/ws` transport treats `.text`
            // as its native control encoding, so any polymorphic
            // caller sending `.text` through this client must land on the
            // control carrier too, not as `.channel` PTY bytes (which
            // would corrupt terminal output on the wire).
            try await sendRawControlFrame(payload)
        case .paged, .rawPaged:
            // Paging events flow host-to-client; requests remain JSON.
            throw PagedTerminalEnvelope.Error.invalid
        }
    }

    public func receive() async throws -> WebSocketFrame {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let flow = lock.withLock { () -> OutputFlow? in
                    if !Task.isCancelled, !deferOutputConsumption, outputPacing?.adaptive == true {
                        outputPacing?.consumerReady(atNanoseconds: uptimeNanoseconds())
                    }
                    if Task.isCancelled { cont.resume(throwing: CancellationError()) }
                    else if let next = popOutputLocked() {
                        cont.resume(returning: next)
                        return takeOutputFlowLocked()
                    }
                    else if let error = didFailReceive { cont.resume(throwing: error) }
                    else if closed { cont.resume(throwing: ClientError.channelClosed) }
                    else {
                        pendingReceivers.append((id, cont))
                        // A faster consumer may release withheld credit while
                        // the host is waiting. Do not require another frame.
                        return takeOutputFlowLocked()
                    }
                    return nil
                }
                flow?.perform()
            }
        } onCancel: {
            let waiter = self.lock.withLock {
                guard let index = self.pendingReceivers.firstIndex(where: { $0.id == id }) else { return nil as CheckedContinuation<WebSocketFrame, Error>? }
                return self.pendingReceivers.remove(at: index).continuation
            }
            waiter?.resume(throwing: CancellationError())
        }
    }

    public func acknowledgeOutputConsumed(bytes: Int, processingNanoseconds: UInt64?) {
        guard deferOutputConsumption, bytes > 0 else { return }
        let flow = lock.withLock { () -> OutputFlow? in
            guard !closed else { return nil }
            let unacknowledged = deliveredOutputBytes &- consumedOutputBytes
            let credited = min(UInt64(bytes), unacknowledged)
            guard credited > 0 else { return nil }
            consumedOutputBytes &+= credited
            if let processingNanoseconds, processingNanoseconds > 0 {
                outputPacing?.recordProcessing(
                    bytes: Int(min(credited, UInt64(Int.max))),
                    elapsedNanoseconds: processingNanoseconds
                )
            }
            return takeOutputFlowLocked()
        }
        flow?.perform()
    }

    public var reportedExitStatus: Int? {
        lock.withLock {
            guard case .sessionEnded(let status) = pendingExit else { return nil }
            return status
        }
    }

    public func close() {
        _ = terminate(discardOutput: true, byCaller: true)
    }

    public func closeAfterPause() {
        _ = terminate(discardOutput: true, sendPauseBeforeClose: true, byCaller: true)
    }

    /// Synchronously marks this channel closed, queues `.pause` followed by
    /// child close on the NIO event loop (with an eager fallback deadline so a
    /// stalled transport still closes even if nobody awaits the returned waiter),
    /// and returns a reusable multi-waiter closure that resolves once `.pause`
    /// flushes or the caller's `flushTimeout` elapses.
    public func beginCloseAfterPause() -> @Sendable (_ flushTimeout: Duration) async -> Void {
        let signal = PauseFlushSignal()
        guard let activeChild = terminate(
            discardOutput: true,
            sendPauseBeforeClose: true,
            pauseFlushSignal: signal,
            byCaller: true
        ) else {
            signal.complete()
            return { _ in }
        }
        return { flushTimeout in
            if flushTimeout > Self.defaultPauseFlushTimeout {
                signal.replaceFallbackDeadline(flushTimeout) {
                    activeChild.close(promise: nil)
                    signal.complete()
                }
            }
            await signal.wait(timeout: flushTimeout) {
                activeChild.close(promise: nil)
            }
        }
    }

    /// Explicit close, overflow and transport failure release retained output
    /// immediately. A deliberate remote exit preserves its final bounded bytes.
    @discardableResult
    private func terminate(
        discardOutput: Bool,
        error: any Error = ClientError.channelClosed,
        sendPauseBeforeClose: Bool = false,
        pauseFlushSignal: PauseFlushSignal? = nil,
        byCaller: Bool = false
    ) -> Channel? {
        let result = lock.withLock {
            closed = true
            if byCaller { closedByCaller = true }
            if didFailReceive == nil { didFailReceive = error }
            if discardOutput { receiveBuffer.removeAll() }
            let pending = pendingReceivers
            pendingReceivers.removeAll()
            let channels = (childChannel, openingChannel)
            let waiter = openingWaiter
            let ack = attachAckWaiter
            childChannel = nil
            openingChannel = nil
            openingWaiter = nil
            attachAckWaiter = nil
            parkedReads.removeAll()
            return (pending, channels, didFailReceive!, waiter, ack)
        }
        result.3?.finish(.failure(result.2))
        result.4?.finish(.failure(result.2))
        for waiter in result.0 { waiter.continuation.resume(throwing: result.2) }
        result.1.1?.close(promise: nil)
        if let activeChild = result.1.0 {
            if sendPauseBeforeClose {
                let payload = WebControlEnvelope.pause.encoded()
                let signal = pauseFlushSignal ?? PauseFlushSignal()
                // Arm an eager close deadline so even synchronous `closeAfterPause()`
                // or unawaited `beginCloseAfterPause()` never leaks an unclosed channel
                // on a stalled transport. Callers passing a larger `flushTimeout` extend it.
                signal.replaceFallbackDeadline(Self.defaultPauseFlushTimeout) {
                    activeChild.close(promise: nil)
                    signal.complete()
                }
                activeChild.eventLoop.execute {
                    if let data = Self.controlData(payload, on: activeChild) {
                        activeChild.writeAndFlush(data).whenComplete { _ in
                            activeChild.close(promise: nil)
                            signal.complete()
                        }
                    } else {
                        activeChild.close(promise: nil)
                        signal.complete()
                    }
                }
            } else {
                activeChild.close(promise: nil)
                pauseFlushSignal?.complete()
            }
        } else {
            pauseFlushSignal?.complete()
        }
        return result.1.0
    }

    public func resize(cols: Int, rows: Int) async {
        let child = lock.withLock { childChannel }
        guard let child else { return }
        let event = SSHChannelRequestEvent.WindowChangeRequest(
            terminalCharacterWidth: cols,
            terminalRowHeight: rows,
            terminalPixelWidth: 0,
            terminalPixelHeight: 0
        )
        try? await child.triggerUserOutboundEvent(event).get()
    }

    // MARK: - REMOTE-9 control-envelope senders

    public func sendHello(
        clientID: DisplayClientID,
        kind: DisplayClientKind,
        role: DisplayClientRole,
        visible: Bool,
        cols: Int,
        rows: Int
    ) async {
        await sendControlEnvelope(.hello(
            clientID: clientID,
            kind: kind,
            role: role,
            visible: visible,
            cols: Self.gridDimension(cols),
            rows: Self.gridDimension(rows)
        ))
    }

    public func sendHello(
        clientID: DisplayClientID,
        kind: DisplayClientKind,
        role: DisplayClientRole,
        visible: Bool,
        cols: Int,
        rows: Int,
        opensLinks: Bool
    ) async {
        await sendControlEnvelope(.hello(
            clientID: clientID,
            kind: kind,
            role: role,
            visible: visible,
            cols: Self.gridDimension(cols),
            rows: Self.gridDimension(rows),
            opensLinks: opensLinks
        ))
    }

    public func takeControl(clientID: DisplayClientID, kind: DisplayClientKind, cols: Int, rows: Int) async {
        await sendControlEnvelope(.takeControl(
            clientID: clientID,
            kind: kind,
            cols: Self.gridDimension(cols),
            rows: Self.gridDimension(rows)
        ))
    }

    public func ownerResize(clientID: DisplayClientID, epoch: UInt64, cols: Int, rows: Int) async {
        await ownerResize(clientID: clientID, epoch: epoch, cols: cols, rows: rows, pixels: .unspecified)
    }

    /// IOS-4.43 / REMOTE-9.12: zero pixel fields are omitted on the wire.
    public func ownerResize(
        clientID: DisplayClientID,
        epoch: UInt64,
        cols: Int,
        rows: Int,
        pixels: TerminalPixelSize
    ) async {
        await sendControlEnvelope(.ownerResize(
            clientID: clientID,
            epoch: epoch,
            cols: Self.gridDimension(cols),
            rows: Self.gridDimension(rows),
            xpixel: pixels.width,
            ypixel: pixels.height
        ))
    }

    public func sendVisibility(_ visibility: TerminalVisibility) async {
        await sendControlEnvelope(.visibility(visibility))
    }

    public func sendPause() async {
        await sendControlEnvelope(.pause)
    }

    public func sendResume(incarnation: UInt64, mutationEpoch: UInt64, lastSeq: UInt64) async {
        await sendControlEnvelope(.resume(
            incarnation: incarnation,
            mutationEpoch: mutationEpoch,
            lastSeq: lastSeq
        ))
    }

    /// Every current caller (`SessionClient`) derives cols/rows from
    /// `UInt16`-typed grids, so this is a no-op today — but these are
    /// public `Int`-taking API and a trapping `UInt16(_:)` conversion
    /// would crash the app on a transient out-of-range layout value.
    /// Clamp into the valid grid range instead (floor 1 keeps the
    /// envelope parseable), AND cap at `WebControlEnvelope.maxGridDimension`
    /// — the same shared bound the server's parser and pty-req/window-change
    /// clamping use (`WebControlEnvelope.clampedGridDimension`). Without the
    /// upper cap here, a transient out-of-range layout value could still be
    /// encoded into a hello/takeControl/ownerResize envelope that the
    /// server-side parser rejects — pre-lenient-hello, that could
    /// permanently strand the connection; even with the server's lenient
    /// fallback, sending an envelope this client itself would reject on
    /// the way in is never correct.
    private static func gridDimension(_ value: Int) -> UInt16 {
        WebControlEnvelope.clampedGridDimension(max(1, value))
    }

    /// Fire-and-forget wrapper around `sendRawControlFrame` for the
    /// internal REMOTE-9 senders (hello/takeControl/ownerResize). Silent
    /// no-op if the channel isn't open yet or the write fails; callers
    /// (`SessionClient`) treat these as fire-and-forget, exactly like
    /// the `/ws` transport's fire-and-forget control sends.
    private func sendControlEnvelope(_ envelope: WebControlEnvelope) async {
        try? await sendRawControlFrame(envelope.encoded())
    }

    /// Length-prefixes `payload` (`<u32 BE length><UTF-8 JSON>`) and writes
    /// it as a `.stdErr`-typed `SSHChannelData` on the session channel — the
    /// same wire shape `StdErrControlFraming.encode` produces server-side
    /// via `TerminalSessionHandler`. Shared by `sendControlEnvelope` (the
    /// fire-and-forget internal senders) and `send(.text)` (the
    /// `WebSocketClient` conformance surface) so both routes land on the
    /// SAME `.stdErr` control carrier `receive()` reads back from, rather
    /// than `send(.text)` writing `.channel` PTY bytes as it did before —
    /// asymmetric with `receive()` and with the `/ws` transport, where
    /// `.text` IS the control encoding.
    private func sendRawControlFrame(_ payload: String) async throws {
        let child = lock.withLock { childChannel }
        guard let child else { throw ClientError.notConnected }
        guard let data = Self.controlData(payload, on: child) else { return }
        try await child.writeAndFlush(data).get()
    }

    private static func controlData(_ payload: String, on channel: Channel) -> SSHChannelData? {
        guard let framed = StdErrControlFraming.encode(payload) else { return nil }
        return SSHChannelData(type: .stdErr, data: .byteBuffer(channel.allocator.buffer(bytes: framed)))
    }

    // MARK: - Inbound bytes from the SSH channel

    func deliverInboundBinary(_ data: Data) {
        deliverInbound(.binary(data))
    }

    func deliverInboundText(_ text: String) {
        deliverInbound(.text(text))
    }

    func deliverInboundPaging(_ event: PagedTerminalEvent) {
        deliverInbound(.paged(event))
    }

    func deliverInboundRawPaging(_ raw: PagedTerminalBinary.RawFrame) {
        deliverInbound(.rawPaged(raw))
    }

    func deliverAttachAck() {
        let waiter = lock.withLock { () -> SSHReplyWaiter<Void>? in
            let current = attachAckWaiter
            attachAckWaiter = nil
            return current
        }
        waiter?.finish(.success(()))
    }

    private func deliverInbound(_ frame: WebSocketFrame) {
        var flow: OutputFlow?
        let overflow = lock.withLock {
            guard !closed else { return false }
            guard receiveBuffer.append(frame) else {
                // Mark failure before releasing the lock so another inbound
                // callback cannot enqueue after overflow but before teardown.
                closed = true
                didFailReceive = ClientError.receiveBufferOverflow
                return true
            }
            while !pendingReceivers.isEmpty, let output = popOutputLocked() {
                pendingReceivers.removeFirst().continuation.resume(returning: output)
            }
            flow = takeOutputFlowLocked()
            return false
        }
        flow?.perform()
        if overflow { terminate(discardOutput: true, error: ClientError.receiveBufferOverflow) }
    }

    /// Continues reading a channel unless its consumer is behind, in which case
    /// the next `receive()` that drains the backlog resumes it.
    fileprivate func readCompleted(on channel: Channel) {
        let shouldRead = lock.withLock {
            guard !closed, receiveBuffer.byteCount >= Self.readHighWater else { return true }
            parkedReads.append(channel)
            return false
        }
        if shouldRead { channel.read() }
    }

    private func popOutputLocked() -> WebSocketFrame? {
        // When consumption is reported after parsing completes (Mobile), cap
        // each popped binary slice to the pacing ACK quantum so credit ACKs
        // stream continuously while remaining slices parse instead of stalling
        // the host for a full RTT per coalesced lump.
        let maxBinaryBytes: Int? = deferOutputConsumption ? outputPacing?.acknowledgementQuantum : nil
        let frame = receiveBuffer.popFirst(maxBinaryBytes: maxBinaryBytes)
        if case .binary(let bytes)? = frame {
            deliveredOutputBytes &+= UInt64(bytes.count)
            if !deferOutputConsumption {
                consumedOutputBytes &+= UInt64(bytes.count)
                if outputPacing?.adaptive == true {
                    outputPacing?.didDeliver(bytes: bytes.count, atNanoseconds: uptimeNanoseconds())
                }
            }
        }
        return frame
    }

    /// Work a consumed frame releases, performed after the lock is dropped.
    private struct OutputFlow {
        let reads: [Channel]
        let acknowledgement: (channel: Channel, bytes: UInt64)?

        func perform() {
            for channel in reads { channel.read() }
            guard let acknowledgement,
                  let data = TerminalSessionClient.controlData(
                      TerminalOutputCredit.encodeConsumed(acknowledgement.bytes), on: acknowledgement.channel
                  ) else { return }
            acknowledgement.channel.writeAndFlush(data, promise: nil)
        }
    }

    private func takeOutputFlowLocked() -> OutputFlow {
        var reads: [Channel] = []
        if !parkedReads.isEmpty, receiveBuffer.byteCount <= Self.readLowWater {
            swap(&reads, &parkedReads)
        }
        var acknowledgement: (Channel, UInt64)?
        // The fixed policy keeps its window-eighth batching. Adaptive pacing
        // may withhold consumed bytes, but never grants bytes not delivered.
        if let total = outputPacing?.acknowledgement(consumed: consumedOutputBytes, acknowledged: acknowledgedOutputBytes),
           let channel = childChannel ?? openingChannel {
            acknowledgedOutputBytes = total
            acknowledgement = (channel, total)
        }
        return OutputFlow(reads: reads, acknowledgement: acknowledgement)
    }

    func handleChildClose() {
        let ended = lock.withLock {
            if didFailReceive == nil, let pendingExit { didFailReceive = pendingExit }
            if let error = didFailReceive as? ClientError, case .sessionEnded = error { return true }
            return false
        }
        terminate(discardOutput: !ended)
    }

    func handleSessionEnded(exitStatus: Int) {
        lock.withLock {
            guard didFailReceive == nil else { return }
            pendingExit = ClientError.sessionEnded(exitStatus: exitStatus)
        }
    }

    // MARK: - Channel-request senders

    private static func sendEnv(channel: Channel, name: String, value: String) async throws {
        // wantReply: false — env is always accepted by the server and
        // we don't need to sequence on the ChannelSuccessEvent reply.
        // Keeping it false avoids the ShellAckWaiter intercepting env/pty
        // replies before the shell reply it's actually waiting for.
        let event = SSHChannelRequestEvent.EnvironmentRequest(
            wantReply: false,
            name: name,
            value: value
        )
        try await channel.triggerUserOutboundEvent(event).get()
    }

    private static func sendPty(channel: Channel, term: String, cols: Int, rows: Int) async throws {
        // wantReply: false — see sendEnv comment above.
        let event = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: false,
            term: term,
            terminalCharacterWidth: cols,
            terminalRowHeight: rows,
            terminalPixelWidth: 0,
            terminalPixelHeight: 0,
            terminalModes: SSHTerminalModes([:])
        )
        try await channel.triggerUserOutboundEvent(event).get()
    }

    private static func sendShell(channel: Channel) async throws {
        let event = SSHChannelRequestEvent.ShellRequest(wantReply: true)
        try await channel.triggerUserOutboundEvent(event).get()
    }
}

/// Inbound relay installed on the SSH child channel. Forwards inbound
/// `SSHChannelData` to the owning `TerminalSessionClient`, demultiplexed
/// by `SSHChannelData.type` exactly like `TerminalSessionHandler` does
/// server-side: `.channel` is raw terminal bytes (unchanged), `.stdErr`
/// is the REMOTE-9 control carrier and is deframed here before being
/// surfaced as a `.text` frame.
///
/// Holds a **strong** reference to `owner`. The retain cycle
/// (TerminalSessionClient → child pipeline → InboundRelay → owner) is
/// bounded: NIO removes all handlers from the pipeline when the child
/// channel closes, breaking the cycle at that point. Using a weak ref
/// here would silently drop bytes if the caller releases its strong
/// reference to TerminalSessionClient while the channel is still alive.
///
/// `InboundRelay` runs exclusively on the child channel's event loop
/// (NIO's single-threaded-per-channel guarantee), so `stdErrDecoder`
/// / `stdErrPoisoned` need no lock — unlike
/// `TerminalSessionHandler.helloLock`, which exists there because that
/// state is also read from a different SSH connection's broadcaster
/// fan-out thread. Nothing analogous touches this client's accumulator
/// off-loop.
private final class InboundRelay: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData

    let owner: TerminalSessionClient
    /// Accumulates/drains the `.stdErr` control carrier's
    /// `<u32 BE length><UTF-8 JSON>` frames — see
    /// `StdErrControlFraming` for the wire format and cap this shares
    /// with `TerminalSessionHandler` on the server side.
    private var stdErrDecoder = StdErrControlFraming.Decoder()
    /// Set once a `.stdErr` frame header claims a length above
    /// `StdErrControlFraming.maxFrameLength`, or undrained accumulation
    /// exceeds that same bound with no complete frame in sight. Framing
    /// is unrecoverable at that point (we can't tell where the next frame
    /// starts) — a single malformed frame's bytes failing UTF-8 decoding
    /// is handled separately and does NOT poison the carrier (framing
    /// stays intact; see `ingestControlBytes`). Mirrors the server
    /// (`TerminalSessionHandler.poisonStdErr`): a poisoned-but-alive
    /// client would be a frozen-ownership black hole — no more
    /// take-control/ownerResize requests could ever be parsed, and (if
    /// this client isn't the owner) inbound ownership updates would stop
    /// too — so closing the child channel here routes into
    /// `SessionClient`'s existing reconnect/backoff and self-heals
    /// instead of hanging silently forever.
    private var stdErrPoisoned = false
    private let inflateStream: WireInflateStream?
    private let passThroughBinaryPaging: Bool
    private var inflatePoisoned = false

    init(owner: TerminalSessionClient, compressedOutput: Bool = false, passThroughBinaryPaging: Bool = false) throws {
        self.owner = owner
        self.inflateStream = compressedOutput ? try WireInflateStream() : nil
        self.passThroughBinaryPaging = passThroughBinaryPaging
    }

    /// Every read is explicit, so an unconsumed backlog closes the SSH window.
    static func install(
        on child: Channel,
        owner: TerminalSessionClient,
        compressedOutput: Bool = false,
        passThroughBinaryPaging: Bool = false
    ) -> EventLoopFuture<Void> {
        let handler: InboundRelay
        do {
            handler = try InboundRelay(
                owner: owner,
                compressedOutput: compressedOutput,
                passThroughBinaryPaging: passThroughBinaryPaging
            )
        } catch {
            return child.eventLoop.makeFailedFuture(error)
        }
        return child.setOption(ChannelOptions.autoRead, value: false).flatMap {
            child.pipeline.addHandler(handler)
        }
    }

    func channelActive(context: ChannelHandlerContext) {
        context.fireChannelActive()
        context.read()
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        context.fireChannelReadComplete()
        owner.readCompleted(on: context.channel)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let channelData = unwrapInboundIn(data)
        guard case let .byteBuffer(buf) = channelData.data else { return }
        // One owned copy: queued output must not pin NIOSSH's packet storage.
        let bytes = Data(buf.readableBytesView)
        switch channelData.type {
        case .stdErr:
            ingestControlBytes(bytes, context: context)
        default:
            if let inflateStream {
                guard !inflatePoisoned else { return }
                do {
                    let inflated = try inflateStream.decompress(bytes, maxOutputBytes: 4 * 1024 * 1024)
                    if !inflated.isEmpty { owner.deliverInboundBinary(inflated) }
                } catch {
                    inflatePoisoned = true
                    context.close(promise: nil)
                }
            } else {
                owner.deliverInboundBinary(bytes)
            }
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let exit = event as? SSHChannelRequestEvent.ExitStatus {
            owner.handleSessionEnded(exitStatus: exit.exitStatus)
        }
        context.fireUserInboundEventTriggered(event)
    }

    /// Accumulates inbound `.stdErr` bytes and drains every complete
    /// `<u32 BE length><UTF-8 JSON>` frame via the shared
    /// `StdErrControlFraming.Decoder`, mirroring
    /// `TerminalSessionHandler.ingestStdErr`/`drainControlFrames`. A frame
    /// whose bytes aren't valid UTF-8 is dropped individually (framing is
    /// still intact — we know exactly where the next frame starts) rather
    /// than poisoning the whole carrier; only a length-prefix overflow
    /// (unrecoverable framing) poisons it.
    private func ingestControlBytes(_ data: Data, context: ChannelHandlerContext) {
        guard !stdErrPoisoned else { return }
        stdErrDecoder.append(data)
        let (frames, oversized) = stdErrDecoder.drain()
        for payload in frames {
            if PagedTerminalBinary.isBinary(payload) {
                if passThroughBinaryPaging {
                    guard let metadata = try? PagedTerminalBinary.decodeMetadata(payload) else {
                        poisonAndClose(context: context)
                        return
                    }
                    owner.deliverInboundRawPaging(PagedTerminalBinary.RawFrame(wire: payload, metadata: metadata))
                    continue
                }
                guard let event = try? PagedTerminalBinary.decode(payload) else {
                    poisonAndClose(context: context)
                    return
                }
                owner.deliverInboundPaging(event)
                continue
            }
            if TerminalAttachRequest.isAck(payload) {
                owner.deliverAttachAck()
                continue
            }
            guard let text = String(data: payload, encoding: .utf8) else { continue }
            owner.deliverInboundText(text)
        }
        if oversized {
            poisonAndClose(context: context)
            return
        }
        // Bound undrained accumulation the same way the server does:
        // more than one max-size frame's worth of bytes past the cursor
        // with no complete frame in sight is itself a protocol violation.
        if stdErrDecoder.isOverAccumulated {
            poisonAndClose(context: context)
        }
    }

    /// Marks the carrier unrecoverably framed and closes the child
    /// channel. `channelInactive` (via `TerminalSessionClient`'s
    /// `closeFuture` observer / `handleChildClose`) then fails any
    /// pending/future `receive()` calls with `.channelClosed`, which
    /// `SessionClient` treats like any other transport drop — it
    /// reconnects with backoff rather than being stuck forever behind a
    /// carrier that can never surface another control envelope.
    private func poisonAndClose(context: ChannelHandlerContext) {
        stdErrPoisoned = true
        stdErrDecoder.reset()
        context.close(promise: nil)
    }
}

/// One-shot handler installed in the child pipeline immediately before
/// `sendShell`. Waits for the server's `ChannelSuccessEvent` (shell
/// accepted, `streamFactory` resolved) or `ChannelFailureEvent` (session
/// name missing / factory threw) and resolves `promise` accordingly.
/// Removes itself from the pipeline after the first reply so it doesn't
/// interfere with normal inbound data.
private final class ShellAckWaiter: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData
    let promise: EventLoopPromise<Void>
    private var resolved = false

    init(promise: EventLoopPromise<Void>) {
        self.promise = promise
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case is ChannelSuccessEvent:
            finish(.success(()), context: context)
        case is ChannelFailureEvent:
            finish(.failure(TerminalSessionClient.ClientError.openFailed(ShellRejectedError())), context: context)
        default:
            break
        }
        context.fireUserInboundEventTriggered(event)
    }

    func channelInactive(context: ChannelHandlerContext) {
        finish(.failure(TerminalSessionClient.ClientError.channelClosed), context: context)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        finish(.failure(error), context: context)
        context.close(promise: nil)
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        guard !resolved else { return }
        resolved = true
        promise.fail(TerminalSessionClient.ClientError.channelClosed)
    }

    private func finish(_ result: Result<Void, Error>, context: ChannelHandlerContext) {
        guard !resolved else { return }
        resolved = true
        promise.completeWith(result)
        context.pipeline.removeHandler(self, promise: nil)
    }
}

private struct ShellRejectedError: Error {}

/// Fan-out completion signal for `.pause` flush before channel close.
/// Unlike single-use `SSHReplyWaiter`, cancelling one caller's wait never
/// poisons the signal for subsequent or concurrent callers, and callers with
/// larger timeouts can extend the eager fallback close deadline.
private final class PauseFlushSignal: @unchecked Sendable {
    private let lock = NIOLock()
    private var completed = false
    private var fallbackDuration: Duration?
    private var cancelFallback: (@Sendable () -> Void)?
    private var waiters: [UUID: (continuation: CheckedContinuation<Void, Never>, cancelTimeout: () -> Void)] = [:]

    func replaceFallbackDeadline(_ duration: Duration, onExpire: @escaping @Sendable () -> Void) {
        let previous: (() -> Void)? = lock.withLock {
            guard !completed else { return nil }
            if let existing = fallbackDuration, duration <= existing { return nil }
            let old = cancelFallback
            fallbackDuration = duration
            cancelFallback = ReplyDeadline.after(duration).schedule(onExpire)
            return old
        }
        previous?()
    }

    func complete() {
        let (toResume, fallback): ([ (continuation: CheckedContinuation<Void, Never>, cancelTimeout: () -> Void) ], (() -> Void)?) = lock.withLock {
            guard !completed else { return ([], nil) }
            completed = true
            let pending = Array(waiters.values)
            waiters.removeAll()
            let oldFallback = cancelFallback
            cancelFallback = nil
            return (pending, oldFallback)
        }
        fallback?()
        for entry in toResume {
            entry.cancelTimeout()
            entry.continuation.resume()
        }
    }

    func wait(timeout: Duration, onTimeout: @escaping @Sendable () -> Void) async {
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeImmediately: Bool = lock.withLock {
                    if completed || Task.isCancelled { return true }
                    let cancelTimeout = ReplyDeadline.after(timeout).schedule { [weak self] in
                        self?.expireWaiter(waiterID, onTimeout: onTimeout)
                    }
                    waiters[waiterID] = (continuation, cancelTimeout)
                    return false
                }
                if resumeImmediately {
                    continuation.resume()
                }
            }
        } onCancel: { [weak self] in
            self?.cancelWaiter(waiterID)
        }
    }

    private func expireWaiter(_ id: UUID, onTimeout: @Sendable () -> Void) {
        let entry = lock.withLock { waiters.removeValue(forKey: id) }
        guard let entry else { return }
        onTimeout()
        entry.continuation.resume()
    }

    private func cancelWaiter(_ id: UUID) {
        let entry = lock.withLock { waiters.removeValue(forKey: id) }
        guard let entry else { return }
        entry.cancelTimeout()
        entry.continuation.resume()
    }
}
