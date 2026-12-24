import AppKit
import Combine
import Foundation
import Observation
import SwiftUI
import GrafttyKit
import GrafttyProtocol
import GrafttyCommandUI

@MainActor
final class SidebarHostController: ObservableObject {
    /// Fine-grained `@Observable` state for window headers so `MainWindow` does
    /// not subscribe to `SidebarHostController.objectWillChange` on every
    /// `hostDataRevision` increment from remote deltas.
    @Observable @MainActor
    final class HeaderState {
        var multiHostOriginKeys: Set<String> = []
        var icons: [String: Data] = [:]
        var drawings: [String: Data] = [:]
        var cloudAgents: [WorktreePanes] = []
    }

    static let shared = SidebarHostController()
    let headerState = HeaderState()
    private var originKeysChecked: [String: Date] = [:]
    /// Origins whose project lives on more than one host right now.
    @Published var multiHostOriginKeys: Set<String> = [] {
        didSet {
            if headerState.multiHostOriginKeys != multiHostOriginKeys {
                headerState.multiHostOriginKeys = multiHostOriginKeys
            }
        }
    }
    /// The app's projects and other hosts' rows, refreshed once for every
    /// window by `refreshHostData`. A window with a collapsed sidebar still
    /// needs them for its breadcrumb and header.
    @Published private(set) var projects: [SidebarProject] = []
    private(set) var remoteSidebar = RemoteSidebar()
    /// Cloud agents, listed beside `projects` but owned by no host.
    @Published private(set) var cloudAgents = CloudAgentSidebarInputs()
    private weak var cloudAgentStore: CloudAgentStore?
    private var cloudAgentChanges: AnyCancellable?
    /// The initial snapshot and later changes to window navigation inputs.
    private(set) var navigationLocalRows: [WorktreePanes] = []
    private var sleepingSnapshot = RemoteMacsModel.SleepingSnapshot()
    private var navigationProjects: [SidebarProject] = []
    private var remoteImageTask: Task<Void, Never>?
    private var remoteImageRefreshPending = false
    private weak var latestRemoteImageModel: RemoteMacsModel?
    let localMetadata = SidebarLocalWorktreeMetadataCache()
    let localRowCache = SidebarLocalWorktreeRowCache()
    private struct LocalInputs: Equatable {
        let repos: [RepoEntry]
        let titles: [PaneSlotID: String]
        let liveness: [String: AgentLiveness]
        let prs: [String: PRInfo]
        let branches: [String: RemoteBranchSnapshot]
    }

    private let localProjection = SidebarProjectionCache<LocalInputs, [WorktreePanes]>()

    func localRows(state: AppState, titles: [PaneSlotID: String], liveness: [String: AgentLiveness],
                   prs: [String: PRInfo], branches: [String: RemoteBranchSnapshot]) -> [WorktreePanes] {
        localProjection.value(for: LocalInputs(repos: state.repos, titles: titles, liveness: liveness, prs: prs, branches: branches)) {
            sidebarLocalWorktrees(state: state, owner: owner, titles: titles, liveness: liveness,
                prBadges: prs.mapValues { PRBadge(from: $0) }, metadataCache: localMetadata, rowCache: localRowCache,
                defaultBranch: { branches[$0.path]?.defaultBranch ?? $0.defaultBranchHint })
        }
    }

    @Published private(set) var hostDataRevision = 0

