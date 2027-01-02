#if canImport(UIKit)
import CoreGraphics
import Foundation
import GhosttyTerminal
import GrafttyProtocol
import GrafttyRemoteClient
import Observation
import os
import UIKit

/// @spec IOS-7.6
/// When a mobile terminal channel is replaced after its mounted terminal has received output, the application shall cancel unfinished VT parsing and reset the retained terminal before applying the replacement zmx attach's first replay bytes, so the replay replaces the existing screen and scrollback instead of appending a duplicate copy.
struct RetainedTerminalReplay {
    /// CAN returns Ghostty's VT parser to its ground state even when the old
    /// transport ended inside an OSC, DCS, or partial CSI. RIS then invokes
    /// Ghostty's full reset, which returns to the primary screen and clears the
    /// screen, scrollback, modes, cursor state, title, and working directory.
    /// `prepare(_:)` prefixes both control sequences to the replay in one
    /// receive call, so the in-memory terminal's serial output queue cannot
    /// interleave them.
    static let resetSequence = Data([0x18, 0x1B, 0x63])

    private var terminalHasOutput = false
    private var resetBeforeNextPayload = false

    mutating func transportDidOpen() {
        resetBeforeNextPayload = terminalHasOutput
    }

    mutating func snapshotDidInstall() {
        terminalHasOutput = true
        resetBeforeNextPayload = false
    }

    mutating func prepare(_ payload: Data) -> Data {
        guard !payload.isEmpty else { return payload }

        let needsReset = resetBeforeNextPayload
        terminalHasOutput = true
        resetBeforeNextPayload = false
        guard needsReset else { return payload }

        var replacement = Data(capacity: Self.resetSequence.count + payload.count)
        replacement.append(Self.resetSequence)
        replacement.append(payload)
        return replacement
    }
}

/// Owns one WebSocket + one libghostty InMemoryTerminalSession. Wires
/// terminal-input → takeover/queued binary WS out; binary WS in → terminal.receive;
/// server-announced ownership/grid → `authoritativeGrid` (observable, for sizing);
/// explicit takeover → ownership request. Followers render passively until
/// terminal input asks to take ownership.
@Observable
@MainActor
public final class SessionClient {

    public private(set) var imagePasteProgress: Double?
    /// True while the upload in progress is a file rather than an image.
    public private(set) var imagePasteIsFile = false
    /// What the upload in progress is, for the messages about it.
    private var imagePasteNoun: String { imagePasteIsFile ? "File" : "Image" }
    public var imagePasteError: String?
    // Older Linux runners advertised a clipboard they could not write.
    var isLinuxHost = false
    private var supportsImagePaste = false
    private var supportsFilePaste = false
    /// Files waiting their turn after the upload in progress (IOS-11.34).
    private var pendingFileUploads: [URL] = []
    private var imagePasteID: UUID?
    private var imagePasteTask: Task<Void, Never>?
    private var imagePasteInputTask: Task<Void, Never>?
    private var imagePasteTimeout: Task<Void, Never>?
    private var imagePasteEpoch: UInt64?
    private var imagePasteInput = PendingInput()
    private enum PasteDelivery {
        case uploading
        /// Nothing of the paste is left to send, so the host may type it.
        case sent
        /// The terminal was hidden after that, which dropped the files waiting behind the paste.
        case sentThenHidden(droppedFiles: Int)
    }
    @ObservationIgnored
    private var pasteDelivery = PasteDelivery.uploading
    @ObservationIgnored
    internal var imagePasteboard: UIPasteboard = .general

    public let sessionName: String
    public private(set) var session: InMemoryTerminalSession
    private(set) var outputBacklog = TerminalOutputBacklogGate()
    // IOS-4.60: `session.receive` never blocks, and dense title updates can
    // parse more slowly than WebRTC delivers. The high mark stays above the
    // 2 MiB a detached session retains, so a hidden pane does not trip it.
    private static let parserBacklogHighWater = 3 * 1024 * 1024
    private static let parserBacklogLowWater = 512 * 1024
    private static let parserBacklogWait: Duration = .seconds(1)
    private final class NativeCallbacks {
        var onBytes: (@Sendable (Data) -> Void)?
        var onResize: (@Sendable (InMemoryTerminalViewport) -> Void)?
    }
    @ObservationIgnored private var nativeCallbacks: NativeCallbacks
    private let rendererOverride: (any PagedTerminalRenderer)?
    public private(set) var paging: PagedTerminalCoordinator?
    @ObservationIgnored private var previousRestoreDiagnostic: PagedTerminalCoordinator.RestoreDiagnostic?
    /// Preserve timeout evidence when recovery replaces the coordinator.
    public var lastRestoreDiagnostic: PagedTerminalCoordinator.RestoreDiagnostic? {
        paging?.lastRestoreDiagnostic ?? previousRestoreDiagnostic
    }
    @ObservationIgnored
    internal var additionalHistoryRowCapacity: (() -> UInt32)?
    private var installingCheckpointGrid: GridSize?
    private var snapshotGrid: GridSize?
    private var usesPagedHistory = false
    private var hasPagedCheckpoint = false
    private var terminalRenderer: (any PagedTerminalRenderer)?
    private var nativeGrid: GridSize?
    /// Diagnostic trail of grid, checkpoint, page, and ownership transitions.
    /// Stream with `log stream --predicate 'subsystem == "com.quotably.graftty" AND category == "paged-trace"'`.
    private static let trace = Logger(subsystem: "com.quotably.graftty", category: "paged-trace")
    /// Last canvas grid the non-paged output path traced; throttles that
    /// per-frame path to one line per grid change.
    @ObservationIgnored
    private var lastTracedLegacyCanvas: GridSize?

    /// Bounded native integration evidence of parsing at the wrong source grid.
    public private(set) var diagnosticPagedGridMismatches: [String] = []

    /// Counts actual owner-resize sends, including requests whose grid is unchanged.
    /// Keep diagnostics outside observation so measuring traffic cannot trigger layout.
    @ObservationIgnored
    public private(set) var diagnosticOwnerResizeRequests: UInt64 = 0
    #if DEBUG
    @ObservationIgnored public private(set) var diagnosticNativeInputFrames: UInt64 = 0
    @ObservationIgnored public private(set) var diagnosticNativeMouseReports: UInt64 = 0
    @ObservationIgnored public private(set) var diagnosticSentInputFrames: UInt64 = 0
    @ObservationIgnored public private(set) var diagnosticSentMouseReports: UInt64 = 0

    private static func mouseWheelReports(in data: Data) -> UInt64 {
        guard data.contains(0x1b) else { return 0 }
        let text = String(decoding: data, as: UTF8.self)
        return ["\u{1b}[<64;", "\u{1b}[<65;", "\u{1b}[M`", "\u{1b}[Ma"].reduce(UInt64(0)) {
            $0 + UInt64(text.components(separatedBy: $1).count - 1)
        }
    }
    #endif

    /// A follower renders the daemon's logical grid on a fitted canvas.
    /// VT-only streams need the same exact grid as paged checkpoints:
    /// fitting a font alone changes wrapping and cursor-relative redraws.
    /// Owners return to the physical viewport after importing the checkpoint.
    public var snapshotCanvasGrid: GridSize? {
        installingCheckpointGrid ?? (isOwner ? nil : (snapshotGrid ?? authoritativeGrid))
    }

    /// Legacy server grid fallback. Ownership snapshots are authoritative
    /// after a display has claimed the session; `.grid` remains the source
    /// for older servers and sessions whose first ownerless hello only
    /// echoes the attaching client's dimensions.
    private var legacyServerGrid: GridSize?

    public private(set) var ownershipSnapshot: DisplayOwnershipSnapshot?

    public var authoritativeGrid: GridSize? {
        if let installingCheckpointGrid { return installingCheckpointGrid }
        if let snapshot = ownershipSnapshot,
           !snapshot.isOwnerless || snapshot.epoch > 0 {
            // Before the first claim the store has no display grid. Its
            // ownerless hello response only echoes this client's viewport.
            // A preview must await the source's grid or checkpoint instead.
            return GridSize(cols: snapshot.grid.cols, rows: snapshot.grid.rows)
        }
        return legacyServerGrid
    }

    public struct GridSize: Equatable, Hashable, Sendable {
        public let cols: UInt16
        public let rows: UInt16
    }

    public struct AttachOptions: Sendable {
        public let initialGrid: DisplayGrid?
        public let hello: TerminalAttachHello?
        public let visibility: TerminalVisibility?
        public let resume: TerminalResumeCursor?

        public init(
            initialGrid: DisplayGrid? = nil,
            hello: TerminalAttachHello? = nil,
            visibility: TerminalVisibility? = nil,
            resume: TerminalResumeCursor? = nil
        ) {
            self.initialGrid = initialGrid
            self.hello = hello
            self.visibility = visibility
            self.resume = resume
        }
    }

