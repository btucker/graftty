#if canImport(AppKit)
import AppKit
import Foundation
import GrafttyProtocol
import ImageIO
import Testing
@testable import GrafttyCommandUI

@MainActor
private func png(side: Int = 4) throws -> Data {
    let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    return try #require(rep.representation(using: .png, properties: [:]))
}

private func pixelWidth(_ data: Data) throws -> Int {
    let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
    let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    return try #require(properties[kCGImagePropertyPixelWidth] as? Int)
}

@MainActor
@Suite("@spec IOS-4.65: When a mobile client fetches a worktree drawing, the application shall keep only a decodable image of at most 262144 bytes, scaled to at most 256 pixels per side, for that revision, and fetch each revision once at a time.")
struct WorktreeDrawingCacheTests {
    @Test func cacheStoresVerifiedDrawing() async throws {
        let cache = WorktreeDrawingCache()
        let data = try png()
        await cache.load(revision: "r:25") { data }
        #expect(try pixelWidth(#require(cache.images["r:25"])) == 4)
        var fetched = false
        await cache.load(revision: "r:25") { fetched = true; return data }
        #expect(!fetched)
    }

    @Test("@spec PERF-1.60: When a Mac sidebar stops referencing a drawing revision, the application shall release its image and discard a pending reply for that revision.")
    func discardedRevisionsCannotRepopulateTheCache() async throws {
        let cache = WorktreeDrawingCache()
        let data = try png()
        cache.retain(revisions: ["old", "visible"])
        await cache.load(revision: "visible") { data }
        await cache.load(revision: "old") {
            cache.retain(revisions: ["visible"])
            return data
        }
        #expect(Set(cache.images.keys) == ["visible"])
        cache.retain(revisions: [])
        #expect(cache.images.isEmpty)
    }

    @Test func cacheBoundsDecodedSize() async throws {
        let cache = WorktreeDrawingCache()
        let huge = try png(side: 2048)
        #expect(huge.count <= WorktreeDrawingCache.maxBytes)
        await cache.load(revision: "huge") { huge }
        #expect(try pixelWidth(#require(cache.images["huge"])) <= 256)
    }

    @Test func cacheRejectsOversizedPayload() async throws {
        let cache = WorktreeDrawingCache()
        await cache.load(revision: "big") { Data(count: 262_145) }
        await cache.load(revision: "junk") { Data("not an image".utf8) }
        #expect(cache.images.isEmpty)
    }

    @Test("@spec PERF-1.75: When WorktreeDrawingCache caches a remote PNG, the application shall decode and re-encode it off @MainActor, and when caching a locally rendered SVG PNG, it shall store the bytes directly without redundant ImageIO re-encoding.")
    func remotePNGRunsOffMainAndLocallyRenderedSVGSkipsReencode() async throws {
        final class Probe: @unchecked Sendable {
            private let lock = NSLock()
            private var _ranOnMain: [Bool] = []
            var ranOnMain: [Bool] { lock.withLock { _ranOnMain } }
            func record(_ onMain: Bool) { lock.withLock { _ranOnMain.append(onMain) } }
        }

        let probe = Probe()
        let cache = WorktreeDrawingCache(diskCacheDirectory: nil) { raw in
            probe.record(Thread.isMainThread)
            guard let source = CGImageSourceCreateWithData(raw as CFData, nil) else { return nil }
            return PNGThumbnail.encode(source: source, maxPixelSize: WorktreeDrawingCache.maxPixelSize)
        }

        let data = try png(side: 8)
        #expect(cache.needsLoad(revision: "remote:1"))
        await cache.loadFetched(revision: "remote:1") { .remotePNG(data) }
        #expect(probe.ranOnMain == [false])
        #expect(!cache.needsLoad(revision: "remote:1"))
        #expect(cache.images["remote:1"] != nil)

        // Locally rendered SVG PNG must bypass ImageIO decode/re-encode completely.
        #expect(cache.needsLoad(revision: "local:1"))
        await cache.loadFetched(revision: "local:1") { .locallyRenderedPNG(data) }
        #expect(probe.ranOnMain.count == 1)
        #expect(!cache.needsLoad(revision: "local:1"))
        #expect(cache.images["local:1"] == data)
    }
}
#endif
