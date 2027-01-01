import Foundation

/// Everything the Mac sidebar shows, once projects and rows from every host
/// are merged. Rows keep their owning host so requests still route to it.
public struct SidebarMergedRows: Sendable {
    public let projects: [MergedProject]
    private let memberToMerged: [String: String]
    private let rowsByProject: [String: [WorktreePanes]]
    private let availabilityByRow: [String: HostAvailability]
    private let availabilityByMember: [String: HostAvailability]
    private var localDeviceID: RemoteDeviceID? = nil

    /// Prefer direct deliveries when a host is also reachable through a Mac.
    /// A peer may report this Mac's own rows back to it; those are excluded.
    public static func make(projects: [SidebarProject], localRows: [WorktreePanes], remoteRows: [WorktreePanes],
                     localDeviceID: RemoteDeviceID?, availability: (SidebarProject) -> HostAvailability) -> SidebarMergedRows {
        let remote = remoteRows.filter {
            ($0.origin?.relayDepth ?? 0) <= 1
                && ($0.origin?.deviceID == nil || $0.origin?.deviceID != localDeviceID)
        }
        let rows = MergedWorktreeList.deduplicated(localRows + remote)
        let known = Set(projects.map(\.id))
        let inferred = SidebarProjection.projects(rows).filter { !known.contains($0.id) }
        let all = projects + inferred
        let merged = ProjectMerge.merge(all, availability: availability, localDeviceID: localDeviceID)
        let memberToMerged = ProjectMerge.memberToMergedID(merged)
        var grouped: [String: [WorktreePanes]] = [:]
        var rowAvailability: [String: HostAvailability] = [:]
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for row in rows {
            let member = SidebarProjection.projectID(row)
            grouped[memberToMerged[member] ?? member, default: []].append(row)
            rowAvailability[MergedWorktreeList.identity(row)] = byID[member].map(availability) ?? .reachable
        }
        return SidebarMergedRows(projects: merged, memberToMerged: memberToMerged, rowsByProject: grouped,
                                 availabilityByRow: rowAvailability, availabilityByMember: byID.mapValues(availability),
                                 localDeviceID: localDeviceID)
    }

    /// What a row says after its name: its host when that matters
    /// (`showsHostLabel`), and whether a sleeping host's row is connected.
    public static func hostText(_ row: MergedWorktreeRow, isLocal: Bool) -> String? {
        let host = isLocal ? "This Mac" : row.hostLabel
        if row.availability == .wakeable {
            let status = row.availability.connectionLabel.lowercased()
            return row.showsHostLabel ? "\(host) · \(status)" : status
        }
        return row.showsHostLabel ? host : nil
    }

    public static func removeTitle(hostLabel: String, isOnSeveralHosts: Bool) -> String {
        isOnSeveralHosts ? "Remove from \(hostLabel)…" : "Remove Repository"
    }

    public static func pullTitle(hostLabel: String, isOnSeveralHosts: Bool) -> String {
        isOnSeveralHosts ? "Pull Default Branch on \(hostLabel)" : "Pull Default Branch"
    }

    /// Hosts of this project that can't be reached or woken, whose rows are hidden.
    public func offlineHosts(for projectID: String) -> [String] {
        var seen: Set<String> = []
        return (project(id: projectID)?.members ?? []).compactMap { member -> String? in
            guard availabilityByMember[member.id] == .offline, let label = member.owner?.deviceLabel,
                  seen.insert(label).inserted else { return nil }
            return label
        }
    }

    public func availability(ofMember id: String) -> HostAvailability {
        availabilityByMember[id] ?? .offline
    }

    public func project(id: String?) -> MergedProject? {
        projects.first { $0.id == id }
    }

    /// Selection may hold a member id from before merging, or from a row just
    /// opened. Nil means no project matches it any more.
    public func selectedProjectID(for selected: String?) -> String? {
        guard let selected else { return nil }
        if let merged = memberToMerged[selected] { return merged }
        return project(id: selected)?.id
    }

    public func mergedID(forMember member: String) -> String {
        memberToMerged[member] ?? member
    }

    public func rekeyed(_ counts: [String: Int]) -> [String: Int] {
        var result: [String: Int] = [:]
        for (member, count) in counts { result[mergedID(forMember: member), default: 0] += count }
        return result
    }

