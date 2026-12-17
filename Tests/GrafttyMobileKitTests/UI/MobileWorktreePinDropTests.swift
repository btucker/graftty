import Testing
import GrafttyProtocol
@testable import GrafttyMobileKit

@Suite("Mobile drag-to-pin and drag-to-unpin")
struct MobileWorktreePinDropTests {
    private let mac = WorktreeOrigin(deviceID: .init(value: "mac"), deviceLabel: "MacBook", relayDepth: 0)
    private let linux = WorktreeOrigin(deviceID: .init(value: "linux"), deviceLabel: "build-box", relayDepth: 0)

    private func row(
        _ name: String,
        owner: WorktreeOrigin,
        project: String = "repo",
        originKey: String = "k/app",
        isMain: Bool = false,
        pinned: Bool = false,
        rank: String? = nil,
        state: WorktreeWireState = .running
    ) -> WorktreePanes {
        WorktreePanes(
            path: "/\(owner.deviceID.value)/\(project)/\(name)",
            displayName: name,
            repoDisplayName: project,
            repositoryID: "/\(owner.deviceID.value)/\(project)",
            displayBranch: name,
            state: state,
            isMainCheckout: isMain,
            prBadge: nil,
            stats: nil,
            attentionText: nil,
            layout: nil,
            origin: owner,
            sidebar: .init(
                id: "\(owner.deviceID.value):\(project):\(name)",
                projectID: "\(owner.deviceID.value):\(project)",
                isPinned: pinned,
                pinnedRank: rank
            )
        )
    }

    private func makeMerged(_ rows: [WorktreePanes], extraProjects: [SidebarProject] = []) -> SidebarMergedRows {
        let projects = [mac, linux].map {
            SidebarProject(id: "\($0.deviceID.value):repo", repositoryID: "/\($0.deviceID.value)/repo", name: "app", owner: $0, originKey: "k/app")
        } + extraProjects
        return SidebarMergedRows.make(
            projects: projects,
            localRows: [],
            remoteRows: rows,
            localDeviceID: nil,
            availability: { _ in .reachable }
        )
    }

    @Test func dragEligibilityExcludesMainInFlightStaleTemporaryAndSearch() throws {
        let home = row("main", owner: mac, isMain: true)
        let role = row("role", owner: mac, pinned: true, rank: "a")
        let staleRole = row("stale-role", owner: mac, pinned: true, rank: "b", state: .stale)
        let task = row("task", owner: mac, pinned: false)
        let staleTask = row("stale-task", owner: mac, pinned: false, state: .stale)
        let creating = row("creating", owner: mac, pinned: false, state: .creating)
        let merged = makeMerged([home, role, staleRole, task, staleTask, creating])
        let all = merged.flattenedRows(for: "origin:k/app")
        func mergedRow(_ wt: WorktreePanes) throws -> MergedWorktreeRow {
            try #require(all.first { $0.row.path == wt.path })
        }

        #expect(!MobileWorktreePinDrop.canDrag(try mergedRow(home), searching: false))
        #expect(MobileWorktreePinDrop.canDrag(try mergedRow(role), searching: false))
        #expect(MobileWorktreePinDrop.canDrag(try mergedRow(staleRole), searching: false))
        #expect(MobileWorktreePinDrop.canDrag(try mergedRow(task), searching: false))
        #expect(!MobileWorktreePinDrop.canDrag(try mergedRow(staleTask), searching: false))
        #expect(!MobileWorktreePinDrop.canDrag(try mergedRow(creating), searching: false))
        #expect(!MobileWorktreePinDrop.canDrag(try mergedRow(task), searching: true))
        #expect(!MobileWorktreePinDrop.canDrag(try mergedRow(role), searching: true))
    }