    nonisolated private let webSocketFactory: @Sendable (AttachOptions) async throws -> WebSocketClient
    nonisolated private let requiresInitialPhysicalViewport: Bool
    nonisolated internal let clock: any Clock
    nonisolated internal let backoffSchedule: [TimeInterval]
    @ObservationIgnored private var ws: WebSocketClient?
    // Each open owns the socket until hello completes.
    @ObservationIgnored private var wsReadyTask: Task<WebSocketClient?, Never>?
    @ObservationIgnored private var initialViewportWaiter: CheckedContinuation<Void, Never>?
    @ObservationIgnored private var pendingPauseFlush: (id: UUID, wait: @Sendable (Duration) async -> Void)?
    public nonisolated static let defaultPauseFlushTimeout: Duration = TerminalSessionClient.defaultPauseFlushTimeout
    private let rendererTimeout: Duration
    private var receiveTask: Task<Void, Never>?
    /// Decoupled PTY binary consumer so control/page frames (`.ownership`,
    /// `.grid`, `.page`, `.unavailable`, `.streamSync`, `.resumeAck`) dispatch
    /// immediately even when Ghostty's parser backlog gate pauses live output.
    @ObservationIgnored private var binaryOutputPump: PagedBinaryOutputPump!
    @ObservationIgnored private var currentVisibility: TerminalVisibility = .visible
    @ObservationIgnored private var pendingVisibilityToSend: TerminalVisibility?
    @ObservationIgnored private var visibilitySendTask: Task<Void, Never>?
    @ObservationIgnored private var streamCursor = TerminalStreamCursorTracker()
    @ObservationIgnored private var pendingResumeCursor: TerminalResumeCursor?
    /// Exposed for tests verifying fast-resume cursor continuity.
    internal var lastResumeCursorForTesting: TerminalResumeCursor? {
        streamCursor.current
    }
    internal var didFastResumeForTesting = false
    private enum TerminalWrite {
        case frames([Data])
        case ownerResize(cols: UInt16, rows: UInt16, pixels: TerminalPixelSize, epoch: UInt64)
        case legacyResize(cols: UInt16, rows: UInt16)
    }
    @ObservationIgnored
    private var terminalWrites: [TerminalWrite] = []
    @ObservationIgnored
    private var terminalWriteTask: Task<Void, Never>?
    // Automatic reconnects reuse transportGeneration. Invalidate their pending
    // writes separately so a late old send cannot drain a replacement's queue.
    @ObservationIgnored
    private var terminalWriteGeneration: UInt64 = 0
    /// Counts the times that hiding the terminal dropped unsent input (IOS-4.85).
    @ObservationIgnored
    private(set) var droppedInputCount = 0
    private var stopped = false
    /// Invalidates async work from an earlier transport lifetime. A WebSocket
    /// factory or receive operation is allowed to ignore task cancellation;
    /// generation checks keep that stale work from attaching after a rapid
    /// background-to-foreground resume.
    @ObservationIgnored
    private var transportGeneration: UInt64 = 0
    /// A new zmx attach always begins with a complete VT replay. Track transport
    /// replacement separately from `transportGeneration`: automatic backoff
    /// reconnects reuse the same generation, while suspend/resume starts a new
    /// one. Both must replace the retained terminal's prior state.
    @ObservationIgnored
    private var terminalReplay = RetainedTerminalReplay()
    /// Last (cols, rows) libghostty reported for the iOS-side view.
    /// Sent with hello/takeover and, while owner, owner resize.
    /// `@ObservationIgnored` — hot-path bookkeeping written on every
    /// layout tick; no view reads it, so don't churn observers.
    @ObservationIgnored
    private var lastIOSViewport: (cols: UInt16, rows: UInt16)?
    @ObservationIgnored
    private var seededInitialViewport: (cols: UInt16, rows: UInt16)?
    @ObservationIgnored
    private var hasInitialPhysicalViewport = false
    /// IOS-4.43: pixel size of `lastIOSViewport`'s grid, sent with owner
    /// resizes so the host PTY reports the phone's real pixel geometry.
    @ObservationIgnored
    private var lastIOSViewportPixels: TerminalPixelSize = .unspecified
    @ObservationIgnored
    private var displayClientID: DisplayClientID = SessionClient.makeDisplayClientID()
    @ObservationIgnored
    private var ownershipTransportMode: OwnershipTransportMode = .pending
    /// IOS-6.12: legacy (non-owner-aware) servers have no ownership
    /// arbitration, so the iOS client must not resize the shared PTY merely by
    /// connecting or laying out — that would steal the column width another
    /// attached client already set. Stays false until the user first engages
    /// (keystroke/paste); reset on every (re)connect in `spawnOpenTask`.
    @ObservationIgnored
    private var legacyEngaged = false
    @ObservationIgnored
    private var pendingInput = PendingInput()
    @ObservationIgnored
    private var awaitingOwnerViewport = false
    /// IOS-4.39: quiet window during which successive owner viewport changes
    /// collapse into one trailing `ownerResize` (keyboard animation, rotation).
    nonisolated public static let ownerResizeQuietWindow: TimeInterval = 0.15
    /// IOS-4.84: an iPad swaps Chat's keyboard for the terminal's when the
    /// terminal shows. The layout pauses on the way (observed: up to 320 ms on
    /// a busy Mac) and ends where it began.
    nonisolated public static let ownerResizeQuietWindowAfterShowing: TimeInterval = 0.5
    /// How long after showing a layout change still counts as part of it.
    nonisolated private static let showingPeriod: TimeInterval = 1
    private var pendingOwnerResize: (cols: UInt16, rows: UInt16, pixels: TerminalPixelSize, epoch: UInt64)?
    private var ownerResizeCoalescer: Task<Void, Never>?
    /// IOS-4.24 / IOS-4.41 / IOS-4.42: the owner-transition resize is parked
    /// behind the quiet window. While set, owner input stays in `pendingInput`
    /// and leaves with the trailing resize, so the PTY adopts the grid before
    /// any byte and nothing overtakes input queued before promotion.
    private var ownerTransitionResizePending = false
    /// IOS-4.88: a resize came due while the terminal was hidden. It goes out when the terminal shows.
    @ObservationIgnored
    private var owesResize = false
    private struct OwnerResize: Equatable {
        let cols, rows: UInt16
        let pixels: TerminalPixelSize
        let epoch: UInt64
        /// New for each connection. A host that restarts can repeat an epoch.
        let client: DisplayClientID
    }
    @ObservationIgnored
    private var shownAt = Date.distantPast
    /// The size that the host has from this connection and term of control.
    @ObservationIgnored
    private var sentOwnerResize: OwnerResize?

    private struct PendingInput: Sendable {
        private static let maxBytes = 1_048_576
        private static let maxFrames = 1_024

        private(set) var frames: [Data] = []
        private var byteCount = 0
        enum Takeover: Sendable {
            case awaitingSnapshot
            /// AGENT-6.534: the terminal was hidden before the request could leave.
            case awaitingTerminal(baseEpoch: UInt64)
            case requested(baseEpoch: UInt64)
        }

        var takeover: Takeover?

        mutating func queue(_ data: Data, replacingOverflow: Bool = true) -> Bool {
            guard data.count <= Self.maxBytes else {
                clear()
                return false
            }
            if frames.count >= Self.maxFrames || byteCount + data.count > Self.maxBytes {
                clear()
                guard replacingOverflow else { return false }
            }
            frames.append(data)
            byteCount += data.count
            return true
        }

        mutating func clear() {
            frames.removeAll()
            byteCount = 0
            takeover = nil
        }

        /// Forgets the input and keeps the request for control.
        mutating func dropFrames() {
            let request = takeover
            clear()
            takeover = request
        }

        mutating func drain() -> [Data] {
            let result = frames
            clear()
            return result
        }
    }

    public var isOwner: Bool {
        guard role != .preview else { return false }
        if ownershipTransportMode == .legacy {
            return true
        }
        return ownershipSnapshot?.ownerClientID == displayClientID
            && ownershipSnapshot?.ownerKind == .ios
    }

    public var isFollower: Bool {
        guard role != .preview, let snapshot = ownershipSnapshot else { return false }
        return !snapshot.isOwnerless && !isOwner
    }

    public var isOwnerless: Bool {
        guard role != .preview else { return false }
        return ownershipSnapshot?.isOwnerless == true
    }

    /// A term of control as one connection saw it. A restarted host can repeat
    /// its epochs, so an epoch alone does not identify a term across connections.
    struct OwnershipTerm: Equatable {
        fileprivate let connection: DisplayClientID
        fileprivate let epoch: UInt64
    }

    var ownershipTerm: OwnershipTerm? {
        ownershipSnapshot.map { OwnershipTerm(connection: displayClientID, epoch: $0.epoch) }
    }

    public var canTakeControl: Bool {
        role == .fullscreen && (isFollower || isOwnerless)
    }

    nonisolated private static let lf = Data([0x0A])
    nonisolated private static let cr = Data([0x0D])

    nonisolated private static func makeDisplayClientID() -> DisplayClientID {
        DisplayClientID(UUID().uuidString)
    }

    private enum OwnershipTransportMode: Sendable {
        case pending
        case webControl
        case legacy
    }

    public enum ArrowDirection: Sendable {
        case up
        case down
        case left
        case right
    }

    public enum ControlCharacter: Sendable {
        case c
        case d
    }

    /// IOS-4.18: pane previews on the worktree-detail screen are
    /// read-only thumbnails. They must never own a display, send input,
    /// resize, or show takeover controls.
    public enum Role: Sendable {
        case fullscreen
        case preview
    }

    public let role: Role

    public enum ConnectionState: Equatable, Sendable {
        case live
        case reconnecting(attempt: Int)
        case ended
    }

    /// @spec IOS-7.4
    public private(set) var connectionState: ConnectionState = .live
    public private(set) var terminalExitStatus: Int?

    /// @spec IOS-10.8, IOS-10.9
    public private(set) var renderPace: TerminalRenderPace = .full

    @ObservationIgnored
    private var lastActivityAt: Date = .distantPast

    @ObservationIgnored
    private var paceWatchdogTask: Task<Void, Never>?

    /// Single source for the production `clock` default — also consulted
    /// by `SessionClient.live`'s own `clock` default
    /// (`SessionLifecycleEnvironment.swift`) so the two never drift
    /// independently. Tests inject their own `Clock` (e.g. `VirtualClock`)
    /// and never touch this.
    public nonisolated static func productionClock() -> any Clock {
        SystemClock()
    }

    /// Single source for the production `backoffSchedule` default — see
    /// `productionClock()`'s doc comment; same duplication concern, same
    /// fix shape. Six exponential attempts, 1s doubling to a 30s cap.
    public nonisolated static func productionBackoffSchedule() -> [TimeInterval] {
        (0..<6).map { n in min(30, pow(2.0, Double(n))) }
    }

    public init(
        sessionName: String,
        webSocketFactory: @Sendable @escaping () async throws -> WebSocketClient,
        clock: any Clock = SessionClient.productionClock(),
        backoffSchedule: [TimeInterval] = SessionClient.productionBackoffSchedule(),
        role: Role = .fullscreen,
        pagedRenderer: (any PagedTerminalRenderer)? = nil,
        rendererTimeout: Duration = .seconds(15),
        webSocketFactoryWithInitialGrid: (@Sendable (DisplayGrid?) async throws -> WebSocketClient)? = nil,
        webSocketFactoryWithAttachOptions: (@Sendable (AttachOptions) async throws -> WebSocketClient)? = nil
    ) {
        self.sessionName = sessionName
        if let webSocketFactoryWithAttachOptions {
            self.webSocketFactory = webSocketFactoryWithAttachOptions
            self.requiresInitialPhysicalViewport = true
        } else if let webSocketFactoryWithInitialGrid {
            self.webSocketFactory = { options in
                try await webSocketFactoryWithInitialGrid(options.initialGrid)
            }
            self.requiresInitialPhysicalViewport = true
        } else {
            self.webSocketFactory = { _ in try await webSocketFactory() }
            self.requiresInitialPhysicalViewport = false
        }
        self.clock = clock
        self.backoffSchedule = backoffSchedule
        self.role = role
        self.currentVisibility = role == .preview ? .preview : .visible
        self.lastActivityAt = clock.now
        self.rendererOverride = pagedRenderer
        self.rendererTimeout = rendererTimeout
        let box = NativeCallbacks()
        self.nativeCallbacks = box
        self.session = Self.makeSession(callbacks: box)
        self.binaryOutputPump = PagedBinaryOutputPump(
            waitForParserBacklog: { [weak self] in
                await self?.waitForParserBacklog()
            },
            applyOutput: { [weak self] data, countsTowardStreamSeq in
                guard let self else { return nil }
                do {
                    return try await self.measureOutputFlush {
                        self.session.receive(data)
                        if countsTowardStreamSeq {
                            self.streamCursor.advance(bytes: data.count)
                        }
                    }
                } catch {
                    // The receive loop may be parked on a cancellation-insensitive
                    // socket, a capacity waiter or a control barrier. Invalidate
                    // it before waking any of those waiters through reset.
                    guard !Task.isCancelled, !self.stopped else { return nil }
                    self.receiveTask?.cancel()
                    self.transportGeneration &+= 1
                    if self.handleTransportFailure(error) {
                        self.startReceiveLoop(generation: self.transportGeneration, openTask: nil)
                    }
                    return nil
                }
            },
            afterApply: { [weak self] in
                guard self?.paging?.status == .requiresRecovery else { return }
                let paging = self?.paging
                await paging?.viewportDidChange(requestHistory: false)
            }
        )
        observeParserBacklog()
        bindNativeCallbacks(box)
        configureTerminalRenderer()
    }

