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
        Self.captureScrollback(surface, reader: readerForScrollback(), total: Int(clamping: liveScrollbackTotal), limit: limit)
    }

    func firstRowText() -> String? {
        let columns = ghostty_surface_size(surface).columns
        guard liveScrollbackTotal > 0, columns > 0 else { return nil }
        return Self.screenRow(surface, y: 0, columns: UInt32(columns))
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

    static func captureScrollback(_ surface: ghostty_surface_t, reader: MacPagedSurface, total: Int, limit: Int) -> ScrollbackRowDecoder {
        let size = ghostty_surface_size(surface)
        let columns = UInt32(size.columns)
        guard total > 0, columns > 0 else { return { nil } }
        let first = max(0, total - max(0, limit))
        #if GRAFTTY_PAGED_HISTORY
        // This renderer clamps every exact point to the active area's height, so a
        // SCREEN row below it reads the active area's last row. Rows above the
        // active area come from history; the active area is read by ACTIVE row.
        let activeStart = max(0, total - Int(size.rows))
        let historyEnd = max(first, activeStart)
        let stamp = historyStamp(surface, first: first, end: historyEnd)
        let activeRows = (historyEnd..<total).map {
            Self.row(surface, tag: GHOSTTY_POINT_ACTIVE, y: UInt32(clamping: $0 - activeStart), columns: columns)
        }
        return {
            guard !Task.isCancelled, reader.withSurface({ historyStamp($0, first: first, end: historyEnd) }) == stamp,
                  let history = captureHistory(reader, from: first, to: historyEnd, columns: Int(columns)) else { return nil }
            var rows = Array(repeating: "", count: history.missing)
            rows.reserveCapacity(total - first)
            for chunk in history.chunks.reversed() {
                guard !Task.isCancelled else { return nil }
                rows.append(contentsOf: plainRows(String(decoding: chunk.bytes, as: UTF8.self), count: chunk.rows))
            }
            guard reader.withSurface({ historyStamp($0, first: first, end: historyEnd) }) == stamp else { return nil }
            rows.append(contentsOf: activeRows)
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

    #if GRAFTTY_PAGED_HISTORY
    private struct HistoryChunk {
        let bytes: Data
        let rows: Int
    }

    private struct HistoryStamp: Equatable {
        let total: UInt64
        let length: UInt64
        let firstRow: Data?
        let lastRow: Data?
    }

    /// A checkpoint, reflow, or scrollback eviction can move row ordinals while
    /// the worker is queued. Compare both ends of the captured history range.
    nonisolated private static func historyStamp(_ surface: ghostty_surface_t, first: Int, end: Int) -> HistoryStamp {
        var bar = ghostty_action_scrollbar_s()
        ghostty_surface_read_scrollbar(surface, &bar)
        return HistoryStamp(total: bar.total, length: bar.len,
            firstRow: first < end ? readChunk(surface, before: first + 1, requested: 1).bytes : nil,
            lastRow: first < end ? readChunk(surface, before: end, requested: 1).bytes : nil)
    }

    nonisolated private static func readChunk(_ surface: ghostty_surface_t, before: Int, requested: UInt32) -> HistoryChunk {
        var text = ghostty_text_s()
        guard ghostty_surface_read_history(surface, UInt64(before), requested, &text) else { return HistoryChunk(bytes: Data(), rows: 0) }
        defer { ghostty_surface_free_text(surface, &text) }
        let count = Int(text.offset_len)
        guard count > 0, count <= Int(requested) else { return HistoryChunk(bytes: Data(), rows: 0) }
        let bytes = text.text.map { Data(bytes: $0, count: Int(text.text_len)) } ?? Data()
        return HistoryChunk(bytes: bytes, rows: count)
    }

    /// Owned VT bytes of history rows `start..<end`, one per physical row, read in the
    /// bounded chunks `ghostty_surface_read_history` returns, newest chunk first.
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
            let chunk = reader.withSurface { readChunk($0, before: before, requested: requested) }
            guard let chunk else { return nil }
            guard chunk.rows > 0 else { break }
            chunks.append(chunk)
            before -= chunk.rows
        }
        guard reader.isOpen else { return nil }
        return (missing: before - start, chunks: chunks)
    }

    /// The history formatter emits VT: strips its escape sequences and splits rows,
    /// restoring the trailing blank rows it omits.
    nonisolated private static func plainRows(_ vt: String, count: Int) -> [String] {
        var plain = ""
        var scalars = vt.unicodeScalars.makeIterator()
        while let scalar = scalars.next() {
            guard scalar == "\u{1B}" else { plain.unicodeScalars.append(scalar); continue }
            switch scalars.next() {
            case "["?:
                while let next = scalars.next(), !(0x40...0x7E).contains(next.value) {}
            case "]"?, "P"?, "_"?, "^"?, "X"?:
                // String sequences end at BEL or ST (ESC \).
                while let next = scalars.next(), next != "\u{07}" {
                    if next == "\u{1B}" { _ = scalars.next(); break }
                }
            default:
                break
            }
        }
        let rows = plain.split(separator: "\r\n", omittingEmptySubsequences: false).prefix(count).map(String.init)
        return rows + Array(repeating: "", count: count - rows.count)
    }
    #endif
}
