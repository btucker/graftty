import AppKit
import Darwin
import Foundation
import GhosttyKit
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient
import ImageIO
import UniformTypeIdentifiers

final class RemoteTerminalSurfaceBackend: @unchecked Sendable {
    typealias SurfaceWriteBuffer = (ghostty_surface_t, Data) -> Void
    typealias PagedRendererFactory = @MainActor (MacPagedSurface, @escaping (DisplayGrid?) -> Void) -> any PagedTerminalRenderer

    enum Error: Swift.Error {
        case alreadyStarted
        case closed
    }

    private enum Lifecycle {
        case idle
        case running
        case closed
    }

    static let receiveBufferCallback: ghostty_surface_receive_buffer_cb = { userdata, ptr, len in
        guard let userdata, let ptr, len > 0 else { return }
        guard let backend = RemoteTerminalSurfaceBackend.backend(from: userdata) else { return }

        try? backend.write(
            Data(bytes: ptr, count: len),
            claimEngagement: backend.emittedBytesClaimEngagement
        )
    }

    static let receiveResizeCallback: ghostty_surface_receive_resize_cb = { userdata, cols, rows, _, _ in
        guard let userdata else { return }
        guard let backend = RemoteTerminalSurfaceBackend.backend(from: userdata) else { return }

        backend.receiveResize(cols: cols, rows: rows)
    }

    private let client: WebSocketClient
    private let writeBuffer: SurfaceWriteBuffer
    private let onUnexpectedClose: () -> Void
    private let lock = NSLock()

    private var lifecycle: Lifecycle = .idle
    private var surface: ghostty_surface_t?
    private var receiveTask: Task<Void, Never>?
    private typealias Outbound = @Sendable (WebSocketClient) async -> Void
    /// Ownership-scoped outbound queue (PTY input + ownerResize), cancelled on
    /// ownership loss (`TERM-12.80`) as well as close.
    private var sendTask: Task<Void, Never>?
    private var sendQueue: [Outbound] = []
    private var sendGeneration: UInt64 = 0
    /// Lifecycle-scoped control queue (hello, visibility, checkpoint recovery),
    /// cancelled only on `close()` so ownership loss never drops visibility or
    /// fast-resume checkpoint recovery frames.
    private var controlTask: Task<Void, Never>?
    private var controlQueue: [Outbound] = []
    private var controlGeneration: UInt64 = 0
    private struct InputDepth {
        var user = 0
        var programmatic = 0
    }
    private var inputDepthByThread: [mach_port_t: InputDepth] = [:]
    private var applyingOwnerPresentation = false
    private var userdataPointer: UnsafeMutableRawPointer?
    private var currentGridSize: () -> (cols: UInt16, rows: UInt16)? = { nil }
    private var requestRefresh: () -> Void
    private let displayClientID: DisplayClientID
    private let initialVisibility: TerminalVisibility
    private var desiredVisibility: TerminalVisibility
    private var lastSentVisibility: TerminalVisibility?
    private var streamIncarnation: UInt64 = 0
    private var streamMutationEpoch: UInt64 = 0
    private var streamSeq: UInt64 = 0
    private var hasInstalledCheckpoint = false
    private var ownershipSnapshot: DisplayOwnershipSnapshot?
    private var ownershipLost: (() -> Void)?

    func bindOwnershipLoss(_ handler: @escaping () -> Void) {
        lock.withLock { ownershipLost = handler }
    }
    private var pendingInput: [Data] = []
    private var pendingNativeInput: [@MainActor (Bool) -> Void] = []
    private var pendingInputBytes = 0
    @MainActor var isLinuxHost = false
    @MainActor var hostDeviceID: RemoteDeviceID?
    @MainActor private var supportsFilePaste = false
    private struct ClipboardUpload {
        let id: UUID
        let timeout: Task<Void, Never>
        let onError: @MainActor @Sendable (String) -> Void
        var input: [Data] = []
        private(set) var inputBytes = 0

        mutating func queue(_ data: Data) -> Bool {
            guard input.count < RemoteTerminalSurfaceBackend.maxPendingInputFrames,
                  data.count <= RemoteTerminalSurfaceBackend.maxPendingInputBytes - inputBytes else { return false }
            input.append(data)
            inputBytes += data.count
            return true
        }
    }
    private var clipboardUpload: ClipboardUpload?
    /// Whether this client has asked to become the display owner.
    private enum Takeover {
        case idle
        case awaitingSnapshot
        case requested(baseEpoch: UInt64, id: UUID)
    }
    private var takeover = Takeover.idle
    private var takeoverTimeout: Task<Void, Never>?
    private var lastOwnerResizeSentAt: ContinuousClock.Instant?
    private var pendingCoalescedResize: (epoch: UInt64, cols: UInt16, rows: UInt16)?
    private var resizeCoalesceToken: UUID?
    private var resizeCoalesceTask: Task<Void, Never>?
    private static let resizeCoalesceInterval: Duration = .milliseconds(75)
    private var didReportUnexpectedClose = false
    private var surfaceAccess: MacPagedSurface?
    private var attachmentGrid: DisplayGrid?
    private var lastPagedGrid: DisplayGrid?
    private var awaitingInitialCheckpoint = false
    private var reconciledPagedOwnerEpoch: UInt64?
    private let pagedRendererFactory: PagedRendererFactory
    @MainActor private weak var pagedAttachment: MacPagedAttachment?
    @MainActor private var publishPaging: (PagedTerminalCoordinator?) -> Void = { _ in }
    private var prepareAttachmentGrid: (DisplayGrid?) -> Void = { _ in }

