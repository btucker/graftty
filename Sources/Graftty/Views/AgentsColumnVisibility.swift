import Foundation

/// Whether the agents column fits beside the terminal. The user's saved choice stays as they set it,
/// so the column returns when the window has room.
struct AgentsColumnVisibility: Equatable {
    static let minimumStageWidth: CGFloat = 400

    private var fits = true
    /// The user asked for the column while it does not fit.
    private var shownWhileNarrow = false

    func isShown(preferred: Bool) -> Bool { preferred && (fits || shownWhileNarrow) }

    mutating func toggle(preferred: inout Bool) {
        let shows = !isShown(preferred: preferred)
        preferred = shows
        shownWhileNarrow = shows && !fits
    }

    mutating func detailResized(to width: CGFloat, columnWidth: CGFloat) {
        guard width > 0 else { return }
        let fits = width - columnWidth >= Self.minimumStageWidth
        guard fits != self.fits else { return }
        self.fits = fits
        shownWhileNarrow = false
    }
}
