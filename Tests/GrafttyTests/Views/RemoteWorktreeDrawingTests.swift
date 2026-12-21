import AppKit
import SwiftUI
import Testing
import GrafttyCommandUI
import GrafttyProtocol
@testable import Graftty
@testable import GrafttyKit

@MainActor
@Suite("@spec LAYOUT-2.243: When a connected remote worktree advertises a drawing, the Mac application shall fetch its matching revision through the delivering host, cache the image, and show it in sidebar rows, pinned tiles, and the selected worktree header, while preserving user-chosen emoji and home checkout icons.")
struct RemoteWorktreeDrawingTests {
    private func row(revision: String = "drawing:25", isMainCheckout: Bool = false) -> WorktreePanes {
        var metadata = SidebarWorktreeMetadata(id: "worker:feature", projectID: "worker:repo", emoji: "🖼️")
        metadata.drawingRevision = revision
        return WorktreePanes(path: "relay-feature", displayName: "feature", repoDisplayName: "Repo",
            displayBranch: "feature", state: .running, isMainCheckout: isMainCheckout,
            prBadge: nil, stats: nil, attentionText: nil, layout: nil, sidebar: metadata)
    }

    private func png() throws -> Data {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8,
            bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(try #require(CGColor(colorSpace: space, components: [1, 0, 0, 1])))
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        let rep = NSBitmapImageRep(cgImage: try #require(context.makeImage()))
        return try #require(rep.representation(using: .png, properties: [:]))
    }

    @Test func fetchesPromotedPathAndRevisionOnce() async throws {
        let controller = SidebarHostController(iconCacheDirectory: nil, drawingCacheDirectory: nil)
        let row = row()
        let image = try png()
        var requests: [WorktreeManagementRequest] = []
        for _ in 0..<2 {
            await controller.loadRemoteDrawings([row]) { request in
                requests.append(request)
                return .icon(image)
            }
        }
        #expect(requests == [.worktreeIcon(worktreeID: row.path, revision: "drawing:25", preferSVG: true)])
        #expect(controller.remoteDrawingData(for: row) != nil)
        #expect(controller.remoteDrawingData(for: self.row(revision: "new:25")) == nil)
        var userMetadata = try #require(row.sidebar)
        userMetadata.emojiChosenByUser = true
        let userEmoji = row.with(sidebar: userMetadata)
        #expect(controller.remoteDrawingData(for: userEmoji) == nil)
        let home = self.row(isMainCheckout: true)
        #expect(controller.remoteDrawingData(for: home) == nil)
    }

    @Test func unavailableImageCanBeRetried() async throws {
        let controller = SidebarHostController(iconCacheDirectory: nil, drawingCacheDirectory: nil)
        let row = row()
        await controller.loadRemoteDrawings([row]) { _ in .icon(nil) }
        #expect(controller.remoteDrawingData(for: row) == nil)
        let image = try png()
        await controller.loadRemoteDrawings([row]) { _ in .icon(image) }
        #expect(controller.remoteDrawingData(for: row) != nil)
    }

    @Test("@spec LAYOUT-2.325: While a local or remote worktree appears in Needs you on Mac, the application shall display its heading and summary on the leading side of an icon-tinted Liquid Glass card with large trailing artwork.")
    func macAttentionCardPlacesLargeArtAfterTheHeading() async throws {
        let row = row()
        let slot = WorktreeRowIdentitySlot(entry: .init(path: row.path, branch: row.displayBranch),
            displayName: row.displayName, isMainCheckout: false, theme: .fallback, prBadge: nil,
            drawingData: try png(), identity: row.iconIdentity)
        let card = MacWorktreeRowLayout(blocker: nil, needsAttention: true, wash: slot.wash,
            menu: { _ in NSMenu() }, theme: .fallback, isActive: false) {
            slot
        } logos: {
            EmptyView()
        } heading: {
            Color.blue.frame(height: 20)
        } status: {
            Color(.sRGB, red: 0, green: 1, blue: 0).frame(height: 18)
        }
        let image = try await renderSidebarCard(card.frame(width: 324))
        try #require(image.pixelsHigh >= 86)
        func pixel(_ x: Int, _ y: Int) -> NSColor {
            image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) ?? .clear
        }
        let mid = image.pixelsHigh / 2
        #expect(pixel(24, mid - 10).blueComponent > 0.9)
        #expect(pixel(24, mid + 10).greenComponent > 0.9)
        // Sample the wash just outside the solid red artwork.
        let wash = pixel(222, mid)
        #expect(wash.redComponent > wash.greenComponent + 0.05)
        // The test image is square, so it fills the art's height.
        for y in [mid - 30, mid + 30] {
            #expect(pixel(260, y).redComponent > 0.9)
            #expect(pixel(260, y).greenComponent < 0.1)
        }
    }

    @Test("@spec LAYOUT-2.331: While a Needs you card has a full-width heading, the application shall keep the summary directly below it and keep the trailing drawing below the heading controls.", arguments: [300, 210])
    func removalHeadingKeepsSummaryClose(width: Int) async throws {
        let wash = WorktreeHeaderWash(identity: row().iconIdentity, project: nil, iconData: try png(),
                                      background: .black, isDark: true)
        let card = SidebarAttentionCard(wash: wash, isSidebar: true, isActive: false,
            foreground: .white, background: .black, actions: Color.white.frame(width: 12, height: 12).padding(.horizontal, 6)) { _ in
            Color(.sRGB, red: 0, green: 1, blue: 0)
        } heading: {
            Color.blue.frame(width: 100, height: 24)
                .frame(maxWidth: .infinity, alignment: .leading)
        } content: {
            // Extra lines must not push the drawing away from the controls.
            Color(.sRGB, red: 0, green: 1, blue: 0).frame(height: width == 210 ? 96 : 16)
        }
        let image = try await renderSidebarCard(card.frame(width: CGFloat(width)).background(.black).environment(\.colorScheme, .dark))
        func pixel(_ x: Int, _ y: Int) -> NSColor {
            image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) ?? .clear
        }
        let headingEnd = try #require((0..<image.pixelsHigh).last { pixel(24, $0).blueComponent > 0.9 })
        #expect(pixel(24, headingEnd + 7).greenComponent > 0.6)
        if width == 300 { #expect(image.pixelsHigh <= 92) }
        let artCenter = headingEnd + 22
        let underControls = pixel(width - 40, headingEnd - 4).greenComponent
        #expect(abs(underControls - pixel(width - 40, 5).greenComponent) < 0.05)
        #expect(pixel(width - 12, headingEnd - 12).blueComponent > 0.9)
        #expect(pixel(width - 40, artCenter).greenComponent > 0.9)
        #expect(pixel(width - 4, artCenter).greenComponent < 0.8)
    }

    @Test("@spec LAYOUT-2.332: While a Needs you card offers removal, the application shall group its actions in a recessed top-trailing corner using the Ghostty sidebar background and foreground, keeping the PR badge outside.", arguments: [true, false])
    func recessedActionsUseTheme(dark: Bool) async throws {
        let ink = GhosttyTheme.RGB(r: 0.1, g: 0.15, b: 0.28)
        let paper = GhosttyTheme.RGB(r: 0.98, g: 0.93, b: 0.8)
        let theme = GhosttyTheme(backgroundRGB: dark ? ink : paper, foregroundRGB: dark ? paper : ink)
        let remove = SidebarRemoveWorktreeButton(name: "test", color: theme.foreground, onRemove: { _ in })
        let card = MacWorktreeRowLayout(blocker: nil, needsAttention: true, cardRemovalButton: remove,
            menu: { _ in NSMenu() }, theme: theme, isActive: true, onClearAttention: {}) {
            EmptyView()
        } logos: {
            EmptyView()
        } heading: {
            Color.clear.frame(height: 24)
        } status: {
            Text("Permission needed")
        }
        let image = try await renderSidebarCard(card.frame(width: 312))
        let background = theme.core.sidebarBackgroundRGB
        // The 300-point card begins at x=6. Sample above the glyphs and outside the recess.
        let corner = try #require(image.colorAt(x: 260, y: 7)?.usingColorSpace(.sRGB))
        let outside = try #require(image.colorAt(x: 220, y: 7)?.usingColorSpace(.sRGB))
        #expect(abs(Double(corner.redComponent) - background.r) < 0.05)
        #expect(abs(Double(corner.blueComponent) - background.b) < 0.05)
        #expect(abs(outside.redComponent - corner.redComponent) > 0.06)
    }

    @Test func rowUsesRemoteDrawingIdentityWithoutLocalSVG() throws {
        let row = row()
        var entry = WorktreeEntry(path: row.path, branch: row.displayBranch)
        entry.emoji = row.sidebar?.emoji
        let slot = WorktreeRowIdentitySlot(entry: entry, displayName: row.displayName,
            isMainCheckout: false, theme: .fallback, prBadge: nil,
            drawingData: try png(), identity: row.iconIdentity)
        let renderer = ImageRenderer(content: slot.frame(width: 48, height: 40).background(Color.white))
        renderer.scale = 1
        let bitmap = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
        let color = try #require(bitmap.colorAt(x: 24, y: 20)?.usingColorSpace(.sRGB))
        #expect(color.redComponent > 0.9)
        #expect(color.greenComponent < 0.2)
        #expect(color.blueComponent < 0.2)
    }

    @Test("@spec PERF-1.79: When SidebarHostController loads remote SVG worktree drawings, it shall render locally and cache the PNG without redundant re-encoding, and skip already-cached revisions on subsequent refreshes.")
    func locallyRenderedRemoteSVGDrawingSkipsRedundantFetchAndReencode() async throws {
        let controller = SidebarHostController(iconCacheDirectory: nil, drawingCacheDirectory: nil)
        let svg = "<svg viewBox='0 0 96 64'><circle cx='48' cy='32' r='20' fill='primary' stroke='ink' stroke-width='2.5'/></svg>"
        let hue = 120.0
        let revision = WorktreeDrawingSVG.revision(svg: try WorktreeDrawingSVG.validate(svg), hue: hue)
        let row = row(revision: revision)

        var requestCount = 0
        await controller.loadRemoteDrawings([row]) { request in
            requestCount += 1
            #expect(request == .worktreeIcon(worktreeID: row.path, revision: revision, preferSVG: true))
            return .worktreeDrawing(svg: svg, hue: hue)
        }
        #expect(requestCount == 1)
        let cached = try #require(controller.remoteDrawingData(for: row))
        #expect(!cached.isEmpty)
        #expect(!controller.remoteDrawingCache.needsLoad(revision: revision))

        // Subsequent call with already-cached revision does zero fetches.
        await controller.loadRemoteDrawings([row]) { _ in
            requestCount += 1
            return .worktreeDrawing(svg: svg, hue: hue)
        }
        #expect(requestCount == 1)
    }
}