    func bindAttachmentGrid(_ prepareGrid: @escaping (DisplayGrid?) -> Void) {
        lock.lock()
        prepareAttachmentGrid = prepareGrid
        lock.unlock()
    }

    private static let maxPendingInputBytes = 1_048_576
    private static let maxPendingInputFrames = 1_024

    init(
        client: WebSocketClient,
        displayClientID: DisplayClientID = DisplayClientID(UUID().uuidString),
        initialVisibility: TerminalVisibility = .visible,
        writeBuffer: @escaping SurfaceWriteBuffer = { surface, data in
            RemoteTerminalSurfaceBackend.defaultWriteBuffer(surface: surface, data: data)
        },
        requestRefresh: @escaping () -> Void = {},
        onUnexpectedClose: @escaping () -> Void = {},
        pagedRendererFactory: @escaping PagedRendererFactory = { surface, prepare in
            MacPagedTerminalRenderer(surface: surface, prepareGrid: prepare)
        }
    ) {
        self.pagedRendererFactory = pagedRendererFactory
        self.client = client
        self.displayClientID = displayClientID
        self.initialVisibility = initialVisibility
        self.desiredVisibility = initialVisibility
        self.writeBuffer = writeBuffer
        self.requestRefresh = requestRefresh
        self.onUnexpectedClose = onUnexpectedClose

        let userdata = RemoteTerminalSurfaceBackendUserdata(backend: self)
        self.userdataPointer = Unmanaged.passRetained(userdata).toOpaque()
    }

    convenience init(
        client: WebSocketClient,
        displayClientID: DisplayClientID = DisplayClientID(UUID().uuidString),
        initialVisibility: TerminalVisibility = .visible,
        writeBuffer: @escaping (Data) -> Void,
        requestRefresh: @escaping () -> Void = {},
        onUnexpectedClose: @escaping () -> Void = {}
    ) {
        self.init(
            client: client,
            displayClientID: displayClientID,
            initialVisibility: initialVisibility,
            writeBuffer: { _, data in writeBuffer(data) },
            requestRefresh: requestRefresh,
            onUnexpectedClose: onUnexpectedClose
        )
    }

    var currentResumeCursor: TerminalResumeCursor? {
        lock.withLock {
            guard streamIncarnation != 0 else { return nil }
            return TerminalResumeCursor(
                incarnation: streamIncarnation,
                mutationEpoch: streamMutationEpoch,
                lastSeq: streamSeq
            )
        }
    }

    deinit {
        close()
        if let userdataPointer {
            Unmanaged<RemoteTerminalSurfaceBackendUserdata>
                .fromOpaque(userdataPointer)
                .release()
        }
    }

    func configure(_ config: inout ghostty_surface_config_s) {
        config.backend = GHOSTTY_SURFACE_IO_BACKEND_HOST_MANAGED
        config.receive_userdata = userdataPointer
        config.receive_buffer = Self.receiveBufferCallback
        config.receive_resize = Self.receiveResizeCallback
    }

    func start(surface: ghostty_surface_t) throws {
        let grid = currentGrid()
        lock.lock()
        switch lifecycle {
        case .idle:
            lifecycle = .running
            self.surface = surface
            surfaceAccess = MacPagedSurface(surface, writeBuffer: writeBuffer)
            if client.supportsPagedHistory {
                awaitingInitialCheckpoint = true
            }
        case .running:
            lock.unlock()
            throw Error.alreadyStarted
        case .closed:
            lock.unlock()
            throw Error.closed
        }
        if client.supportsWebControlTextFrames {
            let visibility = desiredVisibility
            if !client.didBundleHello {
                enqueueControlLocked { [displayClientID] client in
                    await client.sendHello(
                        clientID: displayClientID,
                        kind: .mac,
                        role: .interactive,
                        visible: visibility == .visible,
                        cols: Int(grid.cols),
                        rows: Int(grid.rows)
                    )
                }
                if visibility != .visible || visibility != initialVisibility {
                    enqueueControlLocked { client in
                        await client.sendVisibility(visibility)
                    }
                }
            } else if visibility != initialVisibility {
                enqueueControlLocked { client in
                    await client.sendVisibility(visibility)
                }
            }
            lastSentVisibility = visibility
        }
        receiveTask = Task { [weak self] in
            guard let self else { return }
            if self.client.supportsPagedHistory {
                await self.receivePagedLoop()
            } else {
                await self.receiveLoop(surface: surface)
            }
        }
        lock.unlock()
    }

    func write(_ data: Data, claimEngagement: Bool = true) throws {
        _ = try writeWithDeliveryResult(data, claimEngagement: claimEngagement)
    }

