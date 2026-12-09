import Foundation
import GhosttyKit
import GrafttyCommandUI
import GrafttyProtocol

/// Native scrollback access for the timeline's jump to terminal and the scrollback map.
@MainActor
extension SurfaceHandle: TerminalScrollback {
    /// One row per physical row: a multi-row text read joins soft-wrapped rows,
    /// which would shift every later row index.
    func scrollbackRows(limit: Int) -> ScrollbackRows? {
        let decode = captureScrollback(limit: limit)
        return decode()
    }

    func captureScrollback(limit: Int) -> ScrollbackRowDecoder {
        captureScrollback(fromRow: 0, limit: limit)
    }

    func captureScrollback(fromRow: Int, limit: Int) -> ScrollbackRowDecoder {
        Self.captureScrollback(surface, reader: readerForScrollback(), total: Int(clamping: liveScrollbackTotal), fromRow: fromRow, limit: limit)
    }

    func scrollbackState() -> ScrollbackState? {
        Self.scrollbackState(surface, fallbackScrollbar: followerScrollbar)
    }

    func firstRowText() -> String? {
        #if GRAFTTY_PAGED_HISTORY
        let chunk = Self.readPlainChunk(surface, before: 1, requested: 1)
        guard chunk.rows > 0 else { return nil }
        return ScrollbackRows.splitPlainRows(chunk.bytes, count: chunk.rows).first
        #else
        let columns = ghostty_surface_size(surface).columns
        guard liveScrollbackTotal > 0, columns > 0 else { return nil }
        return Self.screenRow(surface, y: 0, columns: UInt32(columns))
        #endif
    }

    private var liveScrollbackTotal: UInt64 {
        #if GRAFTTY_PAGED_HISTORY
        var scrollbar = ghostty_action_scrollbar_s()
        ghostty_surface_read_scrollbar(surface, &scrollbar)
        return scrollbar.total
        #else
        return followerScrollbar.total
        #endif
    }

    func scroll(toRow row: Int) {
        defer { requestViewportHistory() }
        if followerPresentation?.reveal(row: UInt64(max(0, row))) == true { return }
        Self.scroll(surface, toRow: row)
    }

    static func scrollbackState(_ surface: ghostty_surface_t, fallbackScrollbar: ghostty_action_scrollbar_s = .init()) -> ScrollbackState? {
        #if GRAFTTY_PAGED_HISTORY
        var state = ghostty_history_state_s()
        ghostty_surface_read_history_state(surface, &state)
        guard state.total_rows > 0, state.columns > 0 else { return nil }
        return ScrollbackState(
            totalRows: Int(clamping: state.total_rows),
            viewportLength: Int(clamping: state.viewport_length),
            columns: Int(state.columns),
            historyDiscardGeneration: state.history_discard_generation,
            historyReflowGeneration: state.history_reflow_generation,
            historyPrependGeneration: state.history_prepend_generation,
            screenGeneration: state.screen_generation
        )
        #else
        let size = ghostty_surface_size(surface)
        guard size.columns > 0, fallbackScrollbar.total > 0 else { return nil }
        return ScrollbackState(
            totalRows: Int(clamping: fallbackScrollbar.total),
            viewportLength: Int(clamping: fallbackScrollbar.len),
            columns: Int(size.columns)
        )
        #endif
    }

    static func captureScrollback(_ surface: ghostty_surface_t, reader: MacPagedSurface, total: Int, fromRow: Int = 0, limit: Int) -> ScrollbackRowDecoder {
        let size = ghostty_surface_size(surface)
        let columns = UInt32(size.columns)
        guard total > 0, columns > 0 else { return { nil } }
        let windowFirst = max(0, total - max(0, limit))
        let first = min(total, max(windowFirst, fromRow))
        guard first < total else { return { ScrollbackRows(rows: [], firstRow: total, totalRows: total) } }
        #if GRAFTTY_PAGED_HISTORY
        let stamp = historyStamp(surface)
        return {
            guard !Task.isCancelled, reader.withSurface({ historyStamp($0) }) == stamp,
                  let history = captureHistory(reader, from: first, to: total, columns: Int(columns)) else { return nil }
            var rows = Array(repeating: "", count: history.missing)
            rows.reserveCapacity(total - first)
            for chunk in history.chunks.reversed() {
                guard !Task.isCancelled else { return nil }
                rows.append(contentsOf: ScrollbackRows.splitPlainRows(chunk.bytes, count: chunk.rows))
            }
            guard reader.withSurface({ historyStamp($0) }) == stamp else { return nil }
            return ScrollbackRows(rows: rows, firstRow: first, totalRows: total)
        }
        #else
        let rows = (first..<total).map { Self.screenRow(surface, y: UInt32(clamping: $0), columns: columns) }
        return { ScrollbackRows(rows: rows, firstRow: first, totalRows: total) }
        #endif
    }

