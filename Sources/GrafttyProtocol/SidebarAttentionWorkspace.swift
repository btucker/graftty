import Foundation

/// @spec LAYOUT-2.85: While agent request context is retained, the application shall preserve it across acknowledgement, navigation, and relaunch without the recent-history limit; explicit dismissal shall hide the current request until a later request arrives.
///
/// Durable cards are separate from the bounded history of viewed requests.
/// An occurrence is retained for identity and acknowledgement; `isBusy` controls
/// its current presentation after the agent resumes.
public struct SidebarAttentionWorkspace: Codable, Sendable, Equatable {
    public private(set) var items: [SidebarActivityItem] = []
    private var dismissed: [String: SidebarAttentionOccurrence] = [:]

    public init() {}

    /// Collapse each worktree to one representative card; `newestFirst`
    /// then ranks the result, so the slot kept here only breaks ties.
    public static func cards(from items: [SidebarActivityItem]) -> [SidebarActivityItem] {
        var rows: [SidebarActivityItem] = []
        var positions: [SidebarActivityItem.WorktreeIdentity: Int] = [:]
        for item in items {
            guard let index = positions[item.worktreeIdentity] else {
                positions[item.worktreeIdentity] = rows.count
                rows.append(item)
                continue
            }
            let previous = rows[index]
            let pending = item.needsAttention && !item.isBusy
            let previousPending = previous.needsAttention && !previous.isBusy
            if pending != previousPending {
                if pending { rows[index] = item }
                continue
            }
            let timestamp = item.occurrence?.displayTime ?? .distantPast
            let previousTimestamp = previous.occurrence?.displayTime ?? .distantPast
            if timestamp > previousTimestamp
                || (timestamp == previousTimestamp && item.agentStop?.recap != nil && previous.agentStop?.recap == nil) {
                rows[index] = item
            }
        }
        return rows
    }

    public static func newestFirst(_ rows: [SidebarActivityItem]) -> [SidebarActivityItem] {
        rows.enumerated().sorted { left, right in
            let leftTime = reportTime(left.element), rightTime = reportTime(right.element)
            return leftTime == rightTime ? left.offset < right.offset : leftTime > rightTime
        }.map(\.element)
    }

    private static func reportTime(_ item: SidebarActivityItem) -> Date {
        item.occurrence?.displayTime ?? item.runningSince ?? .distantPast
    }

    public func hasSameDismissals(as other: SidebarAttentionWorkspace) -> Bool {
        dismissed == other.dismissed
    }

    public func isDismissed(_ item: SidebarActivityItem) -> Bool {
        guard let previous = dismissed[item.id], let occurrence = item.occurrence else { return false }
        if occurrence == previous { return true }
        guard let timestamp = occurrence.displayTime, let previousTimestamp = previous.displayTime else { return false }
        return timestamp < previousTimestamp
    }

    public mutating func merge(_ live: [SidebarActivityItem]) {
        guard !live.isEmpty else { return }
        var additions: [SidebarActivityItem] = []
        let positions = Dictionary(items.enumerated().map { ($1.id, $0) }, uniquingKeysWith: min)
        let sorted = live.sorted {
            let lhs = $0.occurrence?.displayTime ?? .distantPast
            let rhs = $1.occurrence?.displayTime ?? .distantPast
            return lhs == rhs ? $0.id < $1.id : lhs > rhs
        }
        for var item in sorted {
            guard !isDismissed(item) else { continue }
            if let index = positions[item.id] {
                if item.needsAttention {
                    // A delayed snapshot must not replace a newer request.
                    guard (item.occurrence?.displayTime ?? .distantPast) >= (items[index].occurrence?.displayTime ?? .distantPast) else { continue }
                    item.isBusy = item.occurrence == items[index].occurrence && items[index].isBusy
                    item.runningSince = item.isBusy ? items[index].runningSince : nil
                    items[index] = item
                } else {
                    items[index].worktreeName = item.worktreeName
                    items[index].branchName = item.branchName
                    items[index].runningSince = item.isBusy ? items[index].runningSince ?? item.runningSince ?? Date() : nil
                    items[index].isBusy = item.isBusy
                    items[index].prBadge = item.prBadge
                }
            } else if item.needsAttention, !additions.contains(where: { $0.id == item.id }) {
                item.isBusy = false
                dismissed[item.id] = nil
                additions.append(item)
            }
        }
        for item in additions.reversed() {
            let position = items.firstIndex { $0.worktreeIdentity == item.worktreeIdentity } ?? 0
            items.insert(item, at: position)
        }
    }

