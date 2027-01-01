import Foundation
import GrafttyProtocol

/// Client-owned placeholders survive snapshots that predate the create request.
/// Host identifiers are opaque, so bind to the returned path after creation.
struct MobileWorktreeCreation: Equatable {
    private struct Pending: Equatable {
        let id: UUID
        let placeholder: WorktreePanes
        let knownPaths: Set<String>
        /// Background creations still track progress but have no pending selection.
        var generation: UInt64?
        var worktreePath: String?

        func matches(_ row: WorktreePanes) -> Bool {
            // Paths can repeat across hosts. An older host's repository names no origin.
            guard placeholder.origin == nil || row.origin?.deviceID == placeholder.origin?.deviceID else { return false }
            if let worktreePath { return row.path == worktreePath }
            return !knownPaths.contains(row.path)
                && row.repositoryID == placeholder.repositoryID
                && row.repoDisplayName == placeholder.repoDisplayName
                && row.displayBranch == placeholder.displayBranch
        }

        func creatingRow(path: String) -> WorktreePanes {
            WorktreePanes(
                path: path, displayName: placeholder.displayName,
                repoDisplayName: placeholder.repoDisplayName,
                repositoryID: placeholder.repositoryID,
                displayBranch: placeholder.displayBranch, state: .creating,
                isMainCheckout: false, prBadge: nil, stats: nil,
                attentionText: nil, layout: nil, origin: placeholder.origin,
                sidebar: placeholder.sidebar
            )
        }
    }

    private var pending: [Pending] = []
    var isEmpty: Bool { pending.isEmpty }

    mutating func begin(placeholder: WorktreePanes, knownPaths: Set<String>, generation: UInt64,
                        agent: WorktreeAgentConfiguration = .init()) -> UUID {
        let id = UUID()
        pending.append(Pending(id: id, placeholder: placeholder, knownPaths: knownPaths,
                               generation: agent.shouldSelectAfterCreation ? generation : nil))
        return id
    }

    mutating func complete(_ id: UUID, worktreePath: String) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        pending[index].worktreePath = worktreePath
    }

    mutating func fail(_ id: UUID) {
        pending.removeAll { $0.id == id }
    }

    func rows(in snapshot: [WorktreePanes]) -> [WorktreePanes] {
        var rows = snapshot
        for item in pending {
            if let index = rows.firstIndex(where: item.matches) {
                // Prefer host progress once the placeholder has a matching row.
                // In particular, never hide its failed/interrupted outcome.
                if rows[index].creationProgress == nil {
                    rows[index] = item.creatingRow(path: rows[index].path)
                }
            } else {
                rows.append(item.creatingRow(path: item.worktreePath ?? item.placeholder.path))
            }
        }
        return rows
    }

    /// Pending rows outside the currently selected project must use the same
    /// authoritative progress as rows in the main list.
    func pendingRows(in snapshot: [WorktreePanes]) -> [WorktreePanes] {
        pending.map { item in
            if let row = snapshot.first(where: item.matches), row.creationProgress != nil { return row }
            return item.creatingRow(path: item.worktreePath ?? item.placeholder.path)
        }
    }

    /// Moves creations that `old` would still open to `new`.
    mutating func carry(from old: UInt64, to new: UInt64) {
        for index in pending.indices where pending[index].generation == old { pending[index].generation = new }
    }

    mutating func takeReadySelection(in snapshot: [WorktreePanes], generation: UInt64) -> WorktreePanes? {
        var selected: WorktreePanes?
        pending.removeAll { item in
            guard item.worktreePath != nil,
                  let row = snapshot.first(where: item.matches),
                  row.state == .running,
                  row.layout?.leaves.isEmpty == false else { return false }
            if item.generation == generation { selected = row }
            return true
        }
        return selected
    }
}

/// List state every mobile worktree list shares. On iPhone the Projects list
/// and a pushed project's list are separate views, so a creation started in
/// one, or a worktree opened in one, must stay known to the other.
@MainActor @Observable
public final class MobileWorktreeListSession {
    var creation = MobileWorktreeCreation()
    /// Bumped by each navigation intent; a creation only auto-selects if no
    /// newer intent superseded it (IOS-9.3).
    var selectionGeneration: UInt64 = 0
    /// The worktree opened last, whose finished turn clears once another opens.
    var lastOpenedWorktree: WorktreePanes?
    /// A pending worktree that pending navigation chose; the list opens it.
    var pendingRoute: SidebarActivityItem?

    @ObservationIgnored private var selectionAtLastChoice: String??

    public init() {}

    func choose(whileShowing selection: String?) -> UInt64 {
        selectionGeneration &+= 1
        selectionAtLastChoice = .some(selection)
        return selectionGeneration
    }

    /// SwiftUI can report a selection only after the user has chosen again from it.
    func selectionMoved(to path: String?) {
        if selectionAtLastChoice != .some(path) { selectionGeneration &+= 1 }
        selectionAtLastChoice = nil
    }

    /// Cancels pending opens, as every navigation intent does, but keeps a
    /// creation: going back from a list or browsing to a project chooses no
    /// other worktree (IOS-9.23).
    func supersedeOpens(keepingCreations: Bool) {
        let old = selectionGeneration
        selectionGeneration &+= 1
        if keepingCreations { creation.carry(from: old, to: selectionGeneration) }
    }
}