    func followCloudAgents(_ store: CloudAgentStore) {
        cloudAgentStore = store
        // The store announces a change before making it.
        cloudAgentChanges = store.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.refreshCloudAgents(), self.hostDataRevision > 0 else { return }
                self.hostDataRevision += 1
            }
        }
        refreshCloudAgents()
    }

    @discardableResult
    private func refreshCloudAgents() -> Bool {
        guard let next = cloudAgentStore?.sidebarInputs(knownOrigins: Set(projects.compactMap(\.originKey))), next != cloudAgents else { return false }
        cloudAgents = next
        if headerState.cloudAgents != next.rows { headerState.cloudAgents = next.rows }
        return true
    }

    struct RemoteSidebar: Equatable {
        var projects: [SidebarProject] = []
        var worktrees: [WorktreePanes] = []
        var authoritativeOwnerIDs: Set<RemoteDeviceID> = []
    }

    /// Refreshes the host-derived sidebar data every window shows: origin
    /// keys, other hosts' projects and rows, the saved project order, and
    /// remote icons and drawings. The app runs this once per state change.
    func refreshHostData(state: Binding<AppState>, remoteMacsModel: RemoteMacsModel,
                         localRows: (() -> [WorktreePanes])? = nil) async {
        // Git can hang, and this loop is what keeps the sidebar current. The
        // result arrives as a state change, which runs this again.
        Task { await refreshOriginKeys(state: state) }
        var remote = await remoteMacsModel.sidebarRelaySnapshot(includeRelayed: true)
        remote.projects.removeAll { $0.owner?.deviceID == owner.deviceID }
        remote.worktrees.removeAll { $0.origin?.deviceID == owner.deviceID }
        let snapshot = snapshot(state: state, owner: owner, remote: remote.projects,
            authoritativeRemoteOwners: remote.authoritativeOwnerIDs,
            savedRemoteOwners: Set(remoteMacsModel.savedRemoteMacs.map(\.id)).union(remote.projects.compactMap { $0.owner?.deviceID }))
        if projects != snapshot.projects { projects = snapshot.projects }
        let cloudAgentsChanged = refreshCloudAgents()
        let next = RemoteSidebar(projects: remote.projects, worktrees: remote.worktrees,
                                 authoritativeOwnerIDs: remote.authoritativeOwnerIDs)
        let remoteNavigationChanged = !Self.remoteSidebarsEqualIgnoringPaneTitles(remoteSidebar, next)
        remoteSidebar = next
        let rows = localRows?() ?? sidebarLocalWorktrees(state: state.wrappedValue, owner: owner, titles: [:], liveness: [:],
                                                         metadataCache: localMetadata, rowCache: localRowCache)
        let localNavigationChanged = !Self.worktreesEqualIgnoringPaneTitles(navigationLocalRows, rows)
        navigationLocalRows = rows
        let sleeping = remoteMacsModel.sleepingSnapshot()
        if hostDataRevision == 0 || navigationProjects != snapshot.projects || remoteNavigationChanged
            || localNavigationChanged || cloudAgentsChanged || sleepingSnapshot != sleeping {
            navigationProjects = snapshot.projects
            sleepingSnapshot = sleeping
            hostDataRevision += 1
        }
        let localRevisions = Set(state.wrappedValue.repos.flatMap { $0.worktrees.compactMap { $0.drawing?.revision } })
        requestedDrawings.formIntersection(localRevisions)
        if drawings.keys.contains(where: { !localRevisions.contains($0) }) {
            drawings = drawings.filter { localRevisions.contains($0.key) }
        }
        let retainedProjects = Set(remote.projects.map(ProjectIconCache.Key.init))
            .union(snapshot.projects.lazy.filter { !$0.isAvailable }.map(ProjectIconCache.Key.init))
        remoteIconCache.reconcile(remote.projects, retainingOnly: retainedProjects)
        // The sidebar also shows a sleeping host's saved rows and the last rows
        // of a host whose feed is recovering; their drawings can't be refetched now.
        let recovering = remoteMacsModel.worktreePanesByRemote.values.flatMap { $0 }
        let retained = (remote.worktrees + sleeping.rows + recovering).compactMap { row -> String? in
            if case .drawing(let revision, _) = row.iconIdentity { return revision }
            return nil
        }
        remoteDrawingCache.retain(revisions: Set(retained))
        scheduleRemoteImageLoad(remoteMacsModel: remoteMacsModel)
    }

    private func scheduleRemoteImageLoad(remoteMacsModel: RemoteMacsModel) {
        latestRemoteImageModel = remoteMacsModel
        let (initialProjects, initialWorktrees) = pendingRemoteImages()
        guard !initialProjects.isEmpty || !initialWorktrees.isEmpty else { return }
        if remoteImageTask != nil {
            remoteImageRefreshPending = true
            return
        }
        remoteImageTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.remoteImageTask = nil
                self.latestRemoteImageModel = nil
            }
            while !Task.isCancelled {
                self.remoteImageRefreshPending = false
                let model = self.latestRemoteImageModel ?? remoteMacsModel
                let (projectsToLoad, worktreesToLoad) = self.pendingRemoteImages()
                if projectsToLoad.isEmpty && worktreesToLoad.isEmpty { break }
                async let iconsLoad: Void = self.loadRemoteProjectIcons(projectsToLoad, remoteMacsModel: model)
                async let drawingsLoad: Void = self.loadRemoteDrawings(worktreesToLoad) {
                    await model.sendRelayedWorktreeManagement($0)
                }
                _ = await (iconsLoad, drawingsLoad)
                if !self.remoteImageRefreshPending { break }
            }
        }
    }

    private func pendingRemoteImages() -> (projects: [SidebarProject], worktrees: [WorktreePanes]) {
        let projects = remoteSidebar.projects.filter {
            $0.isAvailable && remoteIconCache.needsLoad(for: $0)
        }
        let availableProjects = Set(remoteSidebar.projects.lazy.filter(\.isAvailable).map(ProjectIconCache.Key.init))
        var seenRevisions: Set<String> = []
        let worktrees = remoteSidebar.worktrees.filter { worktree in
            guard case .drawing(let revision, _) = worktree.iconIdentity,
                  availableProjects.contains(ProjectIconCache.Key(worktree)),
                  remoteDrawingCache.needsLoad(revision: revision),
                  seenRevisions.insert(revision).inserted else { return false }
            return true
        }
        return (projects, worktrees)
    }

    private func loadRemoteProjectIcons(_ projects: [SidebarProject], remoteMacsModel: RemoteMacsModel) async {
        guard !projects.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            var iterator = projects.makeIterator()
            for _ in 0..<4 {
                guard let project = iterator.next(), let revision = project.iconRevision else { break }
                group.addTask { @MainActor in
                    await self.remoteIconCache.load(for: project) {
                        if case .icon(let data) = await remoteMacsModel.sendRelayedWorktreeManagement(
                            .projectIcon(repositoryID: project.repositoryID, revision: revision)) { return data }
                        return nil
                    }
                }
            }
            while await group.next() != nil {
                guard !Task.isCancelled else { group.cancelAll(); return }
                guard let project = iterator.next(), let revision = project.iconRevision else { continue }
                group.addTask { @MainActor in
                    await self.remoteIconCache.load(for: project) {
                        if case .icon(let data) = await remoteMacsModel.sendRelayedWorktreeManagement(
                            .projectIcon(repositoryID: project.repositoryID, revision: revision)) { return data }
                        return nil
                    }
                }
            }
        }
    }

    /// An older host's project move keeps this device's order.
    func showLocallyOrderedProjects(_ projects: [SidebarProject]) {
        if self.projects != projects { self.projects = projects }
    }

    /// One tracker for every window, so each repair goes out once however
    /// many sidebars report it.
    private var rankRepairs = ProjectRankRepairTracker()

    func dueRankRepairs(_ repairs: [(member: SidebarProject, rank: String, changedAt: Double)])
        -> [(member: SidebarProject, rank: String, changedAt: Double)] {
        rankRepairs.due(repairs)
    }
    /// The process-wide origin of local projects (also `GrafttyApp`'s
    /// `localWorktreeOrigin`). It must exist synchronously, so it is the one
    /// caller that still falls back to a non-persisted ID; remote identity
    /// (pairing, signaling, Bonjour) surfaces store errors instead (REMOTE-1.14).
    let owner = WorktreeOrigin(
        deviceID: SidebarHostController.ownerDeviceIDWithNonPersistedFallback(),
        deviceLabel: AppServices.localHostDisplayName(),
        relayDepth: 0
    )

    private static func ownerDeviceIDWithNonPersistedFallback() -> RemoteDeviceID {
        do {
            return try AppServices.localRemoteDeviceID()
        } catch {
            NSLog(
                "[Graftty] local project origin is using a non-persisted device ID because the host device-ID store failed: %@",
                String(describing: error)
            )
            return RemoteDeviceID.generate()
        }
    }
    private var iconsRevision: UInt64 = 0
    private var precomputedRevisions: [UUID: (data: Data, revision: String)] = [:]
    private var precomputedDominantHues: [UUID: (data: Data, hue: Double?)] = [:]
    @Published private(set) var icons: [String: Data] = [:] {
        didSet {
            var changed = false
            // Drawing colors avoid the project icon's hue (LAYOUT-2.199).
            for key in Set(icons.keys).union(oldValue.keys) where icons[key] != oldValue[key] {
                changed = true
                guard let id = UUID(uuidString: key) else { continue }
                guard let image = icons[key] else {
                    precomputedDominantHues[id] = nil
                    ProjectHueRegistry.shared.set(nil, for: id)
                    continue
                }
                if let cached = precomputedDominantHues[id], cached.data == image {
                    ProjectHueRegistry.shared.set(cached.hue, for: id)
                } else {
                    Task { @MainActor [weak self] in
                        let hue = await Task.detached(priority: .utility) {
                            WorktreeDrawingRenderer.dominantHue(ofImage: image)
                        }.value
                        guard let self, self.icons[key] == image else { return }
                        ProjectHueRegistry.shared.set(hue, for: id)
                    }
                }
            }
            if changed {
                iconsRevision &+= 1
                headerState.icons = icons
            }
        }
    }
    /// Rendered worktree drawings by revision. A render takes milliseconds, so
    /// it runs off the main actor and rows show the emoji until it lands.
    @Published private(set) var drawings: [String: Data] = [:] {
        didSet {
            if headerState.drawings != drawings {
                headerState.drawings = drawings
            }
        }
    }
    private var requestedDrawings = Set<String>()

    func drawingData(for worktree: WorktreeEntry) -> Data? {
        guard let drawing = worktree.drawing, let hue = worktree.drawingHue else { return nil }
        if let data = headerState.drawings[drawing.revision] { return data }
        // A failed render stays requested, so view updates do not retry it.
        guard requestedDrawings.insert(drawing.revision).inserted else { return nil }
        Task {
            let data = await Task.detached(priority: .userInitiated) {
                WorktreeDrawingRenderer.png(for: drawing, hue: hue)
            }.value
            if let data, requestedDrawings.contains(drawing.revision) { drawings[drawing.revision] = data }
        }
        return nil
    }

    let remoteIconCache: ProjectIconCache
    var remoteIcons: [ProjectIconCache.Key: Data] { remoteIconCache.icons }
    let remoteDrawingCache: WorktreeDrawingCache

    func remoteDrawingData(for worktree: WorktreePanes) -> Data? {
        guard case .drawing(let revision, _) = worktree.iconIdentity else { return nil }
        return remoteDrawingCache.images[revision]
    }

    /// Call with live, relay-promoted rows so requests use the delivering host's route.
    /// Requests compact SVG + hue and renders locally on Mac, falling back to PNG
    /// for older hosts or if local rendering rejects an SVG.
    func loadRemoteDrawings(_ worktrees: [WorktreePanes],
                            send: @escaping @MainActor (WorktreeManagementRequest) async -> WorktreeManagementResponse?) async {
        var seenRevisions: Set<String> = []
        let pending = worktrees.compactMap { worktree -> (WorktreePanes, String)? in
            guard case .drawing(let revision, _) = worktree.iconIdentity,
                  remoteDrawingCache.needsLoad(revision: revision),
                  seenRevisions.insert(revision).inserted else { return nil }
            return (worktree, revision)
        }
        guard !pending.isEmpty else { return }
        @MainActor func fetchDrawing(worktree: WorktreePanes, revision: String) async -> WorktreeDrawingCache.FetchedDrawing? {
            let response = await send(.worktreeIcon(worktreeID: worktree.path, revision: revision, preferSVG: true))
            switch response {
            case .worktreeDrawing(let svg, let hue):
                if let png = await Task.detached(priority: .userInitiated, operation: {
                    WorktreeDrawingLocalRenderer.renderPNG(svg: svg, hue: hue, expectedRevision: revision)
                }).value {
                    return .locallyRenderedPNG(png)
                }
                if case .icon(let fallback?) = await send(.worktreeIcon(worktreeID: worktree.path, revision: revision, preferSVG: false)) {
                    return .remotePNG(fallback)
                }
                return nil
            case .icon(let data?):
                return .remotePNG(data)
            default:
                return nil
            }
        }
        await withTaskGroup(of: Void.self) { group in
            var iterator = pending.makeIterator()
            for _ in 0..<4 {
                guard let (worktree, revision) = iterator.next() else { break }
                group.addTask { @MainActor in
                    await self.remoteDrawingCache.loadFetched(revision: revision) {
                        await fetchDrawing(worktree: worktree, revision: revision)
                    }
                }
            }
            while await group.next() != nil {
                guard !Task.isCancelled else { group.cancelAll(); return }
                guard let (worktree, revision) = iterator.next() else { continue }
                group.addTask { @MainActor in
                    await self.remoteDrawingCache.loadFetched(revision: revision) {
                        await fetchDrawing(worktree: worktree, revision: revision)
                    }
                }
            }
        }
    }

    private var resolvedSignatures: [UUID: IconSignature] = [:]
    private struct IconMetadata {
        let data: Data
        let revision: String
        let accentHex: String?
    }
    private var iconMetadata: [UUID: IconMetadata] = [:]
    private let resolveAccent: (Data) -> String?

    init(
        resolveAccent: @escaping (Data) -> String? = ProjectIconDiscovery.accentHex,
        iconCacheDirectory: URL? = DiskRevisionCache.defaultIconsDirectory,
        drawingCacheDirectory: URL? = DiskRevisionCache.defaultDrawingsDirectory
    ) {
        self.resolveAccent = resolveAccent
        self.remoteIconCache = ProjectIconCache(diskCacheDirectory: iconCacheDirectory)
        self.remoteDrawingCache = WorktreeDrawingCache(diskCacheDirectory: drawingCacheDirectory)
    }

    private var checked: [UUID: Date] = [:]
    private struct IconSignature: Equatable { var path: String; var iconOverride: ProjectIconOverride? }
    private var signatures: [UUID: IconSignature] = [:]
    private var loading: [UUID: (signature: IconSignature, token: UUID)] = [:]

    private var iconWatchers: [UUID: (token: UUID, source: DispatchSourceFileSystemObject)] = [:]

    func refreshIcons(_ repos: [RepoEntry], force: Bool = false) {
        let ids = Set(repos.map(\.id))
        for id in signatures.keys where !ids.contains(id) {
            iconWatchers.removeValue(forKey: id)?.source.cancel()
            signatures[id] = nil
            resolvedSignatures[id] = nil
            loading[id] = nil
            checked[id] = nil
            iconMetadata[id] = nil
            precomputedRevisions[id] = nil
            precomputedDominantHues[id] = nil
            if icons[id.uuidString] != nil { icons[id.uuidString] = nil }
        }
        for repo in repos {
            refreshIcon(repo.id, signature: .init(path: repo.path, iconOverride: repo.iconOverride), force: force)
        }
    }

    private func refreshIcon(_ id: UUID, signature: IconSignature, force: Bool) {
        let previous = signatures[id]
        if signature.iconOverride != nil, previous == signature, resolvedSignatures[id] == signature { return }
        guard force || previous != signature
            || Date().timeIntervalSince(checked[id] ?? .distantPast) > 300 else { return }
        signatures[id] = signature
        let key = id.uuidString
        if previous != signature {
            loading[id] = nil
            resolvedSignatures[id] = nil
            precomputedRevisions[id] = nil
            precomputedDominantHues[id] = nil
            iconWatchers.removeValue(forKey: id)?.source.cancel()
            if icons[key] != nil { icons[key] = nil }
        }
        switch signature.iconOverride {
        case .initials:
            if icons[key] != nil { icons[key] = nil }
            checked[id] = Date()
            resolvedSignatures[id] = signature
        case .image(let data):
            guard loading[id]?.signature != signature else { return }
            let token = UUID()
            loading[id] = (signature, token)
            Task { [weak self] in
                let prepared = await Task.detached(priority: .utility) { () -> (Data, String, Double?)? in
                    guard let image = ProjectIconDiscovery.thumbnail(data) else { return nil }
                    let revision = ProjectIconDiscovery.revision(image)
                    let hue = WorktreeDrawingRenderer.dominantHue(ofImage: image)
                    return (image, revision, hue)
                }.value
                guard let self, self.loading[id]?.token == token, self.signatures[id] == signature else { return }
                self.loading[id] = nil
                if let (image, revision, hue) = prepared {
                    self.precomputedRevisions[id] = (image, revision)
                    self.precomputedDominantHues[id] = (image, hue)
                    if self.icons[key] != image { self.icons[key] = image }
                } else {
                    self.precomputedRevisions[id] = nil
                    self.precomputedDominantHues[id] = nil
                    if self.icons[key] != nil { self.icons[key] = nil }
                }
                self.checked[id] = Date()
                self.resolvedSignatures[id] = signature
            }
        case nil:
            guard loading[id]?.signature != signature else { return }
            let token = UUID()
            loading[id] = (signature, token)
            Task { [weak self] in
                let (image, revision, hue, file) = await Task.detached(priority: .utility) { () -> (Data?, String?, Double?, FileHandle?) in
                    guard let icon = ProjectIconDiscovery.discoverIcon(at: URL(fileURLWithPath: signature.path)) else { return (nil, nil, nil, nil) }
                    let fd = open(icon.url.path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW)
                    let revision = ProjectIconDiscovery.revision(icon.data)
                    let hue = WorktreeDrawingRenderer.dominantHue(ofImage: icon.data)
                    return (icon.data, revision, hue, fd >= 0 ? FileHandle(fileDescriptor: fd, closeOnDealloc: true) : nil)
                }.value
                guard let self, self.loading[id]?.token == token, self.signatures[id] == signature else { return }
                self.loading[id] = nil
                self.watch(file, id: id, token: token)
                if let image, let revision {
                    self.precomputedRevisions[id] = (image, revision)
                    self.precomputedDominantHues[id] = (image, hue)
                } else {
                    self.precomputedRevisions[id] = nil
                    self.precomputedDominantHues[id] = nil
                }
                if self.icons[key] != image { self.icons[key] = image }
                self.checked[id] = Date()
                self.resolvedSignatures[id] = signature
            }
        }
    }

    private func watch(_ file: FileHandle?, id: UUID, token: UUID) {
        iconWatchers.removeValue(forKey: id)?.source.cancel()
        guard let file else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: file.fileDescriptor,
            eventMask: [.write, .delete, .rename, .revoke], queue: .main)
        source.setCancelHandler { try? file.close() }
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.iconWatchers[id]?.token == token, let signature = self.signatures[id] else { return }
                self.refreshIcon(id, signature: signature, force: true)
            }
        }
        iconWatchers[id] = (token, source)
        source.activate()
    }

    func localProjects(_ repos: [RepoEntry], owner: WorktreeOrigin) -> [SidebarProject] {
        refreshIcons(repos)
        return repos.map { project(for: $0, owner: owner) }
    }

    func hasResolvedIcon(for repo: RepoEntry) -> Bool {
        resolvedSignatures[repo.id] == IconSignature(path: repo.path, iconOverride: repo.iconOverride)
    }

    func iconData(for repo: RepoEntry) -> Data? {
        // Read `headerState.icons` before the non-observable signature check so
        // SwiftUI Observation registers a dependency even when called before `refreshIcons`.
        let data = headerState.icons[repo.id.uuidString]
        let signature = IconSignature(path: repo.path, iconOverride: repo.iconOverride)
        guard signatures[repo.id] == signature else { return nil }
        return data
    }

    func project(for repo: RepoEntry, owner: WorktreeOrigin) -> SidebarProject {
        let data = iconData(for: repo)
        let metadata: IconMetadata?
        if let data {
            if let cached = iconMetadata[repo.id], cached.data == data { metadata = cached }
            else {
                let revision: String
                if let precomputed = precomputedRevisions[repo.id], precomputed.data == data {
                    revision = precomputed.revision
                } else {
                    revision = ProjectIconDiscovery.revision(data)
                }
                let resolved = IconMetadata(data: data, revision: revision,
                                            accentHex: resolveAccent(data))
                iconMetadata[repo.id] = resolved
                metadata = resolved
            }
        } else {
            iconMetadata[repo.id] = nil
            metadata = nil
        }
        let initials: String?
        if case .initials(let value) = repo.iconOverride { initials = value } else { initials = nil }
        return SidebarProject(id: "\(owner.deviceID.value):\(repo.id.uuidString)", repositoryID: repo.path,
            name: repo.displayName, owner: owner, iconRevision: metadata?.revision,
            initials: initials, accentHex: metadata?.accentHex, supportsWorktreeEditing: repo.isGitTracked, worktreeOrderMode: repo.isGitTracked ? repo.worktreeOrderMode : nil,
            originKey: repo.originKey, rank: repo.projectRank, rankChangedAt: repo.projectRankChangedAt)
    }

    private struct SnapshotCacheKey: Equatable {
        let persistenceRevision: UUID
        let owner: WorktreeOrigin
        let remote: [SidebarProject]
        let authoritativeRemoteOwners: Set<RemoteDeviceID>
        let savedRemoteOwners: Set<RemoteDeviceID>?
        let iconsRevision: UInt64
    }
    private static let maxCachedSnapshots = 4
    private var cachedSnapshots: [(key: SnapshotCacheKey, snapshot: SidebarSnapshot)] = []

    /// Inout access to a SwiftUI binding writes back even when the snapshot
    /// didn't mutate its value. Poll using a copy and publish actual changes.
    func snapshot(state: Binding<AppState>, owner: WorktreeOrigin, remote: [SidebarProject],
                  authoritativeRemoteOwners: Set<RemoteDeviceID> = [],
                  savedRemoteOwners: Set<RemoteDeviceID>? = nil) -> SidebarSnapshot {
        let previous = state.wrappedValue
        refreshIcons(previous.repos)
        let key = SnapshotCacheKey(
            persistenceRevision: previous.persistenceRevision,
            owner: owner,
            remote: remote,
            authoritativeRemoteOwners: authoritativeRemoteOwners,
            savedRemoteOwners: savedRemoteOwners,
            iconsRevision: iconsRevision
        )
        if let index = cachedSnapshots.firstIndex(where: { $0.key == key }) {
            let entry = cachedSnapshots.remove(at: index)
            cachedSnapshots.append(entry)
            return entry.snapshot
        }
        var next = previous
        let result = snapshot(state: &next, owner: owner, remote: remote,
            authoritativeRemoteOwners: authoritativeRemoteOwners, savedRemoteOwners: savedRemoteOwners)
        if next != previous { state.wrappedValue = next }
        let finalRevision = state.wrappedValue.persistenceRevision
        if next.persistenceRevision == previous.persistenceRevision || finalRevision == next.persistenceRevision {
            let finalKey = SnapshotCacheKey(
                persistenceRevision: finalRevision,
                owner: owner,
                remote: remote,
                authoritativeRemoteOwners: authoritativeRemoteOwners,
                savedRemoteOwners: savedRemoteOwners,
                iconsRevision: iconsRevision
            )
            cachedSnapshots.removeAll { $0.key == finalKey }
            cachedSnapshots.append((finalKey, result))
            if cachedSnapshots.count > Self.maxCachedSnapshots {
                cachedSnapshots.removeFirst(cachedSnapshots.count - Self.maxCachedSnapshots)
            }
        }
        return result
    }

    func snapshot(state: inout AppState, owner: WorktreeOrigin, remote: [SidebarProject], authoritativeRemoteOwners: Set<RemoteDeviceID> = [], savedRemoteOwners: Set<RemoteDeviceID>? = nil) -> SidebarSnapshot {
        for index in state.repos.indices where !Self.isCanonicalWorktreeOrder(in: state.repos[index]) {
            state.repos[index].worktrees = SidebarHostNavigation.canonicalWorktrees(in: state.repos[index])
        }
        if Self.hasLegacyEmojis(in: state.repos) {
            SidebarHostNavigation.migrateLegacyEmojis(in: &state.repos)
        }
        var navigation = state.sidebarNavigation ?? .init()
        if Self.needsRankSeeding(in: state.repos) {
            let savedOrder = Dictionary(navigation.order.ids.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
            let projectOrder = state.repos.enumerated().sorted {
                let left = savedOrder["\(owner.deviceID.value):\($0.element.id.uuidString)"] ?? .max
                let right = savedOrder["\(owner.deviceID.value):\($1.element.id.uuidString)"] ?? .max
                return left == right ? $0.offset < $1.offset : left < right
            }.map(\.element.id)
            SidebarHostNavigation.seedRanks(in: &state.repos, projectOrder: projectOrder)
        }
        let local = localProjects(state.repos, owner: owner)
        let localIDs = Set(local.map(\.id))
        let remoteIDs = Set(remote.map(\.id))
        navigation.cachedProjects.removeAll { project in
            guard let device = project.owner?.deviceID else { return false }
            if device == owner.deviceID { return !localIDs.contains(project.id) }
            if let savedRemoteOwners, !savedRemoteOwners.contains(device) { return true }
            return authoritativeRemoteOwners.contains(device) && !remoteIDs.contains(project.id)
        }
        let knownIDs = Set(navigation.cachedProjects.map(\.id) + local.map(\.id) + remote.map(\.id))
        navigation.order.ids.removeAll { !knownIDs.contains($0) }
        let projects = navigation.reconcile(local + remote)
        if state.sidebarNavigation != navigation { state.sidebarNavigation = navigation }
        return .init(projects: projects)
    }

    private static func isCanonicalWorktreeOrder(in repo: RepoEntry) -> Bool {
        var maxBucket = 0
        var lastPinnedRank: String?
        for wt in repo.worktrees {
            let bucket: Int
            if wt.path == repo.path {
                bucket = 0
            } else if wt.isPinned {
                bucket = wt.pinnedRank != nil ? 1 : 2
            } else {
                bucket = wt.state == .stale ? 4 : 3
            }
            if bucket < maxBucket { return false }
            if bucket == 1, let rank = wt.pinnedRank {
                if let previous = lastPinnedRank, rank < previous { return false }
                lastPinnedRank = rank
            }
            maxBucket = bucket
        }
        return true
    }

    private static func hasLegacyEmojis(in repos: [RepoEntry]) -> Bool {
        repos.contains { $0.worktrees.contains { $0.emoji != nil && $0.emojiSource == nil } }
    }

    private static func needsRankSeeding(in repos: [RepoEntry]) -> Bool {
        repos.contains { repo in
            repo.projectRank == nil || repo.worktrees.contains {
                $0.path != repo.path && $0.isPinned && $0.pinnedRank == nil
            }
        }
    }

    private static func remoteSidebarsEqualIgnoringPaneTitles(_ lhs: RemoteSidebar, _ rhs: RemoteSidebar) -> Bool {
        lhs.projects == rhs.projects
            && lhs.authoritativeOwnerIDs == rhs.authoritativeOwnerIDs
            && worktreesEqualIgnoringPaneTitles(lhs.worktrees, rhs.worktrees)
    }

    private static func worktreesEqualIgnoringPaneTitles(_ lhs: [WorktreePanes], _ rhs: [WorktreePanes]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        let sameBuffer = lhs.withUnsafeBufferPointer { l in
            rhs.withUnsafeBufferPointer { r in l.baseAddress == r.baseAddress }
        }
        if sameBuffer { return true }
        for index in lhs.indices {
            if !worktreeEqualIgnoringPaneTitles(lhs[index], rhs[index]) { return false }
        }
        return true
    }

    private static func worktreeEqualIgnoringPaneTitles(_ lhs: WorktreePanes, _ rhs: WorktreePanes) -> Bool {
        lhs.path == rhs.path
            && lhs.displayName == rhs.displayName
            && lhs.repoDisplayName == rhs.repoDisplayName
            && lhs.repositoryID == rhs.repositoryID
            && lhs.displayBranch == rhs.displayBranch
            && lhs.creationProgress == rhs.creationProgress
            && lhs.state == rhs.state
            && lhs.isMainCheckout == rhs.isMainCheckout
            && lhs.prBadge == rhs.prBadge
            && lhs.stats == rhs.stats
            && lhs.attention == rhs.attention
            && lhs.agents == rhs.agents
            && lhs.origin == rhs.origin
            && lhs.route == rhs.route
            && lhs.sidebar == rhs.sidebar
            && lhs.ports == rhs.ports
            && lhs.portBindings == rhs.portBindings
            && layoutsEqualIgnoringTitles(lhs.layout, rhs.layout)
    }

    private static func layoutsEqualIgnoringTitles(_ lhs: PaneLayoutNode?, _ rhs: PaneLayoutNode?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case let (.leaf(ls, _, la, lb, lsrc, lt)?, .leaf(rs, _, ra, rb, rsrc, rt)?):
            return ls == rs && la == ra && lb == rb && lsrc == rsrc && lt == rt
        case let (.split(ld, lr, ll, lright)?, .split(rd, rr, rl, rright)?):
            return ld == rd && lr == rr
                && layoutsEqualIgnoringTitles(ll, rl)
                && layoutsEqualIgnoringTitles(lright, rright)
        default:
            return false
        }
    }

    /// An origin rarely changes, so look again every few minutes, and at once
    /// for a repository this host hasn't checked yet.
    func refreshOriginKeys(state: Binding<AppState>, loader: GitRepositoryOrigin.Loader = { try await GitRepositoryOrigin.advertised(repoPath: $0) }) async {
        let now = Date()
        let due = state.wrappedValue.repos.filter { repo in
            repo.isGitTracked && now.timeIntervalSince(originKeysChecked[repo.path] ?? .distantPast) > 300
        }.map(\.path)
        guard !due.isEmpty else { return }
        for path in due { originKeysChecked[path] = now }
        var keys: [String: String] = [:]
        for path in due {
            if let origin = try? await loader(path) { keys[path] = origin.identityKey }
        }
        var repos = state.wrappedValue.repos
        SidebarHostNavigation.applyOriginKeys(keys, in: &repos)
        if repos != state.wrappedValue.repos { state.wrappedValue.repos = repos }
    }

    func chooseIcon(for repoID: UUID, state: Binding<AppState>,
                    selectPNG: @MainActor () -> Data? = SidebarHostController.selectIconPNG) {
        guard let png = selectPNG(),
              let index = state.wrappedValue.repos.firstIndex(where: { $0.id == repoID }) else { return }
        state.wrappedValue.repos[index].iconOverride = .image(png)
        refreshIcons(state.wrappedValue.repos, force: true)
    }

    private static func selectIconPNG() -> Data? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .ico, .icns]
        guard panel.runModal() == .OK, let url = panel.url,
              let data = ProjectIconDiscovery.readImageData(at: url) else { return nil }
        return ProjectIconDiscovery.thumbnail(data)
    }
}

