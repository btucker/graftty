import Foundation

/// Decides when the sidebar's rows stay put for a pointer that is reaching for
/// one, and when a click lands too soon after a card moved the rows.
///
/// Not observable: the pointer moves far more often than the list should redraw.
@MainActor
public final class SidebarPointerGuard {
    /// A pointer that rests this long isn't reaching, so alerts can appear.
    public static let stillness: Duration = .seconds(2)
    /// Long enough to notice that a row moved and stop the click.
    public static let settling: Duration = .milliseconds(600)

    private enum Pointer {
        case outside, resting
        case reaching(lastMove: ContinuousClock.Instant)
    }

    private var pointer = Pointer.outside
    private var settledAt: ContinuousClock.Instant?

    public init() {}

    /// True when the rows should be held from now on.
    public func moved(at now: ContinuousClock.Instant = .now) -> Bool {
        defer { pointer = .reaching(lastMove: now) }
        if case .reaching = pointer { return false }
        return true
    }

    public func exited() { pointer = .outside }

    /// The time left to hold the rows. Nil ends the hold.
    public func remainingHold(at now: ContinuousClock.Instant = .now) -> Duration? {
        guard case .reaching(let lastMove) = pointer else { return nil }
        let remaining = Self.stillness - (now - lastMove)
        if remaining > .zero { return remaining }
        pointer = .resting
        return nil
    }

    /// Starts the settling period when another row in a listed project asks for the
    /// user. A nil `projectID` means every project is listed.
    public func waitingChanged(from old: [String: Int], to new: [String: Int], listed projectID: String?,
                               at now: ContinuousClock.Instant = .now) {
        let arrived = new.contains { project, count in
            (projectID == nil || project == projectID) && count > old[project] ?? 0
        }
        if arrived { cardArrived(at: now) }
    }

    public func cardArrived(at now: ContinuousClock.Instant = .now) { settledAt = now + Self.settling }

    public func acceptsClick(at now: ContinuousClock.Instant = .now) -> Bool {
        settledAt.map { now >= $0 } ?? true
    }
}
