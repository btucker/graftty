import Foundation
import GhosttyKit
import os
import GrafttyProtocol
import GrafttyRemoteClient

/// Borrows the SurfaceHandle's surface. Parsing runs off main; retirement
/// joins only admitted C calls while main drains the mailbox.
final class MacPagedSurface: @unchecked Sendable {
    typealias WriteBuffer = (ghostty_surface_t, Data) -> Void
    typealias MainScheduler = @Sendable (@escaping @Sendable () -> Void) -> Void
    typealias SetSourceGrid = @Sendable (ghostty_surface_t, UInt16, UInt16) -> Bool
    typealias ClearSourceGrid = @Sendable (ghostty_surface_t) -> Bool
    typealias SnapshotReady = @Sendable (ghostty_surface_t, UInt64, UnsafePointer<UInt8>, Int) -> Bool

    enum SnapshotInstallResult: Sendable {
        case installed
        case gridUnavailable
        case invalidSnapshot
    }

    private struct SourceGridDimensions: Equatable {
        let cols: UInt16
        let rows: UInt16
    }

    private struct QueuedWork {
        let onMainThread: Bool
        let cancellation: Cancellation
        let run: @Sendable () -> Void
        let cancel: @Sendable () -> Void
    }

    private let calls = NSRecursiveLock()
    private let condition = NSCondition()
    private let queueLock = NSLock()
    private let queue = DispatchQueue(label: "com.graftty.paged-output", qos: .userInitiated)
    private var pendingWork: [QueuedWork] = []
    private var pendingHead = 0
    private var workInFlight = false
    private var surface: ghostty_surface_t?
    private var retiringSurface: ghostty_surface_t?
    private var activeCalls = 0
    private var pinnedSourceGrid: SourceGridDimensions?
    private let writeBuffer: WriteBuffer
    private let scheduleOnMain: MainScheduler
    private let setSourceGridOp: SetSourceGrid
    private let clearSourceGridOp: ClearSourceGrid
    private let snapshotReadyOp: SnapshotReady