/// Only structural presentation data. Live entries and row contexts are never retained here.
struct SidebarLocalWorktreeMetadata {
    let ancestry: [UUID: [SidebarWorktreeHierarchy.Folder]]
    let labels: [UUID: String]

    init(repo: RepoEntry, defaultBranch: String?) {
        ancestry = SidebarHostNavigation.folderAncestry(in: repo)
        labels = SidebarWorktreeLabel.texts(for: repo.worktrees, inRepoAtPath: repo.path,
                                          defaultBranch: defaultBranch)
    }
}

@MainActor
final class SidebarLocalWorktreeMetadataCache {
    // Keep this key aligned with folderAncestry and SidebarWorktreeLabel.texts.
    // Branch is needed for the label fallback on an empty/root path. Rank,
    // activity, state, titles, and reports affect live rows, not this metadata.
    private struct WorktreeKey: Equatable {
        let id: UUID
        let path: String
        let branch: String
        let customName: String?
        let isPinned: Bool
    }
    private struct Key: Equatable {
        let path: String
        let defaultBranch: String?
        let worktrees: [WorktreeKey]
    }
    private var entries: [UUID: (key: Key, metadata: SidebarLocalWorktreeMetadata)] = [:]
    private let build: (RepoEntry, String?) -> SidebarLocalWorktreeMetadata

