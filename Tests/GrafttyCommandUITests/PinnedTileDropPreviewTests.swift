import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

@Suite("@spec LAYOUT-2.324: While the user drags a worktree across the pinned tile shelf or into the temporary worktree list on Mac or mobile, the application shall open a live placeholder slot at the pointer's insertion position, lift a dragged pinned tile out of its original slot while keeping default-branch checkouts first, and land the worktree in that slot on drop.")
struct PinnedTileDropPreviewTests {
    private let local = WorktreeOrigin(deviceID: .init(value: "mac"), deviceLabel: "MacBook", relayDepth: 0)
    private let linux = WorktreeOrigin(deviceID: .init(value: "linux"), deviceLabel: "build-box", relayDepth: 0)

    private func mergedRow(_ name: String, origin: WorktreeOrigin? = nil, isMain: Bool = false) -> MergedWorktreeRow {
        let owner = origin ?? local
        let panes = WorktreePanes(
            path: "/repo/\(name)",
            displayName: name,
            repoDisplayName: "repo",
            repositoryID: "/repo",
            displayBranch: name,
            state: .running,
            isMainCheckout: isMain,
            prBadge: nil,
            stats: nil,
            attentionText: nil,
            layout: nil,
            origin: owner,
            sidebar: .init(id: "\(owner.deviceID.value):\(name)", projectID: "\(owner.deviceID.value):repo", isPinned: !isMain, pinnedRank: isMain ? nil : name)
        )
        return MergedWorktreeList.build(
            rows: [panes],
            availability: { _ in .reachable },
            projectIsOnSeveralHosts: true
        ).pinned[0]
    }

    @Test func temporaryRowDragOpensPlaceholderAtPointerSlotAndNeverBeforeMain() {
        let main = mergedRow("main", isMain: true)
        let a = mergedRow("a")
        let b = mergedRow("b")
        let items: [PinnedTileItem] = [.single(main), .single(a), .single(b)]

        // Hovering main (either half) opens room immediately after main (index 1).
        #expect(PinnedShelfDragPreview.insertionIndex(forTargetItemID: main.id, after: false, in: items, liftedRowID: nil) == 1)
        #expect(PinnedShelfDragPreview.insertionIndex(forTargetItemID: main.id, after: true, in: items, liftedRowID: nil) == 1)

        // Hovering leading half of A opens room at index 1 (before A).
        let beforeA = PinnedShelfDragPreview.insertionIndex(forTargetItemID: a.id, after: false, in: items, liftedRowID: nil)
        #expect(beforeA == 1)
        let splitBeforeA = PinnedShelfDragPreview.slotSplit(
            items: items,
            expandedPileID: nil,
            preview: .init(projectID: "p", liftedRowID: nil, insertionIndex: beforeA)
        )
        #expect(splitBeforeA.before == [.item(.single(main)), .placeholder, .item(.single(a)), .item(.single(b))])
        #expect(PinnedShelfDragPreview.dropDestination(forInsertionIndex: beforeA, in: items, liftedRowID: nil)
            == .init(targetRowID: a.id, after: false))

