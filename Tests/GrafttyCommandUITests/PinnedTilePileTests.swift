import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyCommandUI
#if os(macOS)
import AppKit
import SwiftUI
#endif

@Suite("@spec LAYOUT-2.318: While the same pinned worktree exists on multiple hosts, the application shall stack its hosts into one pinned pile tile showing the selected or local host on top, the host count, and the highest-priority status across its hosts, and shall fan the pile out inline inside the pinned shelf when opened so each host can be selected or collapsed back.")
struct PinnedTilePileTests {
    private func mergedRow(
        name: String,
        hostID: String,
        hostLabel: String,
        isMainCheckout: Bool = false,
        branch: String? = nil,
        state: WorktreeWireState = .running,
        availability: HostAvailability = .reachable,
        rank: String? = nil,
        layout: PaneLayoutNode? = nil,
        originalDisplayName: String? = nil
    ) -> MergedWorktreeRow {
        var metadata = SidebarWorktreeMetadata(id: "\(hostID):\(name)", projectID: "\(hostID):graftty",
                                               isPinned: true, pinnedRank: rank)
        metadata.originalDisplayName = originalDisplayName
        let panes = WorktreePanes(
            path: "/repo/\(name)",
            displayName: name,
            repoDisplayName: "graftty",
            displayBranch: branch ?? (isMainCheckout ? "main" : name),
            state: state,
            isMainCheckout: isMainCheckout,
            prBadge: nil,
            stats: nil,
            attentionText: nil,
            layout: layout,
            origin: WorktreeOrigin(deviceID: RemoteDeviceID(value: hostID), deviceLabel: hostLabel, relayDepth: 0),
            sidebar: metadata
        )
        return MergedWorktreeList.build(
            rows: [panes],
            availability: { _ in availability },
            projectIsOnSeveralHosts: true
        ).pinned[0]
    }

    @Test func renamedTilesKeepTheirOriginalPile() {
        let studio = RemoteDeviceID(value: "studio")
        let rows = [
            mergedRow(name: "QA", hostID: studio.value, hostLabel: "Studio", originalDisplayName: "release"),
            mergedRow(name: "release", hostID: "mini", hostLabel: "Mini"),
            mergedRow(name: "QA", hostID: "laptop", hostLabel: "Laptop", originalDisplayName: "other"),
        ]
        let items = PinnedTilePile.items(from: rows, localDeviceID: studio)
        #expect(items.count == 2)
        guard let item = items.first, case .pile(let pile) = item else {
            Issue.record("Expected both release worktrees to share a pile")
            return
        }
        #expect(pile.rows.map(\.hostLabel) == ["Studio", "Mini"])
        #expect(pile.word(selectedRowID: nil) == "QA")
        #expect(pile.fannedSubtitle(for: pile.rows[1]) == "release")
    }

    @Test func groupsMatchingPinnedWorktreesAcrossHosts() {
        let localID = RemoteDeviceID(value: "macbook")
        let rows = [
            mergedRow(name: "graftty", hostID: "mini", hostLabel: "Mini", isMainCheckout: true, branch: "main", availability: .wakeable),
            mergedRow(name: "graftty", hostID: "studio", hostLabel: "Studio", isMainCheckout: true, branch: "fix/ci"),
            mergedRow(name: "graftty", hostID: "macbook", hostLabel: "MacBook", isMainCheckout: true, branch: "main"),
            mergedRow(name: "release", hostID: "studio", hostLabel: "Studio", rank: "b"),
            mergedRow(name: "triage", hostID: "macbook", hostLabel: "MacBook", rank: "c"),
            mergedRow(name: "release", hostID: "macbook", hostLabel: "MacBook", rank: "d"),
        ]

        let items = PinnedTilePile.items(from: rows, localDeviceID: localID)
        #expect(items.count == 3)

        // Default checkouts pile at index 0, even when Studio temporarily checked out another branch.
        guard case .pile(let mainPile) = items[0] else {
            Issue.record("Expected main checkout pile at index 0")
            return
        }
        #expect(mainPile.isMainCheckout)
        #expect(mainPile.rows.map(\.hostLabel) == ["MacBook", "Studio", "Mini"])

        // Non-main matching pinned worktrees pile at earliest member's slot, local host first,
        // while slotAnchor retains the earliest member in original ranked order for drop targeting.
        guard case .pile(let releasePile) = items[1] else {
            Issue.record("Expected release pile at index 1")
            return
        }
        #expect(!releasePile.isMainCheckout)
        #expect(releasePile.rows.map(\.hostLabel) == ["MacBook", "Studio"])
        #expect(releasePile.slotAnchor.hostLabel == "Studio")

        // Single-host worktree stays a single tile.
        guard case .single(let triage) = items[2] else {
            Issue.record("Expected single triage tile at index 2")
            return
        }
        #expect(triage.relativeName == "triage")
    }