    func writeWithDeliveryResult(_ data: Data, claimEngagement: Bool) throws -> Bool {
        guard !data.isEmpty else { return true }
        return try lock.withLock {
            guard lifecycle != .closed else { throw Error.closed }
            if clipboardUpload != nil, !isOwnerLocked, !claimEngagement { return false }
            if let queued = clipboardUpload?.queue(data) {
                if !queued, let id = clipboardUpload?.id {
                    finishUploadLocked(id, error: "Too much input arrived during the upload.", cancel: true)
                }
                return queued
            }
            if isOwnerLocked, applyingOwnerPresentation {
                queuePendingInputLocked(data)
                return true
            }
            if !client.supportsWebControlTextFrames || isOwnerLocked {
                enqueueOutboundLocked { client in
                    try? await client.send(.binary(data))
                }
                return true
            }
            guard claimEngagement else { return false }
            queuePendingInputLocked(data)
            requestTakeoverLocked(grid: ownershipSnapshot?.grid)
            return true
        }
    }

    /// Snapshot the image at the key press. During takeover, editing the
    /// clipboard must neither replace this image nor unblock a queued Return.
    @MainActor
    func pasteClipboardImage(
        from board: NSPasteboard, canPaste: @escaping @MainActor () -> Bool = { true },
        onError: @escaping @MainActor @Sendable (String) -> Void
    ) -> Bool {
        guard isLinuxHost, let type = board.availableType(from: [
            .png, .tiff, .init(UTType.jpeg.identifier), .init(UTType.heic.identifier),
            .init(UTType.gif.identifier), .init(UTType.webP.identifier)
        ]) else { return false }
        guard supportsFilePaste else {
            onError("This Linux pane must support file uploads and be able to read the runner’s files.")
            return true
        }
        guard lock.withLock({ clipboardUpload == nil }) else {
            onError("Wait for the previous image paste to finish.")
            return true
        }
        let version = board.changeCount
        guard let source = board.data(forType: type), version == board.changeCount else {
            onError("The clipboard image could not be read. Copy the image and try again.")
            return true
        }
        // Direct input (e.g. a drop) can arrive while native key dispatch
        // waits for control. Hold it behind this paste from the outset.
        let id = UUID()
        let timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            self?.failUpload(id, "The host did not confirm the paste. Check the prompt before retrying.")
        }
        lock.withLock { clipboardUpload = ClipboardUpload(id: id, timeout: timeout, onError: onError) }
        let paste: @MainActor (Bool) -> Void = { [weak self] owned in
            guard let self else { return }
            guard owned, canPaste() else {
                self.failUpload(id, "Could not take control of this pane.")
                return
            }
            self.startUpload(source, id: id)
        }
        if !deferUserInputUntilOwned(reclaim: true, paste) { paste(true) }
        return true
    }

    /// Conversion and transfer run in the same owner-scoped FIFO as earlier
    /// keystrokes. Later input remains bounded until the host types the path.
    private func startUpload(_ source: Data, id: UUID) {
        lock.withLock {
            guard clipboardUpload?.id == id else { return }
            guard lifecycle == .running, isOwnerLocked else {
                finishUploadLocked(id, error: "Could not take control of this pane.")
                return
            }
            enqueueOutboundLocked { [weak self] client in
                guard let data = Self.clipboardPNG(source) else {
                    self?.failUpload(id, "The image could not be prepared as a PNG of 10 MB or less.")
                    return
                }
                do {
                    func send(_ message: ImagePasteMessage) async throws {
                        guard !Task.isCancelled, let self, self.lock.withLock({ self.clipboardUpload?.id == id })
                        else { throw CancellationError() }
                        try await client.send(.text(WebControlEnvelope.imagePaste(message).encoded()))
                    }
                    try await send(.begin(id: id, byteCount: data.count, fileName: ImagePasteMessage.clipboardFileName))
                    for offset in stride(from: 0, to: data.count, by: ImagePasteMessage.chunkSize) {
                        let end = min(offset + ImagePasteMessage.chunkSize, data.count)
                        try await send(.chunk(id: id, offset: offset, data: data.subdata(in: offset..<end)))
                    }
                    try await send(.commit(id: id))
                } catch {
                    self?.failUpload(id, "The upload was interrupted.")
                }
            }
        }
    }

    private static func clipboardPNG(_ bytes: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...16_384).contains(width), (1...16_384).contains(height),
              width * height <= 40_000_000 else { return nil }
        let png = CGImageSourceGetType(source) as String? == UTType.png.identifier
            ? bytes : PNGThumbnail.encode(source: source, maxPixelSize: max(width, height))
        guard let png, !png.isEmpty, png.count <= ImagePasteMessage.maxImageBytes else { return nil }
        return png
    }

    private func failUpload(_ id: UUID, _ error: String) {
        lock.withLock { finishUploadLocked(id, error: error, cancel: true) }
    }

    private func finishUploadLocked(_ id: UUID, error: String?, cancel: Bool = false) {
        guard let upload = clipboardUpload, upload.id == id else { return }
        clipboardUpload = nil
        upload.timeout.cancel()
        if cancel {
            enqueueControlLocked { client in
                try? await client.send(.text(WebControlEnvelope.imagePaste(.cancel(id: id)).encoded()))
            }
        }
        if let error {
            let message = upload.input.isEmpty ? error : "\(error) Queued input was discarded."
            Task { @MainActor [onError = upload.onError] in onError(message) }
        } else if !upload.input.isEmpty {
            enqueueOutboundLocked { [input = upload.input, onError = upload.onError] client in
                do {
                    for data in input {
                        try Task.checkCancellation()
                        try await client.send(.binary(data))
                    }
                } catch {
                    await onError("The image was pasted, but typing was interrupted. Check the prompt before continuing.")
                }
            }
        }
    }

    func bindSurfaceSync(
        currentWindowSize: @escaping () -> PtyProcess.WindowSize?,
        requestRefresh: @escaping () -> Void
    ) {
        bindSurfaceSync(
            currentGridSize: {
                currentWindowSize().map { (cols: $0.cols, rows: $0.rows) }
            },
            requestRefresh: requestRefresh
        )
    }

    /// The remote transport currently forwards the authoritative grid only.
    /// Retain this overload for focused backend tests and grid-only callers
    /// while SurfaceHandle supplies a full cell-and-pixel snapshot.
    func bindSurfaceSync(
        currentGridSize: @escaping () -> (cols: UInt16, rows: UInt16)?,
        requestRefresh: @escaping () -> Void
    ) {
        lock.lock()
        self.currentGridSize = currentGridSize
        self.requestRefresh = requestRefresh
        lock.unlock()
    }

    func close() {
        _ = closeInternal(pauseForFastResume: false)
    }

    /// Snapshots the latest `(incarnation, mutationEpoch, seq)` stream cursor
    /// and tears down the transport via `closeAfterPause()` so the host can
    /// park the warm stream for fast reattachment.
    func closeForFastResume() -> TerminalResumeCursor? {
        closeInternal(pauseForFastResume: true)
    }

    private func closeInternal(pauseForFastResume: Bool) -> TerminalResumeCursor? {
        let task: Task<Void, Never>?
        lock.lock()
        if case .closed = lifecycle {
            let access = surfaceAccess
            lock.unlock()
            access?.close()
            return nil
        }
        lifecycle = .closed
        surface = nil
        let surfaceAccess = self.surfaceAccess
        task = receiveTask
        receiveTask = nil
        cancelOutboundLocked()
        cancelControlLocked()
        clearPendingInputLocked()
        let nativeInput = pendingNativeInput
        pendingNativeInput.removeAll()
        ownershipSnapshot = nil
        lastSentVisibility = nil
        lock.unlock()

        if !nativeInput.isEmpty {
            Task { @MainActor in for complete in nativeInput { complete(false) } }
        }
        task?.cancel()
        // Stop surface admission and join any in-flight writeBuffer + onWrite
        // before snapshotting streamSeq so committed bytes are never replayed.
        surfaceAccess?.close()
        let cursor: TerminalResumeCursor? = pauseForFastResume
            ? lock.withLock {
                streamIncarnation != 0
                    ? TerminalResumeCursor(
                        incarnation: streamIncarnation,
                        mutationEpoch: streamMutationEpoch,
                        lastSeq: streamSeq
                    )
                    : nil
            }
            : nil
        if pauseForFastResume && client.supportsWebControlTextFrames {
            client.closeAfterPause()
        } else {
            client.close()
        }
        return cursor
    }

    func surfaceWasFreed() {
        lock.lock()
        guard let pointer = userdataPointer else {
            lock.unlock()
            return
        }
        userdataPointer = nil
        lock.unlock()

        Unmanaged<RemoteTerminalSurfaceBackendUserdata>
            .fromOpaque(pointer)
            .release()
    }

    var userdataForTesting: UnsafeMutableRawPointer? {
        lock.lock()
        defer { lock.unlock() }
        return userdataPointer
    }

    private func enqueueOutboundLocked(_ operation: @escaping Outbound) {
        guard lifecycle != .closed else { return }
        sendQueue.append(operation)
        guard sendTask == nil else { return }

        let generation = sendGeneration
        let client = client
        sendTask = Task { [weak self] in
            while let batch = self?.nextOutboundBatch(generation: generation) {
                for operation in batch {
                    guard !Task.isCancelled else { return }
                    await operation(client)
                }
            }
        }
    }

    private func nextOutboundBatch(generation: UInt64) -> [Outbound]? {
        lock.withLock {
            guard sendGeneration == generation else { return nil }
            guard !sendQueue.isEmpty else {
                sendTask = nil
                return nil
            }
            let batch = sendQueue
            sendQueue.removeAll(keepingCapacity: true)
            return batch
        }
    }

    private func cancelOutboundLocked() {
        if let id = clipboardUpload?.id {
            finishUploadLocked(id, error: "The connection or pane control changed.", cancel: true)
        }
        sendGeneration &+= 1
        sendTask?.cancel()
        sendTask = nil
        sendQueue.removeAll()
        resizeCoalesceTask?.cancel()
        resizeCoalesceTask = nil
        resizeCoalesceToken = nil
        pendingCoalescedResize = nil
    }

    private func enqueueControlLocked(_ operation: @escaping Outbound) {
        guard lifecycle != .closed else { return }
        controlQueue.append(operation)
        guard controlTask == nil else { return }

        let generation = controlGeneration
        let client = client
        controlTask = Task { [weak self] in
            while let batch = self?.nextControlBatch(generation: generation) {
                for operation in batch {
                    guard !Task.isCancelled else { return }
                    await operation(client)
                }
            }
        }
    }

    private func nextControlBatch(generation: UInt64) -> [Outbound]? {
        lock.withLock {
            guard controlGeneration == generation else { return nil }
            guard !controlQueue.isEmpty else {
                controlTask = nil
                return nil
            }
            let batch = controlQueue
            controlQueue.removeAll(keepingCapacity: true)
            return batch
        }
    }

    private func cancelControlLocked() {
        controlGeneration &+= 1
        controlTask?.cancel()
        controlTask = nil
        controlQueue.removeAll()
    }

    private func receiveResize(cols: UInt16, rows: UInt16) {
        lock.withLock {
            guard lifecycle != .closed, !isRestoringGridLocked, !applyingOwnerPresentation else { return }
            if client.supportsWebControlTextFrames {
                if isOwnerLocked, let snapshot = ownershipSnapshot {
                    if snapshot.grid.cols == cols && snapshot.grid.rows == rows {
                        resizeCoalesceTask?.cancel()
                        resizeCoalesceTask = nil
                        resizeCoalesceToken = nil
                        pendingCoalescedResize = nil
                        return
                    }
                    let now = ContinuousClock.now
                    if let last = lastOwnerResizeSentAt, now - last < Self.resizeCoalesceInterval {
                        pendingCoalescedResize = (snapshot.epoch, cols, rows)
                        if resizeCoalesceTask == nil {
                            let delay = Self.resizeCoalesceInterval - (now - last)
                            let token = UUID()
                            resizeCoalesceToken = token
                            resizeCoalesceTask = Task { [weak self] in
                                do {
                                    try await Task.sleep(for: delay)
                                } catch {
                                    return
                                }
                                self?.flushCoalescedResize(token: token)
                            }
                        }
                    } else {
                        lastOwnerResizeSentAt = now
                        pendingCoalescedResize = nil
                        resizeCoalesceTask?.cancel()
                        resizeCoalesceTask = nil
                        resizeCoalesceToken = nil
                        enqueueOwnerResizeLocked(epoch: snapshot.epoch, cols: cols, rows: rows)
                    }
                }
            } else {
                enqueueOutboundLocked { client in
                    await client.resize(cols: Int(cols), rows: Int(rows))
                }
            }
        }
    }

    private func flushCoalescedResize(token: UUID) {
        lock.withLock {
            guard resizeCoalesceToken == token else { return }
            resizeCoalesceTask = nil
            resizeCoalesceToken = nil
            guard lifecycle != .closed, !isRestoringGridLocked, !applyingOwnerPresentation,
                  isOwnerLocked, let pending = pendingCoalescedResize,
                  let snapshot = ownershipSnapshot, snapshot.epoch == pending.epoch else {
                pendingCoalescedResize = nil
                return
            }
            pendingCoalescedResize = nil
            guard snapshot.grid.cols != pending.cols || snapshot.grid.rows != pending.rows else { return }
            lastOwnerResizeSentAt = .now
            enqueueOwnerResizeLocked(epoch: pending.epoch, cols: pending.cols, rows: pending.rows)
        }
    }

    private func receiveLoop(surface: ghostty_surface_t) async {
        while !Task.isCancelled {
            do {
                let frame = try await client.receive()
                try Task.checkCancellation()
                switch frame {
                case .binary(let data) where !data.isEmpty:
                    deliver(data, to: surface)
                case .text(let text):
                    await handleTextFrame(text)
                case .binary:
                    break
                case .paged, .rawPaged:
                    throw PagedTerminalEnvelope.Error.invalid
                }
            } catch {
                reportUnexpectedClose()
                return
            }
        }
    }

    /// Runs off `@MainActor` (matching `MacPagedZmxSession` / `PERF-1.33`) so
    /// live `.binary` output writes straight to `native.writeAndWait` without
    /// waiting for a main-actor turn; only checkpoints, grids, pages, and text
    /// control frames hop to `@MainActor`.
    private func receivePagedLoop() async {
        guard let native = lock.withLock({ surfaceAccess }) else { return }
        let attachment: MacPagedAttachment = await MainActor.run {
            let prepare: (DisplayGrid?) -> Void = { [weak self] grid in
                guard let self else { return }
                self.lock.withLock {
                    self.attachmentGrid = grid
                    if grid != nil {
                        self.awaitingInitialCheckpoint = false
                    }
                }
                self.updatePagedPresentation(synchronizeOwner: grid == nil)
            }
            let renderer = self.pagedRendererFactory(native, prepare)
            let attachment = MacPagedAttachment(
                renderer: renderer,
                historyLoading: .onDemand,
                maxInFlightPages: self.client.supportsPipelinedPaging ? 2 : 1,
                sourceGrid: { [weak self] grid in
                    guard let self else { return }
                    self.lock.withLock { self.lastPagedGrid = grid }
                },
                finishGrid: { prepare(nil) }
            ) { [client = self.client] request in
                try await client.send(.text(PagedTerminalEnvelope(request: request).encoded()))
            }
            self.pagedAttachment = attachment
            self.publishPaging(attachment.coordinator)
            return attachment
        }
        do {
            while !Task.isCancelled {
                let frame = try await client.receive()
                try Task.checkCancellation()
                switch frame {
                case .binary(let bytes):
                    if !bytes.isEmpty {
                        try await native.writeAndWait(bytes) { [weak self] in
                            self?.lock.withLock { self?.streamSeq &+= UInt64(bytes.count) }
                        }
                    }
                case .text(let text):
                    if let envelope = try? PagedTerminalEnvelope.parse(text), let event = envelope.event {
                        try await handlePagedEvent(event, on: attachment)
                    } else {
                        await handleTextFrame(text)
                    }
                case .paged(let event):
                    try await handlePagedEvent(event, on: attachment)
                case .rawPaged(let raw):
                    let event = try raw.decodeEvent()
                    try await handlePagedEvent(event, on: attachment)
                }
            }
        } catch {
            if !Task.isCancelled { reportUnexpectedClose() }
        }
        await MainActor.run {
            attachment.close()
            self.pagedAttachment = nil
            self.publishPaging(nil)
        }
    }

    private func handlePagedEvent(
        _ event: PagedTerminalEvent,
        on attachment: MacPagedAttachment
    ) async throws {
        try await attachment.handle(event)
        if case .checkpoint(let checkpoint) = event {
            lock.withLock {
                guard lifecycle == .running else { return }
                if checkpoint.incarnation != streamIncarnation {
                    streamMutationEpoch = 0
                }
                streamIncarnation = checkpoint.incarnation
                streamSeq = 0
                hasInstalledCheckpoint = true
            }
        }
    }

    private var isRestoringGridLocked: Bool { awaitingInitialCheckpoint || attachmentGrid != nil }

    @MainActor
    private func updatePagedPresentation(synchronizeOwner: Bool = true) {
        let presentation = lock.withLock { () -> (((DisplayGrid?) -> Void), DisplayGrid?)? in
            guard case .running = lifecycle else { return nil }
            let grid = attachmentGrid ?? (isOwnerLocked ? nil : lastPagedGrid ?? ownershipSnapshot?.grid)
            return (prepareAttachmentGrid, grid)
        }
        guard let (prepare, grid) = presentation else { return }
        prepare(grid)
        // Layout must release the follower canvas before querying the owner's
        // pane size. The native resize callback also forwards later changes.
        guard synchronizeOwner else { return }
        let current = currentGrid()
        let resizeEpoch = lock.withLock { () -> UInt64? in
            guard lifecycle == .running, !isRestoringGridLocked, isOwnerLocked,
                  let snapshot = ownershipSnapshot else { return nil }
            // The first ownership snapshot can echo our hello before zmx has
            // resized. Check the applied source grid once per ownership tenure
            // so subsequent snapshots cannot echo a resize while VT catches up.
            let reconcileSource = reconciledPagedOwnerEpoch != snapshot.epoch
            reconciledPagedOwnerEpoch = snapshot.epoch
            if reconcileSource, let source = lastPagedGrid, source != current { return snapshot.epoch }
            guard snapshot.grid != current else { return nil }
            return snapshot.epoch
        }
        if let resizeEpoch {
            pagedAttachment?.prepareInitialOwnerResize(cols: current.cols, rows: current.rows)
            lock.withLock {
                guard isOwnerLocked, ownershipSnapshot?.epoch == resizeEpoch else { return }
                enqueueOwnerResizeLocked(epoch: resizeEpoch, cols: current.cols, rows: current.rows)
            }
        }
    }

    private func reportUnexpectedClose() {
        lock.lock()
        guard case .running = lifecycle,
              !didReportUnexpectedClose else {
            lock.unlock()
            return
        }
        didReportUnexpectedClose = true
        let callback = onUnexpectedClose
        lock.unlock()
        callback()
    }

    private func deliver(_ data: Data, to expectedSurface: ghostty_surface_t) {
        let refresh: () -> Void
        lock.lock()
        guard case .running = lifecycle, surface == expectedSurface else {
            lock.unlock()
            return
        }
        let access = surfaceAccess
        refresh = requestRefresh
        lock.unlock()

        access?.write(data) {
            self.lock.withLock { self.streamSeq &+= UInt64(data.count) }
        }

        let shouldRefresh = lock.withLock { () -> Bool in
            if case .running = lifecycle { return true }
            return false
        }
        if shouldRefresh {
            refresh()
        }
    }

    private static func defaultWriteBuffer(surface: ghostty_surface_t, data: Data) {
        data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return
            }
            ghostty_surface_write_buffer(surface, base, UInt(buffer.count))
        }
    }

    private var isOwnerLocked: Bool {
        ownershipSnapshot?.ownerClientID == displayClientID
            && ownershipSnapshot?.ownerKind == .mac
    }

    private func currentGrid() -> DisplayGrid {
        let (query, fallback) = lock.withLock { (currentGridSize, ownershipSnapshot?.grid ?? .daemonFallback) }
        guard let measured = query(), let grid = try? DisplayGrid(cols: measured.cols, rows: measured.rows) else { return fallback }
        return grid
    }

    private func queuePendingInputLocked(_ data: Data) {
        if data.count > Self.maxPendingInputBytes {
            pendingInput.removeAll()
            pendingInputBytes = 0
            return
        }
        if pendingInput.count >= Self.maxPendingInputFrames
            || pendingInputBytes + data.count > Self.maxPendingInputBytes {
            pendingInput.removeAll()
            pendingInputBytes = 0
        }
        pendingInput.append(data)
        pendingInputBytes += data.count
    }

    private func clearPendingInputLocked() {
        pendingInput.removeAll()
        pendingInputBytes = 0
        takeover = .idle
        takeoverTimeout?.cancel()
        takeoverTimeout = nil
    }

    private func requestTakeoverLocked(grid: DisplayGrid?) {
        guard case .idle = takeover else { return }
        takeoverTimeout?.cancel()
        takeoverTimeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            self?.expireTakeover()
        }
        guard let snapshot = ownershipSnapshot else {
            takeover = .awaitingSnapshot
            return
        }
        let id = UUID()
        takeover = .requested(baseEpoch: snapshot.epoch, id: id)
        let grid = grid ?? snapshot.grid
        enqueueOutboundLocked { [weak self, displayClientID] client in
            let stillRequested = self?.lock.withLock {
                guard let self, case .requested(_, let activeID) = self.takeover else { return false }
                return id == activeID
            }
            guard stillRequested == true, !Task.isCancelled else { return }
            await client.takeControl(
                clientID: displayClientID,
                kind: .mac,
                cols: Int(grid.cols),
                rows: Int(grid.rows)
            )
        }
    }

    @MainActor
    private func expireTakeover() {
        let nativeInput = lock.withLock { () -> [@MainActor (Bool) -> Void] in
            guard !Task.isCancelled else { return [] }
            clearPendingInputLocked()
            let input = pendingNativeInput
            pendingNativeInput.removeAll()
            return input
        }
        for complete in nativeInput { complete(false) }
    }

    private func enqueueOwnerResizeLocked(epoch: UInt64, cols: UInt16, rows: UInt16) {
        enqueueOutboundLocked { [displayClientID] client in
            await client.ownerResize(
                clientID: displayClientID,
                epoch: epoch,
                cols: Int(cols),
                rows: Int(rows)
            )
        }
    }

    @MainActor
    private func handleTextFrame(_ text: String) {
        guard let envelope = try? WebControlEnvelope.parse(Data(text.utf8)) else {
            return
        }
        switch envelope {
        case .streamSync(let incarnation, let mutationEpoch, let seq):
            lock.withLock {
                guard lifecycle == .running else { return }
                streamIncarnation = incarnation
                streamMutationEpoch = mutationEpoch
                streamSeq = seq
            }
            return
        case .resumeAck(let incarnation, let mutationEpoch, let fromSeq, _):
            let completeFastResume: Bool? = lock.withLock {
                guard lifecycle == .running else { return nil }
                streamIncarnation = incarnation
                streamMutationEpoch = mutationEpoch
                streamSeq = fromSeq
                if hasInstalledCheckpoint || !client.supportsPagedHistory {
                    awaitingInitialCheckpoint = false
                    return true
                }
                // A newly created blank paged surface reclaimed a warm host
                // stream; request a checkpoint so its screen populates immediately.
                if let encoded = try? PagedTerminalEnvelope(request: .checkpoint).encoded() {
                    enqueueControlLocked { client in
                        try? await client.send(.text(encoded))
                    }
                }
                return false
            }
            if completeFastResume == true {
                pagedAttachment?.coordinator.completeFastResume()
                updatePagedPresentation(synchronizeOwner: client.supportsPagedHistory)
            }
            return
        case .ownership(let snapshot):
            handleOwnershipSnapshot(snapshot)
        case .imagePaste(.fileAvailable):
            supportsFilePaste = true
        case .imagePaste(.result(let id, let error)):
            lock.withLock { finishUploadLocked(id, error: error) }
        case .hello, .takeControl, .ownerResize, .resize, .grid, .imagePaste, .visibility, .pause, .resume:
            return
        }
    }

    @MainActor
    private func handleOwnershipSnapshot(_ snapshot: DisplayOwnershipSnapshot) {

        var nativeInput: [@MainActor (Bool) -> Void] = []
        var allowNativeInput = false
        let callbacks = lock.withLock { () -> (refresh: () -> Void, ownershipLoss: (() -> Void)?)? in
            guard lifecycle == .running else { return nil }
            let previous = ownershipSnapshot
            if let previous,
               snapshot.epoch < previous.epoch
                || (snapshot.epoch == previous.epoch && snapshot.revision < previous.revision) { return nil }

            let wasOwner = isOwnerLocked
            ownershipSnapshot = snapshot
            let lostTenure = wasOwner && (!isOwnerLocked || snapshot.epoch != previous?.epoch)
            if lostTenure {
                cancelOutboundLocked()
                clearPendingInputLocked()
            }
            if isOwnerLocked {
                applyingOwnerPresentation = true
            } else {
                switch takeover {
                case .awaitingSnapshot:
                    takeover = .idle
                    requestTakeoverLocked(grid: snapshot.grid)
                case .requested(let baseEpoch, _) where snapshot.epoch > baseEpoch:
                    clearPendingInputLocked()
                    nativeInput = pendingNativeInput
                    pendingNativeInput.removeAll()
                default:
                    break
                }
            }
            return (requestRefresh, lostTenure ? ownershipLost : nil)
        }
        guard let callbacks else { return }
        callbacks.ownershipLoss?()
        // Release the fitted follower view before measuring the new owner's
        // viewport. During the layout pass, native resize and input can race
        // this frame, so hold them until the promotion resize is queued.
        updatePagedPresentation(synchronizeOwner: client.supportsPagedHistory)
        if lock.withLock({ applyingOwnerPresentation && lifecycle == .running }) {
            let grid = client.supportsPagedHistory ? nil : currentGrid()
            lock.withLock {
                applyingOwnerPresentation = false
                guard lifecycle == .running, isOwnerLocked else { return }
                if let grid, !isRestoringGridLocked, snapshot.grid != grid {
                    enqueueOwnerResizeLocked(epoch: snapshot.epoch, cols: grid.cols, rows: grid.rows)
                }
                let frames = pendingInput
                clearPendingInputLocked()
                nativeInput = pendingNativeInput
                pendingNativeInput.removeAll()
                allowNativeInput = true
                if !frames.isEmpty {
                    enqueueOutboundLocked { client in
                        for data in frames {
                            guard !Task.isCancelled else { return }
                            try? await client.send(.binary(data))
                        }
                    }
                }
            }
        }
        for complete in nativeInput { complete(allowNativeInput) }
        callbacks.refresh()
    }

    private var emittedBytesClaimEngagement: Bool {
        let thread = pthread_mach_thread_np(pthread_self())
        return lock.withLock {
            guard let depth = inputDepthByThread[thread] else { return false }
            return depth.user > 0 && depth.programmatic == 0
        }
    }

    private func withInputDepth(_ depth: WritableKeyPath<InputDepth, Int>, _ body: () -> Void) {
        let thread = pthread_mach_thread_np(pthread_self())
        lock.withLock { inputDepthByThread[thread, default: InputDepth()][keyPath: depth] += 1 }
        defer {
            lock.withLock {
                guard var active = inputDepthByThread[thread] else { return }
                active[keyPath: depth] -= 1
                inputDepthByThread[thread] = active.user == 0 && active.programmatic == 0 ? nil : active
            }
        }
        body()
    }

    private static func backend(from userdata: UnsafeMutableRawPointer) -> RemoteTerminalSurfaceBackend? {
        Unmanaged<RemoteTerminalSurfaceBackendUserdata>
            .fromOpaque(userdata)
            .takeUnretainedValue()
            .backend
    }
}