    private static func makeSession(callbacks box: NativeCallbacks) -> InMemoryTerminalSession {
        InMemoryTerminalSession(
            write: { data in box.onBytes?(data) },
            resize: { viewport in box.onResize?(viewport) }
        )
    }

    private func bindNativeCallbacks(_ box: NativeCallbacks) {
        // Keystroke path: owner-typed bytes go straight onto the WS.
        // Follower keystrokes request ownership and queue until confirmed;
        // previews still block PTY-bound input locally. Raw terminal bytes
        // remain exact here, including Ctrl+J's LF. IOS-6.3 maps software
        // Return to CR earlier, at the committed-text API boundary.
        box.onBytes = { [weak self, weak box] data in
            Task { @MainActor [weak self, weak box] in
                guard let self, self.nativeCallbacks === box else { return }
                #if DEBUG
                self.diagnosticNativeInputFrames &+= 1
                self.diagnosticNativeMouseReports &+= Self.mouseWheelReports(in: data)
                #endif
                // Native writes include automatic terminal replies and focus
                // reports. Only an owner may forward them; explicit user input
                // uses the methods below to request control before writing.
                guard self.isOwner else { return }
                if data == Data([0x16]) {
                    self.sendControlByte(0x16)
                } else {
                    self.sendInput(data)
                }
            }
        }
        // Layout path: libghostty tells us "the iOS view is now N×M".
        // We memoize, but send owner resize only while this display is
        // the confirmed owner. Followers use the authoritative grid for
        // local canvas scaling without resizing the PTY.
        box.onResize = { [weak self, weak box] viewport in
            Task { @MainActor [weak self, weak box] in
                guard let self, self.nativeCallbacks === box else { return }
                self.handleViewport(viewport)
            }
        }
    }

    private func configureTerminalRenderer() {
        let renderer = rendererOverride ?? MobilePagedTerminalRenderer(session: session, additionalHistoryRows: { [weak self] in
            self?.additionalHistoryRowCapacity?() ?? 0
        }, gridMatches: { [weak self] cols, rows in
            self?.nativeGrid == GridSize(cols: cols, rows: rows)
        }) { [weak self] cols, rows in
            self?.installingCheckpointGrid = GridSize(cols: cols, rows: rows)
        }
        terminalRenderer = renderer
        paging = PagedTerminalCoordinator(
            renderer: renderer,
            send: { [weak self] request in
                guard self?.usesPagedHistory == true, let ws = self?.ws else {
                    throw URLError(.notConnectedToInternet)
                }
                try await ws.send(.text(PagedTerminalEnvelope(request: request).encoded()))
            }
        )
        paging?.historyImportTimeout = rendererTimeout
    }

    private func observeParserBacklog() {
        let gate = outputBacklog
        gate.setBacklogged(false)
        session.setOutputBacklogHandler(
            highWater: Self.parserBacklogHighWater, lowWater: Self.parserBacklogLowWater
        ) { gate.setBacklogged($0) }
    }

    /// A transport retry cannot unblock a native operation parked on the old
    /// session's output queue. Replacing the observable session also makes the
    /// mounted or retained view tear down that surface before using the new one.
    private func replaceTimedOutTerminal() {
        previousRestoreDiagnostic = lastRestoreDiagnostic
        let box = NativeCallbacks()
        nativeCallbacks = box
        session.setOutputBacklogHandler(highWater: 1, lowWater: 0, nil)
        // A callback already released by the old parser may still run. Keep
        // it bound to the old gate rather than changing the replacement.
        outputBacklog.setBacklogged(false)
        outputBacklog = TerminalOutputBacklogGate()
        session = Self.makeSession(callbacks: box)
        observeParserBacklog()
        nativeGrid = nil
        snapshotGrid = nil
        terminalReplay = RetainedTerminalReplay()
        bindNativeCallbacks(box)
        configureTerminalRenderer()
    }

    @MainActor
    internal func handleViewport(_ viewport: InMemoryTerminalViewport) {
        updateViewport(viewport, confirmedPhysicalViewport: false)
    }

    internal func physicalViewportDidBecomeReady(_ viewport: InMemoryTerminalViewport) {
        hasInitialPhysicalViewport = true
        updateViewport(viewport, confirmedPhysicalViewport: true)
        resumeInitialViewportWaiter()
    }

    /// Seeds a cached or estimated initial viewport before `start()` so
    /// `spawnOpenTask` can begin `openTerminalSession` immediately in parallel
    /// with UIKit view mount instead of blocking behind `initialViewportWaiter`.
    /// Kept separate from `hasInitialPhysicalViewport` / `lastIOSViewport` so
    /// pre-layout placeholder callbacks cannot overwrite it or emit premature
    /// `ownerResize` frames; once layout finishes, `physicalViewportDidBecomeReady`
    /// reconciles exact dimensions and pixel geometry.
    public func seedInitialViewport(
        cols: UInt16,
        rows: UInt16
    ) {
        seededInitialViewport = (max(1, cols), max(1, rows))
        resumeInitialViewportWaiter()
    }

    private func resumeInitialViewportWaiter() {
        let waiter = initialViewportWaiter
        initialViewportWaiter = nil
        waiter?.resume()
    }

    private func updateViewport(_ viewport: InMemoryTerminalViewport, confirmedPhysicalViewport: Bool) {
        guard !stopped || confirmedPhysicalViewport else { return }
        let cols = max(1, viewport.columns)
        let rows = max(1, viewport.rows)
        nativeGrid = GridSize(cols: cols, rows: rows)
        // Before the mounted view confirms its real physical layout, ignore
        // unconfirmed pre-layout placeholder sizes (e.g. 1x1 / 31x10) so they
        // cannot overwrite the seeded viewport or trigger premature ownerResize.
        guard confirmedPhysicalViewport || !requiresInitialPhysicalViewport
                || role == .preview || hasInitialPhysicalViewport else { return }
        guard snapshotCanvasGrid == nil,
              !awaitingOwnerViewport || confirmedPhysicalViewport else { return }
        lastIOSViewport = (cols, rows)
        let pixels = TerminalPixelSize(
            cols: cols,
            rows: rows,
            cellWidthPixels: viewport.cellWidthPixels,
            cellHeightPixels: viewport.cellHeightPixels,
            widthPixels: viewport.widthPixels,
            heightPixels: viewport.heightPixels
        )
        lastIOSViewportPixels = pixels
        guard !stopped else { return }
        switch ownershipTransportMode {
        case .webControl where isOwner:
            guard let epoch = ownershipSnapshot?.epoch else { return }
            if awaitingOwnerViewport {
                awaitingOwnerViewport = false
                flushPendingInputAfterOwnerResize(cols: cols, rows: rows, pixels: pixels, epoch: epoch)
            } else {
                scheduleCoalescedOwnerResize(cols: cols, rows: rows, pixels: pixels, epoch: epoch)
            }
        case .legacy where legacyEngaged:
            sendLegacyResizeToServer(cols: cols, rows: rows)
        case .webControl, .pending, .legacy:
            break
        }
    }

    /// IOS-6.12: record the user's first interaction with a legacy session and
    /// apply the current viewport. Before this fires, layout ticks leave the
    /// shared PTY untouched so connecting doesn't steal another client's size.
    /// No-op outside `.legacy` mode (`.webControl` resizes are gated on
    /// confirmed ownership instead).
    @MainActor
    private func noteLegacyEngagement() {
        guard ownershipTransportMode == .legacy, !legacyEngaged else { return }
        legacyEngaged = true
        if let viewport = lastIOSViewport {
            sendLegacyResizeToServer(cols: viewport.cols, rows: viewport.rows)
        }
    }

    public func start() {
        guard !stopped, receiveTask == nil else { return }
        startTransport()
    }

    private func startTransport() {
        if pendingResumeCursor != nil {
            paging?.suspendForFastResume()
        } else {
            stopHistoryPaging()
        }
        resetImagePaste()
        resetTerminalWrites()
        resetVisibilitySend()
        binaryOutputPump.reset()
        transportGeneration &+= 1
        let generation = transportGeneration
        lastActivityAt = clock.now
        renderPace = .full
        startPaceWatchdog()
        // Eagerly install a Task that opens the first WS. Outbound
        // writes that fire between `start()` returning and the factory
        // resolving wait on `wsReadyTask` so they don't silently drop
        // their bytes — important on the SSH-over-WebRTC path where
        // opening an SSH child channel is genuinely async, and
        // preserves the in-process test contract on the URL fallback
        // path (factory there resolves without suspending so writes
        // emitted right after `start()` still land).
        startReceiveLoop(generation: generation, openTask: spawnOpenTask(generation: generation))
    }

