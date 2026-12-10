import CoreGraphics
import Foundation
import GrafttyProtocol
import ImageIO
import Testing
@testable import GrafttyCommandUI

@Suite("WorktreeDrawingLocalRenderer")
struct WorktreeDrawingLocalRendererTests {
    private let sampleSVG = """
    <svg viewBox='0 0 96 64'><defs><linearGradient id='g1' x1='0%' y1='0%' x2='100%' y2='100%'><stop offset='0%' stop-color='primary-light'/><stop offset='100%' stop-color='primary'/></linearGradient></defs><g stroke='ink' stroke-width='2.5' stroke-linecap='round' stroke-linejoin='round'><rect x='12' y='12' width='40' height='36' rx='6' fill='url(#g1)'/><circle cx='66' cy='32' r='16' fill='accent'/><path d='M20 28 C26 20 38 20 44 28 L32 42 Z' fill='accent-light'/><line x1='58' y1='32' x2='74' y2='32' stroke-dasharray='3 2'/></g></svg>
    """

    @Test("""
    @spec IOS-4.78: When fetching a remote worktree drawing with `preferSVG: true`, the application shall accept a compact SVG + hue payload, validate the SVG and its content-addressed revision, render the white-outlined PNG locally on Mac and iOS, persist colon-delimited revisions in `DiskRevisionCache`, and reject tampered or invalid SVGs so callers fall back to host-rendered PNGs.
    """)
    func rendersSVGLocallyVerifiesRevisionAndPersistsColonRevisions() throws {
        let hue = 195.0
        let revision = WorktreeDrawingSVG.revision(svg: sampleSVG, hue: hue)
        #expect(revision.contains(":"))

        // Native local render (AppKit on macOS) and pure CoreGraphics renderer (used on iOS).
        let nativePNG = try #require(WorktreeDrawingLocalRenderer.renderPNG(
            svg: sampleSVG,
            hue: hue,
            expectedRevision: revision
        ))
        let cgPNG = try #require(WorktreeDrawingLocalRenderer.renderCoreGraphics(
            svg: sampleSVG,
            hue: hue
        ))
        #expect(nativePNG.count > 100 && nativePNG.count <= WorktreeDrawingLocalRenderer.maxPNGBytes)
        #expect(cgPNG.count > 100 && cgPNG.count <= WorktreeDrawingLocalRenderer.maxPNGBytes)

        // Verify output PNG dimensions match 96:64 aspect at 256px height (384x256).
        let source = try #require(CGImageSourceCreateWithData(cgPNG as CFData, nil))
        let props = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        #expect(props[kCGImagePropertyPixelWidth] as? Int == 384)
        #expect(props[kCGImagePropertyPixelHeight] as? Int == 256)

        // Revision mismatch and unsafe SVG must be rejected (returning nil so caller falls back to PNG).
        #expect(WorktreeDrawingLocalRenderer.renderPNG(svg: sampleSVG, hue: hue, expectedRevision: "wrong:195") == nil)
        #expect(WorktreeDrawingLocalRenderer.renderPNG(svg: "<svg viewBox='0 0 96 64'><script/></svg>", hue: hue) == nil)

        // DiskRevisionCache persists real `<sha256>:<hue>` revisions safely.
        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("drawing-disk-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let diskCache = DiskRevisionCache(directory: cacheDir)
        diskCache.write(cgPNG, revision: revision)
        #expect(diskCache.read(revision: revision) == cgPNG)

        // Wire envelope round-trip for preferSVG + worktreeDrawing response.
        let req = WorktreeManagementRequest.worktreeIcon(worktreeID: "/repo/wt", revision: revision, preferSVG: true)
        let reqData = try JSONEncoder.shared.encode(req)
        #expect(try JSONDecoder.shared.decode(WorktreeManagementRequest.self, from: reqData) == req)

        let resp = WorktreeManagementResponse.worktreeDrawing(svg: sampleSVG, hue: hue)
        let respData = try JSONEncoder.shared.encode(resp)
        #expect(try JSONDecoder.shared.decode(WorktreeManagementResponse.self, from: respData) == resp)
        #expect(respData.count < nativePNG.count / 2)
    }
}