    init(
        _ surface: ghostty_surface_t,
        writeBuffer: @escaping WriteBuffer = { surface, data in
            data.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress else { return }
                ghostty_surface_write_buffer(surface, base.assumingMemoryBound(to: UInt8.self), UInt(bytes.count))
            }
        },
        scheduleOnMain: @escaping MainScheduler = { DispatchQueue.main.async(execute: $0) },
        setSourceGrid: @escaping SetSourceGrid = { surface, cols, rows in
            #if GRAFTTY_PAGED_HISTORY
            ghostty_surface_set_source_grid(surface, cols, rows)
            #else
            false
            #endif
        },
        clearSourceGrid: @escaping ClearSourceGrid = { surface in
            #if GRAFTTY_PAGED_HISTORY
            ghostty_surface_clear_source_grid(surface)
            #else
            false
            #endif
        },
        snapshotReady: @escaping SnapshotReady = { surface, generation, ptr, count in
            #if GRAFTTY_PAGED_HISTORY
            ghostty_surface_snapshot_ready(surface, generation, ptr, count)
            #else
            false
            #endif
        }
    ) {
        self.surface = surface
        self.writeBuffer = writeBuffer
        self.scheduleOnMain = scheduleOnMain
        self.setSourceGridOp = setSourceGrid
        self.clearSourceGridOp = clearSourceGrid
        self.snapshotReadyOp = snapshotReady
    }

    func withSurface<T>(_ body: (ghostty_surface_t) -> T) -> T? {
        calls.lock()
        defer { calls.unlock() }
        condition.lock()
        guard let surface else { condition.unlock(); return nil }
        activeCalls += 1
        condition.unlock()
        defer {
            condition.lock()
            activeCalls -= 1
            condition.broadcast()
            condition.unlock()
        }
        return body(surface)
    }

    var isOpen: Bool { condition.withLock { surface != nil } }
    var pendingCountForTesting: Int { queueLock.withLock { pendingWork.count - pendingHead } }

    /// Polls never wait on the writer's Swift lock or native renderer mutex.
    /// A later viewport poll retries when the current operation has finished.
    func withIdleSurface<T>(_ body: (ghostty_surface_t) -> T) -> T? {
        guard calls.try() else { return nil }
        defer { calls.unlock() }
        return withSurface(body)
    }

    private final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() { lock.withLock { cancelled = true } }
        var isCancelled: Bool { lock.withLock { cancelled } }
    }

    func perform<T: Sendable>(onMainThread: Bool = false,
                             _ body: @escaping @Sendable (ghostty_surface_t) -> T) async -> T? {
        let cancellation = Cancellation()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // Grid and READY APIs run on main while live writes run on the
                // background queue. Serial FIFO draining preserves stream order
                // without blocking a GCD worker thread on DispatchSemaphore.wait,
                // and acquires the surface lease only on the target thread so
                // close() never joins a worker waiting for main.
                let item = QueuedWork(
                    onMainThread: onMainThread,
                    cancellation: cancellation,
                    run: { [self] in
                        let result = cancellation.isCancelled ? nil : self.withSurface(body)
                        continuation.resume(returning: result)
                    },
                    cancel: {
                        continuation.resume(returning: nil)
                    }
                )
                enqueue(item)
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    private func enqueue(_ item: QueuedWork) {
        let toStart: QueuedWork? = queueLock.withLock {
            if workInFlight {
                pendingWork.append(item)
                return nil
            }
            workInFlight = true
            return item
        }
        if let toStart {
            dispatch(toStart)
        }
    }

    private func dispatch(_ initial: QueuedWork) {
        var current: QueuedWork? = initial
        while let item = current {
            if item.cancellation.isCancelled {
                item.cancel()
                current = popNextWork()
                continue
            }
            let execute: @Sendable () -> Void = { [self] in
                item.run()
                if let next = self.popNextWork() {
                    self.dispatch(next)
                }
            }
            if item.onMainThread {
                scheduleOnMain(execute)
            } else {
                queue.async(execute: execute)
            }
            return
        }
    }

    private func popNextWork() -> QueuedWork? {
        queueLock.withLock {
            guard pendingHead < pendingWork.count else {
                pendingWork.removeAll(keepingCapacity: true)
                pendingHead = 0
                workInFlight = false
                return nil
            }
            let next = pendingWork[pendingHead]
            pendingHead += 1
            if pendingHead == pendingWork.count {
                pendingWork.removeAll(keepingCapacity: true)
                pendingHead = 0
            } else if pendingHead >= 64 {
                pendingWork.removeFirst(pendingHead)
                pendingHead = 0
            }
            return next
        }
    }

    private func applySourceGridIfNeeded(_ surface: ghostty_surface_t, target: SourceGridDimensions) -> Bool {
        if queueLock.withLock({ pinnedSourceGrid == target }) {
            return true
        }
        guard setSourceGridOp(surface, target.cols, target.rows) else {
            return false
        }
        queueLock.withLock { pinnedSourceGrid = target }
        return true
    }

    func setSourceGrid(cols: UInt16, rows: UInt16) async -> Bool? {
        guard !Task.isCancelled else { return nil }
        let target = SourceGridDimensions(cols: cols, rows: rows)
        let alreadyPinnedIdle = queueLock.withLock {
            !workInFlight && pinnedSourceGrid == target
        }
        if alreadyPinnedIdle {
            return isOpen ? true : nil
        }
        return await perform(onMainThread: true) { [self] surface in
            self.applySourceGridIfNeeded(surface, target: target)
        }
    }

    func installSnapshotReady(
        cols: UInt16,
        rows: UInt16,
        generation: UInt64,
        ready: Data
    ) async -> SnapshotInstallResult? {
        let target = SourceGridDimensions(cols: cols, rows: rows)
        return await perform(onMainThread: true) { [self] surface in
            guard self.applySourceGridIfNeeded(surface, target: target) else {
                return .gridUnavailable
            }
            let installed = ready.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress else { return false }
                return self.snapshotReadyOp(
                    surface,
                    generation,
                    base.assumingMemoryBound(to: UInt8.self),
                    bytes.count
                )
            }
            return installed ? .installed : .invalidSnapshot
        }
    }

    func clearSourceGrid() async -> Bool? {
        await perform(onMainThread: true) { [self] surface in
            let cleared = self.clearSourceGridOp(surface)
            if cleared {
                self.queueLock.withLock { self.pinnedSourceGrid = nil }
            }
            return cleared
        }
    }

    /// Await each live frame before reading the next event. This bounds the
    /// writer to one frame and fences checkpoint, grid, page and exit events.
    func writeAndWait(_ data: Data, onWrite: (@Sendable () -> Void)? = nil) async throws {
        try Task.checkCancellation()
        guard await perform({ [writeBuffer] surface -> Void in
            writeBuffer(surface, data)
            onWrite?()
        }) != nil else {
            throw CancellationError()
        }
        try Task.checkCancellation()
    }

    /// The legacy PTY reader already supplies ordering and backpressure.
    func write(_ data: Data, onWrite: (() -> Void)? = nil) {
        precondition(!Thread.isMainThread)
        withSurface { surface in
            writeBuffer(surface, data)
            onWrite?()
        }
    }

    /// Stop admission before joining C calls. Queued work checks admission
    /// when it runs and never captures the borrowed pointer. No Swift lock
    /// spans a tick, and no tick runs inside a native parser callback.
    func close() {
        condition.lock()
        if let surface {
            retiringSurface = surface
            self.surface = nil
        }
        while activeCalls > 0 {
            if Thread.isMainThread, let retiringSurface {
                let app = ghostty_surface_app(retiringSurface)
                condition.unlock()
                ghostty_app_tick(app)
                condition.lock()
                if activeCalls > 0 {
                    _ = condition.wait(until: Date(timeIntervalSinceNow: 0.001))
                }
            } else { condition.wait() }
        }
        retiringSurface = nil
        condition.unlock()
    }
}