    /// A pump failure starts a new generation directly in backoff. Normal
    /// startup already has a socket opening so early writes can await hello.
    private func startReceiveLoop(generation: UInt64, openTask: Task<WebSocketClient?, Never>?) {
        receiveTask = Task { @MainActor [weak self] in
            @MainActor func handlePaging(_ event: PagedTerminalEvent) async throws {
                if case .checkpoint = event {
                    self?.binaryOutputPump.reset()
                } else if case .grid = event {
                    try await self?.drainOutput()
                    guard self?.isCurrentTransport(generation) == true else { return }
                }
                // Page processing can wait for the next history request to
                // reach the socket. Only the coordinator needs to stay alive.
                let paging = self?.paging
                let grid = try await paging?.handle(event)
                self?.finishPagingEvent(event, appliedGrid: grid, generation: generation)
            }

            var attempt = 0
            // Wait for the eagerly-spawned open Task to finish so the
            // receive loop sees a coherent `ws` snapshot.
            _ = await openTask?.value
            var needsRetry = openTask == nil
            while self?.isCurrentTransport(generation) == true {
                if needsRetry {
                    guard let schedule = self?.backoffSchedule, let clock = self?.clock else { return }
                    let delay = schedule[min(attempt, schedule.count - 1)]
                    attempt += 1
                    self?.connectionState = .reconnecting(attempt: attempt)
                    do {
                        try await clock.sleep(for: delay)
                    } catch {
                        return
                    }
                    guard self?.isCurrentTransport(generation) == true else { return }
                    // Refresh `wsReadyTask` so outbound writes that fired
                    // during the backoff sleep are released as soon as the
                    // reconnect's WS is in place.
                    let reopenTask = self?.spawnOpenTask(generation: generation)
                    _ = await reopenTask?.value
                    guard self?.isCurrentTransport(generation) == true else { return }
                }
                needsRetry = true
                if self?.connectionState != .live {
                    self?.connectionState = .live
                }
                do {
                    guard let ws = self?.ws else {
                        throw URLError(.cannotConnectToHost)
                    }
                    var initialReplay = Data()
                    while self?.isCurrentTransport(generation) == true {
                        let frame = try await ws.receive()
                        // A transport implementation may park in a checked
                        // continuation and ignore Task cancellation. Reject a
                        // late frame before it can mutate the preserved
                        // terminal session or ownership state after resume.
                        guard self?.isCurrentTransport(generation) == true else { return }
                        // Receiving a frame means we're truly connected;
                        // reset the backoff counter so the next failure
                        // starts again at the schedule's first entry.
                        attempt = 0
                        self?.recordActivity()
                        switch frame {
                        case .binary(let data):
                            guard let self else { return }
                            guard !self.usesPagedHistory || self.hasPagedCheckpoint else {
                                throw URLError(.badServerResponse)
                            }
                            if !self.usesPagedHistory {
                                // SSH can deliver attach output before the hello
                                // response announces its grid. Keep reading control
                                // frames without parsing that replay at phone width.
                                if self.ownershipTransportMode == .webControl, self.authoritativeGrid == nil {
                                    guard data.count <= 16 * 1024 * 1024 - initialReplay.count else {
                                        throw URLError(.dataLengthExceedsMaximum)
                                    }
                                    initialReplay.append(data)
                                    continue
                                }
                                guard try await self.receiveNonPagedOutput(data, generation: generation, transport: ws) else { return }
                                self.streamCursor.advance(bytes: data.count)
                            } else {
                                #if DEBUG && GRAFTTY_PAGED_HISTORY
                                if let grid = self.snapshotGrid, !self.session.gridMatches(columns: grid.cols, rows: grid.rows), self.diagnosticPagedGridMismatches.count < 32 {
                                    self.diagnosticPagedGridMismatches.append("source=\(grid.cols)x\(grid.rows) native=\(self.gridTraceLabel(self.nativeGrid)) owner=\(self.isOwner) bytes=\(data.count)")
                                }
                                #endif
                                if self.paging?.status == .requiresRecovery {
                                    try await self.drainOutput()
                                    guard self.isCurrentTransport(generation) else { return }
                                    await self.waitForParserBacklog()
                                    guard self.isCurrentTransport(generation) else { return }
                                    let elapsed = try await self.measureOutputFlush {
                                        self.session.receive(data)
                                        self.streamCursor.advance(bytes: data.count)
                                    }
                                    ws.acknowledgeOutputConsumed(bytes: data.count, processingNanoseconds: elapsed)
                                    // Screen switches can preserve scrollbar values.
                                    guard self.isCurrentTransport(generation) else { return }
                                    await self.paging?.viewportDidChange(requestHistory: false)
                                } else {
                                    // Decouple paged PTY parsing backpressure from the receive loop so
                                    // .page, .unavailable, and control frames never stall behind
                                    // up to 1s waitForParserBacklog() pauses.
                                    await self.binaryOutputPump.enqueue(data) { [weak ws] processingNanoseconds in
                                        ws?.acknowledgeOutputConsumed(
                                            bytes: data.count,
                                            processingNanoseconds: processingNanoseconds
                                        )
                                    }
                                }
                            }
                        case .paged(let event):
                            guard self?.usesPagedHistory == true else { throw URLError(.badServerResponse) }
                            try await handlePaging(event)
                        case .rawPaged(let raw):
                            guard self?.usesPagedHistory == true else { throw URLError(.badServerResponse) }
                            try await handlePaging(try raw.decodeEvent())
                        case .text(let text):
                            if self?.usesPagedHistory == true,
                               let envelope = try? PagedTerminalEnvelope.parse(text), let event = envelope.event {
                                try await handlePaging(event)
                            } else {
                                guard let self,
                                      try await self.receiveTextFrame(text, generation: generation) else { return }
                                if !initialReplay.isEmpty, self.authoritativeGrid != nil {
                                    guard try await self.receiveNonPagedOutput(initialReplay, generation: generation, transport: ws) else { return }
                                    self.streamCursor.advance(bytes: initialReplay.count)
                                    initialReplay.removeAll()
                                }
                            }
                        }
                    }
                } catch is CancellationError {
                    return
                } catch {
                    // As above, a cancellation-insensitive receive can fail
                    // after a newer transport is already live. In particular,
                    // stale process EOF must not end the resumed client.
                    guard let self, self.isCurrentTransport(generation) else { return }
                    guard self.handleTransportFailure(error) else { return }
                }
            }
        }
    }

    /// Returns true when this pane should retry through the usual backoff.
    private func handleTransportFailure(_ error: any Error) -> Bool {
        resetImagePaste()
        resetTerminalWrites()
        resetVisibilitySend()
        binaryOutputPump.reset()
        NSLog("Graftty terminal channel failed: %@", String(describing: error))
        let timedOut = error as? PagedTerminalCoordinator.RestoreError == .timedOut
        if timedOut {
            pendingResumeCursor = nil
            streamCursor.reset()
        }
        if pendingResumeCursor == nil {
            stopHistoryPaging()
        } else {
            paging?.suspendForFastResume()
        }
        // Replay failures can leave the SSH channel itself open.
        // Release it before backoff, including any cached ready task,
        // so retries cannot strand owners or write to the old channel.
        ws?.close()
        let reportedExit = ws?.reportedExitStatus
        ws = nil
        wsReadyTask = nil
        ownershipTransportMode = .pending
        ownershipSnapshot = nil
        clearPendingInput()
        if case TerminalSessionClient.ClientError.sessionEnded(let status) = error {
            terminalExitStatus = status
        } else {
            terminalExitStatus = reportedExit
        }
        if terminalExitStatus != nil {
            // Process EOF is final for this pane. Retrying an SSH
            // `zmx attach` here can recreate the exited session
            // before the host's pane snapshot removes it.
            connectionState = .ended
            return false
        }
        if timedOut { replaceTimedOutTerminal() }
        return true
    }

    private func isCurrentTransport(_ generation: UInt64) -> Bool {
        !stopped && transportGeneration == generation
    }

    private func tracePagedEvent(_ event: PagedTerminalEvent) {
        guard let summary = event.traceSummary else { return }
        Self.trace.notice("\(summary, privacy: .public) status=\(String(describing: self.paging?.status), privacy: .public) canvas=\(self.gridTraceLabel(self.snapshotCanvasGrid), privacy: .public) native=\(self.gridTraceLabel(self.nativeGrid), privacy: .public) isOwner=\(self.isOwner)")
    }

    private func gridTraceLabel(_ grid: GridSize?) -> String {
        grid.map { "\($0.cols)x\($0.rows)" } ?? "nil"
    }

    private func waitForParserBacklog() async {
        let gate = outputBacklog
        gate.holdIfPendingBytes(session.pendingOutputByteCount,
            highWater: Self.parserBacklogHighWater)
        await gate.waitUntilClear(timeout: Self.parserBacklogWait)
        // A stale high-water snapshot can race the parser's clear callback.
        // Bound that race to one wait instead of throttling every later frame.
        if session.pendingOutputByteCount <= Self.parserBacklogLowWater {
            gate.setBacklogged(false)
        }
    }

    private func receiveNonPagedOutput(_ data: Data, generation: UInt64, transport ws: WebSocketClient) async throws -> Bool {
        // Wait before the grid steps below, so the parser takes this output at
        // the grid they confirmed rather than one a later resize replaced.
        await waitForParserBacklog()
        guard isCurrentTransport(generation) else { return false }
        try await TerminalRendererWait().run(timeout: rendererTimeout) { [terminalRenderer] in
            try await terminalRenderer?.releaseSourceGrid()
        }
        guard isCurrentTransport(generation) else { return false }
        snapshotGrid = nil
        if let grid = snapshotCanvasGrid {
            // Once per canvas grid, not per output frame: a follower or preview
            // tile streaming output would otherwise persist a log line per chunk.
            if grid != lastTracedLegacyCanvas {
                lastTracedLegacyCanvas = grid
                Self.trace.notice("legacyOutput canvas=\(grid.cols)x\(grid.rows) native=\(self.gridTraceLabel(self.nativeGrid), privacy: .public)")
            }
            // Resize callbacks can precede the parser's resize. Let the renderer
            // confirm native readiness even when the callback grid already matches.
            try await TerminalRendererWait().run(timeout: rendererTimeout) { [terminalRenderer] in
                try await terminalRenderer?.resize(cols: grid.cols, rows: grid.rows)
            }
            guard isCurrentTransport(generation) else { return false }
            installingCheckpointGrid = nil
        }
        let elapsed = try await measureOutputFlush {
            session.receive(terminalReplay.prepare(data))
        }
        ws.acknowledgeOutputConsumed(bytes: data.count, processingNanoseconds: elapsed)
        return isCurrentTransport(generation)
    }

    private func measureOutputFlush(after receiving: () -> Void) async throws -> UInt64? {
        let start = DispatchTime.now().uptimeNanoseconds
        // Submit bytes and account for their cursor in one main-actor turn,
        // before a stream sync can overtake them. Only the fence can park.
        receiving()
        let parsed = try await TerminalRendererWait().run(timeout: rendererTimeout) { [session, rendererOverride] in
            let parsed = await session.flushOutput()
            try Task.checkCancellation()
            try await rendererOverride?.flushOutput()
            return parsed
        }
        guard parsed else { return nil }
        let now = DispatchTime.now().uptimeNanoseconds
        return now > start ? now - start : 1
    }

    private func drainOutput(flush: Bool = false) async throws {
        try await TerminalRendererWait().run(timeout: rendererTimeout) { [binaryOutputPump, terminalRenderer] in
            await binaryOutputPump?.drain()
            try Task.checkCancellation()
            if flush { try await terminalRenderer?.flushOutput() }
        }
    }

    private func receiveTextFrame(_ text: String, generation: UInt64) async throws -> Bool {
        guard let envelope = try? WebControlEnvelope.parse(Data(text.utf8)) else { return true }
        switch envelope {
        case .grid, .ownership:
            // Publishing an observable grid schedules layout independently of
            // the receive loop. Drain queued bytes and finish earlier VT parsing before that resize.
            try await drainOutput(flush: true)
            try Task.checkCancellation()
            guard isCurrentTransport(generation) else { return false }
        default:
            break
        }
        handleControlEnvelope(envelope)
        return true
    }

    /// Outbound writes await this open's hello. A socket that finishes
    /// opening after suspension is closed before any task can use it.
    @MainActor
    @discardableResult
    private func spawnOpenTask(
        generation: UInt64
    ) -> Task<WebSocketClient?, Never> {
        resetImagePaste()
        let factory = webSocketFactory
        let task: Task<WebSocketClient?, Never> = Task { @MainActor [weak self] in
            await withCheckedContinuation { continuation in
                guard let self, self.isCurrentTransport(generation), !Task.isCancelled,
                      self.requiresInitialPhysicalViewport, self.role != .preview,
                      !self.hasInitialPhysicalViewport, self.seededInitialViewport == nil else {
                    continuation.resume()
                    return
                }
                self.initialViewportWaiter = continuation
            }
            guard !Task.isCancelled,
                  let attach = self?.prepareAttachOptions(generation: generation) else { return nil }
            do {
                let client = try await factory(attach.options)
                guard let installed = self?.installSocket(
                    client,
                    generation: generation,
                    clientID: client.didBundleHello ? attach.clientID : nil
                ) else {
                    client.close()
                    return nil
                }
                if client.supportsWebControlTextFrames && !client.didBundleHello {
                    await client.sendHello(
                        clientID: installed.clientID,
                        kind: .ios,
                        role: installed.preview ? .preview : .interactive,
                        visible: !installed.preview && installed.visibility == .visible,
                        cols: Int(installed.grid.cols),
                        rows: Int(installed.grid.rows)
                    )
                    if let postHelloVisibility = self?.currentVisibility,
                       self?.isCurrentTransport(generation) == true,
                       postHelloVisibility != .visible {
                        await client.sendVisibility(postHelloVisibility)
                    }
                } else if client.supportsWebControlTextFrames,
                          let updatedVisibility = self?.currentVisibility,
                          self?.isCurrentTransport(generation) == true,
                          updatedVisibility != attach.visibility {
                    // Visibility changed while the single-RTT attach was in flight.
                    await client.sendVisibility(updatedVisibility)
                }
                guard self?.isCurrentTransport(generation) == true, !Task.isCancelled else { return nil }
                return client
            } catch {
                return nil
            }
        }
        wsReadyTask = task
        return task
    }

