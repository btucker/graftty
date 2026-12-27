import Foundation
import GrafttyProtocol
import Observation

public enum PagedTerminalPageResult: Equatable, Sendable {
    case applied, requiresRecovery, limit, stale, failed
}

@MainActor
public protocol PagedTerminalRenderer: AnyObject {
    func install(_ checkpoint: PagedTerminalCheckpoint, generation: UInt64) async throws
    func flushOutput() async throws
    func resize(cols: UInt16, rows: UInt16) async throws
    func setSourceGrid(cols: UInt16, rows: UInt16) async throws
    func releaseSourceGrid() async throws
    func appendHistory(_ data: Data, screen: UInt16, generation: UInt64) async -> PagedTerminalPageResult
    func isNearHistoryTop(screen: UInt16, generation: UInt64) -> Bool
    /// The oldest loaded row, rather than the earlier prefetch threshold.
    func isAtHistoryTop(screen: UInt16, generation: UInt64) -> Bool
}

public extension PagedTerminalRenderer {
    func flushOutput() async throws { }
    func resize(cols: UInt16, rows: UInt16) async throws { }
    func setSourceGrid(cols: UInt16, rows: UInt16) async throws { try await resize(cols: cols, rows: rows) }
    func releaseSourceGrid() async throws { }
}

/// Shares paging order and lifecycle across native clients. The renderer owns
/// imported pages; this coordinator retains only the next request's identity.
@Observable
@MainActor
public final class PagedTerminalCoordinator {
    public private(set) var historyRevision: UInt64 = 0
    private var hasViewportHistoryDemand = false
    public enum RestoreError: Error, Equatable, Sendable { case timedOut }
    /// @spec TERM-12.55
    /// When a checkpoint installation completes or fails in the current attachment, the application shall retain only its latest elapsed installation duration and outcome for diagnosis without retaining snapshot contents.
    public struct RestoreDiagnostic: Codable, Equatable, Sendable {
        public enum Outcome: String, Codable, Sendable { case installed, failed, timedOut, cancelled }
        public let elapsedNanoseconds: UInt64
        public let outcome: Outcome
        public var elapsedMilliseconds: Double { Double(elapsedNanoseconds) / 1_000_000 }
    }
    @ObservationIgnored public private(set) var lastRestoreDiagnostic: RestoreDiagnostic?
    private let diagnosticNow: @MainActor () -> UInt64
    public enum Status: Equatable, Sendable {
        case inactive, installing, available, loading, complete, requiresRecovery, unavailable, limit, pageTooLarge
    }
    public private(set) var status: Status = .inactive {
        didSet { if oldValue != status { onStatusChange?(status) } }
    }
    /// Includes changes caused by a timeout when no further frame arrives.
    @ObservationIgnored public var onStatusChange: (@MainActor (Status) -> Void)?
    private var isAtHistoryBoundary = false
    private var hasCurrentSnapshot = false
    private var suspendedForFastResume = false
    /// Retained rows remain readable after paging fails. Offer recovery where
    /// the reader needs unloaded history, or when there is no current checkpoint.
    public var showsHistoryRecovery: Bool {
        status == .requiresRecovery
            && (!hasCurrentSnapshot || (hasViewportHistoryDemand && isAtHistoryBoundary))
    }
    private let renderer: any PagedTerminalRenderer
    private let send: @MainActor (PagedTerminalRequest) async throws -> Void
    private let requestTimeout: Duration
    @ObservationIgnored public private(set) var maxInFlightPages: Int
    private var checkpoint: PagedTerminalCheckpoint?
    private var generation: UInt64 = 0
    private var nextRequestID: UInt64 = 0
    private var nextOrdinal: [UInt64] = [0, 0]
    private var issuedOrdinal: [UInt64] = [0, 0]
    private var remaining = [false, false]
    /// Ordered FIFO pipeline of outstanding history requests (`>= 2` in flight).
    private var inFlight: [PagedTerminalHistoryRequest] = []
    private var bufferedPages: [UInt64: PagedTerminalPage] = [:]
    private var bufferedFailures: [UInt64: PagedTerminalHistoryFailure] = [:]
    private var retryRequest: PagedTerminalHistoryRequest?
    private var timeout: Task<Void, Never>?
    private let rendererWait = TerminalRendererWait()
    // Only clients that discard the entire native session after a timeout
    // may abandon a page whose native import might still commit.
    @ObservationIgnored package var historyImportTimeout: Duration?
    // Until the caller observes completion, the native grid or history
    // ordinal may already differ from the coordinator's committed state.
    package var hasPendingRendererOperation: Bool { rendererWait.deadline != nil }

#if DEBUG
    /// Read-only evidence for gesture-driven request/import correlation.
    public var historyDiagnosticsForTesting: (generation: UInt64, requests: UInt64, imports: UInt64) {
        (generation, nextRequestID, nextOrdinal.reduce(0, &+))
    }