extension RemoteTerminalSurfaceBackend: SurfaceHandleZmxBackend {
    @MainActor func bindPagedHistory(_ handler: @escaping (PagedTerminalCoordinator?) -> Void) {
        publishPaging = handler
        handler(pagedAttachment?.coordinator)
    }
    @MainActor func historyViewportDidChange(requestHistory: Bool) {
        Task { [weak self] in
            guard let self, self.lock.withLock({ if case .running = self.lifecycle { return true }; return false }) else { return }
            await self.pagedAttachment?.viewportDidChange(requestHistory: requestHistory)
        }
    }

    func write(_ data: Data) throws {
        try write(data, claimEngagement: true)
    }

    func withProgrammaticInput(_ body: () -> Void) {
        withInputDepth(\.programmatic, body)
    }

    func withUserInput(_ body: () -> Void) {
        withInputDepth(\.user, body)
    }

    // Key encoding and clipboard paste complete through Ghostty's IO thread.
    // Hold the native action until the host confirms it can accept those bytes.
    @MainActor
    func deferUserInputUntilOwned(reclaim: Bool, _ completion: @escaping @MainActor (Bool) -> Void) -> Bool {
        guard client.supportsWebControlTextFrames else { return false }
        let queued = lock.withLock { () -> Bool? in
            guard lifecycle == .running, !isOwnerLocked else { return nil }
            if !reclaim, case .idle = takeover { return nil }
            guard pendingNativeInput.count < Self.maxPendingInputFrames else { return false }
            pendingNativeInput.append(completion)
            requestTakeoverLocked(grid: ownershipSnapshot?.grid)
            return true
        }
        if queued == false { completion(false) }
        return queued != nil
    }