    private func prepareAttachOptions(
        generation: UInt64
    ) -> (options: AttachOptions, clientID: DisplayClientID, visibility: TerminalVisibility)? {
        guard isCurrentTransport(generation) else { return nil }
        let grid = helloGrid()
        let newDisplayClientID = Self.makeDisplayClientID()
        let preview = role == .preview
        let visibility = currentVisibility
        let resumeCursor = pendingResumeCursor
        let hello = TerminalAttachHello(
            clientID: newDisplayClientID,
            kind: .ios,
            role: preview ? .preview : .interactive,
            visible: !preview && visibility == .visible,
            cols: grid.cols,
            rows: grid.rows
        )
        let options = AttachOptions(
            initialGrid: try? DisplayGrid(cols: grid.cols, rows: grid.rows),
            hello: hello,
            visibility: visibility,
            resume: resumeCursor
        )
        return (options, newDisplayClientID, visibility)
    }

    private func helloGrid() -> (cols: UInt16, rows: UInt16) {
        if let viewport = lastIOSViewport {
            return viewport
        }
        if let seeded = seededInitialViewport {
            return seeded
        }
        if let grid = authoritativeGrid {
            return (grid.cols, grid.rows)
        }
        return (DisplayGrid.daemonFallback.cols, DisplayGrid.daemonFallback.rows)
    }

    private func installSocket(
        _ client: WebSocketClient,
        generation: UInt64,
        clientID: DisplayClientID? = nil
    ) -> (clientID: DisplayClientID, preview: Bool, grid: (cols: UInt16, rows: UInt16), visibility: TerminalVisibility)? {
        guard isCurrentTransport(generation), !Task.isCancelled else { return nil }
        displayClientID = clientID ?? Self.makeDisplayClientID()
        ownershipSnapshot = nil
        legacyServerGrid = nil
        legacyEngaged = false
        clearPendingInput()
        ownershipTransportMode = client.supportsWebControlTextFrames ? .webControl : .legacy
        terminalReplay.transportDidOpen()
        usesPagedHistory = client.supportsPagedHistory
        if !client.supportsPagedHistory {
            pendingResumeCursor = nil
            paging?.disconnect()
        }
        paging?.setMaxInFlightPages(client.supportsPipelinedPaging ? 2 : 1)
        hasPagedCheckpoint = false
        ws = client
        return (displayClientID, role == .preview, helloGrid(), currentVisibility)
    }

    @MainActor
    private func startPaceWatchdog() {
        paceWatchdogTask?.cancel()
        paceWatchdogTask = Task { @MainActor [weak self] in
            while self?.stopped == false, self?.renderPace == .full,
                  let clock = self?.clock, let lastActivityAt = self?.lastActivityAt {
                let elapsed = clock.now.timeIntervalSince(lastActivityAt)
                let remaining = Self.renderPaceQuietDelay - elapsed
                if remaining <= 0 {
                    self?.renderPace = .reduced(
                        interval: Self.reducedRenderPaceInterval
                    )
                    return
                }
                do {
                    try await clock.sleep(for: remaining)
                } catch {
                    return
                }
            }
        }
    }

    @MainActor
    private func recordActivity() {
        lastActivityAt = clock.now
        if renderPace != .full {
            renderPace = .full
            startPaceWatchdog()
        }
    }

    public func wakeRenderer() {
        recordActivity()
    }

    @MainActor
    /// Returns false when the input goes nowhere.
    @discardableResult
    private func sendInput(_ data: Data) -> Bool {
        guard role != .preview else { return false }
        let mustWait = imagePasteID != nil || ownershipTransportMode == .webControl
            && (!isOwner || awaitingOwnerViewport || ownerTransitionResizePending)
        // IOS-4.85: a keyboard can commit its last word after the terminal is hidden.
        // Behind a write in progress it would wait too, and leave after the terminal shows again.
        if currentVisibility == .hidden, mustWait || terminalWriteTask != nil { return false }
        if let id = imagePasteID {
            guard imagePasteInput.queue(data, replacingOverflow: false) else {
                finishImagePaste(id: id, error: "\(imagePasteNoun) paste was cancelled because too much input was queued. Queued input was discarded.")
                return false
            }
            recordActivity()
            return true
        }
        switch ownershipTransportMode {
        case .webControl where isOwner:
            recordActivity()
            if awaitingOwnerViewport || ownerTransitionResizePending {
                _ = pendingInput.queue(data)
            } else {
                sendBinary(data)
            }
        case .webControl:
            queueInputAndRequestTakeover(data)
        case .legacy:
            noteLegacyEngagement()
            recordActivity()
            sendBinary(data)
        case .pending:
            return false
        }
        return true
    }

    /// IOS-6.4: send literal LF, bypassing the IOS-6.3 translation.
    public func insertNewline() {
        sendInput(Self.lf)
    }

    /// Send a Return/Enter submit keystroke. PTYs conventionally receive
    /// CR for Return; this is distinct from inserting a literal LF.
    public func submitReturn() {
        sendInput(Self.cr)
    }

    /// Send text from the iOS software keyboard as ordinary PTY input
    /// bytes. This deliberately bypasses libghostty's `sendText` path,
    /// which treats committed text like paste input and can emit
    /// bracketed-paste wrappers (`ESC [ 200 ~` / `ESC [ 201 ~`) around
    /// normal typing.
    public func sendSoftwareKeyboardText(_ text: String) {
        guard !text.isEmpty else { return }
        if text == "\n" || text == "\r" {
            submitReturn()
            return
        }
        // A text replacement can commit several lines at once. A raw CR
        // would submit the preceding line in Codex. Check bytes so CRLF
        // (one Swift Character) is covered too.
        if text.utf8.contains(0x0D) {
            sendPaste(text)
            return
        }
        sendInput(Data(text.utf8))
    }

    /// Send one terminal control byte without applying committed-text Return
    /// normalization. Physical Ctrl+letter corrections use this path so
    /// Ctrl+J remains LF instead of becoming CR.
    public func sendControlByte(_ byte: UInt8, pasteboard: UIPasteboard? = nil) {
        let pasteboard = pasteboard ?? imagePasteboard
        if byte == 0x16, pasteboard.hasImages {
            pasteFromClipboard(pasteboard)
            return
        }
        sendInput(Data([byte]))
    }

    /// IOS-11.9: send clipboard text as a single bracketed-paste frame.
    /// Committed software Return normalization does not apply here; the
    /// payload's line endings are part of the paste's meaning.
    /// Returns false when nothing was sent.
    @discardableResult
    public func sendPaste(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        var payload = Data("\u{1B}[200~".utf8)
        let content = text.replacingOccurrences(of: "\u{1B}[200~", with: "")
            .replacingOccurrences(of: "\u{1B}[201~", with: "")
        for scalar in content.unicodeScalars {
            switch scalar.value {
            case 9, 10, 13, 32...126, 160...: payload.append(contentsOf: scalar.utf8)
            default: continue
            }
        }
        payload.append(Data("\u{1B}[201~".utf8))
        return sendInput(payload)
    }

    /// Returns false for an empty clipboard or a paste that is refused.
    @discardableResult
    public func pasteFromClipboard(_ pasteboard: UIPasteboard = .general) -> Bool {
        if pasteboard.hasImages {
            guard canStartImagePaste() else { return false }
            guard let image = pasteboard.image,
                  image.size.width * image.scale <= 16_384,
                  image.size.height * image.scale <= 16_384,
                  image.size.width * image.size.height * image.scale * image.scale <= 40_000_000 else {
                imagePasteError = "This clipboard image could not be prepared for pasting."
                return false
            }
            return startImagePaste {
                await Task.detached(priority: .userInitiated) { image.pngData() }.value
            }
        }
        return sendPaste(pasteboard.string ?? "")
    }

    public func sendImagePaste(_ data: Data) {
        guard canStartImagePaste() else { return }
        guard !data.isEmpty, data.count <= ImagePasteMessage.maxImageBytes else {
            imagePasteError = "Clipboard images must be no larger than 10 MB as PNG."
            return
        }
        startImagePaste { data }
    }

