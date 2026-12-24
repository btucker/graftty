import Foundation
import GrafttyProtocol

/// A project's rows, grouped by what they want from the person looking at them.
/// `Hold` keeps rows where they are while the person is reaching for one.
public struct WorktreeActivitySections: Sendable, Equatable {
    public struct Deletion: Sendable, Equatable, Identifiable {
        public let parent: MergedWorktreeRow
        public let item: DeletedWorktree
        public var id: String { parent.id + item.id.uuidString }
    }
    public var repositories: [MergedWorktreeRow] = []
    public var deleted: [Deletion] = []
    public var archived: [MergedWorktreeRow] = []
    public var blocked: [MergedWorktreeRow] = []
    public var needsYou: [MergedWorktreeRow] = []
    public var pinned: [MergedWorktreeRow] = []
    public var working: [MergedWorktreeRow] = []
    public var recent: [MergedWorktreeRow] = []

    struct Mounts: Equatable {
        var names: Set<String> = []
        var branches: Set<String> = []
    }

    func mounts(for parent: MergedWorktreeRow) -> Mounts {
        let groups = [pinned, needsYou, working, recent, blocked, archived]
        var mounts = Mounts()
        for item in groups.joined() where item.hostID == parent.hostID && item.row.repositoryID == parent.row.repositoryID {
            guard !item.row.isMainCheckout, item.row.state != .stale else { continue }
            mounts.names.insert(item.row.displayName)
            if item.row.state.hasOnDiskWorktree { mounts.branches.insert(item.row.displayBranch) }
        }
        return mounts
    }

    /// The part of these sections a pane of the sidebar shows.
    public func placed(in section: SidebarWorktreeSection) -> WorktreeActivitySections {
        var result = self
        if section == .pinned { return WorktreeActivitySections(pinned: pinned) }
        if section == .tasks { result.pinned = [] }
        return result
    }

    public struct Hold: Sendable, Equatable {
        fileprivate var placements: [String: Placement] = [:]
        fileprivate var positions: [String: Int] = [:]

        /// True when `sections` asks for the user in a row that was held elsewhere.
        public func isMissingCard(in sections: WorktreeActivitySections) -> Bool {
            sections.needsYou.contains { placements[$0.id] != .needsYou }
        }

        /// True when the row was listed outside Needs you, so it must not become a card yet.
        public func keepsOutOfNeedsYou(_ row: WorktreePanes) -> Bool {
            placements[MergedWorktreeList.identity(row)].map { $0 != .needsYou } ?? false
        }
    }

    fileprivate enum Placement: Sendable, Equatable { case needsYou, pinned, working, recent }

    public var hold: Hold {
        var hold = Hold()
        func record(_ ids: [String], as placement: Placement) {
            // A waiting pin also has a tile. Preserve its Needs you position.
            for id in ids where hold.placements[id] == nil {
                hold.positions[id] = hold.positions.count
                hold.placements[id] = placement
            }
        }
        record(needsYou.map(\.id), as: .needsYou)
        record(pinned.map(\.id), as: .pinned)
        record(working.map(\.id), as: .working)
        record(recent.map(\.id), as: .recent)
        return hold
    }

