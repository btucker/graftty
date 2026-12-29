#if canImport(UIKit)
import GhosttyTerminal

/// Remembers the row at the top of a scrolled-back terminal that grew until its end came into view,
/// as it does when the keyboard leaves. Ghostty then follows the end, and would stay there.
struct TerminalReadingPlace {
    private var last: TerminalScrollbar?
    private var row: UInt64?

    /// Returns the row to go back to, once the terminal is short enough to show it at the top again.
    mutating func follow(_ bar: TerminalScrollbar) -> UInt64? {
        defer { last = bar }
        guard let last, bar.total >= last.total else {
            row = nil
            return nil
        }
        let end = bar.end
        if bar.len > last.len {
            if row == nil, last.offset < last.end, bar.offset >= end { row = last.offset }
        } else if bar.len < last.len {
            guard let row, row <= end else { return nil }
            self.row = nil
            return row
        } else if let row, bar.offset < end || bar.offset > row {
            // The user scrolled, or new output pushed the row off the screen.
            self.row = nil
        }
        return nil
    }
}

private extension TerminalScrollbar {
    /// The top row while the last row is showing.
    var end: UInt64 { total > len ? total - len : 0 }
}
#endif