    init(build: @escaping (RepoEntry, String?) -> SidebarLocalWorktreeMetadata = SidebarLocalWorktreeMetadata.init) {
        self.build = build
    }

    func retainRepositories(_ repos: [RepoEntry]) {
        let ids = Set(repos.map(\.id))
        entries = entries.filter { ids.contains($0.key) }
    }

    func metadata(for repo: RepoEntry, defaultBranch: String?) -> SidebarLocalWorktreeMetadata {
        let key = Key(path: repo.path, defaultBranch: defaultBranch, worktrees: repo.worktrees.map {
            WorktreeKey(id: $0.id, path: $0.path, branch: $0.branch, customName: $0.customName, isPinned: $0.isPinned)
        })
        if let cached = entries[repo.id], cached.key == key { return cached.metadata }
        let metadata = build(repo, defaultBranch)
        entries[repo.id] = (key, metadata)
        return metadata
    }
}

/// @spec PERF-1.38
/// Per-worktree cache for local sidebar `WorktreePanes` projections so a live
/// title, liveness, PR badge, or state change in one worktree re-projects only
/// that worktree rather than every row in every repository.
@MainActor
final class SidebarLocalWorktreeRowCache {
    private struct CachedRow {
        let entry: WorktreeEntry
        let repoID: UUID
        let repoDisplayName: String
        let repoPath: String
        let owner: WorktreeOrigin
        let displayName: String
        let folders: [SidebarWorktreeHierarchy.Folder]?
        let prBadge: PRBadge?
        let leafSlots: [PaneSlotID]
        let leafSessionNames: [String?]
        let leafTitles: [String?]
        let leafLiveness: [AgentLiveness?]
        let row: WorktreePanes

