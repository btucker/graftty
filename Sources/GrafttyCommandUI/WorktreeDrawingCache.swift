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
    public nonisolated static let maxBytes = 262_144
    /// Hosts render drawings at 256 pixels; a larger image is re-encoded down.
    static let maxPixelSize = 256
    public private(set) var images: [String: Data] = [:]
    private var loading = Set<String>()
    private var retainedRevisions: Set<String>?
    private let diskCache: DiskRevisionCache?

    public init(diskCacheDirectory: URL? = nil) {
        self.diskCache = diskCacheDirectory.map { DiskRevisionCache(directory: $0, maxEntryBytes: Self.maxBytes) }
    }

    /// Drops drawings none of `worktrees`, every row the hosts report, shows.
    public func retain(_ worktrees: [WorktreePanes]) {
        retain(revisions: Set(worktrees.compactMap {
            guard case .drawing(let revision, _) = $0.iconIdentity else { return nil }
            return revision
        }))
    }

    public func load(revision: String, fetch: () async -> Data?) async {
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
        // Re-encoding bounds the decoded bitmap, not just the wire payload.
        guard let data = await fetch(), !Task.isCancelled, retainedRevisions?.contains(revision) != false,
              data.count <= Self.maxBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = PNGThumbnail.encode(source: source, maxPixelSize: Self.maxPixelSize) else { return }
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
