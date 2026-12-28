import Foundation
import Testing
@testable import GrafttyKit

@Suite("SplitTree Tests")
struct SplitTreeTests {

    @Test func splitTreeStoresPaneSlotIDs() {
        let slot = PaneSlotID()
        let tree = SplitTree(root: .leaf(slot))
        #expect(tree.allLeaves == [slot])
    }

    @Test func singleLeaf() {
        let id = PaneSlotID()
        let tree = SplitTree(root: .leaf(id))
        #expect(tree.root != nil)
        if case .leaf(let leafID) = tree.root {
            #expect(leafID == id)
        } else {
            Issue.record("Expected leaf node")
        }
    }

    @Test func horizontalSplit() {
        let left = PaneSlotID()
        let right = PaneSlotID()
        let tree = SplitTree(root: .split(.init(
            direction: .horizontal,
            ratio: 0.5,
            left: .leaf(left),
            right: .leaf(right)
        )))
        #expect(tree.leafCount == 2)
    }

    @Test func insertSplitAtLeaf() {
        let original = PaneSlotID()
        let tree = SplitTree(root: .leaf(original))
        let newID = PaneSlotID()
        let updated = tree.inserting(newID, at: original, direction: .horizontal)
        #expect(updated.leafCount == 2)
        guard case .split(let s) = updated.root else {
            Issue.record("expected a split at the root")
            return
        }
        // `inserting` places the new leaf on the right — this distinguishes it
        // from `insertingBefore`, which does the opposite.
        #expect(s.left == .leaf(original))
        #expect(s.right == .leaf(newID))
    }

    @Test func insertBeforeSplitAtLeaf() {
        let original = PaneSlotID()
        let tree = SplitTree(root: .leaf(original))
        let newID = PaneSlotID()
        let updated = tree.insertingBefore(newID, at: original, direction: .vertical)
        #expect(updated.leafCount == 2)
        guard case .split(let s) = updated.root else {
            Issue.record("expected a split at the root")
            return
        }
        // `insertingBefore` places the new leaf on the *left/top* — that's what
        // Split Left / Split Up rely on.
        #expect(s.left == .leaf(newID))
        #expect(s.right == .leaf(original))
        #expect(s.direction == .vertical)
    }

    @Test func removeLeaf() {
        let left = PaneSlotID()
        let right = PaneSlotID()
        let tree = SplitTree(root: .split(.init(
            direction: .horizontal,
            ratio: 0.5,
            left: .leaf(left),
            right: .leaf(right)
        )))
        let updated = tree.removing(left)
        #expect(updated.leafCount == 1)
        if case .leaf(let remaining) = updated.root {
            #expect(remaining == right)
        } else {
            Issue.record("Expected single leaf after removal")
        }
    }

    @Test func removeLastLeafReturnsNilRoot() {
        let id = PaneSlotID()
        let tree = SplitTree(root: .leaf(id))
        let updated = tree.removing(id)
        #expect(updated.root == nil)
    }

    @Test func allLeaves() {
        let a = PaneSlotID()
        let b = PaneSlotID()
        let c = PaneSlotID()
        let tree = SplitTree(root: .split(.init(
            direction: .horizontal,
            ratio: 0.5,
            left: .leaf(a),
            right: .split(.init(
                direction: .vertical,
                ratio: 0.5,
                left: .leaf(b),
                right: .leaf(c)
            ))
        )))
        let leaves = tree.allLeaves
        #expect(leaves.count == 3)
        #expect(leaves.contains(a))
        #expect(leaves.contains(b))
        #expect(leaves.contains(c))
    }

    /// Splitting one pane right twice nests two horizontal splits that both start with it.
    @Test func draggingANestedDividerMovesOnlyThatDivider() {
        let a = PaneSlotID(), b = PaneSlotID(), c = PaneSlotID()
        let tree = SplitTree(root: .leaf(a))
            .inserting(c, at: a, direction: .horizontal)
            .inserting(b, at: a, direction: .horizontal)
        let inner = tree.updatingRatio(leftAnchor: a, rightAnchor: b, ratio: 0.2)
        #expect(inner.ratioOfOutermostSplit() == 0.5)
        #expect(inner.ratioOfSplit(containing: b) == 0.2)
        let outer = tree.updatingRatio(leftAnchor: a, rightAnchor: c, ratio: 0.2)
        #expect(outer.ratioOfOutermostSplit() == 0.2)
        #expect(outer.ratioOfSplit(containing: b) == 0.5)
    }

    @Test func positionOfSoleLeafIsNil() {
        let id = PaneSlotID()
        let tree = SplitTree(root: .leaf(id))
        #expect(tree.position(of: id) == nil)
    }

    @Test func positionOfLeftChild() {
        let left = PaneSlotID()
        let right = PaneSlotID()
        let tree = SplitTree(root: .split(.init(
            direction: .horizontal,
            ratio: 0.5,
            left: .leaf(left),
            right: .leaf(right)
        )))
        let pos = tree.position(of: left)
        #expect(pos?.anchorID == right)
        #expect(pos?.direction == .horizontal)
        #expect(pos?.placement == .before)
    }

