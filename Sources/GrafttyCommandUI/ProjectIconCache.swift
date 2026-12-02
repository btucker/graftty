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

    public init() {}

    public func icon(for project: SidebarProject) -> Data? { icons[Key(project)] }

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

    /// Drops what the cache holds for projects outside `projects`, every
    /// project the hosts report, so images don't accumulate (IOS-4.75).
    public func retain(_ projects: [SidebarProject]) {
        let keys = Set(projects.map(Key.init))
        icons = icons.filter { keys.contains($0.key) }
        expectedRevisions = expectedRevisions.filter { keys.contains($0.key) }
        resolvedRevisions = resolvedRevisions.filter { keys.contains($0.key) }
        requests = requests.filter { keys.contains($0.key) }
    }

    public func load(for project: SidebarProject, fetch: () async -> Data?) async {
        let key = Key(project)
        guard let revision = project.iconRevision, expectedRevisions[key] == revision,
              resolvedRevisions[key] != revision, requests[key] == nil else { return }
        let token = UUID()
        requests[key] = token
        defer { if requests[key] == token { requests[key] = nil } }
        let data = await fetch()
        guard !Task.isCancelled, requests[key] == token,
              expectedRevisions[key] == revision, let data,
              let thumbnail = PNGThumbnail.projectIcon(data, revision: revision) else { return }
        icons[key] = thumbnail
        resolvedRevisions[key] = revision
    }
}
