import Foundation

/// A nil queue leaves the worktree in the ordinary activity list.
/// @spec GIT-4.22
/// While a worktree is blocked or archived, the application shall keep it outside the active queue, showing blocked pins only on the pinned shelf, other blocked worktrees in Blocked, and archived worktrees in Archive.
public enum WorktreeQueue: Codable, Sendable, Hashable {
    case blocked(WorktreeBlocker)
    case archived

    public var blocker: WorktreeBlocker? {
        if case .blocked(let blocker) = self { return blocker }
        return nil
    }
}

public struct WorktreeBlocker: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    public let reason: String?
    public let interval: Int?
    public var lastChecked: Date?
    public var result: String?
    public var failure: String?
    public var nextCheck: Date?

    public init(reason: String?, interval: Int?, now: Date) {
        id = UUID()
        self.reason = reason
        self.interval = interval
        nextCheck = interval.map { now.addingTimeInterval(Double($0)) }
    }
}

public struct DeletedWorktree: Codable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public let branch: String
    public let name: String
    public let pr: PRInfo.State?
    public let deletedAt: Date

    public init(id: UUID, branch: String, name: String, pr: PRInfo.State?, deletedAt: Date) {
        self.id = id
        self.branch = branch
        self.name = name
        self.pr = pr
        self.deletedAt = deletedAt
    }
}

public enum WorktreeQueueAction: Codable, Sendable, Hashable {
    case archive(blockerID: UUID?)
    case restore
    case block(reason: String?, interval: Int?, checked: String?)
    case checked(id: UUID, result: String, failed: Bool)
    case unblock(id: UUID?, reason: String?)

    public static func menu(for queue: WorktreeQueue?) -> [Self] {
        switch queue {
        case nil: [.block(reason: nil, interval: nil, checked: nil), .archive(blockerID: nil)]
        case .blocked(let blocker): [.unblock(id: blocker.id, reason: nil), .archive(blockerID: blocker.id)]
        case .archived: [.restore]
        }
    }

    public var title: String {
        switch self {
        case .archive: "Archive"
        case .restore: "Restore"
        case .block: "Mark Blocked"
        case .unblock: "Mark Unblocked"
        case .checked: "Check Blocker"
        }
    }
}
