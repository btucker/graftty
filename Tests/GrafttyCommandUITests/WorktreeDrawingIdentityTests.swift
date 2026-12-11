#if canImport(AppKit)
import AppKit
import SwiftUI
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

@MainActor
private func solidPNG(red: CGFloat, green: CGFloat, blue: CGFloat) throws -> Data {
    let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 16, pixelsHigh: 16, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    for x in 0..<16 { for y in 0..<16 { rep.setColor(NSColor(deviceRed: red, green: green, blue: blue, alpha: 1), atX: x, y: y) } }
    return try #require(rep.representation(using: .png, properties: [:]))
}

private let drawing = WorktreeIconIdentity.drawing(revision: "r:25", emoji: "🗃️")

@MainActor
@Suite("@spec LAYOUT-2.203: When the selected linked worktree has a drawing whose image is available, the application shall draw the header wash from that image without clipping it, and otherwise from its emoji.")
struct WorktreeDrawingWashTests {
    @Test func washUsesDrawingImage() throws {
        let png = try solidPNG(red: 1, green: 0, blue: 0)
        let wash = WorktreeHeaderWash(identity: drawing, project: nil, iconData: png, background: .black, isDark: true)
        #expect(wash?.glyph == .drawing(png))
    }

    @Test func drawingFallsBackToEmoji() {
        #expect(WorktreeHeaderWash(identity: drawing, project: nil, iconData: nil, background: .black, isDark: true)?.glyph == .emoji("🗃️"))
        #expect(WorktreeHeaderWash(identity: .drawing(revision: "r", emoji: nil), project: nil, iconData: nil,
                                   background: .black, isDark: true) == nil)
    }

    @Test func equalityUsesRevisionKeyAndCorruptDataFallsBack() throws {
        // Two distinct valid PNG buffers sharing the same revision and byte count compare equal without byte diffs.
        let pngA = try solidPNG(red: 1, green: 0, blue: 0)
        let pngB = try solidPNG(red: 0, green: 0, blue: 1)
        let sameCountData = Data(repeating: 0xBB, count: pngA.count)
        let washA = try #require(WorktreeHeaderWash(identity: .drawing(revision: "r:99", emoji: "🧪"),
                                                    project: nil, iconData: pngA, background: .black, isDark: true))
        let washB = try #require(WorktreeHeaderWash(identity: .drawing(revision: "r:99", emoji: "🧪"),
                                                    project: nil, iconData: sameCountData, background: .black, isDark: true))
        let washC = try #require(WorktreeHeaderWash(identity: .drawing(revision: "r:100", emoji: "🧪"),
                                                    project: nil, iconData: pngB, background: .black, isDark: true))
        #expect(washA == washB)
        #expect(washA != washC)

        // Corrupt non-image bytes still fall back to emoji or initials.
        let corrupt = Data([0x01, 0x02, 0x03, 0x04])
        #expect(WorktreeHeaderWash(identity: .drawing(revision: "r:corrupt", emoji: "🗃️"),
                                   project: nil, iconData: corrupt, background: .black, isDark: true)?.glyph == .emoji("🗃️"))
        let corruptProj = SidebarProject(id: "p", repositoryID: "/p", name: "Graftty", iconRevision: "rev-corrupt")
        if case .initials = WorktreeHeaderWash(identity: .project, project: corruptProj, iconData: corrupt,
                                               background: .black, isDark: true)?.glyph {
            // Expected fallback.
        } else {
            Issue.record("Expected corrupt project icon bytes to fall back to initials")
        }

        // Project icon equality also keys on iconRevision rather than comparing raw bytes.
        let projA = SidebarProject(id: "p", repositoryID: "/p", name: "P", iconRevision: "rev-1")
        let projB = SidebarProject(id: "p", repositoryID: "/p", name: "P", iconRevision: "rev-2")
        let pWash1 = try #require(WorktreeHeaderWash(identity: .project, project: projA, iconData: pngA, background: .black, isDark: true))
        let pWash2 = try #require(WorktreeHeaderWash(identity: .project, project: projA, iconData: sameCountData, background: .black, isDark: true))
        let pWash3 = try #require(WorktreeHeaderWash(identity: .project, project: projB, iconData: pngB, background: .black, isDark: true))
        #expect(pWash1 == pWash2)
        #expect(pWash1 != pWash3)

        // WorktreeHeaderWashView conforms to Equatable and accepts an explicit size.
        let view1 = WorktreeHeaderWashView(wash: washA, size: CGSize(width: 800, height: 64))
        let view2 = WorktreeHeaderWashView(wash: washB, size: CGSize(width: 800, height: 64))
        let view3 = WorktreeHeaderWashView(wash: washA, size: CGSize(width: 900, height: 64))
        #expect(view1 == view2)
        #expect(view1 != view3)
    }
}

@MainActor
@Suite("@spec LAYOUT-2.202: While a linked worktree with a drawing appears in the Mac sidebar or breadcrumb, the application shall show its rendered drawing in place of the emoji.")
struct WorktreeDrawingIdentityViewTests {
    @Test func identityViewShowsDrawing() throws {
        let png = try solidPNG(red: 1, green: 0, blue: 0)
        let project = SidebarProject(id: "p", repositoryID: "/repo", name: "Repo")
        let renderer = ImageRenderer(content: WorktreeIdentityView(identity: drawing, project: project, imageData: png, size: 40)
            .background(Color.white))
        renderer.scale = 1
        let image = try #require(renderer.cgImage)
        let color = try #require(NSBitmapImageRep(cgImage: image).colorAt(x: 20, y: 20)?.usingColorSpace(.sRGB))
        #expect(color.redComponent > 0.9 && color.greenComponent < 0.2 && color.blueComponent < 0.2)
    }
}
#endif
