import AppKit
import SwiftUI
import Testing
import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol
@testable import Graftty

@MainActor
struct WorktreeHeaderWashTests {
    private static let background = Color(red: 0.11, green: 0.12, blue: 0.14)

    /// The real header composition: breadcrumb above, then a workspace whose
    /// top row starts with a tab header and continues with terminal content
    /// and an optional right-hand sidebar.
    private struct Fixture: View {
        var wash: WorktreeHeaderWash?
        let showsTabs: Bool
        var showsRightColumn: Bool = false
        var rightColumnWidth: CGFloat = 240
        var width: CGFloat = 900
        var height: CGFloat = 300
        var textLeadings: [CGFloat] = []
        var rightColumnTextFrames: [CGRect] = []
        var body: some View {
            MainWindowDetailLayout(headerWash: wash) {
                Color.clear.frame(height: 40)
                    .background { WorktreeHeaderWashTests.background.worktreeHeaderWash() }
            } content: {
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        if showsTabs {
                            Color.clear.frame(height: WorktreeHeaderWash.tabRowHeight)
                                .background { WorktreeHeaderWashTests.background.worktreeHeaderWash() }
                                .overlay(alignment: .topLeading) {
                                    ForEach(textLeadings, id: \.self) { leading in
                                        Color.clear.frame(width: 60, height: 16).worktreeHeaderWashText()
                                            .padding(.leading, leading).padding(.top, 10)
                                    }
                                }
                                .preference(key: WorkspaceTabRowHeightKey.self, value: WorktreeHeaderWash.tabRowHeight)
                        }
                        WorktreeHeaderWashTests.background
                    }
                    .worktreeHeaderWatermarkOverflow()
                    if showsRightColumn {
                        ZStack(alignment: .topLeading) {
                            Color.clear
                            ForEach(Array(rightColumnTextFrames.enumerated()), id: \.offset) { _, frame in
                                Color.clear
                                    .frame(width: frame.width, height: frame.height)
                                    .worktreeHeaderWashText()
                                    .offset(x: frame.minX, y: frame.minY)
                            }
                        }
                        .frame(width: rightColumnWidth)
                        .worktreeColumnWash()
                        .background(Color.white.opacity(0.03))
                        .background(WorktreeHeaderWashTests.background)
                    }
                }
            }
            .frame(width: width, height: height)
        }
    }

    private struct Pixel { let r, g, b: Double }

    @Test("A drawing added to an open gallery aligns both halves of the watermark without a resize")
    func addingDrawingToOpenGallery() throws {
        let renderer = ImageRenderer(content: Fixture(wash: nil, showsTabs: false, showsRightColumn: true,
                                                      rightColumnWidth: 480, width: 1200))
        renderer.scale = 1
        let before = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
        #expect(try #require(before.colorAt(x: 798, y: 20)?.usingColorSpace(.sRGB)).redComponent < 0.35)

        let image = try png { rect in
            NSColor.white.setFill()
            rect.fill()
        }
        let project = SidebarProject(id: "repo", repositoryID: "/repo", name: "Graftty", accentHex: "22cc44")
        renderer.content.wash = WorktreeHeaderWash(identity: .project, project: project, iconData: image,
                                                   background: Self.background, isDark: true)
        let after = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
        for y in [20, 56] {
            #expect(try #require(after.colorAt(x: 798, y: y)?.usingColorSpace(.sRGB)).redComponent > 0.95)
        }
    }

    private func render(_ wash: WorktreeHeaderWash?, showsTabs: Bool = true, showsRightColumn: Bool = false,
                        rightColumnWidth: CGFloat = 240,
                        width: CGFloat = 900, height: CGFloat = 300,
                        textLeadings: [CGFloat] = [],
                        rightColumnTextFrames: [CGRect] = []) throws -> (CGImage, (Int, Int) -> Pixel) {
        let renderer = ImageRenderer(content: Fixture(wash: wash, showsTabs: showsTabs, showsRightColumn: showsRightColumn,
                                                      rightColumnWidth: rightColumnWidth,
                                                      width: width, height: height, textLeadings: textLeadings,
                                                      rightColumnTextFrames: rightColumnTextFrames))
        renderer.scale = 1
        let image = try #require(renderer.cgImage)
        let rep = NSBitmapImageRep(cgImage: image)
        return (image, { x, y in
            let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)
            return Pixel(r: Double(color?.redComponent ?? 0), g: Double(color?.greenComponent ?? 0), b: Double(color?.blueComponent ?? 0))
        })
    }

    /// Draws into 8-bit sRGB. `ImageRenderer.cgImage` picks extended range for project
    /// initials, and that render loses the whole right-hand column.
    private func standardRangePixels(_ wash: WorktreeHeaderWash, rightColumnTextFrames: [CGRect] = []) throws -> (Int, Int) -> Pixel {
        let width = 900, height = 300
        let renderer = ImageRenderer(content: Fixture(wash: wash, showsTabs: false, showsRightColumn: true,
                                                      width: CGFloat(width), height: CGFloat(height),
                                                      rightColumnTextFrames: rightColumnTextFrames))
        let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        renderer.render(rasterizationScale: 1) { _, draw in draw(context) }
        let data = try #require(context.data)
        let bytes = [UInt8](UnsafeRawBufferPointer(start: data, count: width * height * 4))
        return { x, y in
            let i = (y * width + x) * 4
            return Pixel(r: Double(bytes[i]) / 255, g: Double(bytes[i + 1]) / 255, b: Double(bytes[i + 2]) / 255)
        }
    }

    private func png(width: Int = 32, height: Int = 32, draw: @escaping (NSRect) -> Void) throws -> Data {
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
            draw(rect)
            return true
        }
        return try #require(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))?
            .representation(using: .png, properties: [:]))
    }

    @Test("@spec LAYOUT-2.192: While the selected worktree has an emoji or drawing, the application shall draw a wash tinted with the icon's predominant color across the header and top row of agent tabs, together with a tilted watermark toward the right, clear of the header's trailing controls, leaving identity-less worktrees unchanged.")
    func washCoversHeaderAndTopTabsOnly() throws {
        let (_, plain) = try render(nil)
        let (_, washed) = try render(WorktreeHeaderWash(emoji: "🔥", background: Self.background, isDark: true))
        let base = plain(450, 200)

        // Without an emoji the header is exactly today's background.
        for (x, y) in [(40, 20), (860, 20), (40, 58), (450, 200)] {
            let p = plain(x, y)
            #expect(abs(p.r - base.r) < 0.02 && abs(p.g - base.g) < 0.02 && abs(p.b - base.b) < 0.02)
        }
        // The predominant-color wash warms both the leading and trailing ends of the header and tab row.
        for (x, y) in [(60, 20), (60, 58), (850, 20), (850, 58)] {
            let p = washed(x, y)
            #expect(p.r - base.r > 0.08, "predominant wash missing at (\(x), \(y)): \(p)")
            #expect(p.r > p.b + 0.05, "wash is not tinted by the emoji's predominant color at (\(x), \(y)): \(p)")
        }
        // The watermark sits toward the right of the band, clear of the header's trailing controls.
        let mark = washed(700, 44)
        #expect(abs(mark.r - base.r) + abs(mark.g - base.g) + abs(mark.b - base.b) > 0.1, "watermark missing: \(mark)")
        // Terminal content below the watermark overhang stays untouched.
        for (x, y) in [(60, 160), (700, 200), (870, 160), (450, 260)] {
            let p = washed(x, y)
            #expect(abs(p.r - base.r) < 0.02 && abs(p.g - base.g) < 0.02 && abs(p.b - base.b) < 0.02,
                    "wash leaked into terminal at (\(x), \(y)): \(p)")
        }
    }

    @Test("@spec LAYOUT-2.194: While the selected worktree is its project's main checkout, the application shall draw the header wash from the project icon, or from the project's initials in its accent color when the project has no icon.")
    func mainCheckoutWashUsesProjectIcon() throws {
        let iconPNG = try png(width: 64, height: 64) { rect in
            NSColor(srgbRed: 0.1, green: 0.35, blue: 1, alpha: 1).setFill()
            rect.fill()
        }
        let project = SidebarProject(id: "repo", repositoryID: "/repo", name: "Graftty", accentHex: "22cc44")
        let (_, plain) = try render(nil)
        let base = plain(450, 200)

        // The main checkout ignores any emoji and draws from the blue icon.
        let iconWash = try #require(WorktreeHeaderWash(identity: .resolve(isMainCheckout: true, emoji: "🔥"),
            project: project, iconData: iconPNG, background: Self.background, isDark: true))
        let (_, iconed) = try render(iconWash)
        for (x, y) in [(60, 20), (60, 58), (850, 20)] {
            let p = iconed(x, y)
            #expect(p.b - base.b > 0.08 && p.b > p.r + 0.05, "icon wash missing or not blue at (\(x), \(y)): \(p)")
        }
        let mark = iconed(700, 44)
        #expect(mark.b - base.b > 0.08, "icon watermark missing: \(mark)")

        // Without an icon, the wash falls back to the project's green accent.
        let initialsWash = try #require(WorktreeHeaderWash(identity: .project, project: project, iconData: nil,
            background: Self.background, isDark: true))
        let (_, initialed) = try render(initialsWash)
        let accent = initialed(60, 20)
        #expect(accent.g - base.g > 0.06 && accent.g > accent.r && accent.g > accent.b, "accent wash missing: \(accent)")

        // A linked worktree without an emoji still gets no wash.
        #expect(WorktreeHeaderWash(identity: .resolve(isMainCheckout: false, emoji: nil), project: project,
            iconData: iconPNG, background: Self.background, isDark: true) == nil)
    }

    @Test("@spec LAYOUT-2.373: While the terminal drawer's bar is at the top of the page, the application shall keep the header watermark behind the bar, so that its tabs and buttons stay visible.")
    func watermarkStaysBehindTheTerminalBar() async throws {
        let project = SidebarProject(id: "repo", repositoryID: "/repo", name: "Harbor API", accentHex: "dd33ee")
        let wash = try #require(WorktreeHeaderWash(identity: .project, project: project, iconData: nil,
                                                   background: Self.background, isDark: true))
        let plain = try await drawerPage(wash: nil), washed = try await drawerPage(wash: wash)
        // The header is 40 points tall and the bar below it is 30.
        #expect(Self.changedPixels(plain, washed, rows: 42..<68) == 0)
        // The artwork still continues over the terminal beneath the bar.
        #expect(Self.changedPixels(plain, washed, rows: 72..<100) > 0)
    }

    @Test("A deleted worktree's page continues the watermark below the header, and its banner does not")
    func deletedPageContinuesTheWatermark() throws {
        let icon = try png { rect in NSColor.white.setFill(); rect.fill() }
        let project = SidebarProject(id: "repo", repositoryID: "/repo", name: "Harbor API", accentHex: "22cc44")
        let wash = try #require(WorktreeHeaderWash(identity: .project, project: project, iconData: icon,
                                                   background: Self.background, isDark: true))
        func red(isBanner: Bool) throws -> Double {
            let page = MainWindowDetailLayout(headerWash: wash) {
                Color.clear.frame(height: 40).background { Self.background.worktreeHeaderWash() }
            } content: {
                VStack(spacing: 0) {
                    DeletedWorktreeNotice(actions: DeletedWorktreeActions(branch: "feature", removesContent: false,
                        canRecreate: { false }, dismiss: { nil }, recreate: { nil }),
                        isBanner: isBanner, foreground: .white, background: Self.background)
                    if isBanner { Self.background }
                }
            }
            let renderer = ImageRenderer(content: page.frame(width: 900, height: 300))
            renderer.scale = 1
            let rep = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
            return try #require(rep.colorAt(x: 700, y: 52)?.usingColorSpace(.sRGB)).redComponent
        }
        #expect(try red(isBanner: false) > 0.95, "Watermark was clipped at the header bottom")
        #expect(try red(isBanner: true) < 0.35, "Watermark covers the banner")
    }

    /// The whole Mac page for a main checkout whose only pane is a shell.
    private func drawerPage(wash: WorktreeHeaderWash?) async throws -> NSBitmapImageRep {
        _ = NSApplication.shared
        let shell = PaneSlotID()
        var entry = WorktreeEntry(path: "/repo", branch: "main", state: .running, splitTree: SplitTree(root: .leaf(shell)))
        var layout = WorkspaceLayout<PaneSlotID>()
        layout.addTerminal(shell)
        entry.workspaceLayout = layout
        let page = MainWindowDetailLayout(headerWash: wash) {
            Color.clear.frame(height: 40).background { Self.background.worktreeHeaderWash() }
        } content: {
            WorkspaceContentView(terminalManager: TerminalManager(socketPath: "/tmp/graftty-drawer-artwork-test.sock"),
                worktree: Binding(get: { entry }, set: { entry = $0 }), onFocusTerminal: { _ in }, onNewTerminal: {},
                onCloseTerminal: { _ in })
        }
        .environment(\.colorScheme, .dark)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 400), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: page)
        window.contentView = host
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
        }
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }

    /// Pixels left of the agents column that differ between two pages, in the given rows of points.
    private static func changedPixels(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep, rows: Range<Int>) -> Int {
        let scale = a.pixelsWide / 1000
        let columns = 0..<(1000 - Int(WorkspaceGalleryColumn.galleryWidth) - 4)
        return rows.reduce(0) { total, y in
            total + columns.count { x in
                guard let first = a.colorAt(x: x * scale, y: y * scale), let second = b.colorAt(x: x * scale, y: y * scale) else { return true }
                return abs(first.redComponent - second.redComponent) + abs(first.greenComponent - second.greenComponent)
                    + abs(first.blueComponent - second.blueComponent) > 0.02
            }
        }
    }

    @Test("@spec LAYOUT-2.229: While the application draws a header watermark, it shall show the tilted icon at uniform opacity without cropping it at the header's bottom edge, extending below the header band into the terminal and right sidebar.")
    func watermarkExtendsPastTheHeaderBottomAtUniformOpacity() throws {
        let project = SidebarProject(id: "repo", repositoryID: "/repo", name: "Graftty", accentHex: "22cc44")
        let whitePNG = try png(width: 32, height: 32) { rect in
            NSColor.white.setFill()
            rect.fill()
        }
        let wash = try #require(WorktreeHeaderWash(identity: .project, project: project, iconData: whitePNG,
            background: Self.background, isDark: true))

        // Without a tab row (40pt header), the tilted icon continues cleanly below y=40 into the terminal.
        let (_, withoutTabs) = try render(wash, showsTabs: false)
        #expect(withoutTabs(700, 20).r > 0.95, "Watermark missing inside header")
        #expect(withoutTabs(700, 52).r > 0.95, "Watermark was clipped at the 40pt header bottom")
        #expect(withoutTabs(700, 140).r < 0.20, "Watermark leaked deep into terminal")

        // With a tab row (76pt band), the tilted icon continues cleanly below y=76 too.
        let (_, withTabs) = try render(wash, showsTabs: true)
        #expect(withTabs(690, 44).r > 0.95, "Watermark missing inside header+tabs band")
        #expect(withTabs(690, 86).r > 0.95, "Watermark was clipped at the 76pt band bottom")
        #expect(withTabs(690, 180).r < 0.20, "Watermark leaked deep into terminal")
    }

    @Test("@spec LAYOUT-2.265: While the selected worktree has a header wash and its right-hand column is open, the application shall continue the header's predominant-color wash down the top of that column from the colours at the header's bottom edge, fading into the column's background, anchor the header watermark near the column's top-left edge so it moves as the column resizes, and carry any overhanging lower portion of the header watermark behind the column's content.")
    func predominantWashContinuesIntoRightSidebarOnWideWindows() throws {
        // A white-outlined coral drawing on a wide 96x64 canvas, matching real worktree drawings.
        let drawingPNG = try png(width: 96, height: 64) { rect in
            NSColor.clear.setFill()
            rect.fill()
            NSColor.white.setFill()
            NSBezierPath(ovalIn: NSRect(x: 20, y: 6, width: 56, height: 52)).fill()
            NSColor(srgbRed: 0.79, green: 0.34, blue: 0.29, alpha: 1).setFill()
            NSBezierPath(ovalIn: NSRect(x: 26, y: 12, width: 44, height: 40)).fill()
        }
        let wash = try #require(WorktreeHeaderWash(identity: .drawing(revision: "r:28", emoji: nil),
            project: nil, iconData: drawingPNG, background: Self.background, isDark: true))
        let (_, plain) = try render(nil, showsTabs: false, showsRightColumn: true, width: 1200, height: 480)
        let (_, washed) = try render(wash, showsTabs: false, showsRightColumn: true, width: 1200, height: 480)
        let base = plain(1150, 450)

        // Predominant coral hue reaches the far right of the wide 1200pt header...
        let headerRight = washed(1150, 20)
        #expect(headerRight.r - base.r > 0.10 && headerRight.r > headerRight.b + 0.08,
                "Header right lacks predominant coral tint: \(headerRight)")

        // ...continues seamlessly from the header's bottom edge into the right sidebar (x=960...1200, y>=40)...
        let headerSeam = washed(1150, 39)
        let sidebarSeam = washed(1150, 40)
        #expect(abs(headerSeam.r - sidebarSeam.r) < 0.015
                && abs(headerSeam.g - sidebarSeam.g) < 0.015
                && abs(headerSeam.b - sidebarSeam.b) < 0.015,
                "Color step across header/sidebar seam: header=\(headerSeam), sidebar=\(sidebarSeam)")
        let sidebarTop = washed(1150, 60)
        #expect(sidebarTop.r - base.r > 0.08 && sidebarTop.r > sidebarTop.b + 0.06,
                "Right sidebar top lacks predominant wash: \(sidebarTop)")

        // ...and fades smoothly toward the column's background further down.
        let sidebarLow = washed(1150, 460)
        #expect(sidebarTop.r - sidebarLow.r > 0.06,
                "Right sidebar wash did not fade down the column: top=\(sidebarTop), low=\(sidebarLow)")

        // The unclipped drawing extends below y=40 into the right sidebar / seam area.
        let seamOverhang = washed(1000, 50)
        #expect(abs(seamOverhang.r - base.r) + abs(seamOverhang.g - base.g) + abs(seamOverhang.b - base.b) > 0.25,
                "Watermark did not extend below the header into the sidebar/seam: \(seamOverhang)")

        // Widening the right column from 240pt to 480pt moves the anchored watermark with the column's top-left edge.
        let whitePNG = try png(width: 32, height: 32) { rect in
            NSColor.white.setFill()
            rect.fill()
        }
        let project = SidebarProject(id: "repo", repositoryID: "/repo", name: "Graftty", accentHex: "22cc44")
        let iconWash = try #require(WorktreeHeaderWash(identity: .project, project: project, iconData: whitePNG,
            background: Self.background, isDark: true))
        let (_, narrowCol) = try render(iconWash, showsTabs: false, showsRightColumn: true, rightColumnWidth: 240, width: 1200, height: 300)
        let (_, wideCol) = try render(iconWash, showsTabs: false, showsRightColumn: true, rightColumnWidth: 480, width: 1200, height: 300)
        // At 480pt width, column leading edge is x=720, so anchored watermark sits around x=798 (both in header and overhang).
        #expect(narrowCol(798, 56).r < 0.35, "Narrow column unexpectedly had watermark at x=798: \(narrowCol(798, 56))")
        #expect(wideCol(798, 20).r > 0.95, "Header watermark did not move to expanded column's top-left: \(wideCol(798, 20))")
        #expect(wideCol(798, 56).r > 0.95, "Column watermark overhang did not move to expanded column's top-left: \(wideCol(798, 56))")
        #expect(wideCol(1000, 56).r < 0.35, "Old watermark position remained occupied after expanding column: \(wideCol(1000, 56))")
    }

    @Test("@spec LAYOUT-2.244: While header or right-column text overlaps the header watermark, the application shall shade the watermark beneath the whole of that text to nearly the background color, whatever the opacity of the watermark, leaving the rest of the watermark and the surface outside it unshaded.")
    func headerTextShadesTheWatermarkBeneathIt() throws {
        let project = SidebarProject(id: "repo", repositoryID: "/repo", name: "Graftty", accentHex: "22cc44")
        let whitePNG = try png(width: 32, height: 32) { rect in
            NSColor.white.setFill()
            rect.fill()
        }
        let wash = try #require(WorktreeHeaderWash(identity: .project, project: project, iconData: whitePNG,
            background: Self.background, isDark: true))
        let (_, plain) = try render(wash)
        // One label crosses the watermark (x 660...720, y 50...66); one sits over plain header.
        let (_, shaded) = try render(wash, textLeadings: [660, 300])

        #expect(plain(690, 58).r > 0.95)
        #expect(shaded(690, 58).r < 0.6, "Watermark under overlapping text is not shaded: \(shaded(690, 58))")
        // The rest of the watermark keeps full strength.
        #expect(shaded(690, 20).r > 0.95)
        // Text clear of the watermark adds no shading to the header.
        let p = plain(330, 58), s = shaded(330, 58)
        #expect(abs(p.r - s.r) < 0.02 && abs(p.g - s.g) < 0.02 && abs(p.b - s.b) < 0.02)

        // Right-column text overlapping the overhanging watermark also shades only the watermark beneath it.
        // At width=900, right column starts at x=660, y=40; watermark spans ~x=630...750, y=0...88.
        let (_, colPlain) = try render(wash, showsTabs: false, showsRightColumn: true)
        let (_, colShaded) = try render(
            wash,
            showsTabs: false,
            showsRightColumn: true,
            rightColumnTextFrames: [
                CGRect(x: 12, y: 20, width: 140, height: 18),  // crosses overhanging white watermark (global x 672...812, y 60...78)
                CGRect(x: 12, y: -28, width: 140, height: 18), // scrolled above column top into header band (global y 12...30) — must NOT ghost-shade header!
                CGRect(x: 12, y: 140, width: 140, height: 18), // clear of watermark (global y 180...198)
            ]
        )
        #expect(colPlain(700, 68).r > 0.95, "Expected bright overhanging watermark in right column: \(colPlain(700, 68))")
        #expect(colShaded(700, 68).r < 0.5, "Overhanging watermark beneath right-column text was not shaded: \(colShaded(700, 68))")
        // Upper portion of the watermark in the header stays bright even when column text scrolls into y < 0.
        #expect(colShaded(700, 20).r > 0.95, "Header portion of watermark was unexpectedly shaded by scrolled column text: \(colShaded(700, 20))")
        // Right-column text clear of the watermark adds no shading to the column wash.
        let cp = colPlain(700, 188), cs = colShaded(700, 188)
        #expect(abs(cp.r - cs.r) < 0.02 && abs(cp.g - cs.g) < 0.02 && abs(cp.b - cs.b) < 0.02)
    }

    /// The Agents heading is 10-point text over the watermark's lower edge. Project initials are a
    /// translucent tile, which once let the tile's colour through the shade.
    @Test(arguments: [true, false])
    func columnHeadingIsShadedToTheBackground(initials: Bool) throws {
        let project = SidebarProject(id: "repo", repositoryID: "/repo", name: "Tide Main", accentHex: "00d0e8")
        let icon = initials ? nil : try png { rect in NSColor.white.setFill(); rect.fill() }
        let wash = try #require(WorktreeHeaderWash(identity: .project, project: project, iconData: icon,
            background: Self.background, isDark: true))
        let heading = CGRect(x: 30, y: 14, width: 60, height: 12)
        let plain = try standardRangePixels(wash)
        let shaded = try standardRangePixels(wash, rightColumnTextFrames: [heading])
        // The column starts at (660, 40), and the watermark covers the heading up to about x = 745.
        var brightest = 0.0, strongest = 0.0
        for x in stride(from: 690, to: 742, by: 2) {
            for y in 54..<66 {
                let p = shaded(x, y), q = plain(x, y)
                brightest = max(brightest, p.r - 0.11, p.g - 0.12, p.b - 0.14)
                strongest = max(strongest, q.r - 0.11, q.g - 0.12, q.b - 0.14)
            }
        }
        #expect(strongest > 0.2, "The watermark should be behind the heading")
        #expect(brightest < 0.08, "The watermark shows through behind the heading by \(brightest)")
    }

    @Test func oklchDominantHueRejectsBalancedOpposingHues() {
        let hueA = OKLCHColor.sRGB(lightness: 0.65, chroma: 0.14, hue: 40)
        let hueB = OKLCHColor.sRGB(lightness: 0.65, chroma: 0.14, hue: 220)
        func rgba(_ rgb: OKLCHColor.RGB) -> [UInt8] {
            [UInt8((rgb.red * 255).rounded()), UInt8((rgb.green * 255).rounded()), UInt8((rgb.blue * 255).rounded()), 255]
        }
        let single = rgba(hueA)
        let extracted = OKLCHColor.dominantHue(premultipliedRGBA: single, weightByChroma: true, minResultantChroma: 0.02)
        #expect(extracted != nil)
        if let extracted {
            #expect(abs(extracted - 40) < 3)
        }
        let opposing = rgba(hueA) + rgba(hueB)
        #expect(OKLCHColor.dominantHue(premultipliedRGBA: opposing, weightByChroma: true, minResultantChroma: 0.02) == nil)
    }

    @Test("Top-row tab header extends the wash band without WorkspaceTabRowHeightKey preference, while lower split headers stay unwashed")
    func topTabHeaderExtendsBandWithoutPreferenceKey() throws {
        let wash = try #require(WorktreeHeaderWash(emoji: "🔥", background: Self.background, isDark: true))
        let (_, plain) = try render(nil)
        let base = plain(450, 200)

        let view = MainWindowDetailLayout(headerWash: wash) {
            Color.clear.frame(height: 40)
                .background { Self.background.worktreeHeaderWash() }
        } content: {
            VStack(spacing: 0) {
                Color.clear.frame(height: 24)
                    .background { Self.background.worktreeHeaderWash() }
                Self.background.frame(height: 100)
                // A lower split pane header far below the top row must not receive wash or extend the band.
                Color.clear.frame(height: 24)
                    .background { Self.background.worktreeHeaderWash() }
                Self.background
            }
        }
        .frame(width: 900, height: 300)

        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        let rep = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
        func pixel(_ x: Int, _ y: Int) -> Pixel {
            let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)
            return Pixel(r: Double(color?.redComponent ?? 0), g: Double(color?.greenComponent ?? 0), b: Double(color?.blueComponent ?? 0))
        }

        // Breadcrumb (y=20) and top tab row (y=52) both carry the warm wash.
        for (x, y) in [(60, 20), (60, 52), (850, 52)] {
            let p = pixel(x, y)
            #expect(p.r - base.r > 0.08, "wash missing at (\(x), \(y)): \(p)")
        }
        // Lower split header (y=176) stays untouched at the base background.
        let lower = pixel(60, 176)
        #expect(abs(lower.r - base.r) < 0.02 && abs(lower.g - base.g) < 0.02 && abs(lower.b - base.b) < 0.02,
                "wash leaked into lower split header: \(lower)")
    }
}