@MainActor
final class MacPagedTerminalRenderer: PagedTerminalRenderer {
    nonisolated static var isSupported: Bool {
        #if GRAFTTY_PAGED_HISTORY
        true
        #else
        false
        #endif
    }

    private let surface: MacPagedSurface
    private let prepareGrid: (DisplayGrid?) -> Void

    init(surface: MacPagedSurface, prepareGrid: @escaping (DisplayGrid?) -> Void) {
        self.surface = surface
        self.prepareGrid = prepareGrid
    }

    func install(_ checkpoint: PagedTerminalCheckpoint, generation: UInt64) async throws {
        #if GRAFTTY_PAGED_HISTORY
        try Task.checkCancellation()
        let grid = try DisplayGrid(cols: checkpoint.cols, rows: checkpoint.rows)
        let outcome = await surface.installSnapshotReady(
            cols: checkpoint.cols,
            rows: checkpoint.rows,
            generation: generation,
            ready: checkpoint.ready
        )
        try checkActive()
        switch outcome {
        case .installed:
            prepareGrid(grid)
        case .gridUnavailable:
            throw Error.gridUnavailable
        case .invalidSnapshot, nil:
            throw Error.invalidSnapshot
        }
        #else
        throw Error.invalidSnapshot
        #endif
    }

    func resize(cols: UInt16, rows: UInt16) async throws {
        try await setSourceGrid(cols: cols, rows: rows)
        try checkActive()
        prepareGrid(try DisplayGrid(cols: cols, rows: rows))
        try Task.checkCancellation()
    }

    func setSourceGrid(cols: UInt16, rows: UInt16) async throws {
        #if GRAFTTY_PAGED_HISTORY
        try Task.checkCancellation()
        guard await surface.setSourceGrid(cols: cols, rows: rows) == true else {
            throw Error.gridUnavailable
        }
        // Live acknowledgments update parser dimensions only. Preparing a restore
        // grid here briefly gives an owner the follower's fitted frame and shadow,
        // then removes them again when MacPagedAttachment finishes the grid event.
        try checkActive()
        #else
        throw Error.invalidSnapshot
        #endif
    }

    func releaseSourceGrid() async throws {
        #if GRAFTTY_PAGED_HISTORY
        guard await surface.clearSourceGrid() == true else {
            throw Error.gridUnavailable
        }
        #endif
        try checkActive()
    }