        func matches(
            entry: WorktreeEntry,
            repo: RepoEntry,
            owner: WorktreeOrigin,
            displayName: String,
            folders: [SidebarWorktreeHierarchy.Folder]?,
            prBadge: PRBadge?,
            titles: [PaneSlotID: String],
            liveness: [String: AgentLiveness]
        ) -> Bool {
            guard self.repoID == repo.id,
                  entry.path != repo.path || row.sidebar?.deletedWorktrees == repo.unmountedDeletions,
                  self.displayName == displayName,
                  self.prBadge == prBadge,
                  self.repoDisplayName == repo.displayName,
                  self.repoPath == repo.path,
                  self.owner == owner,
                  self.folders == folders,
                  self.entry == entry else {
                return false
            }
            for index in leafSlots.indices {
                let currentTitle = titles.isEmpty ? nil : titles[leafSlots[index]]
                if leafTitles[index] != currentTitle { return false }
                let currentLiveness: AgentLiveness?
                if liveness.isEmpty {
                    currentLiveness = nil
                } else if let sessionName = leafSessionNames[index] {
                    currentLiveness = liveness[sessionName]
                } else {
                    currentLiveness = nil
                }
                if leafLiveness[index] != currentLiveness { return false }
            }
            return true
        }
    }

    typealias Builder = @MainActor (
        _ wt: WorktreeEntry,
        _ repo: RepoEntry,
        _ owner: WorktreeOrigin,
        _ displayName: String,
        _ titles: [PaneSlotID: String],
        _ liveness: [String: AgentLiveness],
        _ prBadge: PRBadge?,
        _ folders: [SidebarWorktreeHierarchy.Folder]?
    ) -> WorktreePanes

