#if canImport(UIKit)
import GhosttyTerminal
import GrafttyCommandUI
import GrafttyProtocol
import UIKit

/// The published terminal package reads only viewport rows, so this pages the native
/// viewport through the loaded scrollback in one main-actor turn and restores it.
extension TerminalInputContainerView: TerminalScrollback {
    private var railScrollbar: TerminalScrollbar? {
        #if GRAFTTY_PAGED_HISTORY
        return terminalView.surface?.currentScrollbar ?? snapshotScrollView.scrollbar
        #else
        return snapshotScrollView.scrollbar
        #endif
    }

    #if GRAFTTY_PAGED_HISTORY
    private func pagedScrollbackState(for surface: TerminalSurface) -> ScrollbackState? {
        guard let state = surface.currentHistoryState, state.totalRows > 0, state.columns > 0 else { return nil }
        return ScrollbackState(
            totalRows: Int(clamping: state.totalRows),
            viewportLength: Int(clamping: state.viewportLength),
            columns: Int(state.columns),
            historyDiscardGeneration: state.historyDiscardGeneration,
            historyReflowGeneration: state.historyReflowGeneration,
            historyPrependGeneration: state.historyPrependGeneration,
            screenGeneration: state.screenGeneration
        )
    }
    #endif

    public func scrollbackState() -> ScrollbackState? {
        #if GRAFTTY_PAGED_HISTORY
        if let surface = terminalView.surface, surface.currentHistoryState != nil {
            return pagedScrollbackState(for: surface)
        }
        #endif
        guard let scrollbar = railScrollbar, scrollbar.total > 0, scrollbar.len > 0 else { return nil }
        let columns = Int(terminalGridMetrics?.columns ?? 0)
        guard columns > 0 else { return nil }
        return ScrollbackState(
            totalRows: Int(clamping: scrollbar.total),
            viewportLength: Int(clamping: scrollbar.len),
            columns: columns
        )
    }

    public func scrollbackRows(limit: Int) -> ScrollbackRows? {
        scrollbackRows(fromRow: 0, limit: limit)
    }

    public func captureScrollback(limit: Int) -> ScrollbackRowDecoder {
        captureScrollback(fromRow: 0, limit: limit)
    }

    public func captureScrollback(fromRow: Int, limit: Int) -> ScrollbackRowDecoder {
        #if GRAFTTY_PAGED_HISTORY
        if let surface = terminalView.surface, surface.currentHistoryState != nil {
            guard let state = pagedScrollbackState(for: surface) else { return { nil } }
            let total = state.totalRows
            let first = ScrollbackRows.clampedFirstRow(fromRow: fromRow, limit: limit, totalRows: total)
            guard first < total else { return { ScrollbackRows(rows: [], firstRow: total, totalRows: total) } }
            let rowsPerChunk = ScrollbackRows.plainRowChunkSize(columns: state.columns)
            var chunks: [ScrollbackRows.PlainChunk] = []
            var before = total
            while before > first {
                let requested = UInt32(clamping: min(rowsPerChunk, before - first))
                guard let slice = surface.readPlainHistory(beforeRow: UInt64(before), rows: requested),
                      slice.rows > 0 else { return { nil } }
                let count = Int(slice.rows)
                chunks.append(ScrollbackRows.PlainChunk(bytes: slice.bytes, rows: count))
                before -= count
            }
            guard before == first, pagedScrollbackState(for: surface) == state else { return { nil } }
            let capturedChunks = chunks
            return {
                ScrollbackRows.decodePlainChunks(
                    capturedChunks,
                    missing: 0,
                    firstRow: first,
                    totalRows: total,
                    isCancelled: { Task.isCancelled }
                )
            }
        }
        #endif
        let snapshot = legacyScrollbackRows(fromRow: fromRow, limit: limit)
        return { snapshot }
    }

    public func scrollbackRows(fromRow: Int, limit: Int) -> ScrollbackRows? {
        captureScrollback(fromRow: fromRow, limit: limit)()
    }

    private func legacyScrollbackRows(fromRow: Int, limit: Int) -> ScrollbackRows? {
        guard let session = scrollbackSession, let surface = terminalView.surface,
              let scrollbar = railScrollbar, scrollbar.total > 0, scrollbar.len > 0 else { return nil }
        let total = Int(clamping: scrollbar.total), page = Int(clamping: scrollbar.len)
        let first = ScrollbackRows.clampedFirstRow(fromRow: fromRow, limit: limit, totalRows: total)
        guard first < total else { return ScrollbackRows(rows: [], firstRow: total, totalRows: total) }
        var rows = [String](repeating: "", count: total - first)
        defer { surface.scrollToRow(UInt(clamping: scrollbar.offset)) }
        var top = first
        while top < total {
            // scroll_to_row clamps the final page so it ends at the last row.
            let pageTop = max(0, min(top, total - page))
            surface.scrollToRow(UInt(pageTop))
            guard let text = session.readViewportRowsText() else { return nil }
            for (offset, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let row = pageTop + offset
                if row >= first, row < total { rows[row - first] = String(line) }
            }
            top = pageTop + page
        }
        return ScrollbackRows(rows: rows, firstRow: first, totalRows: total)
    }

    /// Reads row 0 without moving the viewport when paged plain history is available;
    /// otherwise falls back to paging row 0 and restoring the offset in one turn.
    public func firstRowText() -> String? {
        #if GRAFTTY_PAGED_HISTORY
        if let surface = terminalView.surface,
           let slice = surface.readPlainHistory(beforeRow: 1, rows: 1),
           slice.rows > 0 {
            return ScrollbackRows.splitPlainRows(slice.bytes, count: Int(slice.rows)).first
        }
        #endif
        guard let session = scrollbackSession, let surface = terminalView.surface,
              let scrollbar = railScrollbar, scrollbar.total > 0 else { return nil }
        let atTop = scrollbar.offset == 0
        if !atTop { surface.scrollToRow(0) }
        let text = session.readViewportRowsText()
        if !atTop { surface.scrollToRow(UInt(clamping: scrollbar.offset)) }
        return text.map { String($0.prefix { $0 != "\n" }) }
    }

    public func scroll(toRow row: Int) {
        readingPlace.forget()
        snapshotScrollView.reveal(row: UInt64(max(0, row)))
    }

    public var coveredTopRows: Int {
        let rowHeight = visibleRowHeight
        return rowHeight > 0 ? Int((topCoveredHeight / rowHeight).rounded(.up)) : 0
    }
}

/// Live terminal containers by host and session name, so Context can scroll
/// the agent pane. Two hosts can use the same session name.
@MainActor
final class MobileTerminalRegistry {
    static let shared = MobileTerminalRegistry()
    private struct Key: Hashable {
        let hostID: UUID
        let sessionName: String
    }
    private final class WeakContainer { weak var view: TerminalInputContainerView? ; init(_ view: TerminalInputContainerView) { self.view = view } }
    private var containers: [Key: WeakContainer] = [:]

    func register(_ view: TerminalInputContainerView, hostID: UUID, sessionName: String) {
        containers = containers.filter { $0.value.view != nil }
        containers[Key(hostID: hostID, sessionName: sessionName)] = WeakContainer(view)
    }

    func container(hostID: UUID, sessionName: String) -> TerminalInputContainerView? {
        containers[Key(hostID: hostID, sessionName: sessionName)]?.view
    }
}
#endif
