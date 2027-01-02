public enum GrafttyNavigationShortcuts {
    public enum CandidateSource: Sendable, Hashable {
        case fixedWorktree
        case fixedPane
        case host
    }

    public struct SourcedCandidate<Value> {
        public let source: CandidateSource
        public let value: Value

        public init(source: CandidateSource, value: Value) {
            self.source = source
            self.value = value
        }
    }

    public static let nextPane = ShortcutChord(key: "tab", modifiers: [.control])
    public static let previousPane = ShortcutChord(key: "tab", modifiers: [.control, .shift])
    public static let nextWorktree = ShortcutChord(key: "tab", modifiers: [.control, .option])
    public static let previousWorktree = ShortcutChord(key: "tab", modifiers: [.control, .option, .shift])

    /// Changes between Chat and Terminal mode, unless Ghostty's configuration uses the chord.
    public static let switchAgentView = ShortcutChord(key: "t", modifiers: [.control, .command])

    public static func collisionWinners<Value, Identity: Hashable>(
        from candidates: [SourcedCandidate<Value>],
        identifiedBy identity: (Value) -> Identity
    ) -> [SourcedCandidate<Value>] {
        let sources: [CandidateSource] = [.fixedWorktree, .fixedPane, .host]
        var seen: Set<Identity> = []
        var winners: [SourcedCandidate<Value>] = []

        for source in sources {
            for candidate in candidates where candidate.source == source {
                guard seen.insert(identity(candidate.value)).inserted else { continue }
                winners.append(candidate)
            }
        }

        return winners
    }
}

/// Worktree navigation on Command and the arrow keys, shared by the Mac and iPad.
public enum WorktreeArrowCommand: String, CaseIterable, Sendable, Hashable {
    case back, forward, previous, next

    public var label: String {
        switch self {
        case .back: return "Back"
        case .forward: return "Forward"
        case .previous: return "Previous Worktree"
        case .next: return "Next Worktree"
        }
    }

    public var chord: ShortcutChord {
        let key = switch self {
        case .back: "arrowleft"
        case .forward: "arrowright"
        case .previous: "arrowup"
        case .next: "arrowdown"
        }
        return ShortcutChord(key: key, modifiers: [.command])
    }

    /// Moves through the sidebar's rows rather than Back history.
    public var isStep: Bool { self == .previous || self == .next }

    /// Whether focused text keeps this command for its cursor (KBD-6.5). Empty text
    /// has no cursor to move, and text that takes focus must not stop a step in progress.
    public func isKept(byEmptyText isEmpty: Bool, isStepping: Bool) -> Bool {
        !isEmpty && !(isStepping && isStep)
    }
}