    /// IOS-11.34: files a paste or drop saved on this device, sent to the
    /// pane's host one after another. The host saves each where the shell
    /// can read it and types its path; the device copy is removed once its
    /// bytes are read. Typing waits behind the whole batch, as it waits
    /// behind an image paste. IOS-11.35: a host without file uploads or a
    /// file over the limit stops the batch before anything is sent.
    /// Returns false when the files are refused.
    @discardableResult
    public func sendFilePaste(_ files: [URL]) -> Bool {
        guard let first = files.first else { return false }
        func refuse(_ error: String?) -> Bool {
            Self.discardFiles(files)
            if let error { imagePasteError = error }
            return false
        }
        guard role != .preview, !stopped, wsReadyTask != nil else { return refuse(nil) }
        // IOS-4.85: a drop can finish loading after the terminal is hidden.
        guard currentVisibility != .hidden else { return refuse(Self.pasteAfterLeaving) }
        guard imagePasteID == nil else {
            return refuse("Wait for the current paste to finish before pasting files.")
        }
        guard supportsFilePaste else {
            return refuse("File paste requires an updated Graftty host running this pane locally.")
        }
        let tooLarge = files.contains { file in
            ((try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) > ImagePasteMessage.maxImageBytes
        }
        guard !tooLarge else { return refuse("Files must be no larger than 10 MB to paste.") }
        imagePasteError = nil
        pendingFileUploads = Array(files.dropFirst())
        return startFileUpload(first)
    }

    @discardableResult
    private func startFileUpload(_ file: URL) -> Bool {
        startImagePaste(fileName: TerminalFileStaging.originalName(of: file)) {
            await Task.detached(priority: .userInitiated) {
                defer { try? FileManager.default.removeItem(at: file) }
                return try? Data(contentsOf: file)
            }.value
        }
    }

    /// Removes files a paste or drop saved on this device.
    public nonisolated static func discardFiles(_ files: [URL]) {
        for file in files { try? FileManager.default.removeItem(at: file) }
    }

    private nonisolated static let pasteAfterLeaving = "Nothing was pasted because you left the terminal."

    private func canStartImagePaste() -> Bool {
        guard role != .preview, !stopped, imagePasteID == nil else { return false }
        guard currentVisibility != .hidden else {
            imagePasteError = Self.pasteAfterLeaving
            return false
        }
        guard isLinuxHost ? supportsFilePaste : supportsImagePaste else {
            imagePasteError = isLinuxHost
                ? "Image paste requires a Linux runner with file uploads and a pane that can read the runner’s files."
                : "Image paste requires an updated Graftty host running this pane locally."
            return false
        }
        imagePasteError = nil
        return true
    }

    @discardableResult
    private func startImagePaste(fileName: String? = nil, prepare: @escaping @Sendable () async -> Data?) -> Bool {
        guard let ready = wsReadyTask else { return false }
        let id = UUID()
        let generation = transportGeneration
        let writeGeneration = terminalWriteGeneration
        let noun = fileName == nil ? "Image" : "File"
        let uploadName = fileName ?? (isLinuxHost ? ImagePasteMessage.clipboardFileName : nil)
        imagePasteID = id
        pasteDelivery = .uploading
        imagePasteIsFile = fileName != nil
        imagePasteProgress = 0
        recordActivity()
        if !isOwner { requestTakeControl() }
        imagePasteTimeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            guard let self, self.imagePasteID == id else { return }
            self.finishImagePaste(id: id, error: "\(noun) paste was not confirmed. Check the prompt before trying again.")
        }
        imagePasteTask = Task { @MainActor [weak self] in
            let prepared = await prepare()
            @MainActor func isCurrent() -> Bool {
                self?.imagePasteID == id
                    && self?.isCurrentWrite(transport: generation, writeGeneration: writeGeneration) == true
            }
            guard isCurrent() else { return }
            guard let data = prepared else {
                self?.finishImagePaste(id: id, error: fileName == nil
                    ? "This clipboard image could not be prepared for pasting."
                    : "\(fileName ?? "This file") could not be read for pasting.")
                return
            }
            guard !data.isEmpty, data.count <= ImagePasteMessage.maxImageBytes else {
                let error = if let fileName {
                    data.isEmpty ? "\(fileName) is empty, so there is nothing to paste."
                        : "Files must be no larger than 10 MB to paste."
                } else {
                    "Clipboard images must be no larger than 10 MB as PNG."
                }
                self?.finishImagePaste(id: id, error: error)
                return
            }
            let ws = await ready.value
            guard isCurrent() else { return }
            guard let ws else {
                self?.finishImagePaste(id: id, error: "\(noun) paste was interrupted. Check the connection.")
                return
            }
            do {
                // Wait for ownership and its physical viewport before uploading.
                @MainActor func hasOwnerViewport() -> Bool {
                    self?.isOwner == true && self?.awaitingOwnerViewport == false
                        && self?.ownerTransitionResizePending == false
                }
                for _ in 0..<100 where !hasOwnerViewport() {
                    guard isCurrent() else { throw CancellationError() }
                    try await Task.sleep(for: .milliseconds(20))
                }
                guard isCurrent(), hasOwnerViewport() else {
                    throw URLError(.noPermissionsToReadFile)
                }
                // The paste barrier already holds subsequent typing. Finish
                // input accepted before that barrier before starting the upload.
                // This also includes the promotion resize and its queued input.
                let epoch = self?.ownershipSnapshot?.epoch
                self?.imagePasteEpoch = epoch
                if let precedingWrites = self?.terminalWriteTask { await precedingWrites.value }
                @MainActor func send(_ message: ImagePasteMessage) async throws {
                    guard isCurrent(), self?.isOwner == true,
                          self?.ownershipSnapshot?.epoch == epoch else { throw CancellationError() }
                    try await ws.send(.text(WebControlEnvelope.imagePaste(message).encoded()))
                }
                try await send(.begin(id: id, byteCount: data.count, fileName: uploadName))
                for offset in stride(from: 0, to: data.count, by: ImagePasteMessage.chunkSize) {
                    let end = min(offset + ImagePasteMessage.chunkSize, data.count)
                    try await send(.chunk(id: id, offset: offset, data: data.subdata(in: offset..<end)))
                    if isCurrent() { self?.imagePasteProgress = Double(end) / Double(data.count) }
                }
                if isCurrent() { self?.pasteDelivery = .sent }
                try await send(.commit(id: id))
            } catch {
                // A host acknowledgement can arrive before send(commit)
                // resumes. Once queued input is flushing, that acknowledgement
                // owns completion even if the earlier send reports an error.
                guard self?.imagePasteID == id, self?.imagePasteInputTask == nil else { return }
                self?.finishImagePaste(id: id, error: "\(noun) paste was interrupted. Check the connection and pane control.")
            }
        }
        return true
    }

    private func finishImagePaste(id: UUID, error: String?) {
        guard imagePasteID == id else { return }
        if error == nil {
            guard imagePasteInputTask == nil else { return }
            imagePasteTimeout?.cancel()
            imagePasteTimeout = nil
            // The next file goes before held typing, so every path lands
            // ahead of what the user typed while the batch uploaded.
            if !pendingFileUploads.isEmpty {
                imagePasteTask?.cancel()
                imagePasteTask = nil
                imagePasteID = nil
                startFileUpload(pendingFileUploads.removeFirst())
                return
            }
        }
        if error == nil, !imagePasteInput.frames.isEmpty, let ready = wsReadyTask {
            let generation = transportGeneration
            let writeGeneration = terminalWriteGeneration
            let epoch = imagePasteEpoch
            imagePasteInputTask = Task { @MainActor [weak self] in
                @MainActor func isCurrent() -> Bool {
                    self?.imagePasteID == id && self?.isOwner == true && self?.ownershipSnapshot?.epoch == epoch
                        && self?.isCurrentWrite(transport: generation, writeGeneration: writeGeneration) == true
                }
                do {
                    guard let ws = await ready.value, isCurrent() else { throw CancellationError() }
                    // Keep the paste barrier active through delivery. Input arriving
                    // while a write suspends joins the next batch in this loop.
                    while isCurrent(), let frames = self?.imagePasteInput.drain(), !frames.isEmpty {
                        let dropped = self?.droppedInputCount
                        for frame in frames where self?.droppedInputCount == dropped {
                            guard isCurrent() else { throw CancellationError() }
                            try await ws.send(.binary(frame))
                        }
                    }
                    guard isCurrent() else { throw CancellationError() }
                    self?.completeImagePaste(id: id, error: nil)
                } catch {
                    self?.completeImagePaste(id: id, error: "Queued input was discarded because the connection or pane control changed. Check the prompt before continuing.")
                }
            }
            return
        }
        let message = error.map {
            imagePasteInput.frames.isEmpty && imagePasteInputTask == nil ? $0 : "\($0) Queued input was discarded."
        }
        completeImagePaste(id: id, error: message)
    }

    private func completeImagePaste(id: UUID, error: String?) {
        guard imagePasteID == id else { return }
        if error != nil, let ready = wsReadyTask {
            let generation = transportGeneration
            let writeGeneration = terminalWriteGeneration
            Task { @MainActor [weak self] in
                guard let ws = await ready.value,
                      self?.isCurrentWrite(transport: generation, writeGeneration: writeGeneration) == true else { return }
                try? await ws.send(.text(WebControlEnvelope.imagePaste(.cancel(id: id)).encoded()))
            }
        }
        imagePasteID = nil
        imagePasteEpoch = nil
        imagePasteInput.clear()
        imagePasteProgress = nil
        imagePasteIsFile = false
        Self.discardFiles(pendingFileUploads)
        pendingFileUploads = []
        // A notice raised while this paste ran, such as a refused file
        // paste, outlasts the paste's success; the overlay hid it meanwhile.
        if let error { imagePasteError = error }
        imagePasteTask?.cancel()
        imagePasteTask = nil
        imagePasteInputTask?.cancel()
        imagePasteInputTask = nil
        imagePasteTimeout?.cancel()
        imagePasteTimeout = nil
    }

    private func resetImagePaste() {
        supportsImagePaste = false
        supportsFilePaste = false
        if let id = imagePasteID {
            finishImagePaste(id: id, error: "The connection closed before the \(imagePasteNoun.lowercased()) paste was confirmed. Check the prompt before trying again.")
        }
    }

    public func deleteBackward() {
        sendInput(Data([0x7F]))
    }

    public func sendEscape() {
        sendInput(Data([0x1B]))
    }

    public func sendTab(shift: Bool = false) {
        sendInput(TerminalTrayKey.tab.data(shift: shift))
    }

    public func sendArrow(_ direction: ArrowDirection, shift: Bool = false) {
        let key: TerminalTrayKey
        switch direction {
        case .up:
            key = .up
        case .down:
            key = .down
        case .left:
            key = .left
        case .right:
            key = .right
        }
        sendInput(key.data(shift: shift))
    }

    public func sendControl(_ character: ControlCharacter) {
        let byte: UInt8
        switch character {
        case .c:
            byte = 0x03
        case .d:
            byte = 0x04
        }
        sendControlByte(byte)
    }

    isolated deinit { suspend(preserveForFastResume: false) }

    public func setVisibility(_ visibility: TerminalVisibility) {
        let effective: TerminalVisibility = role == .preview && visibility == .visible ? .preview : visibility
        guard currentVisibility != effective else { return }
        currentVisibility = effective
        if effective == .hidden { dropUnsentInput() }
        reportVisibility(effective)
        guard effective == .visible else { return }
        shownAt = clock.now
        sendOwedResize()
        // After the report, because the request waits for it.
        if case .awaitingTerminal = pendingInput.takeover {
            pendingInput.takeover = nil
            requestTakeControl()
        }
    }

    /// IOS-4.85: input that waits while the terminal is hidden could answer a
    /// prompt that the person has not seen. Input being written has left.
    private func dropUnsentInput() {
        droppedInputCount += 1
        pendingInput.dropFrames()
        terminalWrites.removeAll { if case .frames = $0 { true } else { false } }
        guard let id = imagePasteID else { return }
        let count = pendingFileUploads.count
        switch pasteDelivery {
        case .uploading:
            finishImagePaste(id: id, error: "\(imagePasteNoun) paste was cancelled because you left the terminal.")
            return
        case .sent: pasteDelivery = .sentThenHidden(droppedFiles: count)
        case .sentThenHidden(let dropped): pasteDelivery = .sentThenHidden(droppedFiles: dropped + count)
        }
        imagePasteInput.clear()
        guard count > 0 else { return }
        Self.discardFiles(pendingFileUploads)
        pendingFileUploads = []
        imagePasteError = Self.filesNotPasted(count)
    }

    private nonisolated static func filesNotPasted(_ count: Int) -> String {
        "\(count) \(count == 1 ? "file was" : "files were") not pasted because you left the terminal."
    }

    /// The host's answer to a paste. A paste refused after its terminal was
    /// hidden counts with the files dropped behind it.
    private func finishImagePaste(id: UUID, hostError: String?) {
        guard hostError != nil, imagePasteID == id, case .sentThenHidden(let dropped) = pasteDelivery else {
            finishImagePaste(id: id, error: hostError)
            return
        }
        finishImagePaste(id: id, error: imagePasteIsFile ? Self.filesNotPasted(dropped + 1)
            : "The image was not pasted because you left the terminal.")
    }

