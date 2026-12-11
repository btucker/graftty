import Foundation
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

@MainActor
struct ProjectIconCacheTests {
    @Test("Two hosts' projects that share an identifier keep separate images")
    func hostsSharingAProjectIDKeepSeparateImages() async throws {
        let first = try png(gray: 40), second = try png(gray: 200)
        func project(_ data: Data, owner: String) -> SidebarProject {
            SidebarProject(id: "/repo", repositoryID: "/repo", name: "repo",
                owner: WorktreeOrigin(deviceID: RemoteDeviceID(value: owner), deviceLabel: owner, relayDepth: 0),
                iconRevision: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        }
        let a = project(first, owner: "a"), b = project(second, owner: "b")
        let cache = ProjectIconCache()
        cache.reconcile([a, b])
        await cache.load(for: a) { first }
        await cache.load(for: b) { second }
        let imageA = try #require(cache.icon(for: a))
        let imageB = try #require(cache.icon(for: b))
        #expect(imageA != imageB)
        // Reconciling only one host's projects leaves the other's image alone.
        cache.reconcile([a])
        #expect(cache.icon(for: b) == imageB)

        var offline = b
        offline.isAvailable = false
        offline.iconRevision = nil
        let keepB: Set<ProjectIconCache.Key> = [.init(b)]
        cache.reconcile([offline], retainingOnly: keepB)
        #expect(cache.icon(for: a) == nil)
        #expect(cache.icon(for: offline) == imageB)

        cache.reconcile([a, b])
        await cache.load(for: a) {
            cache.reconcile([offline], retainingOnly: keepB)
            return first
        }
        #expect(cache.icon(for: a) == nil)
        #expect(cache.icon(for: b) == imageB)
        cache.reconcile([], retainingOnly: [])
        #expect(cache.icons.isEmpty)
    }

    @Test("@spec IOS-4.75: When answering hosts stop reporting a project or a worktree drawing, the application shall drop its cached image, so images do not accumulate over a long session.")
    func unreportedImagesAreDropped() async throws {
        let data = try png(gray: 90)
        let revision = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        func project(_ id: String) -> SidebarProject {
            SidebarProject(id: id, repositoryID: id, name: id,
                owner: WorktreeOrigin(deviceID: RemoteDeviceID(value: "host"), deviceLabel: "host", relayDepth: 0),
                iconRevision: revision)
        }
        let kept = project("/kept"), gone = project("/gone")
        let icons = ProjectIconCache()
        icons.reconcile([kept, gone])
        await icons.load(for: kept) { data }
        await icons.load(for: gone) { data }
        // A host that isn't answering may still have the project.
        icons.retain([kept], reportedBy: [])
        #expect(icons.icon(for: gone) != nil)
        icons.retain([kept], reportedBy: [RemoteDeviceID(value: "host")])
        #expect(icons.icon(for: kept) != nil)
        #expect(icons.icon(for: gone) == nil)
        // A project reported again loads its image again.
        icons.reconcile([kept, gone])
        await icons.load(for: gone) { data }
        #expect(icons.icon(for: gone) != nil)

        let drawings = WorktreeDrawingCache()
        await drawings.load(revision: "kept:1") { data }
        await drawings.load(revision: "gone:1") { data }
        drawings.retain(revisions: ["kept:1"])
        #expect(drawings.images.keys.sorted() == ["kept:1"])
    }

    private func png(gray: UInt8) throws -> Data {
        let pixels = [UInt8](repeating: gray, count: 4 * 4 * 4)
        let provider = try #require(CGDataProvider(data: Data(pixels) as CFData))
        let image = try #require(CGImage(width: 4, height: 4, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: 16, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let bytes = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return bytes as Data
    }

    @Test("@spec REMOTE-22.19: When a headless host sends a bounded source image, the application shall verify its revision and cache a thumbnail no larger than 64 pixels while rejecting invalid or oversized images.")
    func sourceImagesBecomeThumbnails() async throws {
        // Valid large PNG with an uncompressed ancillary payload to exceed the old 64 KiB wire limit.
        let pixels = [UInt8](repeating: 128, count: 128 * 128 * 4)
        let provider = try #require(CGDataProvider(data: Data(pixels) as CFData))
        let image = try #require(CGImage(width: 128, height: 128, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: 512, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let bytes = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGDescription: String(repeating: "a", count: 70000)]] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        let data = bytes as Data
        #expect(data.count > 65536)
        let cache = ProjectIconCache()
        func project(_ data: Data) -> SidebarProject {
            SidebarProject(id: "project", repositoryID: "/project", name: "Project", owner: nil,
                iconRevision: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        }
        let valid = project(data)
        cache.reconcile([valid])
        await cache.load(for: valid) { Data("wrong revision".utf8) }
        #expect(cache.icon(for: valid) == nil)
        await cache.load(for: valid) { data }
        let thumbnail = try #require(cache.icon(for: valid))
        #expect(thumbnail.count <= 65536)
        let source = try #require(CGImageSourceCreateWithData(thumbnail as CFData, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(decoded.width == 64 && decoded.height == 64)
        for invalid in [Data("not an image".utf8), Data(repeating: 0, count: 2 * 1024 * 1024 + 1)] {
            let item = project(invalid)
            cache.reconcile([item])
            await cache.load(for: item) { invalid }
            #expect(cache.icon(for: item) == nil)
        }
    }

    @Test("@spec PERF-1.74: When ProjectIconCache processes a fetched icon, the application shall verify its SHA-256 revision and encode its thumbnail off @MainActor and report needsLoad as false once resolved.")
    func iconProcessingRunsOffMainActorAndPreFiltersCachedRevisions() async throws {
        let data = try png(gray: 75)
        let revision = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let project = SidebarProject(
            id: "/repo", repositoryID: "/repo", name: "Repo",
            owner: WorktreeOrigin(deviceID: RemoteDeviceID(value: "host"), deviceLabel: "host", relayDepth: 0),
            iconRevision: revision
        )

        final class Probe: @unchecked Sendable {
            private let lock = NSLock()
            private var _ranOnMain: [Bool] = []
            var ranOnMain: [Bool] { lock.withLock { _ranOnMain } }
            func record(_ onMain: Bool) { lock.withLock { _ranOnMain.append(onMain) } }
        }

        let probe = Probe()
        let cache = ProjectIconCache(diskCacheDirectory: nil) { raw, rev in
            probe.record(Thread.isMainThread)
            return PNGThumbnail.projectIcon(raw, revision: rev)
        }
        cache.reconcile([project])
        #expect(cache.needsLoad(for: project))
        #expect(cache.cachedIcon(forKey: .init(project), revision: revision) == nil)

        await cache.load(for: project) { data }
        #expect(probe.ranOnMain == [false])
        #expect(!cache.needsLoad(for: project))
        #expect(cache.cachedIcon(forKey: .init(project), revision: revision) != nil)
        #expect(cache.cachedIcon(forKey: .init(project), revision: "different-revision") == nil)
    }
}