    var canTakeDisplayControl: Bool {
        lock.withLock {
            lifecycle == .running && client.supportsWebControlTextFrames
                && ownershipSnapshot != nil && !isOwnerLocked
        }
    }

    var followerDisplayGrid: DisplayGrid? {
        lock.withLock { isOwnerLocked ? nil : lastPagedGrid ?? ownershipSnapshot?.grid }
    }

    func setRendererVisible(_ visible: Bool) {
        let mode: TerminalVisibility = visible ? .visible : .hidden
        lock.withLock {
            desiredVisibility = mode
            guard client.supportsWebControlTextFrames, lifecycle == .running else { return }
            guard lastSentVisibility != mode else { return }
            lastSentVisibility = mode
            enqueueControlLocked { client in
                await client.sendVisibility(mode)
            }
        }
    }

    func markLayoutSettled() {
        resyncVisibleGrid()
    }
    func remoteClientsDidDetach() {}
    func resyncVisibleGrid() {
        guard client.supportsWebControlTextFrames else { return }
        let grid = currentGrid()
        receiveResize(cols: grid.cols, rows: grid.rows)
    }

    func takeControl() -> Bool {
        guard client.supportsWebControlTextFrames else { return false }
        let grid = currentGrid()
        return lock.withLock {
            guard lifecycle == .running, !isOwnerLocked else { return false }
            requestTakeoverLocked(grid: grid)
            return true
        }
    }

}

private final class RemoteTerminalSurfaceBackendUserdata {
    weak var backend: RemoteTerminalSurfaceBackend?

    init(backend: RemoteTerminalSurfaceBackend) {
        self.backend = backend
    }
}
