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
        guard let last, !bar.lostHistory(since: last) else {
            row = nil
            return nil
        }
        if bar.len < last.len {
            // At the end itself Ghostty would keep following the end, so wait until the row is above it.
            guard let row, row < bar.end else { return nil }
            self.row = nil
            return row
        }
        if bar.len > last.len, row == nil, last.offset < last.end { row = last.offset }
        if let row, bar.offset < bar.end || bar.offset > row {
            // The end is not in view, or new output pushed the row off the screen.
            self.row = nil
        }
        return nil
    }

    /// The user moved on, though the terminal already shows the end and so does not scroll.
    mutating func forget() { row = nil }
}

private extension TerminalScrollbar {
    /// The top row while the last row is showing.
    var end: UInt64 { total > len ? total - len : 0 }

    /// Rows also leave when a terminal taller than its text shrinks, but those are blank ones under it.
    func lostHistory(since last: Self) -> Bool {
        total + (last.len > len ? last.len - len : 0) < last.total
    }
}
#endif