    public mutating func reconcile(
        worktrees: [WorktreePanes],
        availableProjectIDs: Set<String> = []
    ) {
        let live = SidebarProjection.activity(worktrees)
        merge(live)
        let liveByID = Dictionary(live.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if !dismissed.isEmpty {
            var authoritativeNoticeWorktrees: Set<Substring> = []
            for worktree in worktrees {
                guard availableProjectIDs.contains(SidebarProjection.projectID(worktree)),
                      let sidebar = worktree.sidebar, sidebar.unreadAgentNotices != nil else { continue }
                authoritativeNoticeWorktrees.insert(sidebar.id[...])
            }
            if !authoritativeNoticeWorktrees.isEmpty {
                var staleKeys: [String] = []
                for key in dismissed.keys where liveByID[key] == nil {
                    var searchEnd = key.endIndex
                    while let range = key[..<searchEnd].range(of: ":notice:", options: .backwards) {
                        if authoritativeNoticeWorktrees.contains(key[..<range.lowerBound]) {
                            staleKeys.append(key)
                            break
                        }
                        searchEnd = range.lowerBound
                    }
                }
                for key in staleKeys { dismissed.removeValue(forKey: key) }
            }
        }
        guard !items.isEmpty else { return }
        var firstByStableID: [Substring: Int] = [:]
        var firstByLegacyPath: [String: Int] = [:]
        for index in worktrees.indices.reversed() {
            let worktree = worktrees[index]
            if let id = worktree.sidebar?.id {
                firstByStableID[id[...]] = index
            } else {
                firstByLegacyPath[worktree.path] = index
            }
        }
        var deletedIDs: Set<String> = []
        for index in items.indices {
            let item = items[index]
            // Stable IDs may themselves contain colons. Compare each possible
            // prefix and the legacy path, preserving the first match in snapshot order.
            var first = min(firstByStableID[item.id[...]] ?? worktrees.endIndex,
                            firstByLegacyPath[item.worktreeID] ?? worktrees.endIndex)
            for separator in item.id.indices where item.id[separator] == ":" {
                first = min(first, firstByStableID[item.id[..<separator]] ?? worktrees.endIndex)
            }
            guard first != worktrees.endIndex else {
                if availableProjectIDs.contains(item.projectID) { deletedIDs.insert(item.id) }
                continue // Offline and incomplete snapshots do not remove cards.
            }
            let worktree = worktrees[first]
            if item.agentStop?.notice != nil, availableProjectIDs.contains(SidebarProjection.projectID(worktree)),
               worktree.sidebar?.unreadAgentNotices != nil, liveByID[item.id] == nil {
                deletedIDs.insert(item.id)
                continue
            }
            items[index].worktreeID = worktree.path
            items[index].projectID = SidebarProjection.projectID(worktree)
            items[index].projectName = worktree.repoDisplayName
            items[index].worktreeName = worktree.displayName
            items[index].branchName = worktree.displayBranch
            items[index].worktreeEmoji = worktree.effectiveEmoji
            items[index].isMainCheckout = worktree.isMainCheckout ? true : nil
            items[index].prBadge = worktree.prBadge
            let route = SidebarProjection.attentionPaneRoute(for: item, in: worktree)
            if item.paneID != nil, let route { items[index].paneID = route }
            if item.agentStop?.notice != nil {
                items[index].isBusy = false
                items[index].runningSince = nil
                continue
            }
            if let stop = item.agentStop {
                if let resumedAt = stop.resumedAt(in: worktree.sidebar?.agentProgressTimes), resumedAt >= stop.timestamp {
                    items[index].isBusy = true
                    items[index].runningSince = Date(timeIntervalSinceReferenceDate: resumedAt)
                } else if liveByID[item.id]?.needsAttention == true {
                    items[index].isBusy = false
                } else {
                    items[index].isBusy = worktree.layout?.leaves.first { $0.sessionName == route }?.isBusy == true
                }
            } else if liveByID[item.id]?.needsAttention == true {
                items[index].isBusy = false
            } else if let route {
                items[index].isBusy = worktree.layout?.leaves.first { $0.sessionName == route }?.isBusy == true
            } else {
                items[index].isBusy = worktree.layout?.leaves.contains(where: \.isBusy) == true
            }
            if items[index].isBusy {
                items[index].runningSince = items[index].runningSince ?? liveByID[item.id]?.runningSince ?? Date()
            } else {
                items[index].runningSince = nil
            }
        }
        items.removeAll { deletedIDs.contains($0.id) }
    }

    public mutating func dismiss(_ id: String) {
        guard let target = items.first(where: { $0.id == id }) else { return }
        for item in items where item.worktreeIdentity == target.worktreeIdentity {
            if let occurrence = item.occurrence { dismissed[item.id] = occurrence }
        }
        items.removeAll { $0.worktreeIdentity == target.worktreeIdentity }
    }

    /// A finished turn that asks nothing never joins `items`, but dismissing it
    /// still has to hide it until a later turn finishes.
    public mutating func dismissFinishedTurn(_ item: SidebarActivityItem) {
        guard item.agentStop != nil, let occurrence = item.occurrence else { return }
        dismissed[item.id] = occurrence
    }

    /// A report action may finish after another request reaches this worktree.
    public mutating func dismissOccurrence(_ item: SidebarActivityItem) {
        guard let occurrence = item.occurrence,
              items.contains(where: { $0.id == item.id && $0.occurrence == occurrence }) else { return }
        dismissed[item.id] = occurrence
        items.removeAll { $0.id == item.id && $0.occurrence == occurrence }
    }
}