    func appendHistory(_ data: Data, screen: UInt16, generation: UInt64) async -> PagedTerminalPageResult {
        #if GRAFTTY_PAGED_HISTORY
        let result = await surface.perform { surface in
            data.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress else { return Int32(0) }
                var rows = 0
                return ghostty_surface_snapshot_page(surface, generation, screen,
                    base.assumingMemoryBound(to: UInt8.self), bytes.count, &rows)
            }
        }
        guard !Task.isCancelled, surface.isOpen else { return .stale }
        switch result {
        case 1: return .applied
        case 2: return .requiresRecovery
        case 3: return .limit
        case 4: return .stale
        default: return .failed
        }
        #else
        return .failed
        #endif
    }

    func isNearHistoryTop(screen: UInt16, generation: UInt64) -> Bool {
        #if GRAFTTY_PAGED_HISTORY
        surface.withIdleSurface { ghostty_surface_snapshot_near_top($0, generation, screen, 20) } == true
        #else
        false
        #endif
    }

    func isAtHistoryTop(screen: UInt16, generation: UInt64) -> Bool {
        #if GRAFTTY_PAGED_HISTORY
        surface.withIdleSurface { ghostty_surface_snapshot_near_top($0, generation, screen, 0) } == true
        #else
        false
        #endif
    }

    private func checkActive() throws {
        try Task.checkCancellation()
        guard surface.isOpen else { throw CancellationError() }
    }

    enum Error: Swift.Error { case invalidSnapshot, gridUnavailable }
}

/// Both Mac transports use the same screen-first import and bounded backfill.
@MainActor
final class MacPagedAttachment {
    enum HistoryLoading { case eager, onDemand }
    let coordinator: PagedTerminalCoordinator
    private let historyLoading: HistoryLoading
    private let shouldPrefetch: () -> Bool
    private var prefetchTask: Task<Void, Never>?
    private var prefetchGeneration: UInt64 = 0
    private var needsPrefetch = false
    private let finishGrid: () -> Void
    private let sourceGrid: (DisplayGrid?) -> Void
    private var restoringGrid = false
    private var deferredHistoryWidth: UInt16?
    private var deferredGridChanged = false
    private var checkpointWidth: UInt16?
    private var closed = false
    private var initialCheckpointWidth: UInt16?
    private var didRebaseInitialCheckpoint = false
    private var hasHistoryInteraction = false
    private enum Rebase { case grid(DisplayGrid), checkpoint }
    private var rebase: Rebase?
    private var rebaseTimeout: Task<Void, Never>?
    private let requestTimeout: Duration
    private var queuedHistoryDemand = false

    init(renderer: any PagedTerminalRenderer, historyLoading: HistoryLoading = .eager, requestTimeout: Duration = .seconds(15),
         maxInFlightPages: Int = 2,
         shouldPrefetch: @escaping () -> Bool = { true },
         sourceGrid: @escaping (DisplayGrid?) -> Void = { _ in }, finishGrid: @escaping () -> Void,
         send: @escaping @MainActor (PagedTerminalRequest) async throws -> Void) {
        coordinator = PagedTerminalCoordinator(renderer: renderer, requestTimeout: requestTimeout, maxInFlightPages: maxInFlightPages, send: send)
        self.historyLoading = historyLoading
        self.shouldPrefetch = shouldPrefetch
        self.requestTimeout = requestTimeout
        self.finishGrid = finishGrid
        self.sourceGrid = sourceGrid
        coordinator.onStatusChange = { [weak self] _ in self?.finishGridIfNeeded() }
    }

    private static let trace = Logger(subsystem: "com.graftty.app", category: "paged-trace")

    func handle(_ event: PagedTerminalEvent) async throws {
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        let appliedGrid = try await coordinator.handle(event)
        if case .checkpoint(let checkpoint) = event, appliedGrid != nil {
            deferredHistoryWidth = nil
            deferredGridChanged = false
            checkpointWidth = checkpoint.cols
            if initialCheckpointWidth == nil { initialCheckpointWidth = checkpoint.cols }
            if case .checkpoint = rebase {
                rebase = nil
                rebaseTimeout?.cancel()
                rebaseTimeout = nil
            }
        }
        if case .grid(let cols, let rows) = event,
           case .grid(let target) = rebase, target.cols == cols, target.rows == rows {
            rebase = .checkpoint
            rebaseTimeout?.cancel()
            rebaseTimeout = nil
            await coordinator.recover()
        }
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        if let appliedGrid {
            if case .checkpoint = event { restoringGrid = true }
            sourceGrid(appliedGrid)
        }
        if let summary = event.traceSummary {
            Self.trace.notice("mac \(summary, privacy: .public) restoring=\(self.restoringGrid) status=\(String(describing: self.coordinator.status), privacy: .public)")
        }
        // A later live resize borrows the authoritative grid only while its
        // resize is applied. It must not leave the pane in restore mode.
        if case .grid(let cols, _) = event {
            if let deferredHistoryWidth, deferredHistoryWidth != cols { deferredGridChanged = true }
            if !restoringGrid { finishGrid() }
        }
        if historyLoading == .onDemand, restoringGrid {
            restoringGrid = false
            finishGrid()
        }
        finishGridIfNeeded()
        schedulePrefetch()
        if rebase == nil, queuedHistoryDemand {
            queuedHistoryDemand = false
            await coordinator.viewportDidChange()
        }
    }