    /// Lets tests await timeout completion or cancellation without fixed sleeps.
    var timeoutTaskForTesting: Task<Void, Never>? { rendererWait.deadline ?? timeout }
#endif

    public init(renderer: any PagedTerminalRenderer, requestTimeout: Duration = .seconds(15),
                maxInFlightPages: Int = 2,
                diagnosticNow: @escaping @MainActor () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
                send: @escaping @MainActor (PagedTerminalRequest) async throws -> Void) {
        self.renderer = renderer
        self.requestTimeout = requestTimeout
        self.maxInFlightPages = max(1, maxInFlightPages)
        self.diagnosticNow = diagnosticNow
        self.send = send
    }

    public func setMaxInFlightPages(_ limit: Int) {
        maxInFlightPages = max(1, limit)
    }

    /// Returns a grid only when this event committed source dimensions.
    /// Duplicate checkpoints and stale work do not publish another grid.
    @discardableResult
    public func handle(_ event: PagedTerminalEvent) async throws -> DisplayGrid? {
        switch event {
        case .grid(let cols, let rows):
            let resizingGeneration = generation
            try await rendererWait.run(timeout: requestTimeout) { [renderer] in
                try await renderer.setSourceGrid(cols: cols, rows: rows)
            }
            guard resizingGeneration == generation else { return nil }
            updateHistoryBoundary()
            return try DisplayGrid(cols: cols, rows: rows)
        case .checkpoint(let value):
            guard value.codec == PagedTerminalLimits.codec,
                  !value.ready.isEmpty, value.ready.count <= PagedTerminalLimits.readyBytes else {
                throw PagedTerminalEnvelope.Error.invalid
            }
            if !suspendedForFastResume, checkpoint?.incarnation == value.incarnation, checkpoint?.id == value.id { return nil }
            suspendedForFastResume = false
            hasViewportHistoryDemand = false
            isAtHistoryBoundary = false
            hasCurrentSnapshot = false
            cancelPending()
            retryRequest = nil
            generation &+= 1
            let installingGeneration = generation
            status = .installing
            let started = diagnosticNow()
            do {
                try await rendererWait.run(timeout: requestTimeout) { [renderer] in
                    try await renderer.install(value, generation: installingGeneration)
                }
            } catch {
                // TERM-12.51: an unmounted or cancelled restore must not leave
                // the banner spinning; offer recovery from the live screen.
                if generation == installingGeneration {
                    status = .requiresRecovery
                    let outcome: RestoreDiagnostic.Outcome = error is CancellationError ? .cancelled
                        : error as? RestoreError == .timedOut ? .timedOut : .failed
                    lastRestoreDiagnostic = RestoreDiagnostic(elapsedNanoseconds: diagnosticNow() &- started, outcome: outcome)
                }
                throw error
            }
            guard generation == installingGeneration else { return nil }
            lastRestoreDiagnostic = RestoreDiagnostic(elapsedNanoseconds: diagnosticNow() &- started, outcome: .installed)
            // Do not retain the READY bytes after the renderer has imported them.
            checkpoint = .init(incarnation: value.incarnation, id: value.id, codec: value.codec,
                               cols: value.cols, rows: value.rows, ready: Data(),
                               hasPrimaryHistory: value.hasPrimaryHistory,
                               hasAlternateHistory: value.hasAlternateHistory)
            nextOrdinal = [0, 0]
            issuedOrdinal = [0, 0]
            remaining = [value.hasPrimaryHistory, value.hasAlternateHistory]
            historyRevision &+= 1
            hasCurrentSnapshot = true
            status = remaining.contains(true) ? .available : .complete
            return try DisplayGrid(cols: value.cols, rows: value.rows)

        case .page(let page):
            guard page.data.count <= PagedTerminalLimits.pageBytes else { return nil }
            guard inFlight.contains(page.request) else { return nil }
            if inFlight.first != page.request {
                bufferedPages[page.request.requestID] = page
                return nil
            }
            var currentPage: PagedTerminalPage? = page
            while let activePage = currentPage {
                currentPage = nil
                guard inFlight.first == activePage.request else { break }
                // The reply ends the network deadline. Never retry an individual
                // page whose native import may have committed.
                timeout?.cancel()
                timeout = nil
                let applyingGeneration = generation
                let result: PagedTerminalPageResult
                if activePage.data.isEmpty {
                    result = activePage.complete ? .applied : .failed
                } else if let historyImportTimeout {
                    result = try await rendererWait.run(timeout: historyImportTimeout) { [renderer] in
                        await renderer.appendHistory(activePage.data, screen: activePage.screen, generation: applyingGeneration)
                    }
                } else {
                    result = await renderer.appendHistory(activePage.data, screen: activePage.screen, generation: generation)
                }
                guard generation == applyingGeneration, inFlight.first == activePage.request else { return nil }
                inFlight.removeFirst()
                let screenIndex = Int(activePage.screen)
                switch result {
                case .applied:
                    if !activePage.data.isEmpty { historyRevision &+= 1 }
                    nextOrdinal[screenIndex] &+= 1
                    remaining[screenIndex] = !activePage.complete
                    if activePage.complete {
                        // Drop speculative trailing requests for this screen; their
                        // empty complete replies will be ignored benignly.
                        inFlight.removeAll { $0.screen == activePage.screen }
                        issuedOrdinal[screenIndex] = nextOrdinal[screenIndex]
                    }
                    if let nextHead = inFlight.first {
                        status = .loading
                        startHeadTimeout(for: nextHead)
                        if let buffered = bufferedPages.removeValue(forKey: nextHead.requestID) {
                            currentPage = buffered
                        } else if let bufferedFailure = bufferedFailures.removeValue(forKey: nextHead.requestID) {
                            applyUnavailable(bufferedFailure)
                        }
                    } else {
                        status = remaining.contains(true) ? .available : .complete
                    }
                case .requiresRecovery:
                    cancelPending()
                    status = .requiresRecovery
                case .stale:
                    cancelPending()
                    hasCurrentSnapshot = false
                    status = .requiresRecovery
                case .limit:
                    cancelPending()
                    status = .limit
                case .failed:
                    cancelPending()
                    retryRequest = activePage.request
                    status = .unavailable
                }
            }

        case .unavailable(let failure):
            guard inFlight.contains(failure.request) else { return nil }
            if inFlight.first == failure.request {
                applyUnavailable(failure)
            } else {
                bufferedFailures[failure.request.requestID] = failure
                return nil
            }

        case .output, .ended:
            break
        }
        updateHistoryBoundary()
        await continueViewportHistory()
        return nil
    }

