#if os(macOS)
import AppKit
import GrafttyProtocol
import SwiftUI
import Testing
@testable import GrafttyCommandUI

@MainActor
struct PinnedTileShelfTests {
    private static let red = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)

    private func face(selected: Bool, host: String? = nil) -> PinnedTileFace {
        PinnedTileFace(identity: .none, project: SidebarProject(id: "p", repositoryID: "p", name: "app"), word: "data",
                       hostBadge: host, state: .waiting, isSelected: selected)
    }

    /// Renders `view` over solid red and returns the sRGB colour at a point in points.
    private func pixel<V: View>(_ view: V, size: CGSize, at point: CGPoint) throws -> NSColor {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height).background(Color(nsColor: Self.red)))
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let scale = Double(bitmap.pixelsWide) / size.width
        return try #require(bitmap.colorAt(x: Int(point.x * scale), y: Int(point.y * scale))?.usingColorSpace(.sRGB))
    }

    /// Counts pixels close to the working blue in a render of `view`.
    private func bluePixels<V: View>(_ view: V, size: CGSize) throws -> Int {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height).background(Color.black))
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        var count = 0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                // The working blue at any point of its pulse (35–100% opacity) over black.
                if c.blueComponent > 0.25 && c.blueComponent > c.greenComponent + 0.05 && c.greenComponent > c.redComponent { count += 1 }
            }
        }
        return count
    }

    @Test func workingTileShowsItsDot() throws {
        let size = CGSize(width: 80, height: PinnedTileFace.height)
        func tile(_ state: PinnedTileState) -> PinnedTileFace {
            PinnedTileFace(identity: .none, project: SidebarProject(id: "p", repositoryID: "p", name: "app"), word: "data",
                           hostBadge: nil, state: state, isSelected: false)
        }
        #expect(try bluePixels(tile(.working), size: size) > 10, "A working tile draws its blue dot")
        #expect(try bluePixels(tile(.idle), size: size) == 0)
    }

    /// The selected pad must read on a dark glass sidebar without an outline.
    @Test func selectedPadStandsOutOnADarkSidebar() throws {
        let size = CGSize(width: 80, height: PinnedTileFace.height)
        let sidebar = Color(white: 0.2)
        func brightness<V: View>(_ view: V) throws -> CGFloat {
            let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
                .background(sidebar).environment(\.colorScheme, .dark))
            host.frame = CGRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let scale = Double(bitmap.pixelsWide) / size.width
            return try #require(bitmap.colorAt(x: Int(8 * scale), y: Int(8 * scale))?.usingColorSpace(.sRGB)).brightnessComponent
        }
        let plain = try brightness(Color.clear)
        let selected = try brightness(face(selected: true))
        #expect(selected - plain > 0.08, "Selected pad is \(selected) on a \(plain) sidebar")
    }

    @Test("@spec LAYOUT-2.328: While two or three pins fit in a single row, the application shall share the available width between them without reserving empty columns.")
    func sparseShelfColumns() {
        let columns = PinnedTile.macColumns
        #expect(PinnedTile.shelfColumns(columns, count: 3, available: 330).count == 3)
        #expect(PinnedTile.shelfColumns(columns, count: 2, available: 192).count == 2)
        #expect(PinnedTile.shelfColumns(columns, count: 3, available: 170).count == 1)
        #expect(PinnedTile.shelfColumns(columns, count: 6, available: 330).count == 1)
    }

    @Test func shelfIsADarkerNicheThanTheSidebar() throws {
        let size = CGSize(width: 200, height: 120)
        func brightness<V: View>(_ view: V) throws -> CGFloat {
            let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
                .background(Color(white: 0.25)).environment(\.colorScheme, .dark))
            host.frame = CGRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let scale = Double(bitmap.pixelsWide) / size.width
            return try #require(bitmap.colorAt(x: Int(100 * scale), y: Int(60 * scale))?.usingColorSpace(.sRGB)).brightnessComponent
        }
        let sidebar = try brightness(Color.clear)
        let niche = try brightness(Color.clear.padding(-PinnedTileShelf.inset).pinnedTileShelf())
        #expect(sidebar - niche > 0.05, "The niche is \(niche) inside a \(sidebar) sidebar")
    }

    /// Dots keep their meaning in light mode: a true orange, and a blue strong enough to read.
    @Test func lightModeDotsStayOrangeAndBlue() throws {
        let size = CGSize(width: 80, height: PinnedTileFace.height)
        func count(_ state: PinnedTileState, _ match: (NSColor) -> Bool) throws -> Int {
            let host = NSHostingView(rootView: PinnedTileFace(identity: .none, project: SidebarProject(id: "p", repositoryID: "p", name: "app"),
                word: "data", hostBadge: nil, state: state, isSelected: false)
                .frame(width: size.width, height: size.height).background(Color(white: 0.9)).environment(\.colorScheme, .light))
            host.frame = CGRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            var n = 0
            for y in 0..<bitmap.pixelsHigh { for x in 0..<bitmap.pixelsWide {
                if let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), match(c) { n += 1 }
            } }
            return n
        }
        let orange = try count(.waiting) { $0.redComponent > 0.85 && $0.greenComponent > 0.4 && $0.greenComponent < 0.75 && $0.blueComponent < 0.25 }
        #expect(orange > 10, "A waiting tile draws an orange dot in light mode")
        // Strong blue: at its dimmest pulse it still darkens the light background toward blue.
        let blue = try count(.working) { $0.blueComponent > 0.8 && $0.redComponent < 0.6 && $0.blueComponent - $0.redComponent > 0.3 }
        #expect(blue > 10, "A working tile draws a readable blue dot in light mode")
    }

    /// In light mode the selected pad is a white pill, brighter than the niche around it.
    @Test func lightSelectedPadIsBrighterThanTheNiche() throws {
        let size = CGSize(width: 120, height: PinnedTileFace.height + 2 * PinnedTileShelf.inset)
        let host = NSHostingView(rootView: HStack(spacing: 0) {
            face(selected: true).frame(width: 60)
            face(selected: false).frame(width: 60)
        }
        .pinnedTileShelf()
        .frame(width: size.width, height: size.height)
        .background(Color(white: 0.95)).environment(\.colorScheme, .light))
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let scale = Double(bitmap.pixelsWide) / size.width
        func brightness(_ x: Double, _ y: Double) throws -> CGFloat {
            try #require(bitmap.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB)).brightnessComponent
        }
        // Just inside each tile's top-left corner, clear of icons and text.
        let pad = try brightness(PinnedTileShelf.inset + 10, PinnedTileShelf.inset + 10)
        let niche = try brightness(60 + PinnedTileShelf.inset + 10, PinnedTileShelf.inset + 10)
        #expect(pad - niche > 0.04, "Selected pad \(pad) vs niche \(niche) in light mode")
    }

    @Test("@spec LAYOUT-2.242: While pinned agents are shown as tiles on Mac or mobile, the application shall place them in one shared niche, darker than the sidebar and inset into it, and draw each tile as its icon with its name below, without a fill, band, or frame of its own, raising only the selected tile on a borderless pad concentric with the shelf, and naming a tile's host only when another tile shows the same caption.")
    func tilesAreBareOnOneShelf() throws {
        func same(_ a: NSColor, _ b: NSColor) -> Bool {
            abs(a.redComponent - b.redComponent) < 0.02 && abs(a.greenComponent - b.greenComponent) < 0.02
                && abs(a.blueComponent - b.blueComponent) < 0.02
        }
        let size = CGSize(width: 80, height: PinnedTileFace.height)
        // The bare background, read back through the same colour conversion.
        let background = try pixel(Color.clear, size: size, at: CGPoint(x: 3, y: 3))
        let bare = try pixel(face(selected: false), size: size, at: CGPoint(x: 3, y: 3))
        #expect(same(bare, background), "An unselected tile draws nothing of its own: \(bare) vs \(background)")
        let raised = try pixel(face(selected: true), size: size, at: CGPoint(x: 8, y: 8))
        #expect(!same(raised, background), "The selected tile sits on its own pad: \(raised)")

        // Like a selected toolbar item, the selected tile's pad is concentric with the shelf.
        #expect(PinnedTileFace.cornerRadius == PinnedTileShelf.cornerRadius - PinnedTileShelf.inset)

        // A tile names its host only when another tile shows the same caption.
        #expect(PinnedTile.hostBadges(words: ["main", "main", "data"], hosts: ["KFH6", "MacBook", "KFH6"])
            == ["KFH6", "MacBook", nil])
        #expect(PinnedTile.hostBadges(words: ["main", "data"], hosts: [nil, "KFH6"]) == [nil, nil])

        // One surface around the whole grid.
        let grid = NSHostingView(rootView: Color.clear.frame(width: 200, height: 120).pinnedTileShelf())
        #expect(grid.fittingSize == CGSize(width: 200 + 2 * PinnedTileShelf.inset, height: 120 + 2 * PinnedTileShelf.inset))
    }

    private func mergedPinnedRow(
        path: String,
        name: String,
        hostID: String,
        hostLabel: String,
        isMainCheckout: Bool
    ) -> MergedWorktreeRow {
        let panes = WorktreePanes(
            path: path, displayName: name, repoDisplayName: "App", repositoryID: "/repo",
            displayBranch: name, state: .running, isMainCheckout: isMainCheckout, prBadge: nil, stats: nil,
            attentionText: nil, layout: nil,
            origin: WorktreeOrigin(deviceID: RemoteDeviceID(value: hostID), deviceLabel: hostLabel, relayDepth: 0),
            sidebar: SidebarWorktreeMetadata(id: "\(hostID):\(path)", projectID: "\(hostID):/repo", isPinned: true)
        )
        return MergedWorktreeList.build(
            rows: [panes],
            availability: { _ in .reachable },
            projectIsOnSeveralHosts: true
        ).pinned[0]
    }

    @Test func shelfContentCollapsesOnlyWhenExpandedPileDisappears() async throws {
        let localID = RemoteDeviceID(value: "local")
        let localMain = mergedPinnedRow(path: "/repo", name: "main", hostID: "local", hostLabel: "Mac", isMainCheckout: true)
        let remoteMain = mergedPinnedRow(path: "/repo", name: "main", hostID: "remote", hostLabel: "Studio", isMainCheckout: true)
        let singleRow = mergedPinnedRow(path: "/repo/wt", name: "feature", hostID: "local", hostLabel: "Mac", isMainCheckout: false)

        var collapses = 0
        func makeContent(items: [PinnedTileItem], expandedPileID: String?) -> some View {
            PinnedTileShelfContent(
                items: items,
                expandedPileID: expandedPileID,
                columns: PinnedTile.macColumns,
                spacing: 6,
                onCollapse: { collapses += 1 },
                single: { row in Text(row.relativeName) },
                pile: { pile in Text(pile.baseWord) },
                fanned: { _, row in Text(row.relativeName) }
            )
            .frame(width: 240, height: 140)
        }

        let withPile = PinnedTilePile.items(from: [localMain, remoteMain], localDeviceID: localID)
        let host = NSHostingView(rootView: makeContent(items: withPile, expandedPileID: "main"))
        host.frame = CGRect(x: 0, y: 0, width: 240, height: 140)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        #expect(collapses == 0)

        // Updating items while keeping the expanded pile must not trigger collapse.
        let withExtraSingle = PinnedTilePile.items(from: [localMain, remoteMain, singleRow], localDeviceID: localID)
        host.rootView = makeContent(items: withExtraSingle, expandedPileID: "main")
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        #expect(collapses == 0)

        // Removing the second host dissolves the pile and must collapse it.
        let withoutPile = PinnedTilePile.items(from: [localMain, singleRow], localDeviceID: localID)
        host.rootView = makeContent(items: withoutPile, expandedPileID: "main")
        host.layoutSubtreeIfNeeded()
        for _ in 0..<40 where collapses == 0 {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(collapses == 1)
    }

    @Test func pinnedTileShelfCacheMemoizesPerProjectionAndUpdatesLabelsOnSelectionChange() {
        let localID = RemoteDeviceID(value: "local")
        let rowA = mergedPinnedRow(path: "/repo", name: "main", hostID: "local", hostLabel: "Mac", isMainCheckout: true)
        let rowB = mergedPinnedRow(path: "/repo", name: "feature", hostID: "remote", hostLabel: "Studio", isMainCheckout: true)
        let clashingSingle = mergedPinnedRow(path: "/repo/wt", name: "feature", hostID: "local", hostLabel: "Mac", isMainCheckout: false)
        let rows = [rowA, rowB, clashingSingle]
        final class Token {}
        let token1 = Token()
        let cache = PinnedTileShelfCache()

        let first = cache.entry(for: token1, projectID: "p", rows: rows, localDeviceID: localID, selectedRowID: nil)
        let second = cache.entry(for: token1, projectID: "p", rows: rows, localDeviceID: localID, selectedRowID: nil)
        #expect(first.items == second.items)
        #expect(first.labels.words == second.labels.words)
        // With rowA ("main") on top of pile, clashingSingle ("feature") does not clash.
        #expect(first.labels.badges[clashingSingle.id] ?? nil == nil)

        // Selecting rowB ("feature") puts "feature" on top of the pile, so clashingSingle now needs its host badge.
        let selected = cache.entry(for: token1, projectID: "p", rows: rows, localDeviceID: localID, selectedRowID: rowB.id)
        #expect(selected.items == first.items)
        #expect(selected.labels.badges[clashingSingle.id] ?? nil == "Mac")

        // New projection token invalidates old entries cleanly.
        let token2 = Token()
        let refreshed = cache.entry(for: token2, projectID: "p", rows: [clashingSingle], localDeviceID: localID, selectedRowID: nil)
        #expect(refreshed.items.count == 1)
    }
}
#endif
