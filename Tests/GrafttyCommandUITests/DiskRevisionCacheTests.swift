import CryptoKit
import Foundation
import GrafttyProtocol
import ImageIO
import Testing
@testable import GrafttyCommandUI

@Suite("DiskRevisionCache")
struct DiskRevisionCacheTests {
    @MainActor
    @Test("@spec IOS-4.77: When ProjectIconCache or WorktreeDrawingCache has a disk cache directory, decoded icons and drawings shall persist across cold starts by SHA-256 revision and avoid redundant remote fetches.")
    func persistsProjectIconsAndDrawingsAcrossColdStarts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("graftty-disk-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let png = try makeSolidPNG(width: 16, height: 16)
        let iconRev = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
        let drawingRev = String(repeating: "b", count: 64)
        let project = SidebarProject(id: "proj-1", repositoryID: "/repo", name: "Repo", iconRevision: iconRev, isAvailable: true)

        let iconDir = root.appendingPathComponent("icons", isDirectory: true)
        let drawingDir = root.appendingPathComponent("drawings", isDirectory: true)

        // First cold launch: fetches once from remote and persists to disk.
        var iconFetches = 0
        let firstIcons = ProjectIconCache(diskCacheDirectory: iconDir)
        firstIcons.reconcile([project])
        await firstIcons.load(for: project) {
            iconFetches += 1
            return png
        }
        #expect(iconFetches == 1)
        #expect(firstIcons.icon(for: project) != nil)

        var drawingFetches = 0
        let firstDrawings = WorktreeDrawingCache(diskCacheDirectory: drawingDir)
        await firstDrawings.load(revision: drawingRev) {
            drawingFetches += 1
            return png
        }
        #expect(drawingFetches == 1)
        #expect(firstDrawings.images[drawingRev] != nil)

        // Give detached disk writes a moment to land.
        let deadline = ContinuousClock.now + .seconds(2)
        while DiskRevisionCache(directory: iconDir).read(revision: iconRev) == nil
                || DiskRevisionCache(directory: drawingDir).read(revision: drawingRev) == nil,
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        // Second cold launch (fresh in-memory caches): 0 remote fetches!
        let secondIcons = ProjectIconCache(diskCacheDirectory: iconDir)
        secondIcons.reconcile([project])
        await secondIcons.load(for: project) {
            iconFetches += 1
            return png
        }
        #expect(iconFetches == 1)
        #expect(secondIcons.icon(for: project) != nil)

        let secondDrawings = WorktreeDrawingCache(diskCacheDirectory: drawingDir)
        await secondDrawings.load(revision: drawingRev) {
            drawingFetches += 1
            return png
        }
        #expect(drawingFetches == 1)
        #expect(secondDrawings.images[drawingRev] != nil)
    }

    private func makeSolidPNG(width: Int, height: Int) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1.0)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
        return data as Data
    }
}