        // Hovering trailing half of A opens room at index 2 (between A and B).
        let afterA = PinnedShelfDragPreview.insertionIndex(forTargetItemID: a.id, after: true, in: items, liftedRowID: nil)
        #expect(afterA == 2)
        let splitAfterA = PinnedShelfDragPreview.slotSplit(
            items: items,
            expandedPileID: nil,
            preview: .init(projectID: "p", liftedRowID: nil, insertionIndex: afterA)
        )
        #expect(splitAfterA.before == [.item(.single(main)), .item(.single(a)), .placeholder, .item(.single(b))])
        #expect(PinnedShelfDragPreview.dropDestination(forInsertionIndex: afterA, in: items, liftedRowID: nil)
            == .init(targetRowID: b.id, after: false))

        // Hovering trailing half of B opens room at end (index 3 -> append).
        let afterB = PinnedShelfDragPreview.insertionIndex(forTargetItemID: b.id, after: true, in: items, liftedRowID: nil)
        #expect(afterB == 3)
        #expect(PinnedShelfDragPreview.dropDestination(forInsertionIndex: afterB, in: items, liftedRowID: nil)
            == .init(targetRowID: nil, after: true))
    }

    @Test func draggingPinnedTileLiftsOldSlotSlidesPlaceholderAndCollapsesWhenDraggedOut() {
        let main = mergedRow("main", isMain: true)
        let a = mergedRow("a")
        let b = mergedRow("b")
        let c = mergedRow("c")
        let items: [PinnedTileItem] = [.single(main), .single(a), .single(b), .single(c)]

        // Dragging C onto leading half of A lifts C out and puts placeholder before A (total count stays 4).
        let idx = PinnedShelfDragPreview.insertionIndex(forTargetItemID: a.id, after: false, in: items, liftedRowID: c.id)
        #expect(idx == 1)
        let split = PinnedShelfDragPreview.slotSplit(
            items: items,
            expandedPileID: nil,
            preview: .init(projectID: "p", liftedRowID: c.id, insertionIndex: idx)
        )
        #expect(split.before == [.item(.single(main)), .placeholder, .item(.single(a)), .item(.single(b))])
        #expect(PinnedShelfDragPreview.dropDestination(forInsertionIndex: idx, in: items, liftedRowID: c.id)
            == .init(targetRowID: a.id, after: false))

        // Hysteresis check: while placeholder is at 1, hovering A's leading half still resolves to 1 (no ping-pong).
        #expect(PinnedShelfDragPreview.insertionIndex(forTargetItemID: a.id, after: false, in: items, liftedRowID: c.id) == 1)
        // Crossing A's midpoint to trailing half advances cleanly to 2.
        #expect(PinnedShelfDragPreview.insertionIndex(forTargetItemID: a.id, after: true, in: items, liftedRowID: c.id) == 2)

        // Trailing end when reordering places after the last remaining item (B).
        #expect(PinnedShelfDragPreview.dropDestination(forInsertionIndex: 3, in: items, liftedRowID: c.id)
            == .init(targetRowID: b.id, after: true))

        // Dragging C out into the temporary list (insertionIndex == nil) closes C's slot on the shelf.
        let collapsed = PinnedShelfDragPreview.slotSplit(
            items: items,
            expandedPileID: nil,
            preview: .init(projectID: "p", liftedRowID: c.id, insertionIndex: nil)
        )
        #expect(collapsed.before == [.item(.single(main)), .item(.single(a)), .item(.single(b))])
    }

    @Test func placeholderSplitsCleanlyAroundExpandedPile() throws {
        let main = mergedRow("main", isMain: true)
        let sharedMac = mergedRow("shared", origin: local)
        let sharedLinux = mergedRow("shared", origin: linux)
        let tail = mergedRow("tail")
        let items = PinnedTilePile.items(from: [main, sharedMac, sharedLinux, tail], localDeviceID: local.deviceID)
        guard case .pile(let pile) = items[1] else {
            Issue.record("expected stacked pile at index 1")
            return
        }

        let beforeTray = PinnedShelfDragPreview.slotSplit(
            items: items,
            expandedPileID: pile.id,
            preview: .init(projectID: "p", liftedRowID: nil, insertionIndex: 1)
        )
        #expect(beforeTray.before == [.item(.single(main)), .placeholder])
        #expect(beforeTray.expanded == pile)
        #expect(beforeTray.after == [.item(.single(tail))])

        let afterTray = PinnedShelfDragPreview.slotSplit(
            items: items,
            expandedPileID: pile.id,
            preview: .init(projectID: "p", liftedRowID: nil, insertionIndex: 2)
        )
        #expect(afterTray.before == [.item(.single(main))])
        #expect(afterTray.expanded == pile)
        #expect(afterTray.after == [.placeholder, .item(.single(tail))])
    }

    @Test @MainActor func dragPreviewStatePreventsNestedExitFlickerAndCoordinatesUnpinCollapse() {
        let state = SidebarDragPreviewState()
        state.updatePinned(.init(projectID: "p", liftedRowID: "row-1", insertionIndex: 1))
        let exitToken = state.currentPinnedToken

        // Sibling tile enters before the scheduled exit flushes -> exit is ignored (zero flicker).
        state.updatePinned(.init(projectID: "p", liftedRowID: "row-1", insertionIndex: 2))
        state.flushClearPinned(token: exitToken, projectID: "p", liftedRowID: "row-1")
        #expect(state.pinned == .init(projectID: "p", liftedRowID: "row-1", insertionIndex: 2))

        // Dragging into the temporary list opens the unpin placeholder and collapses the lifted shelf tile.
        state.updateUnpin(.init(projectID: "p", section: .recent, insertionIndex: 1), liftedRowID: "row-1")
        #expect(state.unpin == .init(projectID: "p", section: .recent, insertionIndex: 1))
        #expect(state.pinned == .init(projectID: "p", liftedRowID: "row-1", insertionIndex: nil))

        // Leaving the unpin area with no new hover flushes both previews cleanly.
        let unpinToken = state.currentUnpinToken
        state.flushClearUnpin(token: unpinToken, projectID: "p")
        #expect(state.unpin == nil)
        #expect(state.pinned == nil)

        // Row insertion helper clamps to 0...count.
        #expect(UnpinListDragPreview.insertionIndex(forRowAt: 0, after: false, count: 2) == 0)
        #expect(UnpinListDragPreview.insertionIndex(forRowAt: 0, after: true, count: 2) == 1)
        #expect(UnpinListDragPreview.insertionIndex(forRowAt: 1, after: true, count: 2) == 2)
    }
}
