#if os(macOS)
import AppKit
import SwiftUI
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

@MainActor
struct WideIdentitySlotTests {
    @Test("@spec LAYOUT-2.329: While a worktree is working, the application shall keep agent shortcuts beside its status in wide rows and below it in narrow rows without changing sides when the shortcuts expand.")
    func activityFitsWithoutMovingOnHover() throws {
        for width in [70.0, 112.0] {
            let line = SidebarWorkingLine {
                Color.red.frame(width: width, height: 18)
            } status: {
                Color.blue.frame(height: 16)
            }
            let narrow = try render(line, width: 138, height: 50)
            #expect(narrow(6, 6).blueComponent > 0.9)
            #expect(narrow(6, 26).redComponent > 0.9)
            let wide = try render(line, width: 260, height: 50)
            #expect(wide(6, 6).redComponent > 0.9)
            #expect(wide(160, 6).blueComponent > 0.9)
            let intermediate = try render(line, width: 212, height: 50)
            #expect(intermediate(6, 6).redComponent > 0.9)
        }
    }

    @Test("@spec LAYOUT-2.241: While a compact worktree row is shown in Recent on Mac, the application shall add six points of top padding above its icon and text.")
    func rowInsetsIdentityAndTextTogether() throws {
        let row = SidebarWorktreeRowLayout {
            Color.red
        } content: {
            Color.blue.frame(height: 20)
        }
        let pixel = try render(row, width: 300, height: 50)
        #expect(pixel(30, 3).alphaComponent < 0.1)
        #expect(pixel(80, 3).alphaComponent < 0.1)
        #expect(pixel(30, 8).redComponent > 0.9)
        #expect(pixel(80, 8).blueComponent > 0.9)
    }

    @Test("@spec GIT-4.29: While a Mac or mobile sidebar shows a blocked worktree row, the application shall align the waiting condition under the title beside the same full-strength artwork slot as Recent.")
    func blockedRowAlignsWithRecent() throws {
        let project = SidebarProject(id: "p", repositoryID: "/p", name: "Project")
        let data = try widePNG()
        let card = BlockedWorktreeCard(blocker: .init(reason: nil, interval: nil, now: .now),
                                       isActive: false, foreground: .white) {
            SidebarWorktreeRowIdentity(identity: .drawing(revision: "r", emoji: nil),
                                       project: project, imageData: data)
        } heading: {
            Color.blue.frame(height: 20)
        } details: {
            Color(.sRGB, red: 0, green: 1, blue: 0).frame(height: 14)
        }
        let host = NSHostingView(rootView: card.frame(width: 300))
        #expect(host.fittingSize.height <= 54)
        let pixel = try render(card, width: 300, height: 80)
        #expect(pixel(8, 18).redComponent > 0.95)
        #expect(pixel(46, 18).redComponent > 0.95)
        #expect(pixel(58, 18).blueComponent > 0.9)
        #expect(pixel(16, 35).greenComponent < 0.1)
        #expect(pixel(58, 35).greenComponent > 0.9)
        #expect(pixel(270, 35).greenComponent > 0.9)
    }

    @Test("@spec LAYOUT-2.211: While the Mac sidebar shows a Recent worktree on a connected host, the application shall display its artwork at full opacity.")
    func recentArtworkIsOpaque() throws {
        let project = SidebarProject(id: "p", repositoryID: "/p", name: "Project")
        let icon = SidebarWorktreeRowIdentity(identity: .drawing(revision: "r", emoji: nil),
                                              project: project, imageData: try widePNG())
        let pixel = try render(icon, width: 60, height: 40)
        #expect(pixel(20, 20).alphaComponent > 0.95)
    }

    @Test("Narrow Blocked cards leave the heading room for a name and PR controls")
    func narrowBlockedHeading() throws {
        let card = BlockedWorktreeCard(blocker: .init(reason: nil, interval: nil, now: .now),
                                       isActive: false, foreground: .white) {
            Color.red
        } heading: {
            Color.blue.frame(minWidth: 136, minHeight: 20, maxHeight: 20)
        } details: {
            Color(.sRGB, red: 0, green: 1, blue: 0).frame(height: 14)
        }
        let pixel = try render(card, width: 208, height: 100)
        #expect(pixel(180, 15).blueComponent > 0.9)
    }

    private func render<V: View>(_ view: V, width: CGFloat, height: CGFloat) throws -> (Int, Int) -> NSColor {
        let renderer = ImageRenderer(content: view.frame(width: width, height: height, alignment: .topLeading))
        renderer.scale = 1
        let rep = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
        return { x, y in rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) ?? .clear }
    }

    private func widePNG() throws -> Data {
        let image = NSImage(size: NSSize(width: 96, height: 64), flipped: false) { rect in
            NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1).setFill(); rect.fill(); return true
        }
        return try #require(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))?.representation(using: .png, properties: [:]))
    }

    @Test("@spec LAYOUT-2.230: While a Mac worktree appears in Recent, the application shall give its identity a 42 by 28 point slot that a wide drawing fills, start the row's text after that slot, and keep emoji and project icons at most 32 points.")
    func wideSlotHoldsTheDrawingAndTextFollowsIt() throws {
        let project = SidebarProject(id: "p", repositoryID: "/p", name: "Project")
        let row = SidebarWorktreeRowLayout {
            WorktreeIdentityView(identity: .drawing(revision: "r", emoji: nil), project: project, imageData: try? widePNG(),
                                 size: SidebarWorktreeRowLayout<EmptyView, EmptyView>.identityHeight,
                                 maxWidth: SidebarWorktreeRowLayout<EmptyView, EmptyView>.identityWidth)
        } content: {
            Color.blue.frame(height: 20)
        }
        let pixel = try render(row, width: 300, height: 50)
        // The drawing spans the slot's width and height.
        #expect(pixel(3, 20).redComponent > 0.9)
        #expect(pixel(40, 20).redComponent > 0.9)
        #expect(pixel(30, 9).redComponent > 0.9)
        // Text begins after the slot.
        #expect(pixel(52, 10).blueComponent > 0.9)
        #expect(pixel(46, 10).blueComponent < 0.1)

        let emoji = WorktreeIdentityView(identity: .emoji("🔥"), project: project, size: 40, maxWidth: 60)
        let host = NSHostingView(rootView: emoji)
        #expect(host.fittingSize.height <= WorktreeIdentityView.maxGlyphSize)
    }
}
#endif