    /// Only a user scroll starts history loading. Native viewport updates and
    /// completed pages can then continue it while the viewport remains near top.
    public func viewportDidChange(requestHistory: Bool = true) async {
        if requestHistory { hasViewportHistoryDemand = true }
        updateHistoryBoundary()
        await continueViewportHistory()
    }

    private func updateHistoryBoundary() {
        guard status == .requiresRecovery, hasViewportHistoryDemand, hasCurrentSnapshot else {
            isAtHistoryBoundary = false
            return
        }
        isAtHistoryBoundary = remaining.indices.contains {
            remaining[$0] && renderer.isAtHistoryTop(screen: UInt16($0), generation: generation)
        }
    }

    private func continueViewportHistory() async {
        guard hasViewportHistoryDemand else { return }
        await loadIfNeeded()
    }

    /// Called from scroll demand or a modest viewport poll. Pipelines up to
    /// `maxInFlightPages` (`>= 2` by default) consecutive page requests in
    /// flight so scrollback pagination avoids stop-and-wait stalls, while live
    /// output never waits for this operation.
    public func loadIfNeeded(prefetch: Bool = false) async {
        // Interactive scrollback demand pipelines `>= 2` pages in flight to
        // eliminate stop-and-wait latency; background idle prefetch stays 1-at-a-time.
        let pipelineLimit = prefetch ? 1 : maxInFlightPages
        guard (status == .available || status == .loading),
              inFlight.count < pipelineLimit,
              let checkpoint else { return }
        let startGeneration = generation
        while inFlight.count < pipelineLimit {
            guard generation == startGeneration,
                  (status == .available || status == .loading) else { return }
            guard let screen = (0..<2).first(where: {
                remaining[$0] && (prefetch || renderer.isNearHistoryTop(screen: UInt16($0), generation: generation))
            }) else { return }
            let request: PagedTerminalHistoryRequest
            let isRetry: Bool
            if let retry = retryRequest, retry.screen == UInt16(screen), inFlight.isEmpty {
                request = retry
                retryRequest = nil
                isRetry = true
            } else {
                nextRequestID &+= 1
                request = PagedTerminalHistoryRequest(
                    incarnation: checkpoint.incarnation, checkpointID: checkpoint.id,
                    requestID: nextRequestID, ordinal: issuedOrdinal[screen], screen: UInt16(screen)
                )
                isRetry = false
            }
            issuedOrdinal[screen] = max(issuedOrdinal[screen], request.ordinal &+ 1)
            inFlight.append(request)
            status = .loading
            if inFlight.count == 1 {
                startHeadTimeout(for: request)
            }
            do {
                try await send(.history(request))
            } catch {
                guard generation == startGeneration, inFlight.contains(request) else { return }
                let failedHead = inFlight.first ?? request
                cancelPending()
                retryRequest = failedHead
                status = .unavailable
                return
            }
            guard generation == startGeneration else { return }
            if isRetry { break }
        }
    }

