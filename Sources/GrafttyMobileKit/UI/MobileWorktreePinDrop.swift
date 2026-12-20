import GrafttyProtocol

/// Pure drop planning for dragging worktrees into and out of the mobile
/// Pinned Agents shelf (LAYOUT-2.321, LAYOUT-2.323).
public enum MobileWorktreePinDrop {
    public struct Mutation: Equatable, Sendable {
        public let row: WorktreePanes
        public let request: WorktreeManagementRequest
    }

    static func canChangePin(_ worktree: WorktreePanes) -> Bool {
        guard !worktree.isMainCheckout, !worktree.state.isInFlight else { return false }
        return worktree.sidebar?.isPinned == true || worktree.state.hasOnDiskWorktree
    }

    /// Whether a worktree row or pinned tile can start a drag on mobile.
    public static func canDrag(_ row: MergedWorktreeRow, searching: Bool) -> Bool {
        !searching && canChangePin(row.row)
    }

    /// Plans a drop onto the pinned shelf (`targetID == nil`) or onto a pinned
    /// tile/pile (`targetID != nil`): reorders an already-pinned tile or pins
    /// an eligible temporary worktree from the same project. When `after` is
    /// provided (from a live placeholder slot or tile half), places on that
    /// exact side of `targetID`.
    public static func pinnedDropMutations(
        sourceID: String,
        targetID: String?,
        after: Bool? = nil,
        projectID: String,
        merged: SidebarMergedRows
    ) -> [Mutation] {
        let pinned = merged.sections(for: projectID).pinned
        if let from = pinned.firstIndex(where: { $0.id == sourceID }) {
            guard let targetID, sourceID != targetID,
                  let to = pinned.firstIndex(where: { $0.id == targetID }),
                  let move = merged.pinnedMove(source: sourceID, target: targetID, after: after ?? (from < to), projectID: projectID, isWritable: { row in
                      row.row.sidebar?.pinnedRank != nil && (row.availability == .reachable || row.id == sourceID)
                  }) else { return [] }
            switch move {
            case let .legacy(source, target, after):
                guard let repositoryID = source.row.repositoryID else { return [] }
                return [Mutation(row: source.row, request: .moveWorktree(repositoryID: repositoryID, worktreeID: source.row.path, relativeTo: target.row.path, after: after))]
            case let .ranks(writes):
                return writes.compactMap { write in
                    guard let repositoryID = write.row.row.repositoryID else { return nil }
                    return Mutation(row: write.row.row, request: .setPinnedRank(repositoryID: repositoryID, worktreeID: write.row.row.path, rank: write.rank))
                }
            }
        }

        guard let pin = merged.pinnedPin(source: sourceID, target: targetID, after: after ?? true, projectID: projectID, isWritable: { row in
            row.row.sidebar?.pinnedRank != nil && row.availability == .reachable
        }), let repositoryID = pin.source.row.repositoryID else { return [] }
        var mutations = [Mutation(row: pin.source.row, request: .setWorktreePinned(
            repositoryID: repositoryID, worktreeID: pin.source.row.path, isPinned: true, rank: pin.rank
        ))]
        for write in pin.rebalanced {
            if let repoID = write.row.row.repositoryID {
                mutations.append(Mutation(row: write.row.row, request: .setPinnedRank(repositoryID: repoID, worktreeID: write.row.row.path, rank: write.rank)))
            }
        }
        return mutations
    }

    /// Plans a drop onto the project's temporary worktree area (temporary row,
    /// section header, or New worktree row): unpins a linked pinned worktree
    /// from the same project and rejects all other drops.
    public static func unpinDropMutations(
        sourceID: String,
        projectID: String,
        merged: SidebarMergedRows
    ) -> [Mutation] {
        guard let moving = merged.pinnedUnpin(source: sourceID, projectID: projectID),
              let repositoryID = moving.row.repositoryID else { return [] }
        return [Mutation(row: moving.row, request: .setWorktreePinned(
            repositoryID: repositoryID, worktreeID: moving.row.path, isPinned: false, rank: nil
        ))]
    }
}
