import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyRemoteClient

@MainActor
struct PagedTerminalCoordinatorTests {
    @Test("@spec TERM-12.73: While retained terminal history remains readable, the application shall show checkpoint recovery only after user history interaction at the oldest loaded boundary on Mac and mobile, preserve retained content, and hide the warning when the reader moves away.", arguments: [false, true])
    func recoveryWarningFollowsHistoryBoundary(nativeRejection: Bool) async throws {
        let surface = Surface()
        surface.nearTop = true
        var requests: [PagedTerminalRequest] = []
        let coordinator = PagedTerminalCoordinator(renderer: surface) { requests.append($0) }
        try await coordinator.handle(.checkpoint(checkpoint(1)))
        await coordinator.viewportDidChange()
        guard requests.count == 2,
              case .history(let first) = requests[0],
              case .history(let second) = requests[1] else {
            Issue.record("expected 2 pipelined history requests"); return
        }
        try await coordinator.handle(.page(page(first)))
        #expect(surface.pages == [0])
        let requestCountAfterFirst = requests.count

        // A request can finish after the reader has scrolled away from the top.
        surface.nearTop = false
        if nativeRejection {
            surface.result = .requiresRecovery
            try await coordinator.handle(.page(page(second)))
        } else {
            try await coordinator.handle(.unavailable(.init(request: second, reason: .expired)))
        }
        #expect(coordinator.status == .requiresRecovery)
        #expect(!coordinator.showsHistoryRecovery)
        #expect(surface.installed == [1])
        #expect(surface.pages == [0])

        // The prefetch threshold is not the oldest loaded boundary.
        surface.nearTop = true
        await coordinator.viewportDidChange()
        #expect(!coordinator.showsHistoryRecovery)
        surface.atTop = true
        await coordinator.viewportDidChange()
        #expect(coordinator.showsHistoryRecovery)
        surface.atTop = false
        await coordinator.viewportDidChange(requestHistory: false)
        #expect(!coordinator.showsHistoryRecovery)
        #expect(coordinator.status == .requiresRecovery)
        #expect(requests.count == requestCountAfterFirst, "Viewport changes must not retry or replace the snapshot")
        #expect(surface.pages == [0])
        coordinator.disconnect()
        #expect(!coordinator.showsHistoryRecovery)
    }

    @Test("A background history failure waits for user interaction before showing recovery")
    func backgroundFailureDoesNotDemandRecovery() async throws {
        let surface = Surface()
        surface.nearTop = true
        surface.atTop = true
        var requests: [PagedTerminalRequest] = []
        let coordinator = PagedTerminalCoordinator(renderer: surface) { requests.append($0) }
        try await coordinator.handle(.checkpoint(checkpoint(1)))
        await coordinator.loadIfNeeded(prefetch: true)
        guard case .history(let request) = try #require(requests.last) else { return }
        try await coordinator.handle(.unavailable(.init(request: request, reason: .expired)))
        await coordinator.viewportDidChange(requestHistory: false)
        #expect(!coordinator.showsHistoryRecovery)
        await coordinator.viewportDidChange()
        #expect(coordinator.showsHistoryRecovery)
        coordinator.invalidateHistory()
        #expect(coordinator.showsHistoryRecovery, "Invalidation preserves the reader's history intent")
        await coordinator.recover()
        #expect(!coordinator.showsHistoryRecovery)
        try await coordinator.handle(.checkpoint(checkpoint(2)))
        coordinator.invalidateHistory()
        #expect(!coordinator.showsHistoryRecovery, "A new checkpoint clears earlier scroll intent")
        coordinator.disconnect()
    }

    @Test("A stale native attachment keeps recovery available without a usable history boundary")
    func staleAttachmentKeepsRecoveryActionable() async throws {
        let surface = Surface()
        surface.nearTop = true
        surface.result = .stale
        var requests: [PagedTerminalRequest] = []
        let coordinator = PagedTerminalCoordinator(renderer: surface) { requests.append($0) }
        try await coordinator.handle(.checkpoint(checkpoint(1)))
        await coordinator.viewportDidChange()
        guard case .history(let request) = try #require(requests.first) else { return }
        try await coordinator.handle(.page(page(request)))
        #expect(coordinator.status == .requiresRecovery)
        #expect(coordinator.showsHistoryRecovery)
        try await coordinator.handle(.checkpoint(checkpoint(1)))
        #expect(surface.installed == [1], "A stale attachment still requires explicit recovery, not a duplicate checkpoint")
        #expect(coordinator.showsHistoryRecovery)
        coordinator.disconnect()
    }