    private func applyUnavailable(_ failure: PagedTerminalHistoryFailure) {
        cancelPending()
        switch failure.reason {
        case .expired, .incompatible: status = .requiresRecovery
        // The host's limit is an encoded PAGE budget. Native retention
        // refusals arrive separately from renderer.appendHistory above.
        case .limit: status = .pageTooLarge
        case .unavailable:
            retryRequest = failure.request
            status = .unavailable
        }
    }

    private func startHeadTimeout(for request: PagedTerminalHistoryRequest) {
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: self?.requestTimeout ?? .seconds(15)) } catch { return }
            guard let self, self.inFlight.first == request else { return }
            self.cancelPending()
            self.retryRequest = request
            self.status = .unavailable
        }
    }

    public func retry() async {
        guard status == .unavailable else { return }
        status = .available
        await loadIfNeeded()
    }

    /// A replacement changes the reading position. Call only after explicit
    /// recovery or an initial layout resize before history interaction. Loaded content remains until READY.
    public func recover() async {
        guard status != .installing, checkpoint != nil || status == .requiresRecovery else { return }
        cancelPending()
        // Fence a prior send that can finish after its timeout and a retry.
        generation &+= 1
        hasCurrentSnapshot = false
        // Explicit recovery must accept READY even when the host returns the
        // same identity. The renderer retains loaded content until it arrives.
        checkpoint = nil
        status = .installing
        let recoveringGeneration = generation
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: self?.requestTimeout ?? .seconds(15)) } catch { return }
            guard let self, self.generation == recoveringGeneration, self.status == .installing else { return }
            self.status = .requiresRecovery
        }
        do { try await send(.checkpoint) }
        catch {
            guard generation == recoveringGeneration else { return }
            status = .requiresRecovery
        }
    }

    /// Keep the live terminal visible while offering a fresh history snapshot.
    public func invalidateHistory() {
        cancelPending()
        status = .requiresRecovery
        updateHistoryBoundary()
    }

    /// Cancels any in-flight history requests while preserving the installed
    /// checkpoint identity and loaded page ordinals so a brief mobile fast-resume
    /// (`resumeAck`) keeps scrollback intact without re-downloading history.
    /// If the replacement transport sends a fresh `.checkpoint` instead of
    /// `.resumeAck` (even with the same incarnation/id), `suspendedForFastResume`
    /// ensures the replacement checkpoint is installed rather than deduplicated.
    public func suspendForFastResume() {
        suspendedForFastResume = true
        cancelPending()
        if status == .loading {
            status = remaining.contains(true) ? .available : .complete
        }
    }

    /// Confirms that the replacement transport resumed via delta catch-up
    /// (`.resumeAck`), preserving the existing checkpoint and scrollback.
    public func completeFastResume() {
        suspendedForFastResume = false
    }

    public func disconnect() {
        suspendedForFastResume = false
        hasViewportHistoryDemand = false
        isAtHistoryBoundary = false
        hasCurrentSnapshot = false
        generation &+= 1
        cancelPending()
        rendererWait.cancel()
        checkpoint = nil
        retryRequest = nil
        remaining = [false, false]
        nextOrdinal = [0, 0]
        issuedOrdinal = [0, 0]
        status = .inactive
    }

    private func cancelPending() {
        timeout?.cancel()
        timeout = nil
        inFlight.removeAll()
        bufferedPages.removeAll()
        bufferedFailures.removeAll()
        issuedOrdinal = nextOrdinal
    }
}