    @Test func doesNotPileSameHostOrOriginlessLegacyRowsAndPreservesOrder() {
        // Two rows on the same host separated by another worktree stay single in original order.
        let rows = [
            mergedRow(name: "release", hostID: "studio", hostLabel: "Studio", rank: "b"),
            mergedRow(name: "triage", hostID: "studio", hostLabel: "Studio", rank: "c"),
            mergedRow(name: "release", hostID: "studio", hostLabel: "Studio", rank: "d"),
        ]
        let items = PinnedTilePile.items(from: rows, localDeviceID: nil)
        #expect(items.count == 3)
        #expect(items.compactMap { if case .single(let r) = $0 { return r.relativeName }; return nil } == ["release", "triage", "release"])

        // Origin-less legacy rows (nil hostID, empty hostLabel) do not falsely form a multi-host pile.
        func legacy(_ path: String) -> MergedWorktreeRow {
            let panes = WorktreePanes(
                path: path, displayName: "release", repoDisplayName: "graftty", displayBranch: "release",
                state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
                layout: nil, origin: nil, sidebar: .init(id: path, projectID: "p", isPinned: true)
            )
            return MergedWorktreeList.build(rows: [panes], availability: { _ in .reachable }, projectIsOnSeveralHosts: false).pinned[0]
        }
        let legacyItems = PinnedTilePile.items(from: [legacy("/a"), legacy("/b")], localDeviceID: nil)
        #expect(legacyItems.count == 2)
        for item in legacyItems {
            guard case .single = item else {
                Issue.record("Origin-less legacy rows should not form a multi-host pile")
                return
            }
        }
    }

    @Test func singleTileClashingWithCollapsedPileStillShowsHostBadge() {
        let rows = [
            mergedRow(name: "graftty", hostID: "macbook", hostLabel: "MacBook", isMainCheckout: true, branch: "main"),
            mergedRow(name: "graftty", hostID: "studio", hostLabel: "Studio", isMainCheckout: true, branch: "main"),
            mergedRow(name: "main", hostID: "mini", hostLabel: "Mini", isMainCheckout: false, branch: "main", rank: "b"),
        ]
        let items = PinnedTilePile.items(from: rows, localDeviceID: RemoteDeviceID(value: "macbook"))
        let labels = PinnedTilePile.singleTileLabels(for: items, selectedRowID: nil)
        #expect(labels.words[rows[2].id] == "main")
        #expect(labels.badges[rows[2].id] == "Mini")
    }

