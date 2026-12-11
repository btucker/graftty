import Foundation
import GrafttyProtocol
import ImageIO
import Observation

/// @spec IOS-4.65
/// Rendered worktree drawings a client fetched from its hosts, keyed by
/// revision. A revision hashes the drawing and its hue, so it names one image
/// across hosts while the revision is retained.
@Observable @MainActor
public final class WorktreeDrawingCache {
    public enum FetchedDrawing: Sendable {
        /// Raw PNG received from a remote host; must be decoded and bounded to `maxPixelSize`.
        case remotePNG(Data)
        /// PNG already rendered locally at bounded 256px dimensions via `WorktreeDrawingLocalRenderer`.
        case locallyRenderedPNG(Data)
    }

    public nonisolated static let maxBytes = 262_144
    /// Hosts render drawings at 256 pixels; a larger image is re-encoded down.
    nonisolated static let maxPixelSize = 256
    public private(set) var images: [String: Data] = [:]
    private var loading = Set<String>()
    private var retainedRevisions: Set<String>?
    private let diskCache: DiskRevisionCache?
    private let encodeRemotePNG: @Sendable (Data) -> Data?

    public convenience init(diskCacheDirectory: URL? = nil) {
        self.init(diskCacheDirectory: diskCacheDirectory, encodeRemotePNG: { Self.defaultEncodeRemotePNG($0) })
    }

    init(diskCacheDirectory: URL? = nil, encodeRemotePNG: @escaping @Sendable (Data) -> Data?) {
        self.diskCache = diskCacheDirectory.map { DiskRevisionCache(directory: $0, maxEntryBytes: Self.maxBytes) }
        self.encodeRemotePNG = encodeRemotePNG
    }

    private nonisolated static func defaultEncodeRemotePNG(_ data: Data) -> Data? {
        guard data.count <= maxBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return PNGThumbnail.encode(source: source, maxPixelSize: maxPixelSize)
    }

    /// True when `revision` is retained, not yet cached in memory, and not currently loading.
    public func needsLoad(revision: String) -> Bool {
        retainedRevisions?.contains(revision) != false
            && images[revision] == nil
            && !loading.contains(revision)
    }

    /// Drops drawings none of `worktrees`, every row the hosts report, shows.
    public func retain(_ worktrees: [WorktreePanes]) {
        retain(revisions: Set(worktrees.compactMap {
            guard case .drawing(let revision, _) = $0.iconIdentity else { return nil }
            return revision
        }))
    }

    public func load(revision: String, fetch: () async -> Data?) async {
        await loadFetched(revision: revision) {
            await fetch().map(FetchedDrawing.remotePNG)
        }
    }

    public func loadFetched(revision: String, fetch: () async -> FetchedDrawing?) async {
        guard retainedRevisions?.contains(revision) != false, images[revision] == nil, loading.insert(revision).inserted else { return }
        defer { loading.remove(revision) }
        if let diskCache {
            let cached = await Task.detached(priority: .utility) { diskCache.read(revision: revision) }.value
            if let cached, !Task.isCancelled, retainedRevisions?.contains(revision) != false {
                images[revision] = cached
                return
            }
            guard !Task.isCancelled, retainedRevisions?.contains(revision) != false else { return }
        }
        guard let fetched = await fetch(), !Task.isCancelled, retainedRevisions?.contains(revision) != false else { return }
        let image: Data?
        switch fetched {
        case .locallyRenderedPNG(let data):
            // Locally-rendered SVGs are already bounded 256px PNGs; skip redundant ImageIO decode/re-encode.
            image = (!data.isEmpty && data.count <= Self.maxBytes) ? data : nil
        case .remotePNG(let data):
            guard !data.isEmpty, data.count <= Self.maxBytes else { return }
            // Re-encoding bounds the decoded bitmap, not just the wire payload — run off @MainActor.
            let encodeRemotePNG = self.encodeRemotePNG
            image = await Task.detached(priority: .utility) {
                encodeRemotePNG(data)
            }.value
        }
        guard !Task.isCancelled, retainedRevisions?.contains(revision) != false, let image else { return }
        images[revision] = image
        if let diskCache {
            Task.detached(priority: .utility) { diskCache.write(image, revision: revision) }
        }
    }

    public func retain(revisions: Set<String>) {
        guard retainedRevisions != revisions else { return }
        retainedRevisions = revisions
        for revision in images.keys where !revisions.contains(revision) { images[revision] = nil }
    }
}
