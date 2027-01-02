/// A worktree's auto-tracking switch, as its host offers it.
public struct WorktreeAutoTrack: Equatable, Sendable {
    public let title: String
    public let isEnabled: Bool

    public static func title(isMainCheckout: Bool) -> String {
        isMainCheckout ? "Auto-Track Remote" : "Auto-Track Default Branch"
    }
}

extension WorktreePanes {
    /// Nil where the host can't auto-track this worktree.
    public var autoTrack: WorktreeAutoTrack? {
        sidebar?.isAutoTracked.map { WorktreeAutoTrack(title: WorktreeAutoTrack.title(isMainCheckout: isMainCheckout), isEnabled: $0) }
    }
}
