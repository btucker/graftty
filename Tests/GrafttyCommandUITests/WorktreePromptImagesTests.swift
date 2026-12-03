import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import GrafttyCommandUI

@MainActor
struct WorktreePromptImagesTests {
    @Test("@spec GIT-5.47: When the user removes an image attached to the initial worktree prompt, the application shall show each remaining image's own preview, including on the render that follows the removal.")
    func removingAnImageKeepsPreviewsAligned() throws {
        let context = try #require(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let removedPreview = try #require(context.makeImage())
        var images = [Data([1]), Data([2])]
        // The second image's preview hasn't been decoded yet.
        var thumbnails: [CGImage?] = [removedPreview, nil]
        WorktreePromptImages<EmptyView>.remove(at: 0, images: &images, thumbnails: &thumbnails)
        #expect(images == [Data([2])])
        #expect(thumbnails.count == 1)
        #expect(thumbnails.first.flatMap { $0 } == nil)
    }
}
