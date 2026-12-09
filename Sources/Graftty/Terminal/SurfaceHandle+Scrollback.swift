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
        #if GRAFTTY_PAGED_HISTORY
        return Self.captureScrollback(surface, reader: readerForScrollback(), total: nil, fromRow: fromRow, limit: limit)
        #else
        return Self.captureScrollback(surface, reader: readerForScrollback(), total: Int(clamping: followerScrollbar.total), fromRow: fromRow, limit: limit)
        #endif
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
        guard followerScrollbar.total > 0, columns > 0 else { return nil }
        return Self.screenRow(surface, y: 0, columns: UInt32(columns))
        #endif
    }

    func scroll(toRow row: Int) {
        defer { requestViewportHistory() }
        if followerPresentation?.reveal(row: UInt64(max(0, row))) == true { return }
        Self.scroll(surface, toRow: row)
    }

    static func scrollbackState(_ surface: ghostty_surface_t, fallbackScrollbar: ghostty_action_scrollbar_s = .init()) -> ScrollbackState? {
        #if GRAFTTY_PAGED_HISTORY
        return pagedScrollbackState(surface)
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

    static func captureScrollback(_ surface: ghostty_surface_t, reader: MacPagedSurface, total: Int?, fromRow: Int = 0, limit: Int) -> ScrollbackRowDecoder {
        #if GRAFTTY_PAGED_HISTORY
        guard let stamp = pagedScrollbackState(surface) else { return { nil } }
        let targetTotal = total ?? stamp.totalRows
        guard targetTotal > 0, targetTotal <= stamp.totalRows else { return { nil } }
        let first = ScrollbackRows.clampedFirstRow(fromRow: fromRow, limit: limit, totalRows: targetTotal)
        guard first < targetTotal else { return { ScrollbackRows(rows: [], firstRow: targetTotal, totalRows: targetTotal) } }
        let columns = stamp.columns
        return {
            guard !Task.isCancelled, reader.withSurface({ pagedScrollbackState($0) }) == stamp,
                  let history = captureHistory(reader, from: first, to: targetTotal, columns: columns),
                  history.missing == 0,
                  reader.withSurface({ pagedScrollbackState($0) }) == stamp else { return nil }
            return ScrollbackRows.decodePlainChunks(
                history.chunks,
                missing: history.missing,
                firstRow: first,
                totalRows: targetTotal,
                isCancelled: { Task.isCancelled }
            )
        }
        #else
        let size = ghostty_surface_size(surface)
        let columns = UInt32(size.columns)
        guard let targetTotal = total, targetTotal > 0, columns > 0 else { return { nil } }
        let first = ScrollbackRows.clampedFirstRow(fromRow: fromRow, limit: limit, totalRows: targetTotal)
        guard first < targetTotal else { return { ScrollbackRows(rows: [], firstRow: targetTotal, totalRows: targetTotal) } }
        let rows = (first..<targetTotal).map { Self.screenRow(surface, y: UInt32(clamping: $0), columns: columns) }
        return { ScrollbackRows(rows: rows, firstRow: first, totalRows: targetTotal) }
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
    /// Reads O(1) structural state atomically under Ghostty's renderer mutex without touching page memory.
    nonisolated private static func pagedScrollbackState(_ surface: ghostty_surface_t) -> ScrollbackState? {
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
    }

    nonisolated private static func readPlainChunk(_ surface: ghostty_surface_t, before: Int, requested: UInt32) -> ScrollbackRows.PlainChunk {
        var text = ghostty_text_s()
        guard ghostty_surface_read_history_plain(surface, UInt64(before), requested, &text) else {
            return ScrollbackRows.PlainChunk(bytes: Data(), rows: 0)
        }
        defer { ghostty_surface_free_text(surface, &text) }
        let count = Int(text.offset_len)
        guard count > 0, count <= Int(requested) else { return ScrollbackRows.PlainChunk(bytes: Data(), rows: 0) }
        let bytes = text.text.map { Data(bytes: $0, count: Int(text.text_len)) } ?? Data()
        return ScrollbackRows.PlainChunk(bytes: bytes, rows: count)
    }

    /// Owned plain-text UTF-8 bytes of rows `start..<end`, one per physical row, read in
    /// bounded chunks without restoring compressed pages in-place, newest chunk first.
    nonisolated private static func captureHistory(_ reader: MacPagedSurface, from start: Int, to end: Int, columns: Int)
        -> (missing: Int, chunks: [ScrollbackRows.PlainChunk])? {
        var chunks: [ScrollbackRows.PlainChunk] = []
        var before = end
        // Limit each renderer-mutex hold to 32K cells and release the lifetime
        // lease between chunks so closing a pane does not wait for the full map.
        let rowsPerChunk = ScrollbackRows.plainRowChunkSize(columns: columns)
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
