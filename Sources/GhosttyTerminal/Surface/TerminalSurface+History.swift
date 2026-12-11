import Foundation
import GhosttyKit

/// A bounded copy of history, independent of the source viewport.
public struct TerminalHistorySlice: Equatable, Sendable {
    public let rows: UInt32
    public let bytes: Data
}

/// O(1) snapshot of a surface's history geometry and structural generations,
/// read without touching or decompressing historical pages.
public struct TerminalHistoryState: Equatable, Sendable {
    public let totalRows: UInt64
    public let viewportOffset: UInt64
    public let viewportLength: UInt64
    public let historyDiscardGeneration: UInt64
    public let historyReflowGeneration: UInt64
    public let historyPrependGeneration: UInt64
    public let screenGeneration: UInt64
    public let columns: UInt32
    public let rows: UInt32
}

extension TerminalSurface {
    /// The current native viewport, independent of queued renderer callbacks.
    public var currentScrollbar: TerminalScrollbar? {
        guard let surface = rawValue else { return nil }
        var result = ghostty_action_scrollbar_s()
        ghostty_surface_read_scrollbar(surface, &result)
        return TerminalScrollbar(total: result.total, offset: result.offset, len: result.len)
    }

    /// O(1) history geometry and structural generations without decompressing pages.
    public var currentHistoryState: TerminalHistoryState? {
        guard let surface = rawValue else { return nil }
        var state = ghostty_history_state_s()
        ghostty_surface_read_history_state(surface, &state)
        return TerminalHistoryState(
            totalRows: state.total_rows,
            viewportOffset: state.viewport_offset,
            viewportLength: state.viewport_length,
            historyDiscardGeneration: state.history_discard_generation,
            historyReflowGeneration: state.history_reflow_generation,
            historyPrependGeneration: state.history_prepend_generation,
            screenGeneration: state.screen_generation,
            columns: state.columns,
            rows: state.rows
        )
    }

    /// The live native font size, including runtime zoom actions.
    public var currentFontSize: Float? {
        guard let surface = rawValue else { return nil }
        return ghostty_surface_font_size(surface)
    }

    /// Returns styled rows immediately before an absolute history row without scrolling
    /// or changing the source terminal's cursor, dimensions, or selection.
    public func readHistory(beforeRow: UInt64, rows: UInt32) -> TerminalHistorySlice? {
        readHistorySlice(rows: rows) { surface, result in
            ghostty_surface_read_history(surface, beforeRow, rows, &result)
        }
    }

    /// Returns plain-text rows immediately before `beforeRow` (covering both history and
    /// active rows) without scrolling or restoring compressed pages in-place.
    public func readPlainHistory(beforeRow: UInt64, rows: UInt32) -> TerminalHistorySlice? {
        readHistorySlice(rows: rows) { surface, result in
            ghostty_surface_read_history_plain(surface, beforeRow, rows, &result)
        }
    }

    private func readHistorySlice(
        rows: UInt32,
        _ read: (ghostty_surface_t, inout ghostty_text_s) -> Bool
    ) -> TerminalHistorySlice? {
        guard let surface = rawValue, rows > 0 else { return nil }
        var result = ghostty_text_s()
        guard read(surface, &result) else { return nil }
        defer { ghostty_surface_free_text(surface, &result) }
        guard result.offset_len > 0, result.offset_len <= rows, let text = result.text else { return nil }
        return TerminalHistorySlice(rows: result.offset_len, bytes: Data(bytes: text, count: Int(result.text_len)))
    }
}
