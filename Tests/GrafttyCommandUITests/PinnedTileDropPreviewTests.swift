import SwiftUI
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

    @Test func columnCountMatchesAdaptiveAndExplicitGridColumns() {
        let macColumns = PinnedTile.macColumns // minimum 56, spacing 6
        #expect(PinnedTileShelfSlotSplit.columnCount(forWidth: 0, columns: macColumns, spacing: 6) == 0)
        #expect(PinnedTileShelfSlotSplit.columnCount(forWidth: -20, columns: macColumns, spacing: 6) == 0)
        #expect(PinnedTileShelfSlotSplit.columnCount(forWidth: .nan, columns: macColumns, spacing: 6) == 0)
        #expect(PinnedTileShelfSlotSplit.columnCount(forWidth: 200, columns: [], spacing: 6) == 0)
        #expect(PinnedTileShelfSlotSplit.columnCount(forWidth: 40, columns: macColumns, spacing: 6) == 1)
        #expect(PinnedTileShelfSlotSplit.columnCount(forWidth: 117, columns: macColumns, spacing: 6) == 1)
        #expect(PinnedTileShelfSlotSplit.columnCount(forWidth: 118, columns: macColumns, spacing: 6) == 2)
        #expect(PinnedTileShelfSlotSplit.columnCount(forWidth: 180, columns: macColumns, spacing: 6) == 3)
        #expect(PinnedTileShelfSlotSplit.columnCount(forWidth: 242, columns: macColumns, spacing: 6) == 4)

        let phoneColumns = PinnedTile.mobileColumns(isPhone: true) // minimum 72, spacing 8
        #expect(PinnedTileShelfSlotSplit.columnCount(forWidth: 151, columns: phoneColumns, spacing: PinnedTile.mobileSpacing) == 1)
        #expect(PinnedTileShelfSlotSplit.columnCount(forWidth: 152, columns: phoneColumns, spacing: PinnedTile.mobileSpacing) == 2)
        #expect(PinnedTileShelfSlotSplit.columnCount(forWidth: 232, columns: phoneColumns, spacing: PinnedTile.mobileSpacing) == 3)
        #expect(PinnedTileShelfSlotSplit.columnCount(forWidth: 356, columns: phoneColumns, spacing: PinnedTile.mobileSpacing) == 4)

        let padColumns = PinnedTile.mobileColumns(isPhone: false) // minimum 56, spacing 8
        #expect(PinnedTileShelfSlotSplit.columnCount(forWidth: 119, columns: padColumns, spacing: PinnedTile.mobileSpacing) == 1)
        #expect(PinnedTileShelfSlotSplit.columnCount(forWidth: 120, columns: padColumns, spacing: PinnedTile.mobileSpacing) == 2)
        #expect(PinnedTileShelfSlotSplit.columnCount(forWidth: 260, columns: padColumns, spacing: PinnedTile.mobileSpacing) == 4)

        let fixedColumns = [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())]
        #expect(PinnedTileShelfSlotSplit.columnCount(forWidth: 120, columns: fixedColumns, spacing: 6) == 3)
    }

    @Test func resolvedShelfLayoutKeepsSparseShelfColumnsAndDividerInLockstepAcrossMacAndMobile() {
        let macColumns = PinnedTile.macColumns
        // Mac sparse 2- and 3-slot shelves expand to exact flexible column counts.
        let macSparse2 = PinnedTileShelfSlotSplit.resolvedShelfLayout(columns: macColumns, slotCount: 2, width: 330, spacing: 6)
        #expect(macSparse2.columns.count == 2)
        #expect(macSparse2.columnCount == 2)

        let macSparse3 = PinnedTileShelfSlotSplit.resolvedShelfLayout(columns: macColumns, slotCount: 3, width: 330, spacing: 6)
        #expect(macSparse3.columns.count == 3)
        #expect(macSparse3.columnCount == 3)

        // When 3 items don't fit on one row, sparse expansion declines and adaptive count (2) governs wrapping.
        let macWrap3 = PinnedTileShelfSlotSplit.resolvedShelfLayout(columns: macColumns, slotCount: 3, width: 170, spacing: 6)
        #expect(macWrap3.columns.count == 1)
        #expect(macWrap3.columnCount == 2)

        // Four or more items use adaptive columns directly.
        let macFull = PinnedTileShelfSlotSplit.resolvedShelfLayout(columns: macColumns, slotCount: 4, width: 330, spacing: 6)
        #expect(macFull.columns.count == 1)
        #expect(macFull.columnCount == 5)

        // Unmeasured width (0) reports 0 columns so no premature divider draws.
        let unmeasured = PinnedTileShelfSlotSplit.resolvedShelfLayout(columns: macColumns, slotCount: 2, width: 0, spacing: 6)
        #expect(unmeasured.columns.count == 1)
        #expect(unmeasured.columnCount == 0)

        // Mobile iPhone (min 72, spacing 8): sparse 2-col at 356pt, 4-col adaptive at 356pt, narrow 1-col fallback at 140pt.
        let phoneColumns = PinnedTile.mobileColumns(isPhone: true)
        let phoneSparse2 = PinnedTileShelfSlotSplit.resolvedShelfLayout(columns: phoneColumns, slotCount: 2, width: 356, spacing: PinnedTile.mobileSpacing)
        #expect(phoneSparse2.columns.count == 2)
        #expect(phoneSparse2.columnCount == 2)

        let phoneAdaptive4 = PinnedTileShelfSlotSplit.resolvedShelfLayout(columns: phoneColumns, slotCount: 4, width: 356, spacing: PinnedTile.mobileSpacing)
        #expect(phoneAdaptive4.columns.count == 1)
        #expect(phoneAdaptive4.columnCount == 4)

        let phoneNarrow = PinnedTileShelfSlotSplit.resolvedShelfLayout(columns: phoneColumns, slotCount: 2, width: 140, spacing: PinnedTile.mobileSpacing)
        #expect(phoneNarrow.columns.count == 1)
        #expect(phoneNarrow.columnCount == 1)

        // Mobile iPad (min 56, spacing 8): sparse 3-col at 260pt, 4-col adaptive at 260pt, narrow 1-col fallback at 110pt.
        let padColumns = PinnedTile.mobileColumns(isPhone: false)
        let padSparse3 = PinnedTileShelfSlotSplit.resolvedShelfLayout(columns: padColumns, slotCount: 3, width: 260, spacing: PinnedTile.mobileSpacing)
        #expect(padSparse3.columns.count == 3)
        #expect(padSparse3.columnCount == 3)

        let padAdaptive4 = PinnedTileShelfSlotSplit.resolvedShelfLayout(columns: padColumns, slotCount: 4, width: 260, spacing: PinnedTile.mobileSpacing)
        #expect(padAdaptive4.columns.count == 1)
        #expect(padAdaptive4.columnCount == 4)

        let padNarrow = PinnedTileShelfSlotSplit.resolvedShelfLayout(columns: padColumns, slotCount: 2, width: 110, spacing: PinnedTile.mobileSpacing)
        #expect(padNarrow.columns.count == 1)
        #expect(padNarrow.columnCount == 1)

        // End-to-end divider index check on mobile widths: narrow omits, multi-column places at anchor slot.
        let main = mergedRow("main", origin: local, isMain: true)
        let peerA = mergedRow("alpha")
        let peerB = mergedRow("beta")
        let twoSlotSplit = PinnedShelfDragPreview.slotSplit(items: [.single(main), .single(peerA)], expandedPileID: nil, preview: nil)
        #expect(twoSlotSplit.anchorDividerSlotIndex(columnCount: phoneNarrow.columnCount) == nil)
        #expect(twoSlotSplit.anchorDividerSlotIndex(columnCount: phoneSparse2.columnCount) == 0)
        #expect(twoSlotSplit.anchorDividerSlotIndex(columnCount: padNarrow.columnCount) == nil)

        let threeSlotSplit = PinnedShelfDragPreview.slotSplit(items: [.single(main), .single(peerA), .single(peerB)], expandedPileID: nil, preview: nil)
        #expect(threeSlotSplit.anchorDividerSlotIndex(columnCount: padSparse3.columnCount) == 0)
    }

    @Test func anchorDividerSlotIndexCoversAnchorPeerPileDragAndWrapScenarios() {
        let mainMac = mergedRow("main", origin: local, isMain: true)
        let mainLinux = mergedRow("main", origin: linux, isMain: true)
        let peerA = mergedRow("alpha")
        let peerB = mergedRow("beta")
        let sharedMac = mergedRow("shared", origin: local)
        let sharedLinux = mergedRow("shared", origin: linux)

        // No anchor -> no divider.
        let noAnchor = PinnedShelfDragPreview.slotSplit(
            items: [.single(peerA), .single(peerB)],
            expandedPileID: nil,
            preview: nil
        )
        #expect(noAnchor.anchorDividerSlotIndex(columnCount: 4) == nil)

        // Sole anchor -> no divider; entering a drag placeholder shows divider at 0, exit removes it.
        let soleAnchor = PinnedShelfDragPreview.slotSplit(
            items: [.single(mainMac)],
            expandedPileID: nil,
            preview: nil
        )
        #expect(soleAnchor.anchorDividerSlotIndex(columnCount: 4) == nil)

        let soleAnchorWithDrag = PinnedShelfDragPreview.slotSplit(
            items: [.single(mainMac)],
            expandedPileID: nil,
            preview: .init(projectID: "p", liftedRowID: nil, insertionIndex: 1)
        )
        #expect(soleAnchorWithDrag.anchorDividerSlotIndex(columnCount: 4) == 0)

        // Single anchor + peers -> divider at 0 when >= 2 columns, nil when 1 column or unmeasured.
        let anchorAndPeers = PinnedShelfDragPreview.slotSplit(
            items: [.single(mainMac), .single(peerA), .single(peerB)],
            expandedPileID: nil,
            preview: nil
        )
        #expect(anchorAndPeers.anchorDividerSlotIndex(columnCount: 4) == 0)
        #expect(anchorAndPeers.anchorDividerSlotIndex(columnCount: 2) == 0)
        #expect(anchorAndPeers.anchorDividerSlotIndex(columnCount: 1) == nil)
        #expect(anchorAndPeers.anchorDividerSlotIndex(columnCount: 0) == nil)

        // Multi-host anchor pile: collapsed -> divider at 0; expanded -> nil (tray spans full-width).
        let mainPileItems = PinnedTilePile.items(from: [mainMac, mainLinux, peerA], localDeviceID: local.deviceID)
        let collapsedMainPile = PinnedShelfDragPreview.slotSplit(
            items: mainPileItems,
            expandedPileID: nil,
            preview: nil
        )
        #expect(collapsedMainPile.anchorDividerSlotIndex(columnCount: 4) == 0)
        if case .pile(let mainPile) = mainPileItems[0] {
            let expandedMainPile = PinnedShelfDragPreview.slotSplit(
                items: mainPileItems,
                expandedPileID: mainPile.id,
                preview: nil
            )
            #expect(expandedMainPile.anchorDividerSlotIndex(columnCount: 4) == nil)
        } else {
            Issue.record("expected main pile at index 0")
        }

        // Expanded peer pile directly after anchor -> nil, unless a drag placeholder sits between them.
        let peerPileItems = PinnedTilePile.items(from: [mainMac, sharedMac, sharedLinux, peerB], localDeviceID: local.deviceID)
        if case .pile(let peerPile) = peerPileItems[1] {
            let expandedPeerDirectlyAfter = PinnedShelfDragPreview.slotSplit(
                items: peerPileItems,
                expandedPileID: peerPile.id,
                preview: nil
            )
            #expect(expandedPeerDirectlyAfter.anchorDividerSlotIndex(columnCount: 4) == nil)

            let dragBeforeExpandedPeer = PinnedShelfDragPreview.slotSplit(
                items: peerPileItems,
                expandedPileID: peerPile.id,
                preview: .init(projectID: "p", liftedRowID: nil, insertionIndex: 1)
            )
            #expect(dragBeforeExpandedPeer.anchorDividerSlotIndex(columnCount: 4) == 0)
        } else {
            Issue.record("expected peer pile at index 1")
        }

        // Multi-anchor row wrap: 2 anchors + peer -> nil at 2 columns (wraps to row 2), 1 at 3 columns.
        let twoAnchorsAndPeer = PinnedShelfDragPreview.slotSplit(
            items: [.single(mainMac), .single(mainLinux), .single(peerA)],
            expandedPileID: nil,
            preview: nil
        )
        #expect(twoAnchorsAndPeer.anchorDividerSlotIndex(columnCount: 2) == nil)
        #expect(twoAnchorsAndPeer.anchorDividerSlotIndex(columnCount: 3) == 1)
    }
}