    private var entries: [UUID: CachedRow] = [:]
    private let build: Builder

    init(build: @escaping Builder = { wt, repo, owner, displayName, titles, liveness, prBadge, folders in
        sidebarLocalWorktree(wt, repo: repo, owner: owner, displayName: displayName,
                             titles: titles, liveness: liveness, prBadge: prBadge, folders: folders)
    }) {
        self.build = build
    }

    func retainWorktrees(in repos: [RepoEntry]) {
        guard !entries.isEmpty else { return }
        var liveIDs: Set<UUID> = []
        for repo in repos {
            for worktree in repo.worktrees { liveIDs.insert(worktree.id) }
        }
        if entries.count != liveIDs.count || entries.keys.contains(where: { !liveIDs.contains($0) }) {
            entries = entries.filter { liveIDs.contains($0.key) }
        }
    }

    func row(for wt: WorktreeEntry, in repo: RepoEntry, owner: WorktreeOrigin,
             displayName: String, titles: [PaneSlotID: String], liveness: [String: AgentLiveness],
             prBadge: PRBadge?, folders: [SidebarWorktreeHierarchy.Folder]?) -> WorktreePanes {
        if let cached = entries[wt.id],
           cached.matches(entry: wt, repo: repo, owner: owner, displayName: displayName,
                          folders: folders, prBadge: prBadge, titles: titles, liveness: liveness) {
            return cached.row
        }
        let leaves = wt.splitTree.allLeaves
        let leafSessionNames = leaves.map { wt.paneSessions[$0].map(ZmxLauncher.sessionName(for:)) }
        let leafTitles = titles.isEmpty ? [String?](repeating: nil, count: leaves.count) : leaves.map { titles[$0] }
        let leafLiveness: [AgentLiveness?] = liveness.isEmpty
            ? [AgentLiveness?](repeating: nil, count: leaves.count)
            : leafSessionNames.map { $0.flatMap { liveness[$0] } }
        let projected = build(wt, repo, owner, displayName, titles, liveness, prBadge, folders)
        entries[wt.id] = CachedRow(
            entry: wt,
            repoID: repo.id,
            repoDisplayName: repo.displayName,
            repoPath: repo.path,
            owner: owner,
            displayName: displayName,
            folders: folders,
            prBadge: prBadge,
            leafSlots: leaves,
            leafSessionNames: leafSessionNames,
            leafTitles: leafTitles,
            leafLiveness: leafLiveness,
            row: projected
        )
        return projected
    }
}