/// Starting another operation on this instance cancels the previous wait.
/// Use independent waits for concurrent output parsing and history imports.
@MainActor
package final class TerminalRendererWait {
    package init() {}

    private struct RendererOperation {
        let id: UUID
        let deadline: Task<Void, Never>
        let cancel: () -> Void
    }
    // Renderer waits and network page requests can overlap. Keep their
    // deadlines separate so a grid update cannot disable a page timeout.
    private var rendererOperation: RendererOperation?

    var deadline: Task<Void, Never>? { rendererOperation?.deadline }

    func cancel() {
        rendererOperation?.cancel()
        rendererOperation?.deadline.cancel()
        rendererOperation = nil
    }

    /// Native queues may ignore cancellation. Release the caller without
    /// joining parked work, and discard its eventual result.
    package func run<Value: Sendable>(
        timeout: Duration, _ operation: @escaping @MainActor () async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        cancel()
        let id = UUID()
        let result = AsyncStream<Result<Value, any Error>>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let work = Task {
            do {
                try Task.checkCancellation()
                let value = try await operation()
                result.continuation.yield(.success(value))
            } catch {
                result.continuation.yield(.failure(error))
            }
            result.continuation.finish()
        }
        let deadline = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            result.continuation.yield(.failure(PagedTerminalCoordinator.RestoreError.timedOut))
            result.continuation.finish()
        }
        rendererOperation = RendererOperation(id: id, deadline: deadline, cancel: {
            work.cancel()
            result.continuation.finish()
        })
        defer {
            work.cancel()
            deadline.cancel()
            result.continuation.finish()
            if rendererOperation?.id == id { rendererOperation = nil }
        }
        for await completion in result.stream {
            try Task.checkCancellation()
            return try completion.get()
        }
        throw CancellationError()
    }
}