    /// `frozenOrder` holds rows still while a report is open, so a row doesn't
    /// move out from under its popover when activity arrives.
    public func sections(for projectID: String, frozenOrder: [String]? = nil) -> (pinned: [MergedWorktreeRow], temporary: [MergedWorktreeRow]) {
        let isOnSeveralHosts = project(id: projectID)?.isOnSeveralHosts ?? false
        var result = MergedWorktreeList.build(uniqueRows: rowsByProject[projectID] ?? [],
            availability: { availabilityByRow[MergedWorktreeList.identity($0)] ?? .reachable },
            projectIsOnSeveralHosts: isOnSeveralHosts, localDeviceID: localDeviceID)
        if let frozenOrder {
            let positions = Dictionary(frozenOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
            result.temporary = result.temporary.enumerated().sorted {
                let left = positions[$0.element.id] ?? frozenOrder.count + $0.offset
                let right = positions[$1.element.id] ?? frozenOrder.count + $1.offset
                return left < right
            }.map(\.element)
        }
        return result
    }

    /// The project a row belongs to, whichever project is selected. Paths can
    /// repeat across hosts, so the host is part of the question.
    public func projectID(holdingRowAt path: String, on host: RemoteDeviceID?) -> String? {
        rowsByProject.first { _, rows in rows.contains { $0.path == path && $0.origin?.deviceID == host } }?.key
    }

    /// The project that lists the row with this `MergedWorktreeRow.id`.
    public func projectID(listing rowID: String) -> String? {
        rowsByProject.first { _, rows in rows.contains { MergedWorktreeList.identity($0) == rowID } }?.key
    }

    /// Each project's temporary rows as they stand, to hand back as `frozenOrder`.
    public func temporaryOrder() -> [String: [String]] {
        Dictionary(uniqueKeysWithValues: projects.map { ($0.id, sections(for: $0.id).temporary.map(\.id)) })
    }

    /// Displayed order: pinned agents, then temporary worktrees.
    public func flattenedRows(for projectID: String) -> [MergedWorktreeRow] {
        let section = sections(for: projectID)
        return section.pinned + section.temporary
    }

    public enum PinnedMove: Equatable, Sendable {
        /// Rank writes, each sent to the row's own host.
        case ranks([PinnedRankWrite])
        /// A row on an older host, which only understands moves within itself.
        case legacy(source: MergedWorktreeRow, target: MergedWorktreeRow, after: Bool)
    }

    public struct PinnedRankWrite: Equatable, Sendable {
        public let row: MergedWorktreeRow
        public let rank: String
    }

    public struct PinnedPinAction: Equatable, Sendable {
        public let source: MergedWorktreeRow
        public let rank: String?
        public let rebalanced: [PinnedRankWrite]
    }

    /// Pinning a temporary worktree onto the pinned shelf (target == nil) appends
    /// it; dropping onto a pinned tile places it beside that tile while keeping
    /// default-branch checkouts first.
    public func pinnedPin(source: String, target: String?, after: Bool, projectID: String,
                          isWritable: (MergedWorktreeRow) -> Bool) -> PinnedPinAction? {
        let section = sections(for: projectID)
        guard let moving = section.temporary.first(where: { $0.id == source }),
              !moving.row.isMainCheckout, !moving.row.state.isInFlight,
              moving.row.state.hasOnDiskWorktree else { return nil }
        let ranked = section.pinned.filter { !$0.row.isMainCheckout }
        let toIndex: Int
        if let target {
            guard let destination = section.pinned.first(where: { $0.id == target }),
                  !destination.row.state.isInFlight else { return nil }
            toIndex = destination.row.isMainCheckout ? 0
                : (ranked.firstIndex { $0.id == destination.id } ?? ranked.count) + (after ? 1 : 0)
        } else {
            toIndex = ranked.count
        }
        let writes = RankPlacement.insert(moving.id, atIndex: toIndex, in: ranked.map {
            RankPlacement.Row(id: $0.id, rank: $0.row.sidebar?.pinnedRank, isWritable: isWritable($0))
        })
        let sourceRank = writes.first(where: { $0.id == moving.id })?.rank
        let byID = Dictionary(uniqueKeysWithValues: ranked.map { ($0.id, $0) })
        let rebalanced = writes.filter { $0.id != moving.id }.compactMap { write in
            byID[write.id].map { PinnedRankWrite(row: $0, rank: write.rank) }
        }
        return PinnedPinAction(source: moving, rank: sourceRank, rebalanced: rebalanced)
    }

    /// Unpins a linked pinned worktree in `projectID` when dragged out of the
    /// pinned section. Rejects default-branch checkouts and in-flight worktrees;
    /// stale pinned worktrees can still be unpinned (LAYOUT-2.105).
    public func pinnedUnpin(source: String, projectID: String) -> MergedWorktreeRow? {
        guard let moving = sections(for: projectID).pinned.first(where: { $0.id == source }),
              !moving.row.isMainCheckout, !moving.row.state.isInFlight else { return nil }
        return moving
    }

    /// Pinned agents are one flat grid, so any tile can move next to any other,
    /// except one being created or deleted.
    public func pinnedMove(source: String, target: String, after: Bool, projectID: String,
                    isWritable: (MergedWorktreeRow) -> Bool) -> PinnedMove? {
        let rows = sections(for: projectID).pinned
        guard source != target,
              let moving = rows.first(where: { $0.id == source }), !moving.row.isMainCheckout, !moving.row.state.isInFlight,
              let destination = rows.first(where: { $0.id == target }), !destination.row.state.isInFlight else { return nil }
        if moving.row.sidebar?.pinnedRank == nil {
            guard moving.hostID == destination.hostID, destination.row.sidebar?.pinnedRank == nil else { return nil }
            return .legacy(source: moving, target: destination, after: after)
        }
        let ranked = rows.filter { !$0.row.isMainCheckout }
        let rest = ranked.filter { $0.id != source }
        let toIndex = destination.row.isMainCheckout ? 0
            : (rest.firstIndex { $0.id == target } ?? rest.count) + (after ? 1 : 0)
        let writes = RankPlacement.move(source, toIndex: toIndex, in: ranked.map {
            RankPlacement.Row(id: $0.id, rank: $0.row.sidebar?.pinnedRank, isWritable: isWritable($0))
        })
        let byID = Dictionary(uniqueKeysWithValues: ranked.map { ($0.id, $0) })
        return .ranks(writes.compactMap { write in byID[write.id].map { PinnedRankWrite(row: $0, rank: write.rank) } })
    }

    /// The same rank and time go to every member it can reach. Empty when the
    /// project has no reachable member that stores ranks.
    public func projectMove(id: String, target: String, after: Bool, changedAt: Double,
                     isReachable: (SidebarProject) -> Bool) -> [(member: SidebarProject, rank: String, changedAt: Double)] {
        let rest = projects.filter { $0.id != id }
        guard let index = rest.firstIndex(where: { $0.id == target }) else { return [] }
        let writes = RankPlacement.move(id, toIndex: index + (after ? 1 : 0), in: projects.map { project in
            RankPlacement.Row(id: project.id, rank: project.rank, isWritable: project.members.contains { $0.rank != nil && isReachable($0) })
        })
        return writes.flatMap { write -> [(member: SidebarProject, rank: String, changedAt: Double)] in
            (project(id: write.id)?.members ?? []).filter { $0.rank != nil && isReachable($0) }
                .map { (member: $0, rank: write.rank, changedAt: changedAt) }
        }
    }

    /// Moves a project whose hosts are all asleep by waking `member`'s host
    /// and giving it the rank. The rows are read after the wake, since the
    /// woken host's report can change the ranks the project lands between.
    /// Nil when the host doesn't wake.
    public static func projectMoveAfterWaking(
        id: String, target: String, after: Bool, member: SidebarProject,
        wake: () async -> Bool, current: () -> SidebarMergedRows,
        now: () -> Double = { Date().timeIntervalSinceReferenceDate },
        isolation: isolated (any Actor)? = #isolation
    ) async -> [(member: SidebarProject, rank: String, changedAt: Double)]? {
        guard await wake() else { return nil }
        return current().projectMove(id: id, target: target, after: after, changedAt: now(), isReachable: { $0.id == member.id })
    }
}

/// Sends each repair once: a host's next report is what clears it.
public struct ProjectRankRepairTracker: Sendable {
    private var sent: [String: Double] = [:]

    public init() {}

    public mutating func due(_ repairs: [(member: SidebarProject, rank: String, changedAt: Double)])
        -> [(member: SidebarProject, rank: String, changedAt: Double)] {
        repairs.filter { repair in
            guard (sent[repair.member.id] ?? -.infinity) < repair.changedAt else { return false }
            sent[repair.member.id] = repair.changedAt
            return true
        }
    }
}
