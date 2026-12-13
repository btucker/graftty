#if canImport(UIKit)
import Foundation
import GhosttyTerminal
import GrafttyProtocol
import GrafttyRemoteClient

@MainActor
final class MobilePagedTerminalRenderer: PagedTerminalRenderer {
    nonisolated static var isSupported: Bool {
        #if GRAFTTY_PAGED_HISTORY
        true
        #else
        false
        #endif
    }
    private let session: InMemoryTerminalSession
    private let additionalHistoryRows: () -> UInt32
    private let prepareGrid: (UInt16, UInt16) -> Void
    private let gridMatches: (UInt16, UInt16) -> Bool
    private var mayHaveSourceGrid = false

    init(session: InMemoryTerminalSession, additionalHistoryRows: @escaping () -> UInt32 = { 0 }, gridMatches: @escaping (UInt16, UInt16) -> Bool = { _, _ in false }, prepareGrid: @escaping (UInt16, UInt16) -> Void) {
        self.session = session
        self.additionalHistoryRows = additionalHistoryRows
        self.prepareGrid = prepareGrid
        self.gridMatches = gridMatches
    }

    func install(_ checkpoint: PagedTerminalCheckpoint, generation: UInt64) async throws {
        #if GRAFTTY_PAGED_HISTORY
        try await setSourceGrid(cols: checkpoint.cols, rows: checkpoint.rows)
        prepareGrid(checkpoint.cols, checkpoint.rows)
        guard await session.installSnapshot(checkpoint.ready, generation: generation) else {
            throw Error.invalidSnapshot
        }
        #else
        throw Error.invalidSnapshot
        #endif
    }

    func flushOutput() async throws {
        #if GRAFTTY_PAGED_HISTORY
        // A detached surface has no earlier output to drain. Grid readiness
        // is checked separately when the mounted view is resized.
        _ = await session.flushOutput()
        #endif
        try Task.checkCancellation()
    }

    func setSourceGrid(cols: UInt16, rows: UInt16) async throws {
        #if GRAFTTY_PAGED_HISTORY
        try Task.checkCancellation()
        // Pin the parser in stream order without refitting the owner's view.
        // Acknowledging a resize must not create another physical resize.
        // SessionClient publishes the committed grid to followers afterward.
        try await flushOutput()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        // Record intent before awaiting native work: a canceled transport may
        // have applied the pin before its Swift continuation resumes.
        mayHaveSourceGrid = true
        while true {
            try Task.checkCancellation()
            // Sharing receive()'s queue fences earlier VT and page imports.
            if await session.setSourceGrid(columns: cols, rows: rows) { break }
            guard ContinuousClock.now < deadline else { throw Error.gridUnavailable }
            try await Task.sleep(for: .milliseconds(10))
        }
        try Task.checkCancellation()
        #else
        try await resize(cols: cols, rows: rows)
        #endif
    }

    func releaseSourceGrid() async throws {
        #if GRAFTTY_PAGED_HISTORY
        guard mayHaveSourceGrid else { return }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while true {
            try Task.checkCancellation()
            if await session.clearSourceGrid() { break }
            guard ContinuousClock.now < deadline else { throw Error.gridUnavailable }
            try await Task.sleep(for: .milliseconds(10))
        }
        mayHaveSourceGrid = false
        try Task.checkCancellation()
        #endif
    }

    func resize(cols: UInt16, rows: UInt16) async throws {
        try Task.checkCancellation()
        guard !nativeGridMatches(cols: cols, rows: rows) else { return }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        // receive() queues VT bytes. Drain them before layout can change the
        // native grid, otherwise the resize could overtake older output.
        try await flushOutput()
        try Task.checkCancellation()
        prepareGrid(cols, rows)
        // Layout owns the local grid. Wait outside Ghostty's renderer lock
        // until SwiftUI has fitted the mounted view to the authoritative grid.
        while !nativeGridMatches(cols: cols, rows: rows) {
            guard ContinuousClock.now < deadline else { throw Error.gridUnavailable }
            try await Task.sleep(for: .milliseconds(10))
        }
        try Task.checkCancellation()
    }

    private func nativeGridMatches(cols: UInt16, rows: UInt16) -> Bool {
        #if GRAFTTY_PAGED_HISTORY
        session.gridMatches(columns: cols, rows: rows)
        #else
        gridMatches(cols, rows)
        #endif
    }

    func appendHistory(_ data: Data, screen: UInt16, generation: UInt64) async -> PagedTerminalPageResult {
        #if GRAFTTY_PAGED_HISTORY
        switch await session.appendHistory(data, generation: generation, screen: screen) {
        case .applied: return .applied
        case .requiresRecovery: return .requiresRecovery
        case .limitReached: return .limit
        case .stale: return .stale
        case .failed: return .failed
        }
        #else
        return .failed
        #endif
    }

    func isNearHistoryTop(screen: UInt16, generation: UInt64) -> Bool {
        #if GRAFTTY_PAGED_HISTORY
        // The fitted follower can display rows above the native viewport.
        // Treat those visible rows as demand even while the live grid stays
        // at the bottom. The native check still gates screen and generation.
        session.nearHistoryTop(generation: generation, screen: screen,
                               thresholdRows: max(20, additionalHistoryRows()))
        #else
        false
        #endif
    }

    func isAtHistoryTop(screen: UInt16, generation: UInt64) -> Bool {
        #if GRAFTTY_PAGED_HISTORY
        // At the top of a tall pane the oldest row is on the history
        // display, so the native viewport starts below it.
        session.nearHistoryTop(generation: generation, screen: screen, thresholdRows: additionalHistoryRows())
        #else
        false
        #endif
    }

    enum Error: Swift.Error { case gridUnavailable, invalidSnapshot }
}
#endif