    @Test("@spec TERM-12.60: When a remote viewer scrolls toward unloaded history, the application shall pipeline a bounded window of at least two history pages in flight and continue only while the viewport needs history, without initial prefetch or recurring polling.")
    func viewportDemandStartsAndContinuesBoundedHistory() async throws {
        let surface = Surface()
        surface.nearTop = true
        var requests: [PagedTerminalRequest] = []
        let coordinator = PagedTerminalCoordinator(renderer: surface) { requests.append($0) }
        try await coordinator.handle(.checkpoint(checkpoint(1)))
        await coordinator.viewportDidChange(requestHistory: false)
        #expect(requests.isEmpty, "A checkpoint or native scrollbar update is not scroll demand")
        await coordinator.viewportDidChange()
        await coordinator.viewportDidChange()
        #expect(requests.count == 2, "Bounded pipelining keeps at least 2 requests in flight")
        guard case .history(let first) = requests[0],
              case .history(let second) = requests[1] else {
            Issue.record("expected pipelined requests"); return
        }
        #expect(first.ordinal == 0)
        #expect(second.ordinal == 1)
        try await coordinator.handle(.page(page(first)))
        #expect(requests.count == 3, "A completed page advances the pipeline while viewport demand continues")
        guard case .history(let third) = requests[2] else { return }
        #expect(third.ordinal == 2)
        surface.nearTop = false
        try await coordinator.handle(.page(page(second)))
        try await coordinator.handle(.page(page(third)))
        #expect(requests.count == 3, "Scrolling away stops further requests")
        try await coordinator.handle(.checkpoint(checkpoint(2)))
        surface.nearTop = true
        await coordinator.viewportDidChange(requestHistory: false)
        #expect(requests.count == 3, "A replacement checkpoint clears old scroll demand")
        coordinator.disconnect()
        await coordinator.viewportDidChange()
        #expect(requests.count == 3)
    }

    @Test("@spec TERM-12.55: When a checkpoint installation completes or fails in the current attachment, the application shall retain only its latest elapsed installation duration and outcome for diagnosis without retaining snapshot contents.")
    func checkpointDiagnosticsReplacePreviousMeasurement() async throws {
        struct InvalidSnapshot: Error { }
        let surface = Surface()
        var ticks: UInt64 = 0
        surface.onInstall = { ticks += 5_000_000 }
        let coordinator = PagedTerminalCoordinator(renderer: surface, diagnosticNow: { ticks }) { _ in }
        #expect(coordinator.lastRestoreDiagnostic == nil)
        try await coordinator.handle(.checkpoint(checkpoint(1)))
        #expect(coordinator.lastRestoreDiagnostic?.outcome == .installed)
        #expect(coordinator.lastRestoreDiagnostic?.elapsedMilliseconds == 5)
        surface.installError = InvalidSnapshot()
        await #expect(throws: InvalidSnapshot.self) { try await coordinator.handle(.checkpoint(checkpoint(2))) }
        #expect(coordinator.lastRestoreDiagnostic?.outcome == .failed)
        #expect(coordinator.lastRestoreDiagnostic?.elapsedMilliseconds == 5)
        coordinator.disconnect()
    }