    /// `temporary` arrives newest first. A pin change made while held still applies:
    /// a row can only sit in Pinned if it's pinned.
    ///
    /// Pinned tiles stay in rank order even when their rows also appear in Needs you.
    public static func make(pinned: [MergedWorktreeRow], temporary: [MergedWorktreeRow],
                            context: (WorktreePanes) -> SidebarWorktreeContext, holding hold: Hold?) -> WorktreeActivitySections {
        var result = WorktreeActivitySections()
        func collectAndCheckActivity(_ row: MergedWorktreeRow) -> Bool {
            if row.row.isMainCheckout, row.row.repositoryID != nil {
                result.repositories.append(row)
            }
            if let records = row.row.sidebar?.deletedWorktrees, row.row.isMainCheckout {
                result.deleted += records.map { Deletion(parent: row, item: $0) }
            }
            if row.row.hasPinnedTile {
                result.pinned.append(row)
                return row.row.sidebarQueue == nil
            }
            switch row.row.sidebarQueue {
            case nil: return true
            case .blocked: result.blocked.append(row)
            case .archived: result.archived.append(row)
            }
            return false
        }
        var asked: [String: Double] = [:]
        // A sleeping host's status never says working, so only creation has to ask.
        func livePlacement(_ row: MergedWorktreeRow) -> Placement {
            let rowContext = context(row.row)
            let isCached = row.availability == .wakeable
            let status = SidebarRowStatus.resolve(context: rowContext, worktree: row.row, isCached: isCached)
            if status.waitsForUser {
                asked[row.id] = rowDate(row.row, context: rowContext)?.timeIntervalSinceReferenceDate ?? -.infinity
                return .needsYou
            }
            if case .working = status { return .working }
            return row.row.state == .creating && !isCached ? .working : .recent
        }
        for row in pinned {
            guard collectAndCheckActivity(row) else { continue }
            let held = hold?.placements[row.id]
            if held == .needsYou || (held != .pinned && SidebarListProjection.canWaitForUser(row.row)
                                     && livePlacement(row) == .needsYou) {
                result.needsYou.append(row)
            }
        }
        for row in temporary {
            guard collectAndCheckActivity(row) else { continue }
            // A pin change applies even while held: see above.
            let held = hold?.placements[row.id].flatMap { $0 == .pinned ? nil : $0 }
            switch held ?? livePlacement(row) {
            case .needsYou: result.needsYou.append(row)
            case .working: result.working.append(row)
            case .recent, .pinned: result.recent.append(row)
            }
        }
        result.deleted.sort { $0.item.deletedAt > $1.item.deletedAt }
        if let hold {
            func heldOrder(_ rows: [MergedWorktreeRow]) -> [MergedWorktreeRow] {
                rows.enumerated().sorted {
                    let left = hold.positions[$0.element.id] ?? hold.positions.count + $0.offset
                    let right = hold.positions[$1.element.id] ?? hold.positions.count + $1.offset
                    return left < right
                }.map(\.element)
            }
            result.needsYou = heldOrder(result.needsYou)
            result.working = heldOrder(result.working)
            result.recent = heldOrder(result.recent)
        } else {
            result.needsYou = result.needsYou.enumerated().sorted {
                let left = asked[$0.element.id] ?? -.infinity, right = asked[$1.element.id] ?? -.infinity
                return left == right ? $0.offset < $1.offset : left > right
            }.map(\.element)
        }
        return result
    }

    /// A long Needs you list mustn't push the project list off the first screen.
    public static func preview(_ rows: [MergedWorktreeRow], showsAll: Bool, limit: Int = 2) -> (rows: [MergedWorktreeRow], hidden: Int) {
        showsAll ? (rows, 0) : (Array(rows.prefix(limit)), max(0, rows.count - limit))
    }

    /// When a row asked, or else when it was last active: an ask card's time,
    /// and the order of Needs you.
    public static func rowDate(_ worktree: WorktreePanes, context: SidebarWorktreeContext) -> Date? {
        context.pending.compactMap { $0.occurrence?.timestamp }.max()
            ?? worktree.sidebar?.activityTime.map(Date.init(timeIntervalSinceReferenceDate:))
    }

    /// The date comes off the wire, and converting a huge one to `Int` would trap.
    public static func ageText(since date: Date, now: Date) -> String {
        let minutes = Int(max(0, min(now.timeIntervalSince(date) / 60, Double(Int32.max))))
        if minutes < 1 { return "now" }
        if minutes < 60 { return "\(minutes)m" }
        if minutes < 60 * 24 { return "\(minutes / 60)h" }
        if minutes < 60 * 24 * 7 { return "\(minutes / (60 * 24))d" }
        return "\(minutes / (60 * 24 * 7))w"
    }
}
