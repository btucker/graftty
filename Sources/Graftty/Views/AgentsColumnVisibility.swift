import Foundation

/// Whether the agents column fits beside the terminal. The user's saved choice stays as they set it,
/// so the column returns when the window has room.
struct AgentsColumnVisibility: Equatable {
    static let minimumStageWidth: CGFloat = 400

    private var fits = true
    /// The user asked for the column while it does not fit, with the button or by dragging it wider.
    private var shownWhileNarrow = false

    func isShown(preferred: Bool) -> Bool { preferred && (fits || shownWhileNarrow) }

    mutating func toggle(preferred: inout Bool) {
        let shows = !isShown(preferred: preferred)
        preferred = shows
        shownWhileNarrow = shows && !fits
    }

    mutating func detailResized(from oldWidth: CGFloat? = nil, to width: CGFloat, columnWidth: CGFloat) {
        guard width > 0 else { return }
        // The width that fitted no longer does, so the user has dragged the column wider since.
        if self.fits, let oldWidth, oldWidth > 0, oldWidth - columnWidth < Self.minimumStageWidth {
            self.fits = false
            shownWhileNarrow = true
        }
        let fits = width - columnWidth >= Self.minimumStageWidth
        guard fits != self.fits else { return }
        self.fits = fits
        shownWhileNarrow = false
    }
}

/// The last measured width of the main area. A reference, so storing it does not redraw the window.
@MainActor
final class DetailWidth {
    var last: CGFloat?
}