/// A live remote report uses pane aliases that this Mac can open. Its section
/// can use that same context when the host supplied stable attention identities.
struct SidebarPromotedRows {
    private var reports: [String: WorktreePanes] = [:]
    private var sources: [String: WorktreePanes] = [:]

    init(promoted: [WorktreePanes], sources: [String: WorktreePanes]) {
        for alias in promoted {
            let id = Self.key(alias)
            guard reports[id] == nil else { continue }
            reports[id] = alias
            guard let raw = sources[alias.path], raw.sidebar?.id != nil,
                  raw.layout?.leaves.contains(where: { $0.attentionText != nil && raw.sidebar?.paneIDs?[$0.sessionName] == nil }) != true
            else { continue }
            self.sources[id] = raw
        }
    }

    func reportRow(for row: WorktreePanes) -> WorktreePanes { reports[Self.key(row)] ?? row }

    func placementRow(for row: WorktreePanes) -> WorktreePanes {
        guard !sources.isEmpty else { return row }
        let id = Self.key(row)
        // Other deliveries can carry older content. Legacy pane attention can
        // also be dismissed under its raw session name independently of its alias.
        return sources[id] == row ? reports[id] ?? row : row
    }

    private static func key(_ row: WorktreePanes) -> String {
        (row.sidebar?.id ?? row.path) + "\u{0}" + SidebarProjection.projectID(row)
    }
}