    @Test func representativeAndHostCaptionsTrackSelectionAndBranchDifferences() {
        let localID = RemoteDeviceID(value: "macbook")
        let macbook = mergedRow(name: "graftty", hostID: "macbook", hostLabel: "MacBook", isMainCheckout: true, branch: "main")
        let studio = mergedRow(name: "graftty", hostID: "studio", hostLabel: "Studio", isMainCheckout: true, branch: "release-1")
        let mini = mergedRow(name: "graftty", hostID: "mini", hostLabel: "Mini", isMainCheckout: true, branch: "main", availability: .wakeable)
        guard case .pile(let pile) = PinnedTilePile.items(from: [mini, studio, macbook], localDeviceID: localID).first else {
            Issue.record("Expected pile")
            return
        }

        // Unselected: local host on top, no host badge under collapsed caption.
        #expect(pile.representative(selectedRowID: nil).id == macbook.id)
        #expect(pile.word(selectedRowID: nil) == "main")
        #expect(pile.selectedHostBadge(selectedRowID: nil, localDeviceID: localID) == nil)

        // Selected local host: shows "This Mac" under caption.
        #expect(pile.representative(selectedRowID: macbook.id).id == macbook.id)
        #expect(pile.selectedHostBadge(selectedRowID: macbook.id, localDeviceID: localID) == "This Mac")

        // Selected remote host on a different branch: shows its branch and host label.
        #expect(pile.representative(selectedRowID: studio.id).id == studio.id)
        #expect(pile.word(selectedRowID: studio.id) == "release-1")
        #expect(pile.selectedHostBadge(selectedRowID: studio.id, localDeviceID: localID) == "Studio")

        // Fanned-out tile labels: host name as caption, branch subtitle only when it is non-empty and differs.
        let emptyBranch = mergedRow(name: "graftty", hostID: "other", hostLabel: "Other", isMainCheckout: true, branch: "")
        #expect(pile.hostDisplayName(for: macbook, localDeviceID: localID) == "This Mac")
        #expect(pile.hostDisplayName(for: studio, localDeviceID: localID) == "Studio")
        #expect(pile.fannedSubtitle(for: macbook) == nil)
        #expect(pile.fannedSubtitle(for: studio) == "release-1")
        #expect(pile.fannedSubtitle(for: emptyBranch) == nil)
    }

    @Test("@spec LAYOUT-2.378: When the user opens a pinned pile, the application shall fan it out and also select its most recently opened reachable host that still has the worktree on disk, or its first such host if none was opened before, unless one of its hosts is already selected.")
    func openingAPilePicksItsMostRecentlyOpenedReachableHost() throws {
        let rows = [
            mergedRow(name: "release", hostID: "macbook", hostLabel: "MacBook"),
            mergedRow(name: "release", hostID: "studio", hostLabel: "Studio"),
            mergedRow(name: "release", hostID: "mini", hostLabel: "Mini", availability: .wakeable),
        ]
        let pile = PinnedTilePile(id: "name:release", rows: rows, isMainCheckout: false)
        let (macbook, studio, mini) = (rows[0].id, rows[1].id, rows[2].id)

        #expect(pile.rowToOpen(openRowID: "elsewhere", recentRowIDs: ["elsewhere", studio, macbook])?.id == studio)
        #expect(pile.rowToOpen(openRowID: nil, recentRowIDs: [mini, studio])?.id == studio)
        #expect(pile.rowToOpen(openRowID: nil, recentRowIDs: [])?.id == macbook)
        #expect(pile.rowToOpen(openRowID: macbook, recentRowIDs: [macbook, studio]) == nil)
        #expect(pile.rowToOpen(openRowID: nil, recentRowIDs: [macbook], hasRoute: { $0.id != macbook })?.id == studio)
        let deleted = mergedRow(name: "release", hostID: "laptop", hostLabel: "Laptop", state: .stale)
        let partlyDeleted = PinnedTilePile(id: "name:release", rows: [deleted, rows[1]], isMainCheckout: false)
        #expect(partlyDeleted.rowToOpen(openRowID: nil, recentRowIDs: [deleted.id])?.id == studio)
        #expect(partlyDeleted.rowToOpen(openRowID: nil, recentRowIDs: [])?.id == studio)
        let asleep = PinnedTilePile(id: "name:release", rows: [rows[2]], isMainCheckout: false)
        #expect(asleep.rowToOpen(openRowID: nil, recentRowIDs: [mini]) == nil)
    }