    @Test("@spec TERM-12.23: When a Mac attachment prefetches older history, the application shall install the current screen first and fetch at most one bounded history page at a time, including history on the inactive screen.")
    func backgroundHistoryFollowsScreen() async throws {
        let surface = Surface()
        surface.nearTop = false
        var requests: [PagedTerminalRequest] = []
        let coordinator = PagedTerminalCoordinator(renderer: surface) { requests.append($0) }
        await coordinator.loadIfNeeded(prefetch: true)
        #expect(requests.isEmpty)
        try await coordinator.handle(.checkpoint(.init(
            incarnation: 1, id: 1, cols: 80, rows: 24, ready: Data([1]),
            hasPrimaryHistory: true, hasAlternateHistory: true
        )))
        #expect(coordinator.historyRevision == 1)
        #expect(surface.installed == [1])
        #expect(requests.isEmpty)
        await coordinator.loadIfNeeded(prefetch: true)
        await coordinator.loadIfNeeded(prefetch: true)
        #expect(requests.count == 1)
        guard case .history(let first) = try #require(requests.first) else { return }
        #expect(first.screen == 0)
        try await coordinator.handle(.page(.init(
            incarnation: first.incarnation, checkpointID: first.checkpointID,
            requestID: first.requestID, ordinal: first.ordinal, screen: first.screen,
            data: Data([1]), complete: true
        )))
        await coordinator.loadIfNeeded(prefetch: true)
        #expect(coordinator.historyRevision == 2)
        guard case .history(let second) = try #require(requests.last) else { return }
        #expect(second.screen == 1)
        #expect(second.ordinal == 0)
        coordinator.disconnect()
    }

    @Test("A duplicate checkpoint cannot republish a grid superseded by live output")
    func duplicateCheckpointDoesNotCommitStaleGrid() async throws {
        let surface = Surface()
        let coordinator = PagedTerminalCoordinator(renderer: surface) { _ in }
        let first = checkpoint(1)
        #expect(try await coordinator.handle(.checkpoint(first)) == DisplayGrid(cols: first.cols, rows: first.rows))
        #expect(try await coordinator.handle(.grid(cols: 41, rows: 23)) == DisplayGrid(cols: 41, rows: 23))
        #expect(try await coordinator.handle(.checkpoint(first)) == nil)
        #expect(coordinator.historyRevision == 1)
        #expect(surface.installed == [1])
        coordinator.disconnect()
    }

    @Test("Retry accepts a delayed response to the original timed-out page request")
    func retryPreservesRequestIdentity() async throws {
        let surface = Surface()
        surface.nearTop = true
        var requests: [PagedTerminalRequest] = []
        let coordinator = PagedTerminalCoordinator(renderer: surface, requestTimeout: .milliseconds(30)) {
            requests.append($0)
        }
        try await coordinator.handle(.checkpoint(checkpoint(1)))
        await coordinator.loadIfNeeded()
        guard case .history(let original) = try #require(requests.first) else { return }
        let timeout = try #require(coordinator.timeoutTaskForTesting)
        await timeout.value
        #expect(coordinator.status == .unavailable)
        await coordinator.retry()
        #expect(requests.last == .history(original))
        try await coordinator.handle(.page(page(original)))
        #expect(surface.pages == [0])
        #expect(coordinator.status == .available)
        coordinator.disconnect()
    }
    @Test("A received page cannot time out while the renderer is importing it")
    func importOutlivesNetworkTimeout() async throws {
        let surface = Surface()
        surface.nearTop = true
        surface.holdImport = true
        var requests: [PagedTerminalRequest] = []
        // Cancellation completes the timeout task immediately, so this test
        // can use the production timeout without racing page delivery.
        let coordinator = PagedTerminalCoordinator(renderer: surface) {
            requests.append($0)
        }
        try await coordinator.handle(.checkpoint(checkpoint(1)))
        await coordinator.loadIfNeeded()
        guard case .history(let request) = try #require(requests.first) else { return }
        let timeout = try #require(coordinator.timeoutTaskForTesting)
        let importTask = Task { try await coordinator.handle(.page(page(request))) }
        while surface.importContinuation == nil { await Task.yield() }
        await timeout.value
        #expect(timeout.isCancelled)
        #expect(coordinator.status == .loading)
        surface.holdImport = false
        surface.importContinuation?.resume()
        _ = try await importTask.value
        await coordinator.loadIfNeeded()
        guard case .history(let next) = try #require(requests.dropFirst().first) else { return }
        #expect(next.ordinal == 1)
        #expect(surface.pages.count == 1)
        coordinator.disconnect()
    }
    @Test("A checkpoint makes the screen usable without requesting any older page")
    func screenBeforeHistory() async throws {
        let surface = Surface()
        var requests: [PagedTerminalRequest] = []
        let coordinator = PagedTerminalCoordinator(renderer: surface) { requests.append($0) }
        try await coordinator.handle(.checkpoint(checkpoint(1)))
        #expect(surface.installed == [1])
        #expect(requests.isEmpty)
        #expect(coordinator.status == .available)
        surface.nearTop = true
        await coordinator.loadIfNeeded()
        #expect(requests.count == 2)
        await coordinator.loadIfNeeded()
        #expect(requests.count == 2)
    }