    /// An initial owner layout can invalidate READY before the user reads any
    /// history. Refresh only after the ordered host grid acknowledgment. Later
    /// changes require explicit recovery so a reader's position is not reset.
    func prepareInitialOwnerResize(cols: UInt16, rows: UInt16) {
        guard historyLoading == .onDemand, !closed, !hasHistoryInteraction,
              !didRebaseInitialCheckpoint, let initialCheckpointWidth,
              initialCheckpointWidth != cols,
              let target = try? DisplayGrid(cols: cols, rows: rows) else { return }
        didRebaseInitialCheckpoint = true
        rebase = .grid(target)
        rebaseTimeout = Task { [weak self, requestTimeout] in
            do { try await Task.sleep(for: requestTimeout) } catch { return }
            guard let self, !self.closed, self.rebase != nil else { return }
            self.rebase = nil
            let requestHistory = self.queuedHistoryDemand
            self.queuedHistoryDemand = false
            self.coordinator.invalidateHistory()
            await self.coordinator.viewportDidChange(requestHistory: requestHistory)
        }
    }

    func viewportDidChange(requestHistory: Bool) async {
        guard !closed, historyLoading == .onDemand else { return }
        if requestHistory { hasHistoryInteraction = true }
        if rebase != nil {
            queuedHistoryDemand = queuedHistoryDemand || requestHistory
            return
        }
        await coordinator.viewportDidChange(requestHistory: requestHistory)
    }

    /// Hidden warm surfaces keep the checkpoint and at most the page already
    /// in flight. Showing the pane resumes import at the same ordinal.
    func schedulePrefetch() {
        guard historyLoading == .eager, !closed else { return }
        guard shouldPrefetch() else {
            if restoringGrid {
                // Input and owner resizes must keep flowing while a hidden pane
                // defers history. A width change will need a fresh checkpoint.
                deferredHistoryWidth = checkpointWidth
                restoringGrid = false
                finishGrid()
            }
            return
        }
        guard coordinator.status == .available || deferredGridChanged else { return }
        needsPrefetch = true
        if prefetchTask == nil {
            prefetchGeneration &+= 1
            let generation = prefetchGeneration
            prefetchTask = Task { [weak self] in
                guard let self else { return }
                defer {
                    if self.prefetchGeneration == generation { self.prefetchTask = nil }
                }
                while self.needsPrefetch, self.shouldPrefetch(), !self.closed, !Task.isCancelled {
                    self.needsPrefetch = false
                    if self.deferredGridChanged {
                        self.deferredGridChanged = false
                        self.deferredHistoryWidth = nil
                        await self.coordinator.recover()
                    } else {
                        await self.coordinator.loadIfNeeded(prefetch: true)
                    }
                }
            }
        }
    }

    private func finishGridIfNeeded() {
        guard !closed else { return }
        switch coordinator.status {
        case .complete, .limit, .pageTooLarge, .requiresRecovery, .unavailable:
            if coordinator.status == .requiresRecovery || coordinator.status == .unavailable {
                rebase = nil
                rebaseTimeout?.cancel()
                rebaseTimeout = nil
                queuedHistoryDemand = false
            }
            prefetchGeneration &+= 1
            prefetchTask?.cancel()
            prefetchTask = nil
            needsPrefetch = false
            if coordinator.status == .complete { deferredHistoryWidth = nil }
            if restoringGrid { restoringGrid = false; finishGrid() }
        default: break
        }
    }

    func close() {
        closed = true
        rebaseTimeout?.cancel()
        rebaseTimeout = nil
        rebase = nil
        prefetchTask?.cancel()
        prefetchTask = nil
        coordinator.disconnect()
    }

    deinit { prefetchTask?.cancel(); rebaseTimeout?.cancel() }
}