    @Test func draggingTemporaryWorktreeOntoShelfOrTilePinsItWithTargetRank() throws {
        let home = row("main", owner: mac, isMain: true)
        let roleA = row("role-a", owner: mac, pinned: true, rank: "a")
        let roleB = row("role-b", owner: linux, pinned: true, rank: "c")
        let task = row("task", owner: linux, pinned: false)
        let merged = makeMerged([home, roleA, roleB, task])
        let projectID = "origin:k/app"

        // Drop onto shelf appends after role-b.
        let shelfMutations = MobileWorktreePinDrop.pinnedDropMutations(
            sourceID: MergedWorktreeList.identity(task),
            targetID: nil,
            projectID: projectID,
            merged: merged
        )
        #expect(shelfMutations.count == 1)
        guard case let .setWorktreePinned(repoID, wtID, isPinned, rank)? = shelfMutations.first?.request else {
            Issue.record("expected setWorktreePinned request")
            return
        }
        #expect(repoID == "/linux/repo")
        #expect(wtID == task.path)
        #expect(isPinned == true)
        #expect((rank ?? "") > "c")

        // Drop onto role-a inserts after role-a and before role-b.
        let tileMutations = MobileWorktreePinDrop.pinnedDropMutations(
            sourceID: MergedWorktreeList.identity(task),
            targetID: MergedWorktreeList.identity(roleA),
            projectID: projectID,
            merged: merged
        )
        #expect(tileMutations.count == 1)
        guard case let .setWorktreePinned(_, _, tilePinned, tileRank)? = tileMutations.first?.request else {
            Issue.record("expected setWorktreePinned request")
            return
        }
        #expect(tilePinned == true)
        let resolvedRank = try #require(tileRank)
        #expect(resolvedRank > "a" && resolvedRank < "c")

        // Drop onto role-a with after == false inserts before role-a (directly after main).
        let beforeTileMutations = MobileWorktreePinDrop.pinnedDropMutations(
            sourceID: MergedWorktreeList.identity(task),
            targetID: MergedWorktreeList.identity(roleA),
            after: false,
            projectID: projectID,
            merged: merged
        )
        #expect(beforeTileMutations.count == 1)
        guard case let .setWorktreePinned(_, _, beforePinned, beforeRank)? = beforeTileMutations.first?.request else {
            Issue.record("expected setWorktreePinned request")
            return
        }
        #expect(beforePinned == true)
        #expect((beforeRank ?? "") < "a")

        // Drop onto main checkout still keeps main first (rank before role-a).
        let homeMutations = MobileWorktreePinDrop.pinnedDropMutations(
            sourceID: MergedWorktreeList.identity(task),
            targetID: MergedWorktreeList.identity(home),
            projectID: projectID,
            merged: merged
        )
        guard case let .setWorktreePinned(_, _, true, homeRank)? = homeMutations.first?.request else {
            Issue.record("expected setWorktreePinned request")
            return
        }
        #expect((homeRank ?? "") < "a")
    }

    @Test func draggingPinnedWorktreeOntoTemporaryAreaUnpinsAndRejectsInvalidSources() {
        let home = row("main", owner: mac, isMain: true)
        let role = row("role", owner: mac, pinned: true, rank: "a")
        let staleRole = row("stale-role", owner: linux, pinned: true, rank: "b", state: .stale)
        let task = row("task", owner: mac, pinned: false)
        let otherProject = SidebarProject(id: "mac:other", repositoryID: "/mac/other", name: "other", owner: mac, originKey: "k/other")
        let otherTask = row("other-task", owner: mac, project: "other", originKey: "k/other", pinned: false)
        let merged = makeMerged([home, role, staleRole, task, otherTask], extraProjects: [otherProject])
        let projectID = "origin:k/app"

        // Dragging a linked pinned tile out unpins it.
        let unpin = MobileWorktreePinDrop.unpinDropMutations(
            sourceID: MergedWorktreeList.identity(role),
            projectID: projectID,
            merged: merged
        )
        #expect(unpin == [.init(row: role, request: .setWorktreePinned(
            repositoryID: "/mac/repo", worktreeID: role.path, isPinned: false, rank: nil
        ))])

        // Stale pinned worktree can be dragged out to unpin.
        let staleUnpin = MobileWorktreePinDrop.unpinDropMutations(
            sourceID: MergedWorktreeList.identity(staleRole),
            projectID: projectID,
            merged: merged
        )
        #expect(staleUnpin == [.init(row: staleRole, request: .setWorktreePinned(
            repositoryID: "/linux/repo", worktreeID: staleRole.path, isPinned: false, rank: nil
        ))])

        // Main checkout, temporary worktrees, and cross-project drops are rejected.
        #expect(MobileWorktreePinDrop.unpinDropMutations(sourceID: MergedWorktreeList.identity(home), projectID: projectID, merged: merged).isEmpty)
        #expect(MobileWorktreePinDrop.unpinDropMutations(sourceID: MergedWorktreeList.identity(task), projectID: projectID, merged: merged).isEmpty)
        #expect(MobileWorktreePinDrop.unpinDropMutations(sourceID: MergedWorktreeList.identity(role), projectID: "origin:k/other", merged: merged).isEmpty)
        #expect(MobileWorktreePinDrop.pinnedDropMutations(sourceID: MergedWorktreeList.identity(otherTask), targetID: nil, projectID: projectID, merged: merged).isEmpty)
    }

    @Test func draggingPinnedTileOntoAnotherPinnedTileStillReorders() throws {
        let roleA = row("role-a", owner: mac, pinned: true, rank: "a")
        let roleB = row("role-b", owner: linux, pinned: true, rank: "b")
        let roleC = row("role-c", owner: mac, pinned: true, rank: "c")
        let merged = makeMerged([roleA, roleB, roleC])

        let reorder = MobileWorktreePinDrop.pinnedDropMutations(
            sourceID: MergedWorktreeList.identity(roleC),
            targetID: MergedWorktreeList.identity(roleB),
            projectID: "origin:k/app",
            merged: merged
        )
        #expect(reorder.count == 1)
        guard case let .setPinnedRank(repoID, wtID, rank)? = reorder.first?.request else {
            Issue.record("expected setPinnedRank request")
            return
        }
        #expect(repoID == "/mac/repo")
        #expect(wtID == roleC.path)
        #expect(rank > "a" && rank < "b")
    }
}
