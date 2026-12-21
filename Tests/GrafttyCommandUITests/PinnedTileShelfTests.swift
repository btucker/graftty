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

    @Test("@spec LAYOUT-2.242: While pinned agents are shown as tiles on Mac or mobile, the application shall place them in one shared niche, darker than the sidebar and inset into it, and draw each non-anchor tile as its icon with its name below, without a fill, band, or frame of its own, raising the selected tile on a borderless pad concentric with the shelf, and naming a tile's host only when another tile shows the same caption.")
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

    @Test("@spec LAYOUT-2.330: While Pinned Agents displays a default-branch checkout on Mac or mobile, the application shall anchor it in the leading slot with a soft borderless resting pad dimmer than selection, draw a vertical hairline divider in its trailing gutter when trailing peers or a drag placeholder share the row (omitting the divider when sole, narrow to one column, wrapped at row end, or adjacent to an expanded pile), keep fanned pile tiles bare, and span an expanded multi-host default-branch pile full-width.")
    func mainAnchorRestingPadAndGutterDivider() async throws {
        let project = SidebarProject(id: "p", repositoryID: "p", name: "app")

        func renderBitmap<V: View>(_ view: V, size: CGSize, scheme: ColorScheme) throws -> NSBitmapImageRep {
            let sidebar = scheme == .dark ? Color(white: 0.2) : Color(white: 0.95)
            let host = NSHostingView(
                rootView: view
                    .frame(width: size.width, height: size.height, alignment: .topLeading)
                    .background(sidebar)
                    .environment(\.colorScheme, scheme)
            )
            host.frame = CGRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return bitmap
        }

        func color(in bitmap: NSBitmapImageRep, size: CGSize, x: CGFloat, y: CGFloat) throws -> NSColor {
            let scale = Double(bitmap.pixelsWide) / size.width
            return try #require(bitmap.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB))
        }

        func sameColor(_ a: NSColor, _ b: NSColor, tolerance: CGFloat = 0.015) -> Bool {
            abs(a.redComponent - b.redComponent) < tolerance
                && abs(a.greenComponent - b.greenComponent) < tolerance
                && abs(a.blueComponent - b.blueComponent) < tolerance
        }

        // 1. Resting pad contrast: bare < anchor < selected in both dark & light mode,
        // for single tiles and collapsed piles, and selected anchor uses the exact standard selected pill.
        let tileShelfSize = CGSize(width: 240 + 2 * PinnedTileShelf.inset, height: PinnedTileFace.height + 2 * PinnedTileShelf.inset)
        for scheme in [ColorScheme.dark, ColorScheme.light] {
            let singleRow = HStack(spacing: 0) {
                PinnedTileFace(identity: .none, project: project, word: "peer", hostBadge: nil, state: .idle, isSelected: false, isAnchor: false).frame(width: 60)
                PinnedTileFace(identity: .none, project: project, word: "main", hostBadge: nil, state: .idle, isSelected: false, isAnchor: true).frame(width: 60)
                PinnedTileFace(identity: .none, project: project, word: "sel", hostBadge: nil, state: .idle, isSelected: true, isAnchor: false).frame(width: 60)
                PinnedTileFace(identity: .none, project: project, word: "msel", hostBadge: nil, state: .idle, isSelected: true, isAnchor: true).frame(width: 60)
            }.pinnedTileShelf()
            let bitmap = try renderBitmap(singleRow, size: tileShelfSize, scheme: scheme)
            let sampleY = PinnedTileShelf.inset + 8
            let bare = try color(in: bitmap, size: tileShelfSize, x: PinnedTileShelf.inset + 8, y: sampleY).brightnessComponent
            let anchor = try color(in: bitmap, size: tileShelfSize, x: PinnedTileShelf.inset + 60 + 8, y: sampleY).brightnessComponent
            let selected = try color(in: bitmap, size: tileShelfSize, x: PinnedTileShelf.inset + 120 + 8, y: sampleY).brightnessComponent
            let selectedAnchor = try color(in: bitmap, size: tileShelfSize, x: PinnedTileShelf.inset + 180 + 8, y: sampleY).brightnessComponent
            #expect(anchor - bare > 0.025, "Anchor pad (\(anchor)) must read softly above bare niche (\(bare)) in \(scheme)")
            #expect(selected - anchor > 0.03, "Selected pill (\(selected)) must read brighter than anchor pad (\(anchor)) in \(scheme)")
            #expect(abs(selectedAnchor - selected) < 0.015, "Selected anchor must reuse standard selected pill without double fill in \(scheme)")

            let pileRow = HStack(spacing: 0) {
                PinnedTilePileFace(identity: .none, project: project, word: "peer", hostBadge: nil, hostCount: 2, state: .idle, isSelected: false, isAnchor: false).frame(width: 60)
                PinnedTilePileFace(identity: .none, project: project, word: "main", hostBadge: nil, hostCount: 2, state: .idle, isSelected: false, isAnchor: true).frame(width: 60)
                PinnedTilePileFace(identity: .none, project: project, word: "sel", hostBadge: nil, hostCount: 2, state: .idle, isSelected: true, isAnchor: true).frame(width: 60)
            }.pinnedTileShelf()
            let pileSize = CGSize(width: 180 + 2 * PinnedTileShelf.inset, height: PinnedTileFace.height + 2 * PinnedTileShelf.inset)
            let pileBitmap = try renderBitmap(pileRow, size: pileSize, scheme: scheme)
            let pileBare = try color(in: pileBitmap, size: pileSize, x: PinnedTileShelf.inset + 8, y: sampleY).brightnessComponent
            let pileAnchor = try color(in: pileBitmap, size: pileSize, x: PinnedTileShelf.inset + 60 + 8, y: sampleY).brightnessComponent
            let pileSelected = try color(in: pileBitmap, size: pileSize, x: PinnedTileShelf.inset + 120 + 8, y: sampleY).brightnessComponent
            #expect(pileAnchor - pileBare > 0.025, "Anchor pile pad (\(pileAnchor)) must read softly above bare (\(pileBare)) in \(scheme)")
            #expect(pileSelected - pileAnchor > 0.03, "Selected anchor pile (\(pileSelected)) must read brighter than resting anchor pile (\(pileAnchor)) in \(scheme)")
        }

        // 2. Vertical hairline divider presence/absence in PinnedTileShelfContent.
        let localID = RemoteDeviceID(value: "local")
        let mainMac = mergedPinnedRow(path: "/repo", name: "main", hostID: "local", hostLabel: "Mac", isMainCheckout: true)
        let mainStudio = mergedPinnedRow(path: "/repo", name: "main", hostID: "remote", hostLabel: "Studio", isMainCheckout: true)
        let peerA = mergedPinnedRow(path: "/repo/a", name: "alpha", hostID: "local", hostLabel: "Mac", isMainCheckout: false)
        let peerB = mergedPinnedRow(path: "/repo/b", name: "beta", hostID: "local", hostLabel: "Mac", isMainCheckout: false)
        let peerC = mergedPinnedRow(path: "/repo/c", name: "gamma", hostID: "local", hostLabel: "Mac", isMainCheckout: false)

        func shelfView(
            items: [PinnedTileItem],
            expandedPileID: String? = nil,
            dragPreview: PinnedShelfDragPreview? = nil,
            columns: [GridItem] = PinnedTile.macColumns,
            spacing: CGFloat = 6,
            gridWidth: CGFloat = 192, // 3 columns of 60pt + 2*6pt gutters
            injectWidth: Bool = true,
            onWidthMeasured: ((CGFloat) -> Void)? = nil
        ) -> some View {
            PinnedTileShelfContent(
                items: items,
                expandedPileID: expandedPileID,
                dragPreview: dragPreview,
                columns: columns,
                spacing: spacing,
                availableWidth: injectWidth ? gridWidth : nil,
                onWidthMeasured: onWidthMeasured,
                onCollapse: {},
                single: { row in
                    PinnedTileFace(identity: .none, project: project, word: row.relativeName, hostBadge: nil,
                                   state: .idle, isSelected: false, isAnchor: row.row.isMainCheckout)
                },
                pile: { pile in
                    PinnedTilePileFace(identity: .none, project: project, word: pile.baseWord, hostBadge: nil,
                                       hostCount: pile.rows.count, state: .idle, isSelected: false, isAnchor: pile.isMainCheckout)
                },
                fanned: { _, row in
                    PinnedTileFace(identity: .none, project: project, word: row.hostLabel, hostBadge: nil,
                                   state: .idle, isSelected: false, isAnchor: false)
                },
                placeholder: { PinnedTileDropPlaceholder() }
            )
            .frame(width: gridWidth)
            .pinnedTileShelf()
        }

        // For 192pt grid width with 3 columns (spacing 6), each column is 60pt wide.
        // Gutter 0 spans x = inset + 60 ... inset + 66; midpoint is inset + 63.
        let wideGridWidth: CGFloat = 192
        let wideShelfSize = CGSize(width: wideGridWidth + 2 * PinnedTileShelf.inset, height: PinnedTileFace.height + 2 * PinnedTileShelf.inset)
        let gutterMidX = PinnedTileShelf.inset + 63
        let gutterMidY = PinnedTileShelf.inset + PinnedTileFace.height / 2
        let gutterTopInsetY = PinnedTileShelf.inset + 4
        // Gutter 1 (between peerA and peerB) spans inset + 126 ... inset + 132; midpoint inset + 129 (always plain niche).
        let plainGutterX = PinnedTileShelf.inset + 129

        for scheme in [ColorScheme.dark, ColorScheme.light] {
            let withPeers = try renderBitmap(
                shelfView(items: [.single(mainMac), .single(peerA), .single(peerB)], gridWidth: wideGridWidth),
                size: wideShelfSize,
                scheme: scheme
            )
            let dividerColor = try color(in: withPeers, size: wideShelfSize, x: gutterMidX, y: gutterMidY)
            let plainNiche = try color(in: withPeers, size: wideShelfSize, x: plainGutterX, y: gutterMidY)
            let insetMargin = try color(in: withPeers, size: wideShelfSize, x: gutterMidX, y: gutterTopInsetY)
            #expect(!sameColor(dividerColor, plainNiche), "Anchor trailing gutter must draw a hairline divider in \(scheme): \(dividerColor) vs \(plainNiche)")
            #expect(sameColor(insetMargin, plainNiche), "Anchor hairline must be vertically inset inside the tile height in \(scheme)")

            // Sole anchor omits the divider.
            let sole = try renderBitmap(
                shelfView(items: [.single(mainMac)], gridWidth: wideGridWidth),
                size: wideShelfSize,
                scheme: scheme
            )
            let soleGutter = try color(in: sole, size: wideShelfSize, x: gutterMidX, y: gutterMidY)
            let solePlain = try color(in: sole, size: wideShelfSize, x: plainGutterX, y: gutterMidY)
            #expect(sameColor(soleGutter, solePlain), "Sole anchor must omit the trailing divider in \(scheme)")
        }

        // Sparse 2-item shelf shares width via PinnedTile.shelfColumns (2x162pt at 330pt width)
        // and centers the anchor divider in the widened gutter (x = inset + 165).
        let sparseGridWidth: CGFloat = 330
        let sparseShelfSize = CGSize(width: sparseGridWidth + 2 * PinnedTileShelf.inset, height: PinnedTileFace.height + 2 * PinnedTileShelf.inset)
        let sparseGutterMidX = PinnedTileShelf.inset + 165
        let sparseBitmap = try renderBitmap(
            shelfView(items: [.single(mainMac), .single(peerA)], gridWidth: sparseGridWidth),
            size: sparseShelfSize,
            scheme: .dark
        )
        let sparseDivider = try color(in: sparseBitmap, size: sparseShelfSize, x: sparseGutterMidX, y: gutterMidY)
        let sparseTopInset = try color(in: sparseBitmap, size: sparseShelfSize, x: sparseGutterMidX, y: gutterTopInsetY)
        #expect(!sameColor(sparseDivider, sparseTopInset), "Sparse 2-column shelf must align anchor divider to PinnedTile.shelfColumns gutter")

        // RTL layout keeps the hairline centered in the trailing gutter (between col 0 on the right and col 1),
        // without double-flipping it inside the anchor tile.
        let rtlBitmap = try renderBitmap(
            shelfView(items: [.single(mainMac), .single(peerA), .single(peerB)], gridWidth: wideGridWidth)
                .environment(\.layoutDirection, .rightToLeft),
            size: wideShelfSize,
            scheme: .dark
        )
        let rtlDivider = try color(in: rtlBitmap, size: wideShelfSize, x: plainGutterX, y: gutterMidY)
        let rtlPlain = try color(in: rtlBitmap, size: wideShelfSize, x: gutterMidX, y: gutterMidY)
        let rtlInsideAnchor = try color(in: rtlBitmap, size: wideShelfSize, x: PinnedTileShelf.inset + 136, y: gutterMidY)
        let rtlAnchorInterior = try color(in: rtlBitmap, size: wideShelfSize, x: PinnedTileShelf.inset + 140, y: gutterMidY)
        #expect(!sameColor(rtlDivider, rtlPlain), "RTL anchor trailing gutter must carry the hairline divider")
        #expect(sameColor(rtlInsideAnchor, rtlAnchorInterior), "RTL anchor divider must not double-flip inside the anchor tile")

        // Sole anchor + active drag placeholder renders 2 sparse columns (93pt each at 192pt width, gutter midpoint inset + 96)
        // with the divider centered between anchor and placeholder.
        let dragGutterMidX = PinnedTileShelf.inset + 96
        let dragBitmap = try renderBitmap(
            shelfView(
                items: [.single(mainMac)],
                dragPreview: .init(projectID: "p", liftedRowID: nil, insertionIndex: 1),
                gridWidth: wideGridWidth
            ),
            size: wideShelfSize,
            scheme: .dark
        )
        let dragDivider = try color(in: dragBitmap, size: wideShelfSize, x: dragGutterMidX, y: gutterMidY)
        let dragTopInset = try color(in: dragBitmap, size: wideShelfSize, x: dragGutterMidX, y: gutterTopInsetY)
        #expect(!sameColor(dragDivider, dragTopInset), "Active drag placeholder after sole anchor must show the divider")

        // Narrow 1-column width omits the divider.
        let narrowWidth: CGFloat = 90
        let narrowSize = CGSize(width: narrowWidth + 2 * PinnedTileShelf.inset, height: 2 * PinnedTileFace.height + 6 + 2 * PinnedTileShelf.inset)
        let narrowBitmap = try renderBitmap(
            shelfView(items: [.single(mainMac), .single(peerA)], gridWidth: narrowWidth),
            size: narrowSize,
            scheme: .dark
        )
        // Right outside the single column inside the shelf inset should remain plain niche.
        let narrowTrailing = try color(in: narrowBitmap, size: narrowSize, x: PinnedTileShelf.inset + narrowWidth + 3, y: gutterMidY)
        let narrowRow2Trailing = try color(in: narrowBitmap, size: narrowSize, x: PinnedTileShelf.inset + narrowWidth + 3, y: gutterMidY + PinnedTileFace.height + 6)
        #expect(sameColor(narrowTrailing, narrowRow2Trailing), "1-column narrow shelf must omit the vertical anchor divider")

        // Expanded peer pile directly after anchor omits the trailing divider on the anchor row.
        let peerPileMac = mergedPinnedRow(path: "/repo/shared", name: "shared", hostID: "local", hostLabel: "Mac", isMainCheckout: false)
        let peerPileStudio = mergedPinnedRow(path: "/repo/shared", name: "shared", hostID: "remote", hostLabel: "Studio", isMainCheckout: false)
        let peerPileItems = PinnedTilePile.items(from: [mainMac, peerPileMac, peerPileStudio, peerB], localDeviceID: localID)
        let expandedPeerSize = CGSize(width: wideGridWidth + 2 * PinnedTileShelf.inset, height: 260)
        if case .pile(let peerPile) = peerPileItems[1] {
            let expandedPeerBitmap = try renderBitmap(
                shelfView(items: peerPileItems, expandedPileID: peerPile.id, gridWidth: wideGridWidth),
                size: expandedPeerSize,
                scheme: .dark
            )
            let afterAnchor = try color(in: expandedPeerBitmap, size: expandedPeerSize, x: gutterMidX, y: gutterMidY)
            let plainRow0 = try color(in: expandedPeerBitmap, size: expandedPeerSize, x: plainGutterX, y: gutterMidY)
            #expect(sameColor(afterAnchor, plainRow0), "Expanded peer pile directly after anchor must omit the trailing anchor divider")
        } else {
            Issue.record("expected peer pile at index 1")
        }

        // Expanded multi-host anchor pile spans full-width without a divider and keeps fanned tiles bare.
        let mainPileItems = PinnedTilePile.items(from: [mainMac, mainStudio, peerA], localDeviceID: localID)
        let expandedSize = CGSize(width: wideGridWidth + 2 * PinnedTileShelf.inset, height: 190)
        let expandedBitmap = try renderBitmap(
            shelfView(items: mainPileItems, expandedPileID: "main", gridWidth: wideGridWidth),
            size: expandedSize,
            scheme: .dark
        )
        // Inside the expanded 2-host tray (3-column grid), the first fanned tile's top-left corner
        // matches the empty 3rd column's plain tray background (no extra anchor pad), and the gutter
        // between the fanned tiles has no vertical divider.
        let traySampleY: CGFloat = PinnedTileShelf.inset + 36
        let fannedFirst = try color(in: expandedBitmap, size: expandedSize, x: PinnedTileShelf.inset + 14, y: traySampleY)
        let trayEmptyColumn = try color(in: expandedBitmap, size: expandedSize, x: PinnedTileShelf.inset + 150, y: traySampleY)
        let fannedGutter = try color(in: expandedBitmap, size: expandedSize, x: PinnedTileShelf.inset + 5 + 57 + 3, y: traySampleY + 24)
        #expect(sameColor(fannedFirst, trayEmptyColumn), "Fanned tiles inside expanded main pile must stay bare without an extra anchor pad")
        #expect(sameColor(fannedGutter, trayEmptyColumn), "Expanded main pile tray must not draw an anchor divider between fanned tiles")

        // 3. Live onGeometryChange path (production injectWidth: false) updates shelfWidth
        // deterministically without relying on a fixed sleep.
        var measuredWidth: CGFloat = 0
        let liveHost = NSHostingView(
            rootView: shelfView(
                items: [.single(mainMac), .single(peerA), .single(peerB)],
                gridWidth: wideGridWidth,
                injectWidth: false,
                onWidthMeasured: { measuredWidth = $0 }
            )
            .frame(width: wideShelfSize.width, height: wideShelfSize.height, alignment: .topLeading)
            .background(Color(white: 0.2))
            .environment(\.colorScheme, .dark)
        )
        liveHost.frame = CGRect(origin: .zero, size: wideShelfSize)
        let deadline = ContinuousClock.now + .seconds(2)
        while measuredWidth < wideGridWidth - 1 && ContinuousClock.now < deadline {
            liveHost.layoutSubtreeIfNeeded()
            await Task.yield()
        }
        #expect(abs(measuredWidth - wideGridWidth) < 1, "Live onGeometryChange must report shelf width (\(measuredWidth) vs \(wideGridWidth))")
        liveHost.layoutSubtreeIfNeeded()
        let liveBitmap = try #require(liveHost.bitmapImageRepForCachingDisplay(in: liveHost.bounds))
        liveHost.cacheDisplay(in: liveHost.bounds, to: liveBitmap)
        let liveDivider = try color(in: liveBitmap, size: wideShelfSize, x: gutterMidX, y: gutterMidY)
        let livePlain = try color(in: liveBitmap, size: wideShelfSize, x: plainGutterX, y: gutterMidY)
        #expect(!sameColor(liveDivider, livePlain), "Live geometry measurement must render the anchor hairline divider")

        // 4. Mobile parity smoke checks (iPhone & iPad column widths, sparse shelf, and narrow 1-col fallback).
        let mobileSpacing = PinnedTile.mobileSpacing
        let phoneColumns = PinnedTile.mobileColumns(isPhone: true)
        let padColumns = PinnedTile.mobileColumns(isPhone: false)

        // iPhone portrait 4-column grid (356pt: 4x83pt + 3x8pt gutters -> gutter 0 mid at inset + 87, gutter 1 mid at inset + 178).
        let phoneWideWidth: CGFloat = 356
        let phoneWideSize = CGSize(width: phoneWideWidth + 2 * PinnedTileShelf.inset, height: PinnedTileFace.height + 2 * PinnedTileShelf.inset)
        for scheme in [ColorScheme.dark, ColorScheme.light] {
            let phoneBitmap = try renderBitmap(
                shelfView(
                    items: [.single(mainMac), .single(peerA), .single(peerB), .single(peerC)],
                    columns: phoneColumns,
                    spacing: mobileSpacing,
                    gridWidth: phoneWideWidth
                ),
                size: phoneWideSize,
                scheme: scheme
            )
            let phoneAnchorBright = try color(in: phoneBitmap, size: phoneWideSize, x: PinnedTileShelf.inset + 8, y: PinnedTileShelf.inset + 8).brightnessComponent
            let phonePeerBright = try color(in: phoneBitmap, size: phoneWideSize, x: PinnedTileShelf.inset + 91 + 8, y: PinnedTileShelf.inset + 8).brightnessComponent
            #expect(phoneAnchorBright - phonePeerBright > 0.025, "iPhone anchor pad must stay softly raised over bare peer in \(scheme)")
            let phoneDivider = try color(in: phoneBitmap, size: phoneWideSize, x: PinnedTileShelf.inset + 87, y: gutterMidY)
            let phonePlain = try color(in: phoneBitmap, size: phoneWideSize, x: PinnedTileShelf.inset + 178, y: gutterMidY)
            #expect(!sameColor(phoneDivider, phonePlain), "iPhone 4-column shelf must render anchor hairline divider in \(scheme)")
        }

        // iPhone sparse 2-item shelf (356pt -> 2x174pt + 8pt gutter -> midpoint inset + 178).
        let phoneSparseBitmap = try renderBitmap(
            shelfView(
                items: [.single(mainMac), .single(peerA)],
                columns: phoneColumns,
                spacing: mobileSpacing,
                gridWidth: phoneWideWidth
            ),
            size: phoneWideSize,
            scheme: .dark
        )
        let phoneSparseDivider = try color(in: phoneSparseBitmap, size: phoneWideSize, x: PinnedTileShelf.inset + 178, y: gutterMidY)
        let phoneSparseTopInset = try color(in: phoneSparseBitmap, size: phoneWideSize, x: PinnedTileShelf.inset + 178, y: gutterTopInsetY)
        #expect(!sameColor(phoneSparseDivider, phoneSparseTopInset), "iPhone sparse 2-item shelf must center divider in widened gutter")

        // iPhone narrow 1-column fallback (140pt < 2*72+8=152pt) omits divider.
        let phoneNarrowWidth: CGFloat = 140
        let phoneNarrowSize = CGSize(width: phoneNarrowWidth + 2 * PinnedTileShelf.inset, height: 2 * PinnedTileFace.height + mobileSpacing + 2 * PinnedTileShelf.inset)
        let phoneNarrowBitmap = try renderBitmap(
            shelfView(
                items: [.single(mainMac), .single(peerA)],
                columns: phoneColumns,
                spacing: mobileSpacing,
                gridWidth: phoneNarrowWidth
            ),
            size: phoneNarrowSize,
            scheme: .dark
        )
        let phoneNarrowRow0 = try color(in: phoneNarrowBitmap, size: phoneNarrowSize, x: PinnedTileShelf.inset + phoneNarrowWidth + 3, y: gutterMidY)
        let phoneNarrowRow1 = try color(in: phoneNarrowBitmap, size: phoneNarrowSize, x: PinnedTileShelf.inset + phoneNarrowWidth + 3, y: gutterMidY + PinnedTileFace.height + mobileSpacing)
        #expect(sameColor(phoneNarrowRow0, phoneNarrowRow1), "iPhone 1-column narrow fallback must omit anchor divider")

        // iPad sidebar 4-column grid (260pt: 4x59pt + 3x8pt gutters -> gutter 0 mid at inset + 63, gutter 1 mid at inset + 130)
        // and narrow 1-column fallback (110pt < 2*56+8=120pt).
        let padWideWidth: CGFloat = 260
        let padWideSize = CGSize(width: padWideWidth + 2 * PinnedTileShelf.inset, height: PinnedTileFace.height + 2 * PinnedTileShelf.inset)
        let padBitmap = try renderBitmap(
            shelfView(
                items: [.single(mainMac), .single(peerA), .single(peerB), .single(peerC)],
                columns: padColumns,
                spacing: mobileSpacing,
                gridWidth: padWideWidth
            ),
            size: padWideSize,
            scheme: .dark
        )
        let padAnchorBright = try color(in: padBitmap, size: padWideSize, x: PinnedTileShelf.inset + 8, y: PinnedTileShelf.inset + 8).brightnessComponent
        let padPeerBright = try color(in: padBitmap, size: padWideSize, x: PinnedTileShelf.inset + 67 + 8, y: PinnedTileShelf.inset + 8).brightnessComponent
        #expect(padAnchorBright - padPeerBright > 0.025, "iPad anchor pad must stay softly raised over bare peer")
        let padDivider = try color(in: padBitmap, size: padWideSize, x: PinnedTileShelf.inset + 63, y: gutterMidY)
        let padPlain = try color(in: padBitmap, size: padWideSize, x: PinnedTileShelf.inset + 130, y: gutterMidY)
        #expect(!sameColor(padDivider, padPlain), "iPad 4-column shelf must render anchor hairline divider")

        let padNarrowWidth: CGFloat = 110
        let padNarrowSize = CGSize(width: padNarrowWidth + 2 * PinnedTileShelf.inset, height: 2 * PinnedTileFace.height + mobileSpacing + 2 * PinnedTileShelf.inset)
        let padNarrowBitmap = try renderBitmap(
            shelfView(
                items: [.single(mainMac), .single(peerA)],
                columns: padColumns,
                spacing: mobileSpacing,
                gridWidth: padNarrowWidth
            ),
            size: padNarrowSize,
            scheme: .dark
        )
        let padNarrowRow0 = try color(in: padNarrowBitmap, size: padNarrowSize, x: PinnedTileShelf.inset + padNarrowWidth + 3, y: gutterMidY)
        let padNarrowRow1 = try color(in: padNarrowBitmap, size: padNarrowSize, x: PinnedTileShelf.inset + padNarrowWidth + 3, y: gutterMidY + PinnedTileFace.height + mobileSpacing)
        #expect(sameColor(padNarrowRow0, padNarrowRow1), "iPad 1-column narrow fallback must omit anchor divider")
    }
}
#endif
