import AppKit
import CoreTransferable
import Foundation
import Testing
@testable import Graftty
import GrafttyKit
import GrafttyProtocol

@Suite("Drag worktrees into Pinned Agents")
struct WorktreeDropPinTests {
    @Test func recentActivityAllowsTemporaryDragForPinning() {
        let fixture = makeFixture(mode: .recentActivity)
        #expect(WorktreeReorderTarget.canDrag(fixture.task, in: fixture.repo, isEnabled: true))
        #expect(!WorktreeReorderTarget.canDrag(fixture.task, in: fixture.repo, isEnabled: false))
        #expect(!WorktreeReorderTarget.canDrag(fixture.home, in: fixture.repo, isEnabled: true))
    }

    @Test("@spec LAYOUT-2.113: When a user drops an eligible temporary local worktree on the pinned tile grid or a pinned tile in its repository, the application shall pin it, preserve its workspace and existing peer order, and keep the default checkout first, including when temporary worktrees use recent activity order.")
    func gridDropPinsWithoutChangingWorkspace() throws {
        for mode in [WorktreeOrderMode.manual, .recentActivity] {
            let fixture = makeFixture(mode: mode)
            var state = AppState(repos: [fixture.repo])
            let payload = TransferableWorktreeMove(repoID: fixture.repo.id, worktreeID: fixture.task.id)
            #expect(WorktreeDropReorder.pin(payload, repoID: fixture.repo.id, to: &state))
            var expected = fixture.task
            expected.isPinned = true
            #expect(state.worktree(forPath: fixture.task.path) == expected)
            #expect(state.repos[0].worktrees.filter { $0.id != fixture.task.id }
                == fixture.repo.worktrees.filter { $0.id != fixture.task.id })
            #expect(SidebarHostNavigation.displayedWorktrees(in: state.repos[0]).map(\.id)
                == [fixture.home.id, fixture.role.id, fixture.task.id, fixture.other.id])
            let restored = try JSONDecoder().decode(AppState.self, from: JSONEncoder().encode(state))
            #expect(restored.worktree(forPath: fixture.task.path)?.isPinned == true)
            #expect(!WorktreeDropReorder.pin(payload, repoID: fixture.repo.id, to: &state))
        }
    }

    @Test func rowDropPinsAtAnEligiblePinnedPositionAndKeepsHomeFirst() {
        for targetHome in [false, true] {
            let fixture = makeFixture(mode: .recentActivity)
            var state = AppState(repos: [fixture.repo])
            let target = targetHome ? fixture.home : fixture.role
            let result = WorktreeRowDrop.worktree(.init(repoID: fixture.repo.id, worktreeID: fixture.task.id))
                .apply(repoID: fixture.repo.id, targetWorktreeID: target.id, placement: .before,
                       allowsReordering: true, to: &state)
            #expect(result == .pinned)
            #expect(state.worktree(forPath: fixture.task.path)?.isPinned == true)
            #expect(SidebarHostNavigation.displayedWorktrees(in: state.repos[0]).map(\.id)
                == [fixture.home.id, fixture.task.id, fixture.role.id, fixture.other.id])
        }
    }

    @Test func invalidSourcesAndCrossRepositoryDropsDoNotMutateState() {
        let fixture = makeFixture()
        for source in [fixture.home, fixture.role, WorktreeEntry(path: "/repo/.worktrees/stale", branch: "stale", state: .stale),
                       WorktreeEntry(path: "/repo/.worktrees/new", branch: "new", state: .creating),
                       WorktreeEntry(path: "/repo/.worktrees/old", branch: "old", state: .deleting)] {
            var repo = fixture.repo
            if !repo.worktrees.contains(where: { $0.id == source.id }) { repo.worktrees.append(source) }
            var state = AppState(repos: [repo])
            let original = state.repos
            #expect(!WorktreeDropReorder.pin(.init(repoID: repo.id, worktreeID: source.id), repoID: repo.id, to: &state))
            #expect(state.repos == original)
        }
        var state = AppState(repos: [fixture.repo])
        let original = state.repos
        for payload in [TransferableWorktreeMove(repoID: UUID(), worktreeID: fixture.task.id),
                        TransferableWorktreeMove(repoID: fixture.repo.id, worktreeID: UUID())] {
            #expect(!WorktreeDropReorder.pin(payload, repoID: fixture.repo.id, to: &state))
        }
        #expect(!WorktreeDropReorder.pin(.init(repoID: fixture.repo.id, worktreeID: fixture.task.id), repoID: UUID(), to: &state))
        #expect(state.repos == original)
    }

    @Test func appKitPayloadDecodesForTheHeaderDestination() async throws {
        let fixture = makeFixture()
        let payload = TransferableWorktreeMove(repoID: fixture.repo.id, worktreeID: fixture.task.id)
        let writer = try #require(WorktreeDragPasteboardWriter(payload))
        let data = writer.data
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: TransferableWorktreeMove.contentType.identifier, visibility: .all) { completion in
            completion(data, nil)
            return nil
        }
        let decoded: TransferableWorktreeMove = try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadTransferable(type: TransferableWorktreeMove.self) { continuation.resume(with: $0) }
        }
        var state = AppState(repos: [fixture.repo])
        #expect(WorktreeDropReorder.pin(decoded, repoID: fixture.repo.id, to: &state))
        #expect(state.worktree(forPath: fixture.task.path)?.isPinned == true)
    }

    @Test func pendingNeighborKeepsTheNewRoleAppended() {
        let home = WorktreeEntry(path: "/repo", branch: "trunk")
        let task = WorktreeEntry(path: "/repo/.worktrees/task", branch: "task")
        var neighbor = WorktreeEntry(path: "/repo/.worktrees/neighbor", branch: "neighbor", state: .creating)
        neighbor.isPinned = true
        var target = WorktreeEntry(path: "/repo/.worktrees/target", branch: "target")
        target.isPinned = true
        let repo = RepoEntry(path: home.path, displayName: "Repo", worktrees: [home, task, neighbor, target])
        var state = AppState(repos: [repo])
        #expect(WorktreeRowDrop.worktree(.init(repoID: repo.id, worktreeID: task.id))
            .apply(repoID: repo.id, targetWorktreeID: target.id, placement: .before,
                   allowsReordering: true, to: &state) == .pinned)
        #expect(state.repos[0].worktrees.last?.id == task.id)
        #expect(state.repos[0].worktrees.last?.isPinned == true)
        #expect(state.repos[0].worktrees.filter { $0.id != task.id } == [home, neighbor, target])
    }

    @Test("@spec LAYOUT-2.321: When a user drags a pinned linked worktree out of Pinned Agents onto its project's temporary worktree area or a temporary worktree row, the application shall unpin it, preserve its workspace and peer order, and keep the default-branch checkout always pinned.")
    func droppingPinnedWorktreeOnTemporarySectionUnpinsIt() throws {
        let fixture = makeFixture(mode: .recentActivity)
        var state = AppState(repos: [fixture.repo])
        // Dropping a pinned linked worktree onto a temporary worktree row unpins it.
        #expect(WorktreeRowDrop.worktree(.init(repoID: fixture.repo.id, worktreeID: fixture.role.id))
            .apply(repoID: fixture.repo.id, targetWorktreeID: fixture.task.id, placement: .before,
                   allowsReordering: false, to: &state) == .unpinned)
        let unpinned = try #require(state.worktree(forPath: fixture.role.path))
        #expect(!unpinned.isPinned)
        #expect(unpinned.pinnedRank == nil)
        #expect(unpinned.splitTree == fixture.role.splitTree)
        #expect(state.worktree(forPath: fixture.task.path) == fixture.task)
        #expect(state.worktree(forPath: fixture.other.path) == fixture.other)

        // Dropping a temporary worktree onto another temporary worktree still rejects reordering.
        let afterUnpin = state
        #expect(WorktreeRowDrop.worktree(.init(repoID: fixture.repo.id, worktreeID: fixture.task.id))
            .apply(repoID: fixture.repo.id, targetWorktreeID: fixture.other.id, placement: .before,
                   allowsReordering: false, to: &state) == .rejected)
        #expect(state == afterUnpin)

        // Direct section-level unpin works for pinned linked worktrees (including stale ones),
        // and rejects the default-branch checkout, temporary rows, in-flight rows, and cross-repo drops.
        var staleRole = WorktreeEntry(path: "/repo/.worktrees/stale-role", branch: "stale-role", state: .stale)
        staleRole.isPinned = true
        var creatingRole = WorktreeEntry(path: "/repo/.worktrees/creating-role", branch: "creating-role", state: .creating)
        creatingRole.isPinned = true
        var repo = fixture.repo
        repo.worktrees.append(contentsOf: [staleRole, creatingRole])
        state = AppState(repos: [repo])

        #expect(WorktreeDropReorder.unpin(.init(repoID: repo.id, worktreeID: fixture.role.id), repoID: repo.id, to: &state))
        #expect(state.worktree(forPath: fixture.role.path)?.isPinned == false)
        #expect(WorktreeDropReorder.unpin(.init(repoID: repo.id, worktreeID: staleRole.id), repoID: repo.id, to: &state))
        #expect(state.worktree(forPath: staleRole.path)?.isPinned == false)

        let immutable = state
        #expect(!WorktreeDropReorder.unpin(.init(repoID: repo.id, worktreeID: fixture.home.id), repoID: repo.id, to: &state))
        #expect(!WorktreeDropReorder.unpin(.init(repoID: repo.id, worktreeID: fixture.task.id), repoID: repo.id, to: &state))
        #expect(!WorktreeDropReorder.unpin(.init(repoID: repo.id, worktreeID: creatingRole.id), repoID: repo.id, to: &state))
        #expect(!WorktreeDropReorder.unpin(.init(repoID: UUID(), worktreeID: fixture.role.id), repoID: repo.id, to: &state))
        #expect(!WorktreeDropReorder.unpin(.init(repoID: repo.id, worktreeID: fixture.role.id), repoID: UUID(), to: &state))
        #expect(state == immutable)
    }

    @Test func remoteWorktreeDragPayloadRoundTripsThroughAppKitWriter() async throws {
        let identity = RemoteMacIdentity(
            id: .init(value: "remote-mac"),
            fingerprint: try RemoteIdentityFingerprint(rawBytes: Data(repeating: 0x11, count: 32))
        )
        let payload = RemoteWorktreeDragPayload(identity: identity, path: "/repo/.worktrees/feature")
        let writer = try #require(RemoteWorktreeDragPasteboardWriter(payload))
        let data = writer.data
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: RemoteWorktreeDragPayload.contentType.identifier, visibility: .all) { completion in
            completion(data, nil)
            return nil
        }
        let drop: WorktreeRowDrop = try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadTransferable(type: WorktreeRowDrop.self) { continuation.resume(with: $0) }
        }
        guard case .remote(let decoded) = drop else { Issue.record("expected remote worktree drop"); return }
        #expect(decoded == payload)
    }

    @Test func remoteDragPolicyAllowsTemporaryWorktreesForPinningWhileKeepingReorderDisabled() {
        let task = WorktreePanes(path: "/repo/.worktrees/task", displayName: "task", repoDisplayName: "Repo", repositoryID: "/repo",
            displayBranch: "task", state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
            sidebar: .init(id: "task", projectID: "project", isPinned: false))
        let staleTask = WorktreePanes(path: "/repo/.worktrees/stale", displayName: "stale", repoDisplayName: "Repo", repositoryID: "/repo",
            displayBranch: "stale", state: .stale, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
            sidebar: .init(id: "stale", projectID: "project", isPinned: false))
        let stalePinned = WorktreePanes(path: "/repo/.worktrees/stale-pin", displayName: "stale-pin", repoDisplayName: "Repo", repositoryID: "/repo",
            displayBranch: "stale-pin", state: .stale, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
            sidebar: .init(id: "stale-pin", projectID: "project", isPinned: true))
        let main = WorktreePanes(path: "/repo", displayName: "main", repoDisplayName: "Repo", repositoryID: "/repo",
            displayBranch: "main", state: .running, isMainCheckout: true, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
            sidebar: .init(id: "main", projectID: "project", isPinned: false))
        #expect(RemoteWorktreeReorderPolicy.allowsDrag(task, editableProjectIDs: ["project"], query: ""))
        #expect(!RemoteWorktreeReorderPolicy.allowsDrag(task, editableProjectIDs: [], query: ""))
        #expect(!RemoteWorktreeReorderPolicy.allowsDrag(task, editableProjectIDs: ["project"], query: "q"))
        #expect(!RemoteWorktreeReorderPolicy.allowsDrag(staleTask, editableProjectIDs: ["project"], query: ""))
        #expect(RemoteWorktreeReorderPolicy.allowsDrag(stalePinned, editableProjectIDs: ["project"], query: ""))
        #expect(!RemoteWorktreeReorderPolicy.allowsDrag(main, editableProjectIDs: ["project"], query: ""))
    }

    private func makeFixture(mode: WorktreeOrderMode = .manual) -> (repo: RepoEntry, home: WorktreeEntry, task: WorktreeEntry, role: WorktreeEntry, other: WorktreeEntry) {
        let home = WorktreeEntry(path: "/repo", branch: "trunk")
        let pane = PaneSlotID()
        var task = WorktreeEntry(path: "/repo/.worktrees/task", branch: "task", state: .running, splitTree: .init(root: .leaf(pane)))
        _ = task.ensurePaneSession(for: pane)
        var role = WorktreeEntry(path: "/repo/.worktrees/reviewer", branch: "reviewer")
        role.isPinned = true
        let other = WorktreeEntry(path: "/repo/.worktrees/other", branch: "other")
        var repo = RepoEntry(path: home.path, displayName: "Repo", worktrees: [task, home, other, role])
        repo.worktreeOrderMode = mode
        return (repo, home, task, role, other)
    }
}