    @Test func aggregateStateSurfacesHighestPriorityAcrossHosts() {
        let r1 = mergedRow(name: "graftty", hostID: "macbook", hostLabel: "MacBook", isMainCheckout: true)
        let r2 = mergedRow(name: "graftty", hostID: "studio", hostLabel: "Studio", isMainCheckout: true)
        let r3 = mergedRow(name: "graftty", hostID: "mini", hostLabel: "Mini", isMainCheckout: true, availability: .wakeable)
        guard case .pile(let pile) = PinnedTilePile.items(from: [r1, r2, r3], localDeviceID: RemoteDeviceID(value: "macbook")).first else {
            Issue.record("Expected pile")
            return
        }

        #expect(pile.aggregateState { $0.id == r2.id ? .waiting : ($0.id == r1.id ? .working : .asleep) } == .waiting)
        #expect(pile.aggregateState { $0.id == r2.id ? .working : ($0.id == r1.id ? .finished : .asleep) } == .working)
        #expect(pile.aggregateState { $0.id == r1.id ? .finished : .asleep } == .finished)
        #expect(pile.aggregateState { $0.id == r1.id ? .idle : .asleep } == .idle)
        #expect(pile.aggregateState { _ in .asleep } == .asleep)
    }

    @Test func hoverTextAndAccessibilitySummarizeEveryHost() {
        let localID = RemoteDeviceID(value: "macbook")
        let macbook = mergedRow(name: "graftty", hostID: "macbook", hostLabel: "MacBook", isMainCheckout: true, branch: "main")
        let studio = mergedRow(name: "graftty", hostID: "studio", hostLabel: "Studio", isMainCheckout: true, branch: "main")
        let mini = mergedRow(name: "graftty", hostID: "mini", hostLabel: "Mini", isMainCheckout: true, branch: "main", availability: .wakeable)
        guard case .pile(let pile) = PinnedTilePile.items(from: [macbook, studio, mini], localDeviceID: localID).first else {
            Issue.record("Expected pile")
            return
        }

        let hover = pile.hoverText(selectedRowID: macbook.id, localDeviceID: localID) { row in
            if row.id == studio.id { return .question("Ship now?", paneID: nil) }
            if row.id == macbook.id { return .working("Running tests") }
            return .none
        }
        #expect(hover == "main · 3 hosts\nThis Mac: Running tests\nStudio: Needs your input: Ship now?\nMini: Asleep")

        let a11y = pile.accessibilityLabel(selectedRowID: macbook.id, localDeviceID: localID, state: .waiting)
        #expect(a11y == "main, 3 hosts, This Mac selected, waiting for you")
    }