    static func scroll(_ surface: ghostty_surface_t, toRow row: Int) {
        let action = "scroll_to_row:\(max(0, row))"
        _ = action.withCString { ghostty_surface_binding_action(surface, $0, UInt(action.utf8.count)) }
    }

    #if !GRAFTTY_PAGED_HISTORY
    private static func screenRow(_ surface: ghostty_surface_t, y: UInt32, columns: UInt32) -> String {
        row(surface, tag: GHOSTTY_POINT_SCREEN, y: y, columns: columns)
    }

    private static func row(_ surface: ghostty_surface_t, tag: ghostty_point_tag_e, y: UInt32, columns: UInt32) -> String {
        let selection = ghostty_selection_s(
            top_left: .init(tag: tag, coord: GHOSTTY_POINT_COORD_EXACT, x: 0, y: y),
            bottom_right: .init(tag: tag, coord: GHOSTTY_POINT_COORD_EXACT, x: columns - 1, y: y),
            rectangle: false)
        var text = ghostty_text_s()
        guard ghostty_surface_read_text(surface, selection, &text) else { return "" }
        defer { ghostty_surface_free_text(surface, &text) }
        guard let bytes = text.text else { return "" }
        return String(decoding: UnsafeRawBufferPointer(start: bytes, count: Int(text.text_len)), as: UTF8.self)
    }
    #endif

    #if GRAFTTY_PAGED_HISTORY
    private struct HistoryChunk {
        let bytes: Data
        let rows: Int
    }

    private struct HistoryStamp: Equatable {
        let total: UInt64
        let length: UInt64
        let columns: UInt32
        let discardGeneration: UInt64
        let reflowGeneration: UInt64
        let prependGeneration: UInt64
        let screenGeneration: UInt64
    }

    /// A checkpoint, reflow, or scrollback eviction can move row ordinals while
    /// the worker is queued. Read O(1) structural state without touching page memory.
    nonisolated private static func historyStamp(_ surface: ghostty_surface_t) -> HistoryStamp {
        var state = ghostty_history_state_s()
        ghostty_surface_read_history_state(surface, &state)
        return HistoryStamp(
            total: state.total_rows,
            length: state.viewport_length,
            columns: state.columns,
            discardGeneration: state.history_discard_generation,
            reflowGeneration: state.history_reflow_generation,
            prependGeneration: state.history_prepend_generation,
            screenGeneration: state.screen_generation
        )
    }

    nonisolated private static func readPlainChunk(_ surface: ghostty_surface_t, before: Int, requested: UInt32) -> HistoryChunk {
        var text = ghostty_text_s()
        guard ghostty_surface_read_history_plain(surface, UInt64(before), requested, &text) else { return HistoryChunk(bytes: Data(), rows: 0) }
        defer { ghostty_surface_free_text(surface, &text) }
        let count = Int(text.offset_len)
        guard count > 0, count <= Int(requested) else { return HistoryChunk(bytes: Data(), rows: 0) }
        let bytes = text.text.map { Data(bytes: $0, count: Int(text.text_len)) } ?? Data()
        return HistoryChunk(bytes: bytes, rows: count)
    }

    /// Owned plain-text UTF-8 bytes of rows `start..<end`, one per physical row, read in
    /// bounded chunks without restoring compressed pages in-place, newest chunk first.
    nonisolated private static func captureHistory(_ reader: MacPagedSurface, from start: Int, to end: Int, columns: Int)
        -> (missing: Int, chunks: [HistoryChunk])? {
        var chunks: [HistoryChunk] = []
        var before = end
        // Limit each renderer-mutex hold to 32K cells and release the lifetime
        // lease between chunks so closing a pane does not wait for the full map.
        let rowsPerChunk = max(1, 32768 / columns)
        while before > start {
            guard !Task.isCancelled else { return nil }
            let requested = UInt32(clamping: min(rowsPerChunk, before - start))
            let chunk = reader.withSurface { readPlainChunk($0, before: before, requested: requested) }
            guard let chunk else { return nil }
            guard chunk.rows > 0 else { break }
            chunks.append(chunk)
            before -= chunk.rows
        }
        guard reader.isOpen else { return nil }
        return (missing: before - start, chunks: chunks)
    }
    #endif
}