    @Test func positionOfRightChildInNestedSplit() {
        let a = PaneSlotID()
        let b = PaneSlotID()
        let c = PaneSlotID()
        // H-split: a | V-split(b over c)
        let tree = SplitTree(root: .split(.init(
            direction: .horizontal,
            ratio: 0.5,
            left: .leaf(a),
            right: .split(.init(
                direction: .vertical,
                ratio: 0.5,
                left: .leaf(b),
                right: .leaf(c)
            ))
        )))
        let pos = tree.position(of: c)
        #expect(pos?.anchorID == b)
        #expect(pos?.direction == .vertical)
        #expect(pos?.placement == .after)
    }

    @Test func positionSurvivesRemoveAndReinsert() {
        let a = PaneSlotID()
        let b = PaneSlotID()
        let c = PaneSlotID()
        let tree = SplitTree(root: .split(.init(
            direction: .horizontal,
            ratio: 0.5,
            left: .leaf(a),
            right: .split(.init(
                direction: .vertical,
                ratio: 0.5,
                left: .leaf(b),
                right: .leaf(c)
            ))
        )))
        guard let pos = tree.position(of: b) else {
            Issue.record("expected a position for b")
            return
        }
        let pruned = tree.removing(b)
        #expect(pruned.allLeaves.contains(pos.anchorID))

        let restored: SplitTree
        switch pos.placement {
        case .before:
            restored = pruned.insertingBefore(b, at: pos.anchorID, direction: pos.direction)
        case .after:
            restored = pruned.inserting(b, at: pos.anchorID, direction: pos.direction)
        }
        #expect(restored.allLeaves.count == 3)
        let restoredPos = restored.position(of: b)
        #expect(restoredPos?.anchorID == pos.anchorID)
        #expect(restoredPos?.direction == pos.direction)
        #expect(restoredPos?.placement == pos.placement)
    }

    @Test func codableRoundTrip() throws {
        let a = PaneSlotID()
        let b = PaneSlotID()
        let tree = SplitTree(root: .split(.init(
            direction: .horizontal,
            ratio: 0.6,
            left: .leaf(a),
            right: .leaf(b)
        )))
        let data = try JSONEncoder().encode(tree)
        let decoded = try JSONDecoder().decode(SplitTree.self, from: data)
        #expect(decoded.leafCount == 2)
        #expect(decoded.allLeaves.contains(a))
        #expect(decoded.allLeaves.contains(b))
    }

    private static func damaged(_ slot: PaneSlotID, beside other: PaneSlotID) -> SplitTree {
        SplitTree(root: .split(.init(direction: .vertical, ratio: 0.3, left: .leaf(other), right: .split(.init(
            direction: .horizontal, ratio: 0.5, left: .leaf(slot), right: .leaf(slot))))), zoomed: slot)
    }

    @Test func insertingASlotThatIsAlreadyPresentKeepsItOnce() {
        let a = PaneSlotID(), b = PaneSlotID()
        let tree = SplitTree(root: .leaf(a)).inserting(b, at: a, direction: .horizontal)
        #expect(tree.inserting(b, at: a, direction: .vertical) == tree)
        #expect(tree.insertingBefore(a, at: a, direction: .vertical) == tree)
    }

    @Test("@spec PERSIST-3.10: When a saved split tree lists a pane slot more than once, the application shall load the worktree with the first occurrence of that slot and drop the others, preserving the rest of the layout.")
    func savedDuplicateSlotsAreRepaired() throws {
        let slot = PaneSlotID(), other = PaneSlotID()
        let saved = try JSONEncoder().encode(Self.damaged(slot, beside: other))
        let loaded = try JSONDecoder().decode(SplitTree.self, from: saved)
        #expect(loaded.root == .split(.init(direction: .vertical, ratio: 0.3, left: .leaf(other), right: .leaf(slot))))
        #expect(loaded.zoomed == slot)
    }

    @Test func damagedStateFileLoadsRepairedAndSavesClean() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let slot = PaneSlotID(), other = PaneSlotID(), session = PaneSessionID()
        var worktree = WorktreeEntry(path: "/repo/feature", branch: "feature", state: .running,
                                     splitTree: Self.damaged(slot, beside: other))
        worktree.workspaceLayout = .preserving(worktree.splitTree)
        worktree.recordPaneSession(session, for: slot)
        worktree.focusedPaneSlotID = slot
        try AppState(repos: [RepoEntry(path: "/repo", displayName: "repo", worktrees: [worktree])]).save(to: directory)

        var state = try AppState.load(from: directory)
        try #require(state.repos[0].worktrees[0].splitTree.allLeaves == [other, slot])
        state.repos[0].worktrees[0].ensureWorkspaceLayout()
        #expect(state.repos[0].worktrees[0].workspaceLayout?.sessions == [other, slot])
        #expect(state.repos[0].worktrees[0].paneSessions == [slot: session])
        #expect(state.repos[0].worktrees[0].focusedPaneSlotID == slot)
        state.capturePaneTitleMetadata([slot: PaneTitleMetadata(title: "agent", pwd: nil)])
        try state.save(to: directory)
        #expect(try AppState.load(from: directory).repos[0].worktrees[0].splitTree.allLeaves == [other, slot])
    }
}