    @Test func shelfSplitDividesAroundExpandedPileForInlineFanOut() {
        let rows = [
            mergedRow(name: "graftty", hostID: "a", hostLabel: "A", isMainCheckout: true),
            mergedRow(name: "graftty", hostID: "b", hostLabel: "B", isMainCheckout: true),
            mergedRow(name: "triage", hostID: "a", hostLabel: "A", rank: "b"),
            mergedRow(name: "release", hostID: "a", hostLabel: "A", rank: "c"),
            mergedRow(name: "release", hostID: "b", hostLabel: "B", rank: "d"),
            mergedRow(name: "docs", hostID: "a", hostLabel: "A", rank: "e"),
        ]
        let items = PinnedTilePile.items(from: rows, localDeviceID: nil)
        #expect(items.count == 4)

        // Nothing expanded -> single leading grid.
        #expect(PinnedTilePile.shelfSplit(items: items, expandedPileID: nil) == PinnedTileShelfSplit(
            before: items, expanded: nil, after: []
        ))

        // First item expanded -> empty before, expanded tray, trailing grid.
        guard case .pile(let mainPile) = items[0], case .pile(let releasePile) = items[2] else {
            Issue.record("Expected two piles")
            return
        }
        #expect(PinnedTilePile.shelfSplit(items: items, expandedPileID: mainPile.id) == PinnedTileShelfSplit(
            before: [], expanded: mainPile, after: Array(items[1...])
        ))

        // Middle item expanded -> leading grid, expanded tray, trailing grid.
        #expect(PinnedTilePile.shelfSplit(items: items, expandedPileID: releasePile.id) == PinnedTileShelfSplit(
            before: Array(items[0..<2]), expanded: releasePile, after: [items[3]]
        ))
    }

    #if os(macOS)
    @MainActor
    @Test func pileFaceStaysBareWhenUnselectedAndRaisesSelectedPad() throws {
        let project = SidebarProject(id: "p", repositoryID: "p", name: "graftty")
        func pixel(_ view: some View, at point: CGPoint) throws -> NSColor {
            let size = CGSize(width: 80, height: PinnedTileFace.height)
            let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height).background(Color(nsColor: .red)))
            host.frame = CGRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let scale = Double(bitmap.pixelsWide) / size.width
            return try #require(bitmap.colorAt(x: Int(point.x * scale), y: Int(point.y * scale))?.usingColorSpace(.sRGB))
        }
        func same(_ a: NSColor, _ b: NSColor) -> Bool {
            abs(a.redComponent - b.redComponent) < 0.02
                && abs(a.greenComponent - b.greenComponent) < 0.02
                && abs(a.blueComponent - b.blueComponent) < 0.02
        }

        let unselected = PinnedTilePileFace(
            identity: .project, project: project, imageData: nil, word: "main",
            hostBadge: nil, hostCount: 3, state: .idle, isSelected: false
        )
        let selected = PinnedTilePileFace(
            identity: .project, project: project, imageData: nil, word: "main",
            hostBadge: "This Mac", hostCount: 3, state: .waiting, isSelected: true
        )
        let bg = try pixel(Color.clear, at: CGPoint(x: 3, y: 3))
        #expect(same(try pixel(unselected, at: CGPoint(x: 3, y: 3)), bg))
        #expect(!same(try pixel(selected, at: CGPoint(x: 8, y: 8)), bg))
    }

    @MainActor
    @Test func expandedInlineTrayDrawsEachHostSharingSamePath() throws {
        let localID = RemoteDeviceID(value: "macbook")
        let macbook = mergedRow(name: "graftty", hostID: "macbook", hostLabel: "MacBook", isMainCheckout: true, branch: "main")
        let studio = mergedRow(name: "graftty", hostID: "studio", hostLabel: "Studio", isMainCheckout: true, branch: "main")
        let items = PinnedTilePile.items(from: [macbook, studio], localDeviceID: localID)
        guard case .pile(let pile) = items.first else {
            Issue.record("Expected pile")
            return
        }

        let columns = [GridItem(.adaptive(minimum: PinnedTile.minimumWidth), spacing: 6)]
        let pureRed = Color(red: 1, green: 0, blue: 0)
        let shelf = PinnedTileShelfContent(
            items: items,
            expandedPileID: pile.id,
            columns: columns,
            spacing: 6,
            onCollapse: {},
            single: { _ in Color.blue.frame(height: 40) },
            pile: { _ in Color.green.frame(height: 40) },
            fanned: { _, _ in pureRed.frame(height: 40) }
        )
        .pinnedTileShelf()
        .frame(width: 260, alignment: .topLeading)

        let renderer = ImageRenderer(content: shelf)
        renderer.scale = 1
        let rep = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
        // Both fanned host tiles should render pure-red pixels side by side inside the tray.
        var redX: [Int] = []
        for x in 0..<rep.pixelsWide {
            var hasRed = false
            for y in 0..<rep.pixelsHigh {
                if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                   c.redComponent > 0.85 && c.greenComponent < 0.25 && c.blueComponent < 0.25 {
                    hasRed = true
                    break
                }
            }
            if hasRed { redX.append(x) }
        }
        // Two tiles separated by a 6pt gap produce two disjoint horizontal red spans.
        let gaps = zip(redX, redX.dropFirst()).filter { $1 - $0 > 3 }
        #expect(redX.count > 80, "Expected red pixels for both fanned tiles, got \(redX.count) columns (size \(rep.pixelsWide)x\(rep.pixelsHigh))")
        #expect(gaps.count == 1, "Expected two distinct fanned host tiles inside expanded tray, got \(gaps.count) gaps across \(redX.count) red columns")
    }
    #endif
}