    private func reportVisibility(_ visibility: TerminalVisibility) {
        guard !stopped, ws != nil else { return }
        pendingVisibilityToSend = visibility
        guard visibilitySendTask == nil else { return }
        let generation = transportGeneration
        visibilitySendTask = Task { @MainActor [weak self] in
            defer { self?.finishVisibilitySend(generation: generation) }
            while let (next, ws) = self?.takePendingVisibility(generation: generation) {
                await ws.sendVisibility(next)
            }
        }
    }

    private func takePendingVisibility(generation: UInt64) -> (TerminalVisibility, WebSocketClient)? {
        guard isCurrentTransport(generation), !Task.isCancelled,
              let next = pendingVisibilityToSend, let ws else { return nil }
        pendingVisibilityToSend = nil
        return (next, ws)
    }

    private func resetVisibilitySend() {
        visibilitySendTask?.cancel()
        visibilitySendTask = nil
        pendingVisibilityToSend = nil
    }

    private func finishVisibilitySend(generation: UInt64) {
        guard !Task.isCancelled, isCurrentTransport(generation) else { return }
        visibilitySendTask = nil
    }

    public var hasPendingPauseFlush: Bool { pendingPauseFlush != nil }

    public func waitForPendingPauseFlush(timeout: Duration = defaultPauseFlushTimeout) async {
        guard let pending = pendingPauseFlush else { return }
        await pending.wait(timeout)
        if pendingPauseFlush?.id == pending.id {
            pendingPauseFlush = nil
        }
    }

    public func suspendAndFlush(timeout: Duration = defaultPauseFlushTimeout) async {
        suspend()
        await waitForPendingPauseFlush(timeout: timeout)
    }

    public func stop() {
        pendingPauseFlush = nil
        pendingResumeCursor = nil
        streamCursor.reset()
        suspend(preserveForFastResume: false)
    }

    /// Close authenticated transport without releasing `session`. Preserves
    /// the current stream cursor and loaded scrollback so brief background →
    /// foreground transitions fast-resume with only missed delta bytes instead
    /// of wiping scrollback and re-downloading a full checkpoint.
    public func suspend() {
        suspend(preserveForFastResume: true)
    }

    private func suspend(preserveForFastResume: Bool) {
        guard !stopped else { return }
        stopped = true
        pendingPauseFlush = nil
        // A cancelled import can still commit natively. Replaying the same
        // page ordinal on fast resume would duplicate scrollback.
        if paging?.hasPendingRendererOperation == true { streamCursor.reset() }
        if preserveForFastResume, let cursor = streamCursor.current, !binaryOutputPump.hasUnappliedPreSyncOutput {
            pendingResumeCursor = cursor
            paging?.suspendForFastResume()
        } else {
            pendingResumeCursor = nil
            stopHistoryPaging()
        }
        resetImagePaste()
        resetTerminalWrites()
        resetVisibilitySend()
        binaryOutputPump.reset()
        transportGeneration &+= 1
        receiveTask?.cancel()
        receiveTask = nil
        wsReadyTask?.cancel()
        wsReadyTask = nil
        resumeInitialViewportWaiter()
        paceWatchdogTask?.cancel()
        paceWatchdogTask = nil
        renderPace = .reduced(interval: Self.reducedRenderPaceInterval)
        clearPendingInput()
        if let activeWS = ws {
            ws = nil
            if preserveForFastResume, activeWS.supportsWebControlTextFrames {
                if let flushing = activeWS as? any PauseFlushingWebSocketClient {
                    pendingPauseFlush = (UUID(), flushing.beginCloseAfterPause())
                } else {
                    activeWS.closeAfterPause()
                }
            } else {
                activeWS.close()
            }
            if let status = activeWS.reportedExitStatus {
                terminalExitStatus = status
                connectionState = .ended
            }
        }
        ownershipTransportMode = .pending
        ownershipSnapshot = nil
    }

    private func finishPagingEvent(_ event: PagedTerminalEvent, appliedGrid: DisplayGrid?, generation: UInt64) {
        self.tracePagedEvent(event)
        guard self.isCurrentTransport(generation) else { return }
        if case .checkpoint(let checkpoint) = event, appliedGrid != nil {
            self.pendingResumeCursor = nil
            self.hasPagedCheckpoint = true
            self.binaryOutputPump.noteCursorSync()
            self.streamCursor.recordCheckpoint(incarnation: checkpoint.incarnation)
            self.didFastResumeForTesting = false
            self.terminalReplay.snapshotDidInstall()
        }
        if let appliedGrid {
            self.snapshotGrid = GridSize(cols: appliedGrid.cols, rows: appliedGrid.rows)
        }
        self.installingCheckpointGrid = nil
    }

    public func historyViewportDidChange(requestHistory: Bool = true) async {
        guard !stopped, usesPagedHistory, hasPagedCheckpoint, role != .preview else { return }
        await paging?.viewportDidChange(requestHistory: requestHistory)
    }

    private func stopHistoryPaging() {
        paging?.disconnect()
        usesPagedHistory = false
        hasPagedCheckpoint = false
        installingCheckpointGrid = nil
    }

    public func resume() {
        // Process EOF is terminal, not a transport interruption. In
        // particular, retained preview clients must not reattach an exited
        // zmx session merely because a background/foreground cycle calls
        // suspendAll()/resumeAll().
        guard stopped, connectionState != .ended else { return }
        pendingPauseFlush = nil
        stopped = false
        startTransport()
    }

    public func forceReconnectNow() {
        guard !stopped, connectionState != .ended else { return }
        wsReadyTask?.cancel()
        wsReadyTask = nil
        resumeInitialViewportWaiter()
        ws?.close()
        // Closing first seals the channel against a racing SSH exit report.
        let reportedExit = ws?.reportedExitStatus
        ws = nil
        if let reportedExit {
            terminalExitStatus = reportedExit
            connectionState = .ended
            stop()
            return
        }
        ownershipTransportMode = .pending
        ownershipSnapshot = nil
        clearPendingInput()
        receiveTask?.cancel()
        receiveTask = nil
        self.start()
    }

    public func takeControl() {
        guard canTakeControl else { return }
        requestTakeControl()
    }

    private func queueInputAndRequestTakeover(_ data: Data) {
        recordActivity()
        guard pendingInput.queue(data) else { return }
        requestTakeControl()
    }

    private func requestTakeControl() {
        guard pendingInput.takeover == nil, !stopped, !isOwner else { return }
        guard let epoch = ownershipSnapshot?.epoch else {
            pendingInput.takeover = .awaitingSnapshot
            return
        }
        let generation = transportGeneration
        let writeGeneration = terminalWriteGeneration
        // IOS-4.40: while a follower canvas is active the native grid is the
        // leader's, and the last memoized viewport predates the canvas (on
        // device it was a 31x10 pre-layout placeholder that briefly shrank
        // the PTY to ten rows). Claim at the canvas grid so the claim itself
        // never resizes; the confirmed physical viewport (IOS-4.32) carries
        // the owner's real grid afterwards.
        let grid: (cols: UInt16, rows: UInt16)
        if let canvas = snapshotCanvasGrid {
            grid = (canvas.cols, canvas.rows)
        } else {
            grid = helloGrid()
        }
        pendingInput.takeover = .requested(baseEpoch: epoch)
        let ready = wsReadyTask
        let clientID = displayClientID
        Task { @MainActor [weak self] in
            let ws = await ready?.value
            // AGENT-6.534: the host refuses control to a device that it thinks shows no terminal.
            while let report = self?.visibilitySendTask { await report.value }
            guard let ws, ws.supportsWebControlTextFrames,
                  self?.isCurrentWrite(transport: generation, writeGeneration: writeGeneration) == true,
                  self?.isOwner == false, case .requested(let currentEpoch) = self?.pendingInput.takeover,
                  currentEpoch == epoch else { return }
            guard self?.currentVisibility == .visible else {
                self?.pendingInput.takeover = .awaitingTerminal(baseEpoch: currentEpoch)
                return
            }
            await ws.takeControl(clientID: clientID, kind: .ios, cols: Int(grid.cols), rows: Int(grid.rows))
        }
    }

    private func clearPendingInput() {
        pendingInput.clear()
        awaitingOwnerViewport = false
        cancelCoalescedOwnerResize()
    }

    /// IOS-4.39: a software keyboard animating in, or a rotation, delivers a
    /// burst of viewport ticks (observed: six grids inside 130 ms). Each one
    /// forwarded verbatim is a daemon PTY resize, a SIGWINCH, and a TUI
    /// repaint on every display. Park the latest grid and send it once the
    /// burst goes quiet; a newer tick restarts the window.
    private func scheduleCoalescedOwnerResize(cols: UInt16, rows: UInt16, pixels: TerminalPixelSize, epoch: UInt64) {
        pendingOwnerResize = (cols, rows, pixels, epoch)
        ownerResizeCoalescer?.cancel()
        let window = hostHasSize(epoch: epoch) && clock.now.timeIntervalSince(shownAt) < Self.showingPeriod
            ? Self.ownerResizeQuietWindowAfterShowing : Self.ownerResizeQuietWindow
        ownerResizeCoalescer = Task { @MainActor [weak self] in
            guard let self else { return }
            do { try await self.clock.sleep(for: window) } catch { return }
            guard !Task.isCancelled, let pending = self.pendingOwnerResize else { return }
            self.pendingOwnerResize = nil
            self.ownerResizeCoalescer = nil
            let carriesInput = self.ownerTransitionResizePending
            self.ownerTransitionResizePending = false
            guard !self.stopped, self.isOwner, self.ownershipSnapshot?.epoch == pending.epoch else { return }
            let frames = carriesInput ? self.pendingInput.drain() : []
            if frames.isEmpty {
                self.sendOwnerResizeToServer(cols: pending.cols, rows: pending.rows, pixels: pending.pixels, epoch: pending.epoch)
            } else {
                self.sendOwnerResizeThenFrames(
                    cols: pending.cols, rows: pending.rows, pixels: pending.pixels, epoch: pending.epoch, frames: frames
                )
            }
        }
    }

    /// Whether the host got a size from this device in this term of control.
    private func hostHasSize(epoch: UInt64) -> Bool {
        sentOwnerResize?.client == displayClientID && sentOwnerResize?.epoch == epoch
    }

    private func cancelCoalescedOwnerResize() {
        ownerResizeCoalescer?.cancel()
        ownerResizeCoalescer = nil
        pendingOwnerResize = nil
        ownerTransitionResizePending = false
        owesResize = false
    }

    private func sendOwedResize() {
        guard owesResize, let viewport = lastIOSViewport else { return }
        owesResize = false
        guard ownershipTransportMode != .legacy else {
            sendLegacyResizeToServer(cols: viewport.cols, rows: viewport.rows)
            return
        }
        guard isOwner, let epoch = ownershipSnapshot?.epoch else { return }
        // IOS-4.86: control came while the terminal was hidden, so its first size still goes before input.
        if !hostHasSize(epoch: epoch) { ownerTransitionResizePending = true }
        scheduleCoalescedOwnerResize(cols: viewport.cols, rows: viewport.rows, pixels: lastIOSViewportPixels, epoch: epoch)
    }

