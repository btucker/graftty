import Foundation
import Observation
import GrafttyProtocol

/// Revision checks and request tokens protect icon updates on Mac and mobile.
/// Images are keyed by the owning host as well as the project: a headless
/// host's project identifiers are repository paths, which another host may reuse.
@Observable @MainActor
public final class ProjectIconCache {
    public struct Key: Hashable, Sendable {
        let owner: String?
        let projectID: String

        public init(projectID: String, owner: RemoteDeviceID?) {
            self.projectID = projectID
            self.owner = owner?.value
        }
        public init(_ project: SidebarProject) { self.init(projectID: project.id, owner: project.owner?.deviceID) }
        /// A row's project lives on the host that reported the row.
        public init(_ row: WorktreePanes) {
            self.init(projectID: SidebarProjection.projectID(row), owner: row.origin?.deviceID)
        }
    }

    public private(set) var icons: [Key: Data] = [:]
    private var expectedRevisions: [Key: String] = [:]
    private var resolvedRevisions: [Key: String] = [:]
    private var requests: [Key: UUID] = [:]
    private let diskCache: DiskRevisionCache?
    private let processIcon: @Sendable (Data, String) -> Data?

    public convenience init(diskCacheDirectory: URL? = nil) {
        self.init(diskCacheDirectory: diskCacheDirectory, processIcon: { PNGThumbnail.projectIcon($0, revision: $1) })
    }

    init(diskCacheDirectory: URL? = nil, processIcon: @escaping @Sendable (Data, String) -> Data?) {
        self.diskCache = diskCacheDirectory.map { DiskRevisionCache(directory: $0, maxEntryBytes: 128 * 1024) }
        self.processIcon = processIcon
    }

    public func icon(for project: SidebarProject) -> Data? { icons[Key(project)] }

    /// Returns the cached icon thumbnail only if it was resolved for `revision`.
    public func cachedIcon(forKey key: Key, revision: String) -> Data? {
        guard resolvedRevisions[key] == revision else { return nil }
        return icons[key]
    }

    /// True when `project` has an expected revision that is neither already
    /// resolved nor currently in flight. Callers check this before spawning
    /// `Task` / `TaskGroup` work on every feed delta.
    public func needsLoad(for project: SidebarProject) -> Bool {
        let key = Key(project)
        guard let revision = project.iconRevision else { return false }
        return expectedRevisions[key] == revision
            && resolvedRevisions[key] != revision
            && requests[key] == nil
    }

    public func reconcile(_ projects: [SidebarProject], retainingOnly keys: Set<Key>? = nil) {
        if let keys {
            for key in expectedRevisions.keys where !keys.contains(key) {
                expectedRevisions[key] = nil
                requests[key] = nil
                resolvedRevisions[key] = nil
                if icons[key] != nil { icons[key] = nil }
            }
        }
        for project in projects where project.isAvailable {
            let key = Key(project)
            if expectedRevisions[key] != project.iconRevision {
                expectedRevisions[key] = project.iconRevision
                requests[key] = nil
                icons[key] = nil
                resolvedRevisions[key] = nil
            }
        }
    }

    /// Drops what the cache holds for projects that `owners`, hosts
    /// answering now, no longer report among `projects`, so images don't
    /// accumulate (IOS-4.75). A host not answering keeps its images.
    public func retain(_ projects: [SidebarProject], reportedBy owners: Set<RemoteDeviceID>) {
        let keys = Set(projects.map(Key.init)), owners = Set(owners.map(\.value))
        func keeps(_ key: Key) -> Bool { keys.contains(key) || !owners.contains(key.owner ?? "") }
        if icons.keys.contains(where: { !keeps($0) }) { icons = icons.filter { keeps($0.key) } }
        expectedRevisions = expectedRevisions.filter { keeps($0.key) }
        resolvedRevisions = resolvedRevisions.filter { keeps($0.key) }
        requests = requests.filter { keeps($0.key) }
    }

    public func load(for project: SidebarProject, fetch: () async -> Data?) async {
        let key = Key(project)
        guard let revision = project.iconRevision, expectedRevisions[key] == revision,
              resolvedRevisions[key] != revision, requests[key] == nil else { return }
        let token = UUID()
        requests[key] = token
        defer { if requests[key] == token { requests[key] = nil } }
        if let diskCache {
            let cached = await Task.detached(priority: .utility) { diskCache.read(revision: revision) }.value
            if let cached, !Task.isCancelled, requests[key] == token, expectedRevisions[key] == revision {
                icons[key] = cached
                resolvedRevisions[key] = revision
                return
            }
            guard !Task.isCancelled, requests[key] == token, expectedRevisions[key] == revision else { return }
        }
        let data = await fetch()
        guard !Task.isCancelled, requests[key] == token,
              expectedRevisions[key] == revision, let data else { return }
        let processIcon = self.processIcon
        let thumbnail = await Task.detached(priority: .utility) {
            processIcon(data, revision)
        }.value
        guard !Task.isCancelled, requests[key] == token,
              expectedRevisions[key] == revision, let thumbnail else { return }
        icons[key] = thumbnail
        resolvedRevisions[key] = revision
        if let diskCache {
            Task.detached(priority: .utility) { diskCache.write(thumbnail, revision: revision) }
        }
    }
}