    @Test("@spec TERM-12.4: When a history page arrives, the application shall validate its session incarnation, checkpoint, screen, and page position before importing it, reject stale or duplicate pages, and preserve a contiguous history range without mixing content across checkpoints.")
    func rejectsStaleAndDuplicatePages() async throws {
        let surface = Surface()
        surface.nearTop = true
        var requests: [PagedTerminalRequest] = []
        let coordinator = PagedTerminalCoordinator(renderer: surface) { requests.append($0) }
        try await coordinator.handle(.checkpoint(checkpoint(1)))
        await coordinator.loadIfNeeded()
        guard case .history(let first) = try #require(requests.first) else {
            Issue.record("expected history request"); return
        }
        try await coordinator.handle(.checkpoint(checkpoint(2)))
        try await coordinator.handle(.page(page(first)))
        #expect(surface.pages.isEmpty)
        let beforeSecondLoad = requests.count
        await coordinator.loadIfNeeded()
        guard case .history(let current) = requests[beforeSecondLoad] else { return }
        try await coordinator.handle(.page(page(current)))
        try await coordinator.handle(.page(page(current)))
        #expect(surface.pages == [0])
        guard case .history(let next) = requests[beforeSecondLoad + 1] else { return }
        #expect(next.ordinal == 1)
    }

    @Test("A width change keeps loaded content and requests a replacement only after explicit recovery")
    func resizeRequiresExplicitRecovery() async throws {
        let surface = Surface()
        surface.nearTop = true
        surface.result = .requiresRecovery
        var requests: [PagedTerminalRequest] = []
        let coordinator = PagedTerminalCoordinator(renderer: surface) { requests.append($0) }
        try await coordinator.handle(.checkpoint(checkpoint(1)))
        await coordinator.loadIfNeeded()
        guard case .history(let request) = try #require(requests.first) else { return }
        let countBeforeFailure = requests.count
        try await coordinator.handle(.page(page(request)))
        #expect(coordinator.status == .requiresRecovery)
        #expect(surface.installed == [1])
        await coordinator.loadIfNeeded()
        #expect(requests.count == countBeforeFailure)
        await coordinator.recover()
        #expect(requests.last == .checkpoint)
        #expect(surface.installed == [1])
    }

    @Test("Page failure and disconnect leave existing content intact")
    func failureAndDisconnect() async throws {
        let surface = Surface()
        surface.nearTop = true
        var requests: [PagedTerminalRequest] = []
        let coordinator = PagedTerminalCoordinator(renderer: surface) { requests.append($0) }
        try await coordinator.handle(.checkpoint(checkpoint(1)))
        await coordinator.loadIfNeeded()
        guard case .history(let request) = try #require(requests.first) else { return }
        try await coordinator.handle(.unavailable(.init(request: request, reason: .expired)))
        #expect(coordinator.status == .requiresRecovery)
        coordinator.disconnect()
        try await coordinator.handle(.page(page(request)))
        #expect(surface.pages.isEmpty)
        #expect(surface.installed == [1])
    }

    @Test("@spec TERM-12.44: If the host cannot fit a history row within its page transport budget, then the application shall distinguish that refusal from local memory exhaustion, stop automatic retries, and preserve loaded content until explicit checkpoint recovery.")
    func hostPageBudgetIsDistinctFromLocalRetention() async throws {
        let surface = Surface()
        surface.nearTop = true
        var requests: [PagedTerminalRequest] = []
        let coordinator = PagedTerminalCoordinator(renderer: surface) { requests.append($0) }
        try await coordinator.handle(.checkpoint(checkpoint(1)))
        await coordinator.loadIfNeeded()
        guard requests.count >= 2,
              case .history(let first) = requests[0],
              case .history(let second) = requests[1] else { return }
        try await coordinator.handle(.page(page(first)))
        let countBeforeLimit = requests.count
        try await coordinator.handle(.unavailable(.init(request: second, reason: .limit)))
        #expect(String(describing: coordinator.status) == "pageTooLarge")
        await coordinator.loadIfNeeded(prefetch: true)
        await coordinator.retry()
        #expect(requests.count == countBeforeLimit)
        #expect(surface.pages == [0])
        await coordinator.recover()
        #expect(requests.last == .checkpoint)
        #expect(surface.pages == [0])
        try await coordinator.handle(.checkpoint(checkpoint(2)))
        surface.result = .limit
        let beforeSecondCheckpointLoad = requests.count
        await coordinator.loadIfNeeded()
        guard case .history(let next) = requests[beforeSecondCheckpointLoad] else { return }
        try await coordinator.handle(.page(page(next)))
        #expect(coordinator.status == .limit)
        coordinator.disconnect()
    }

    @Test("@spec TERM-12.67: If an expired history recovery finishes after a newer recovery begins, then the application shall ignore the stale completion and preserve the newer recovery state.")
    func expiredRecoveryCannotOverwriteNewAttempt() async throws {
        let surface = Surface()
        var firstSend: CheckedContinuation<Void, any Error>?
        var attempts = 0
        let coordinator = PagedTerminalCoordinator(renderer: surface, requestTimeout: .milliseconds(20)) { _ in
            attempts += 1
            if attempts == 1 {
                try await withCheckedThrowingContinuation { firstSend = $0 }
            }
        }
        try await coordinator.handle(.checkpoint(checkpoint(1)))
        let first = Task { await coordinator.recover() }
        while firstSend == nil { await Task.yield() }
        await coordinator.timeoutTaskForTesting?.value
        #expect(coordinator.status == .requiresRecovery)
        await coordinator.recover()
        #expect(attempts == 2)
        firstSend?.resume(throwing: CancellationError())
        firstSend = nil
        await first.value
        #expect(coordinator.status == .installing)
        try await coordinator.handle(.checkpoint(checkpoint(2)))
        #expect(coordinator.status == .available)
        coordinator.disconnect()
    }

    private func checkpoint(_ id: UInt64) -> PagedTerminalCheckpoint {
        .init(incarnation: 7, id: id, cols: 80, rows: 24, ready: Data([1]),
              hasPrimaryHistory: true, hasAlternateHistory: false)
    }
    @Test("@spec TERM-12.51: If restoring a terminal checkpoint fails, then the application shall leave the restoring state, offer recovery from the live screen, and accept the same checkpoint when it arrives again.")
    func failedInstallLeavesRestoringState() async throws {
        struct Unmounted: Error {}
        let surface = Surface()
        surface.installError = Unmounted()
        let coordinator = PagedTerminalCoordinator(renderer: surface) { _ in }
        let value = PagedTerminalCheckpoint(incarnation: 1, id: 7, cols: 80, rows: 24, ready: Data([1]),
                                            hasPrimaryHistory: true, hasAlternateHistory: false)
        await #expect(throws: Unmounted.self) { try await coordinator.handle(.checkpoint(value)) }
        #expect(coordinator.status == .requiresRecovery)
        #expect(coordinator.showsHistoryRecovery, "Initial restore failure must remain actionable")

        surface.installError = nil
        try await coordinator.handle(.checkpoint(value))
        #expect(surface.installed == [7])
        #expect(coordinator.status == .available)
    }

    @Test("@spec TERM-12.52: If a terminal checkpoint installation stalls, then the application shall fail the attachment within its restore deadline, leave the restoring state, and reject late completion from the stalled installation.")
    func stalledInstallFailsWithoutWaitingForRendererCancellation() async throws {
        let surface = Surface()
        surface.holdInstall = true
        var requests: [PagedTerminalRequest] = []
        let coordinator = PagedTerminalCoordinator(renderer: surface, requestTimeout: .milliseconds(30)) { requests.append($0) }
        let installation = Task { try await coordinator.handle(.checkpoint(checkpoint(1))) }
        while surface.installContinuation == nil { await Task.yield() }
        defer { surface.installContinuation?.resume(); surface.installContinuation = nil }
        // The renderer deliberately ignores cancellation. A task-group race
        // would hang waiting for this operation even after the deadline fires.
        let deadline = try #require(coordinator.timeoutTaskForTesting)
        await deadline.value
        await #expect(throws: PagedTerminalCoordinator.RestoreError.timedOut) { try await installation.value }
        #expect(coordinator.status == .requiresRecovery)
        #expect(coordinator.lastRestoreDiagnostic?.outcome == .timedOut)
        surface.holdInstall = false
        try await coordinator.handle(.checkpoint(checkpoint(2)))
        surface.installContinuation?.resume()
        surface.installContinuation = nil
        while !surface.installed.contains(1) { await Task.yield() }
        #expect(coordinator.status == .available)
        surface.nearTop = true
        await coordinator.loadIfNeeded()
        guard case .history(let request) = try #require(requests.last) else { return }
        #expect(request.checkpointID == 2)
        coordinator.disconnect()
    }

    @Test("@spec TERM-12.54: If applying a terminal source grid stalls, then the application shall fail the attachment within its restore deadline and release the wait on disconnect or cancellation so recovery can replace the stalled renderer.", arguments: ["timeout", "disconnect", "cancel"])
    func stalledGridReleasesWait(reason: String) async throws {
        let surface = Surface()
        surface.holdGrid = true
        let coordinator = PagedTerminalCoordinator(renderer: surface, requestTimeout: .milliseconds(30)) { _ in }
        let applying = Task { try await coordinator.handle(.grid(cols: 120, rows: 40)) }
        while surface.gridContinuation == nil { await Task.yield() }
        defer { surface.gridContinuation?.resume(); surface.gridContinuation = nil }
        let deadline = try #require(coordinator.timeoutTaskForTesting)
        if reason == "timeout" {
            await deadline.value
            await #expect(throws: PagedTerminalCoordinator.RestoreError.timedOut) { try await applying.value }
        } else {
            if reason == "disconnect" { coordinator.disconnect() } else { applying.cancel() }
            await #expect(throws: CancellationError.self) { try await applying.value }
        }
        surface.holdGrid = false
        #expect(try await coordinator.handle(.grid(cols: 80, rows: 24)) == DisplayGrid(cols: 80, rows: 24))
        coordinator.disconnect()
    }

    @Test("A source-grid wait preserves the pending history request's deadline")
    func gridWaitKeepsHistoryDeadline() async throws {
        let surface = Surface()
        surface.nearTop = true
        let coordinator = PagedTerminalCoordinator(renderer: surface) { _ in }
        try await coordinator.handle(.checkpoint(checkpoint(1)))
        await coordinator.loadIfNeeded()
        let historyDeadline = try #require(coordinator.timeoutTaskForTesting)
        surface.holdGrid = true
        let applying = Task { try await coordinator.handle(.grid(cols: 120, rows: 40)) }
        while surface.gridContinuation == nil { await Task.yield() }
        defer { surface.gridContinuation?.resume(); surface.gridContinuation = nil }
        #expect(!historyDeadline.isCancelled)
        coordinator.disconnect()
        await #expect(throws: CancellationError.self) { try await applying.value }
        #expect(historyDeadline.isCancelled)
    }

    @Test("Cancellation releases a stalled checkpoint wait before its renderer completes")
    func cancelStalledInstall() async throws {
        let surface = Surface()
        surface.holdInstall = true
        let coordinator = PagedTerminalCoordinator(renderer: surface) { _ in }
        let installation = Task { try await coordinator.handle(.checkpoint(checkpoint(1))) }
        while surface.installContinuation == nil { await Task.yield() }
        defer { surface.installContinuation?.resume(); surface.installContinuation = nil }
        installation.cancel()
        await #expect(throws: CancellationError.self) { try await installation.value }
        #expect(coordinator.status == .requiresRecovery)
        #expect(coordinator.lastRestoreDiagnostic?.outcome == .cancelled)
        coordinator.disconnect()
        #expect(coordinator.status == .inactive)
    }

    @Test("Disconnect releases a stalled checkpoint wait and preserves inactive status")
    func disconnectStalledInstall() async throws {
        let surface = Surface()
        surface.holdInstall = true
        let coordinator = PagedTerminalCoordinator(renderer: surface) { _ in }
        let installation = Task { try await coordinator.handle(.checkpoint(checkpoint(1))) }
        while surface.installContinuation == nil { await Task.yield() }
        defer { surface.installContinuation?.resume(); surface.installContinuation = nil }
        coordinator.disconnect()
        await #expect(throws: CancellationError.self) { try await installation.value }
        #expect(coordinator.status == .inactive)
    }

    @Test("Recovery can request a snapshot after the first installation fails")
    func recoverAfterFirstInstallFailure() async throws {
        struct Unmounted: Error {}
        let surface = Surface()
        surface.installError = Unmounted()
        var requests: [PagedTerminalRequest] = []
        let coordinator = PagedTerminalCoordinator(renderer: surface) { requests.append($0) }
        await #expect(throws: Unmounted.self) { try await coordinator.handle(.checkpoint(checkpoint(1))) }
        await coordinator.recover()
        #expect(requests == [.checkpoint])
        surface.installError = nil
        try await coordinator.handle(.checkpoint(checkpoint(1)))
        #expect(coordinator.status == .available)
        coordinator.disconnect()
    }

    @Test("Explicit recovery accepts a checkpoint with the same identity")
    func recoverWithSameCheckpoint() async throws {
        let surface = Surface()
        let coordinator = PagedTerminalCoordinator(renderer: surface) { _ in }
        try await coordinator.handle(.checkpoint(checkpoint(1)))
        await coordinator.recover()
        try await coordinator.handle(.checkpoint(checkpoint(1)))
        #expect(surface.installed == [1, 1])
        #expect(coordinator.status == .available)
        coordinator.disconnect()
    }

    private func page(_ request: PagedTerminalHistoryRequest) -> PagedTerminalPage {
        .init(incarnation: request.incarnation, checkpointID: request.checkpointID,
              requestID: request.requestID, ordinal: request.ordinal, screen: request.screen,
              data: Data([2]), complete: false)
    }
    private final class Surface: PagedTerminalRenderer {
        var holdImport = false
        var importContinuation: CheckedContinuation<Void, Never>?
        var installed: [UInt64] = []
        var pages: [UInt16] = []
        var nearTop = false
        var atTop = false
        var result: PagedTerminalPageResult = .applied
        var installError: (any Error)?
        var holdInstall = false
        var installContinuation: CheckedContinuation<Void, Never>?
        var onInstall: (() -> Void)?
        var holdGrid = false
        var gridContinuation: CheckedContinuation<Void, Never>?
        func setSourceGrid(cols: UInt16, rows: UInt16) async throws {
            if holdGrid { await withCheckedContinuation { gridContinuation = $0 } }
        }
        func install(_ checkpoint: PagedTerminalCheckpoint, generation: UInt64) async throws {
            onInstall?()
            if let installError { throw installError }
            if holdInstall { await withCheckedContinuation { installContinuation = $0 } }
            installed.append(checkpoint.id)
        }
        func appendHistory(_ data: Data, screen: UInt16, generation: UInt64) async -> PagedTerminalPageResult {
            if holdImport { await withCheckedContinuation { importContinuation = $0 } }
            if result == .applied { pages.append(screen) }
            return result
        }
        func isNearHistoryTop(screen: UInt16, generation: UInt64) -> Bool { nearTop && screen == 0 }
        func isAtHistoryTop(screen: UInt16, generation: UInt64) -> Bool { atTop && screen == 0 }
    }
}