    /// The last check before a resize leaves, because the terminal can be hidden while it waits its turn.
    /// A resize stopped here is owed until the terminal shows.
    private func allowResizeOrOweIt() -> Bool {
        guard currentVisibility == .visible else {
            owesResize = true
            return false
        }
        return true
    }

    private func shouldSend(_ resize: OwnerResize) -> Bool {
        guard allowResizeOrOweIt(), sentOwnerResize != resize else { return false }
        sentOwnerResize = resize
        return true
    }

    private func flushPendingInput() {
        // IOS-4.42: input parked behind the owner-transition resize leaves
        // with it, not with a same-owner snapshot that lands meanwhile.
        guard !ownerTransitionResizePending else { return }
        let frames = pendingInput.drain()
        guard !frames.isEmpty else { return }
        sendBinaryFrames(frames)
    }

    private func sendOwnerResizeToServer(cols: UInt16, rows: UInt16, pixels: TerminalPixelSize, epoch: UInt64) {
        enqueueTerminalWrites([.ownerResize(cols: cols, rows: rows, pixels: pixels, epoch: epoch)])
    }

    /// IOS-4.24 + ordered flush: on owner promotion, send the owner-transition
    /// resize and THEN the queued input on a single task, so the remote PTY
    /// adopts the iOS grid before the queued bytes are written. Two independent
    /// tasks (`sendOwnerResizeToServer` + `flushPendingInput`) have no ordering
    /// guarantee, so the queued keystrokes could otherwise be processed at the
    /// previous owner's grid. The web client (TerminalPane.tsx) sends these in
    /// order on its single thread; this restores the same guarantee on iOS.
    private func flushPendingInputAfterOwnerResize(cols: UInt16, rows: UInt16, pixels: TerminalPixelSize, epoch: UInt64) {
        // IOS-4.41: the confirmed viewport is measured before the software
        // keyboard slides in, so sending it at once produced a grow-then-
        // shrink bounce on the PTY. Park it, and the queued input, behind the
        // same quiet window; the trailing send keeps the resize ahead of the
        // bytes (IOS-4.24) while carrying the settled grid. Input typed in
        // the meantime queues behind it as well (IOS-4.42).
        ownerTransitionResizePending = true
        scheduleCoalescedOwnerResize(cols: cols, rows: rows, pixels: pixels, epoch: epoch)
    }

    private func sendOwnerResizeThenFrames(
        cols: UInt16, rows: UInt16, pixels: TerminalPixelSize, epoch: UInt64, frames: [Data]
    ) {
        // Publish the resize and old input together, before new typing can
        // enqueue behind them. Awaiting only within a separate task lets live
        // keystrokes overtake both when ownerResize suspends.
        enqueueTerminalWrites([
            .ownerResize(cols: cols, rows: rows, pixels: pixels, epoch: epoch), .frames(frames),
        ])
    }

    private func sendLegacyResizeToServer(cols: UInt16, rows: UInt16) {
        enqueueTerminalWrites([.legacyResize(cols: cols, rows: rows)])
    }

    private func sendBinary(_ data: Data) {
        sendBinaryFrames([data])
    }

    private func sendBinaryFrames(_ frames: [Data]) {
        guard !frames.isEmpty else { return }
        enqueueTerminalWrites([.frames(frames)])
    }

    private func resetTerminalWrites() {
        terminalWriteGeneration &+= 1
        terminalWriteTask?.cancel()
        terminalWriteTask = nil
        terminalWrites.removeAll()
    }

    private func enqueueTerminalWrites(_ writes: [TerminalWrite]) {
        guard !stopped, let ready = wsReadyTask else { return }
        terminalWrites.append(contentsOf: writes)
        guard terminalWriteTask == nil else { return }
        let generation = transportGeneration
        let writeGeneration = terminalWriteGeneration
        // A MainActor task per keystroke does not preserve wire order: each
        // async socket send can hop to another executor and suspend. One
        // drain owns all ordinary input until its transport write completes.
        terminalWriteTask = Task { @MainActor [weak self] in
            defer { self?.finishTerminalWrites(generation: writeGeneration) }
            @MainActor func isCurrent() -> Bool {
                self?.isCurrentWrite(transport: generation, writeGeneration: writeGeneration) == true
            }
            guard let ws = await ready.value else { return }
            while isCurrent(), let batch = self?.drainTerminalWrites(), !batch.isEmpty {
                let dropped = self?.droppedInputCount
                for write in batch {
                    guard isCurrent() else { return }
                    switch write {
                    case .frames(let frames):
                        for data in frames where self?.droppedInputCount == dropped {
                            guard isCurrent() else { return }
                            #if DEBUG
                            if (try? await ws.send(.binary(data))) != nil {
                                self?.diagnosticSentInputFrames &+= 1
                                self?.diagnosticSentMouseReports &+= Self.mouseWheelReports(in: data)
                            }
                            #else
                            try? await ws.send(.binary(data))
                            #endif
                        }
                    case let .ownerResize(cols, rows, pixels, epoch):
                        guard ws.supportsWebControlTextFrames, let id = self?.displayClientID,
                              self?.shouldSend(.init(cols: cols, rows: rows, pixels: pixels,
                                                     epoch: epoch, client: id)) == true else { continue }
                        self?.diagnosticOwnerResizeRequests &+= 1
                        await ws.ownerResize(clientID: id, epoch: epoch,
                            cols: Int(cols), rows: Int(rows), pixels: pixels)
                    case let .legacyResize(cols, rows):
                        guard !ws.supportsWebControlTextFrames, self?.allowResizeOrOweIt() == true else { continue }
                        await ws.resize(cols: Int(cols), rows: Int(rows))
                    }
                }
            }
        }
    }

    private func drainTerminalWrites() -> [TerminalWrite] {
        let batch = terminalWrites
        terminalWrites.removeAll()
        return batch
    }

    private func finishTerminalWrites(generation: UInt64) {
        guard terminalWriteGeneration == generation else { return }
        terminalWriteTask = nil
        terminalWrites.removeAll()
    }

    private func isCurrentWrite(transport generation: UInt64, writeGeneration: UInt64) -> Bool {
        !Task.isCancelled && isCurrentTransport(generation) && terminalWriteGeneration == writeGeneration
    }

    internal func handleTextFrame(_ text: String) {
        guard let envelope = try? WebControlEnvelope.parse(Data(text.utf8)) else { return }
        handleControlEnvelope(envelope)
    }

    private func handleControlEnvelope(_ envelope: WebControlEnvelope) {
        switch envelope {
        case .imagePaste(.available):
            supportsImagePaste = true
        case .imagePaste(.fileAvailable):
            supportsFilePaste = true
        case .imagePaste(.result(let id, let error)):
            finishImagePaste(id: id, hostError: error)
        case .imagePaste:
            break
        case let .grid(cols, rows):
            let adoptsLegacyGrid = ownershipSnapshot == nil
                || (ownershipSnapshot?.isOwnerless == true && ownershipSnapshot?.epoch == 0)
            Self.trace.notice("grid \(cols)x\(rows) legacy=\(adoptsLegacyGrid) canvas=\(self.gridTraceLabel(self.snapshotCanvasGrid), privacy: .public)")
            if adoptsLegacyGrid {
                legacyServerGrid = GridSize(cols: cols, rows: rows)
            }
        case .resize:
            // Client never receives resize; ignore.
            break
        case let .ownership(snapshot):
            // IOS-4.23 / IOS-4.27: ignore reordered, stale broadcasts. The server
            // enqueues sends across threads without ordering, so a superseded
            // snapshot can arrive after a newer one on the same socket; applying it
            // would revert the owner/grid we already advanced past. Reject when the
            // epoch regressed, or — within the same ownership tenure, where owner
            // resizes keep the epoch fixed — when the monotonic `revision` regressed
            // (a reordered same-epoch grid). revision advances on every store
            // mutation, so it orders same-epoch resizes that epoch alone cannot.
            if let last = ownershipSnapshot {
                if snapshot.epoch < last.epoch { break }
                if snapshot.epoch == last.epoch, snapshot.revision < last.revision { break }
            }
            let wasOwner = isOwner
            let previousEpoch = ownershipSnapshot?.epoch
            let wasUsingSnapshotCanvas = snapshotCanvasGrid != nil
            ownershipSnapshot = snapshot
            let retainedOwnership = wasOwner && isOwner && previousEpoch == snapshot.epoch
            if wasOwner, !retainedOwnership {
                // Input has no epoch on the wire. After loss/reacquisition the
                // host would accept old queued bytes as current-owner input.
                // An already submitted write cannot be recalled; discard every
                // unsent write, even if the intermediate loss snapshot was missed.
                resetTerminalWrites()
                clearPendingInput()
            }
            Self.trace.notice("ownership owner=\(snapshot.ownerClientID?.rawValue ?? "none", privacy: .public) grid=\(snapshot.grid.cols)x\(snapshot.grid.rows) epoch=\(snapshot.epoch) rev=\(snapshot.revision) isOwner=\(self.isOwner) wasOwner=\(wasOwner) canvas=\(self.gridTraceLabel(self.snapshotCanvasGrid), privacy: .public) native=\(self.gridTraceLabel(self.nativeGrid), privacy: .public)")
            if let id = imagePasteID,
               (wasOwner && !retainedOwnership)
                || (imagePasteEpoch.map { !isOwner || snapshot.epoch != $0 } ?? false) {
                finishImagePaste(id: id, error: "\(imagePasteNoun) paste was interrupted because pane control changed.")
            }
            if isOwner {
                pendingInput.takeover = nil
                if !retainedOwnership, wasUsingSnapshotCanvas {
                    // The canvas retains the host's native grid through rotations.
                    // Wait for its release before using a physical owner viewport.
                    awaitingOwnerViewport = true
                }
                guard !awaitingOwnerViewport else { break }
                if !retainedOwnership,
                   ownershipTransportMode == .webControl,
                   let viewport = lastIOSViewport {
                    flushPendingInputAfterOwnerResize(
                        cols: viewport.cols, rows: viewport.rows, pixels: lastIOSViewportPixels, epoch: snapshot.epoch
                    )
                } else {
                    flushPendingInput()
                }
            } else {
                switch pendingInput.takeover {
                case .awaitingSnapshot:
                    pendingInput.takeover = nil
                    requestTakeControl()
                case .requested(let baseEpoch) where snapshot.epoch > baseEpoch,
                     .awaitingTerminal(let baseEpoch) where snapshot.epoch > baseEpoch:
                    clearPendingInput()
                default:
                    break
                }
            }
        case .streamSync(let incarnation, let mutationEpoch, let seq):
            binaryOutputPump.noteCursorSync()
            streamCursor.sync(incarnation: incarnation, mutationEpoch: mutationEpoch, seq: seq)
        case .resumeAck(let incarnation, let mutationEpoch, let fromSeq, _):
            pendingResumeCursor = nil
            paging?.completeFastResume()
            binaryOutputPump.noteCursorSync()
            streamCursor.sync(incarnation: incarnation, mutationEpoch: mutationEpoch, seq: fromSeq)
            hasPagedCheckpoint = true
            didFastResumeForTesting = true
            terminalReplay.snapshotDidInstall()
        case .hello, .takeControl, .ownerResize, .visibility, .pause, .resume:
            break
        }
    }
}
#endif