/// Uses the same `WorktreePanes(entry:repo:inputs:)` projection as the published snapshot.
@MainActor
func sidebarLocalWorktrees(state: AppState, owner: WorktreeOrigin,
                          titles: [PaneSlotID: String], liveness: [String: AgentLiveness], prBadges: [String: PRBadge] = [:],
                          metadataCache: SidebarLocalWorktreeMetadataCache? = nil,
                          rowCache: SidebarLocalWorktreeRowCache? = nil,
                          defaultBranch: (RepoEntry) -> String? = { $0.defaultBranchHint }) -> [WorktreePanes] {
    metadataCache?.retainRepositories(state.repos)
    rowCache?.retainWorktrees(in: state.repos)
    return state.repos.flatMap { repo in
        sidebarLocalWorktrees(SidebarHostNavigation.displayedWorktrees(in: repo), in: repo, owner: owner,
                              titles: titles, liveness: liveness, prBadge: { prBadges[$0] },
                              metadataCache: metadataCache, rowCache: rowCache, defaultBranch: defaultBranch)
    }
}

/// The row `sidebarLocalWorktrees` would produce for `path`. Labels depend
/// on siblings, so only the owning repository is projected.
@MainActor
func sidebarLocalWorktree(atPath path: String, state: AppState, owner: WorktreeOrigin,
                          titles: [PaneSlotID: String], liveness: [String: AgentLiveness], prBadge: PRBadge?,
                          metadataCache: SidebarLocalWorktreeMetadataCache? = nil,
                          rowCache: SidebarLocalWorktreeRowCache? = nil,
                          defaultBranch: (RepoEntry) -> String? = { $0.defaultBranchHint }) -> WorktreePanes? {
    guard let indices = state.indices(forWorktreePath: path) else { return nil }
    let repo = state.repos[indices.repo]
    return sidebarLocalWorktrees([repo.worktrees[indices.worktree]], in: repo, owner: owner,
                                 titles: titles, liveness: liveness, prBadge: { _ in prBadge },
                                 metadataCache: metadataCache, rowCache: rowCache, defaultBranch: defaultBranch).first
}

/// Projects `worktrees` of `repo`. Labels and folder ancestry depend on
/// every sibling, so they always come from the whole repository.
@MainActor
private func sidebarLocalWorktrees(_ worktrees: [WorktreeEntry], in repo: RepoEntry, owner: WorktreeOrigin,
                                   titles: [PaneSlotID: String], liveness: [String: AgentLiveness],
                                   prBadge: (String) -> PRBadge?, metadataCache: SidebarLocalWorktreeMetadataCache? = nil,
                                   rowCache: SidebarLocalWorktreeRowCache? = nil,
                                   defaultBranch: (RepoEntry) -> String?) -> [WorktreePanes] {
    let branch = defaultBranch(repo)
    let metadata = metadataCache?.metadata(for: repo, defaultBranch: branch)
        ?? SidebarLocalWorktreeMetadata(repo: repo, defaultBranch: branch)
    return worktrees.map { wt in
        let displayName = metadata.labels[wt.id] ?? ""
        let badge = prBadge(wt.path)
        let folders = metadata.ancestry[wt.id]
        if let rowCache {
            return rowCache.row(for: wt, in: repo, owner: owner, displayName: displayName,
                                titles: titles, liveness: liveness, prBadge: badge, folders: folders)
        }
        return sidebarLocalWorktree(wt, repo: repo, owner: owner, displayName: displayName,
                                    titles: titles, liveness: liveness, prBadge: badge, folders: folders)
    }
}

/// Build one row without projecting every sibling on each row render.
/// Stats stay nil (the sidebar reads `WorktreeStatsStore` directly), and
/// stopped worktrees keep their saved layout, unlike published snapshots.
@MainActor
func sidebarLocalWorktree(_ wt: WorktreeEntry, repo: RepoEntry, owner: WorktreeOrigin,
                          displayName: String, titles: [PaneSlotID: String], liveness: [String: AgentLiveness],
                          prBadge: PRBadge?, folders: [SidebarWorktreeHierarchy.Folder]? = nil) -> WorktreePanes {
    WorktreePanes(entry: wt, repo: repo, inputs: WorktreeRowInputs(
        origin: owner, projectID: "\(owner.deviceID.value):\(repo.id.uuidString)", displayName: displayName,
        folders: folders, prBadge: prBadge, paneTitles: titles, liveness: liveness,
        includeLayoutWhenStopped: true, offersChat: true))
}
