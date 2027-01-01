import SwiftUI
import AppKit
import UniformTypeIdentifiers
import GrafttyKit
import GrafttyProtocol
import GrafttyCommandUI
import GrafttyRemoteClient

private struct SleepingWorktreeIndicator: View {
    @ObservedObject var state: WorktreeSleepState
    let path: String

    var body: some View {
        if state.paths.contains(path) {
            Image(systemName: "moon.zzz.fill")
                .font(.caption).foregroundStyle(.secondary)
                .help("Sleeping. Open to resume existing sessions.")
                .accessibilityLabel("Sleeping worktree")
                .padding(.trailing, 6)
        }
    }
}

/// @spec LAYOUT-2.62: When the project rail setting changes, the application shall place Add Project beside Manage Remote Hosts in the project footer if enabled, or retain the labeled Add Project button in the single-sidebar footer if disabled.

/// @spec LAYOUT-2.64: When the pointer rests over a repository or remote Mac footer icon, the application shall display a tooltip describing the button's action.
struct SidebarView: View {
    @Binding var appState: AppState
    /// Used to read pane titles. Title change invalidation is deliberately
    /// scoped to `paneTitleInvalidations` below so MainWindow does not
    /// recompute on every shell title/PWD event.
    let terminalManager: TerminalManager
    @ObservedObject var paneTitleInvalidations: PaneTitleInvalidationSource
    @ObservedObject var voiceDictation: VoiceDictationController
    let selectedVoicePaneID: PaneSlotID?
    let theme: GhosttyTheme
    let statsStore: WorktreeStatsStore
    let prStatusStore: PRStatusStore
    /// Injected by GrafttyApp so each pane row can merge derived claude
    /// busy/idle liveness (notify pings still win) into its attention pill.
    let claudeSessionRegistry: ClaudeSessionRegistry
    let remoteBranchStore: RemoteBranchStore
    @ObservedObject var remoteMacsModel: RemoteMacsModel
    var teamEventDispatcher: TeamEventDispatcher? = nil
    let selectedLocalWorktreePath: String?
    let selectedRemoteIdentity: RemoteMacIdentity?
    let selectedRemoteWorktreePath: String?
    let selectedRemotePaneSessionName: String?
    let onSelect: (String) -> Void
    /// The selected cloud agent's row, by `MergedWorktreeRow.id`.
    var selectedCloudAgentID: String? = nil
    var onSelectCloudAgent: (String) -> Void = { _ in }
    var onOpenAttention: (SidebarActivityItem) async -> Bool = { _ in false }
    /// Selects a worktree with one of its agents on stage, from the agent logo stack.
    var onSelectAgent: (SidebarAgentSelection) -> Void = { _ in }
    var onNavigationIntent: () -> Void = {}
    let onSelectRemoteMac: (RemoteMac) -> Void
    let onSelectRemoteWorktree: (RemoteMac, String) -> Void
    let onWakeRemoteWorktree: (RemoteMac, String) -> Void
    let onDeleteRemoteWorktree: (RemoteMac, WorktreePanes) -> Void
    let onAddRemoteMac: () -> Void
    var onUpdateHost: ((RemoteMac) -> Void)? = nil
    let onAddRepo: () -> Void
    let onAddPath: (String) -> Void
    let onRemoveRepo: (RepoEntry) -> Void
    let onInitializeGit: (RepoEntry) -> Void
    let onStopWorktree: (String) -> Void
    let onDeleteWorktree: (String, NSWindow) -> Void
    /// Called when the user submits the add-worktree sheet. Returns nil
    /// on success, or a user-visible error string (typically git's
    /// stderr) on failure so the sheet can display it inline.
    let onAddWorktree: (RepoEntry, String, BranchSelection, WorktreeAgentConfiguration) async -> String?

    /// Injected by GrafttyApp so the terminal menu can gate "Copy web URL" on
    /// `controller.status == .listening` and read the address to compose it.
    @EnvironmentObject private var webController: WebServerController

    /// SwiftUI's environment-provided window-opener. Used by the
    /// worktree-row context menu's *Show Team Activity…* item
    /// (TEAM-7.2) to route to the `TeamActivityLogWindowID`-keyed
    /// `WindowGroup` declared in `GrafttyApp`.
    @Environment(\.openWindow) private var openWindow

    @Environment(\.localSetupChannel) private var localSetupChannel
    @Binding var pendingAddWorktree: AddWorktreeRequest?
    @State private var pendingWorktreeMigration: WorktreeMigrationSheet.Request?
    @State private var pendingWorktreeMigrationSetup: SidebarWorktreeMigrationSetup?

    private struct SidebarWorktreeMigrationSetup: Identifiable {
        let id = UUID()
        let hostID: RemoteDeviceID
        let hostLabel: String
        let projectName: String
        let originKey: String
        let source: RemoteProjectSetupSheet.CopySource
        let initialWorktreePath: String
    }

    @State private var remoteSectionExpansion = RemoteSidebarExpansion()

    @AppStorage(SidebarLayoutPolicy.projectRailSettingKey) private var showsProjectRail = true
    @State var navigation = SidebarNavigationState(prefix: "sidebar.mac")
    /// Moves through these rows with Command+Up and Command+Down.
    let stepController: SidebarStepController
    /// The scroll identity a step moved to, until the list has scrolled there.
    @State private var stepScrollID: String?
    /// The row last selected in each merged project. Paths alone can repeat across hosts.
    @State private var rememberedRowIDs: [String: String] = [:]
    @State private var collapsedMergedFolders: Set<String> = []
    @State private var expandedPinnedPile: PinnedPileSelection?
    @StateObject private var dragPreview = SidebarDragPreviewState()
    @ObservedObject private var iconStore = SidebarHostController.shared
    private var projects: [SidebarProject] { iconStore.projects + iconStore.cloudAgents.projects }
    @State private var navigationError: String?
    @State private var remoteProjectOperationInProgress = false
    @State private var cloud: CloudPresentation?
    @State private var showsRemoteManagement = false
    @State private var titleBarSpacerHeight: CGFloat = 40
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var owner: WorktreeOrigin { iconStore.owner }
    private func localProjectID(_ repo: RepoEntry) -> String { "\(owner.deviceID.value):\(repo.id.uuidString)" }
    private var localWorktrees: [WorktreePanes] {
        iconStore.localRows(state: appState, titles: terminalManager.displayTitles,
            liveness: claudeSessionRegistry.livenessBySession, prs: prStatusStore.infos, branches: remoteBranchStore.branchesByRepo)
    }

    private struct RemoteProjectionInputs: Equatable {
        let hosts: [RemoteMac]
        let rows: [RemoteMacIdentity: [WorktreePanes]]
        let connections: [RemoteMacIdentity: RemoteMacConnectionState]
        let failures: [RemoteMacIdentity: String]
        let wakeable: Set<RemoteDeviceID>
        /// Only snapshots for currently disconnected wakeable hosts affect `sleepingSnapshot()`,
        /// avoiding redundant `WorktreePanes.==` comparisons on connected hosts' saved snapshots.
        let sleepingSnapshots: [RemoteDeviceID: HostSnapshotCache.Snapshot]

        init(from inputs: RemoteMacsModel.SidebarInputs) {
            self.hosts = inputs.hosts
            self.rows = inputs.rows
            self.connections = inputs.connections
            self.failures = inputs.failures
            self.wakeable = inputs.wakeable
            if inputs.wakeable.isEmpty || inputs.snapshots.isEmpty {
                self.sleepingSnapshots = [:]
            } else {
                var relevant: [RemoteDeviceID: HostSnapshotCache.Snapshot] = [:]
                for host in inputs.hosts where inputs.wakeable.contains(host.id) {
                    let identity = RemoteMacIdentity(host)
                    if inputs.connections[identity] != .connected,
                       let snapshot = inputs.snapshots[host.id] {
                        relevant[host.id] = snapshot
                    }
                }
                self.sleepingSnapshots = relevant
            }
        }
    }

    private struct ProjectionInputs: Equatable {
        let local: [WorktreePanes]
        let projects: [SidebarProject]
        let remote: RemoteProjectionInputs
        let cloud: CloudAgentSidebarInputs
        let attention: UUID
    }

    private struct SearchInputs: Equatable {
        let query: String
        let repos: [RepoEntry]
    }

    private struct SearchRow: Identifiable {
        let entry: WorktreeEntry
        let row: WorktreePanes
        var id: UUID { entry.id }
    }

    @MainActor
    private struct Projection {
        private let search = SidebarProjectionCache<SearchInputs, [UUID: [SearchRow]]>()
        let attention: UUID
        let remote: RemoteProjectionInputs
        let promoted: [WorktreePanes]
        let list: SidebarListProjection
        let localByProject: [String: [WorktreePanes]]
        let routes: SidebarPromotedRows
        let railProjects: [SidebarProject]
        let projectsByID: [String: SidebarProject]
        let editableProjectIDs: Set<String>

        func searchResults(query: String, repos: [RepoEntry], owner: RemoteDeviceID) -> [UUID: [SearchRow]] {
            search.value(for: SearchInputs(query: query, repos: repos)) {
                var results: [UUID: [SearchRow]] = [:]
                for repo in repos {
                    let project = "\(owner.value):\(repo.id.uuidString)"
                    let entries = Dictionary(uniqueKeysWithValues: repo.worktrees.map { (project + ":" + $0.id.uuidString, $0) })
                    results[repo.id] = localByProject[project]?.compactMap { row in
                        guard let id = row.sidebar?.id, let entry = entries[id],
                              list.context(for: row).matches(query: query) else { return nil }
                        return SearchRow(entry: entry, row: row)
                    }
                }
                return results
            }
        }

        func remoteContext(for row: WorktreePanes) -> SidebarWorktreeContext {
            list.context(for: routes.reportRow(for: row))
        }
    }

    @State private var projectionCache = SidebarProjectionCache<ProjectionInputs, Projection>()
    @State private var pointerGuard = SidebarPointerGuard()
    /// Set while the pointer reaches for a row (LAYOUT-2.340).
    @State private var rowHold: WorktreeActivitySections.Hold?
    @State private var rowHoldRelease: Task<Void, Never>?
    /// Keyboard stepping keeps the rows in place even once the pointer leaves (KBD-6.9).
    private var heldRows: WorktreeActivitySections.Hold? { stepController.hold ?? rowHold }
    /// Open queue sections and archive filter, by merged project ID.
    @State private var queueDisclosure: [String: WorktreeQueueDisclosure] = [:]
    @State private var pinnedTileCache = PinnedTileShelfCache()
    @State private var localLookupCache = SidebarProjectionCache<[RepoEntry], [String: (repo: RepoEntry, worktree: WorktreeEntry)]>()

    private var localWorktreesByPath: [String: (repo: RepoEntry, worktree: WorktreeEntry)] {
        localLookupCache.value(for: appState.repos) {
            var map: [String: (repo: RepoEntry, worktree: WorktreeEntry)] = [:]
            for repo in appState.repos {
                for worktree in repo.worktrees where map[worktree.path] == nil {
                    map[worktree.path] = (repo, worktree)
                }
            }
            return map
        }
    }

    private var projection: Projection {
        let inputs = ProjectionInputs(local: localWorktrees, projects: projects,
                                      remote: RemoteProjectionInputs(from: remoteMacsModel.sidebarInputs),
                                      cloud: iconStore.cloudAgents,
                                      attention: navigation.contextVersion)
        return projectionCache.value(for: inputs) { previous in
            let promoted: [WorktreePanes]
            let routes: SidebarPromotedRows
            if let previous, previous.remote == inputs.remote {
                promoted = previous.promoted
                routes = previous.routes
            } else {
                var sources: [String: WorktreePanes] = [:]
                promoted = remoteMacsModel.promotedWorktreesForRelay(includeRelayed: true) { raw, alias in
                    sources[alias.path] = raw
                }.filter { $0.origin?.deviceID != owner.deviceID }
                routes = SidebarPromotedRows(promoted: promoted, sources: sources)
            }
            // Nothing is known to be running behind a connection that failed.
            let live = inputs.local + promoted + inputs.cloud.rows.filter { !inputs.cloud.unavailableProjects.contains(SidebarProjection.projectID($0)) }
            let merged = makeMerged(local: inputs.local)
            let list = SidebarListProjection(merged: merged, live: live,
                placementRow: routes.placementRow,
                reusing: previous?.attention == inputs.attention ? previous?.list : nil,
                context: navigation.contextBuilder())
            let projectsByID = Dictionary(inputs.projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let editableProjectIDs = Set(inputs.projects.lazy.filter { $0.isAvailable && $0.supportsWorktreeEditing == true }.map(\.id))
            return Projection(attention: inputs.attention, remote: inputs.remote, promoted: promoted,
                list: list, localByProject: Dictionary(grouping: inputs.local, by: SidebarProjection.projectID),
                routes: routes, railProjects: merged.projects.map(\.representative),
                projectsByID: projectsByID, editableProjectIDs: editableProjectIDs)
        }
    }

    private var mergedSidebar: SidebarMergedRows { projection.list.merged }

    private func makeMerged(local: [WorktreePanes]) -> SidebarMergedRows {
        let sleeping = remoteMacsModel.sleepingSnapshot()
        let known = Set(projects.map(\.id))
        let localID = owner.deviceID
        return SidebarMergedRows.make(projects: projects + sleeping.projects.filter { !known.contains($0.id) }, localRows: local,
            remoteRows: remoteMacsModel.worktreePanesByRemote.values.flatMap { $0 } + sleeping.rows + iconStore.cloudAgents.rows, localDeviceID: localID,
            availability: { project in
                if project.owner?.deviceID == localID || project.isAvailable { return .reachable }
                // An unavailable connection keeps its rows, dimmed, like a sleeping host.
                if iconStore.cloudAgents.unavailableProjects.contains(project.id) { return .wakeable }
                return project.owner.map { sleeping.hostIDs.contains($0.deviceID) } == true ? .wakeable : .offline
            })
    }

    private func openReport(_ context: SidebarWorktreeContext) async -> Bool {
        let item = context.questionItem ?? context.pending.first ?? context.item
        guard projects.first(where: { $0.id == item.projectID })?.isAvailable == true else { return false }
        onNavigationIntent()
        let visit = navigation.beginOpening(item)
        let opened = await onOpenAttention(item)
        navigation.finishOpening(visit, succeeded: opened, navigateToProject: opened)
        if !opened { navigationError = "This target is unavailable or its request has changed." }
        return opened
    }
    /// This window's part of the sidebar refresh. The host-derived data
    /// comes from `SidebarHostController.refreshHostData`, which the app
    /// runs once for every window.
    private func refreshNavigation() {
        let remote = iconStore.remoteSidebar
        let authoritativeProjects = Set(appState.repos.map(localProjectID))
            .union(remote.projects.filter {
                $0.owner.map { remote.authoritativeOwnerIDs.contains($0.deviceID) } == true
            }.map(\.id))
            .union(iconStore.cloudAgents.projects.map(\.id))
        let local = iconStore.navigationLocalRows
        // Reuse the cached merged projection before reconcile may rotate `contextVersion`.
        let merged = projection.list.merged
        navigation.reconcile(worktrees: local + remote.worktrees + iconStore.cloudAgents.rows, projects: projects,
            authoritativeProjectIDs: authoritativeProjects)
        // Store the merged id, so the selection outlives whichever host set it.
        let selected = merged.selectedProjectID(for: navigation.selectedProjectID)
        let fallback = appState.repos.first(where: { repo in repo.worktrees.contains { $0.path == selectedLocalWorktreePath } })
            .map { merged.mergedID(forMember: localProjectID($0)) } ?? merged.projects.first?.id
        let shared = Set(merged.projects.filter(\.isOnSeveralHosts).compactMap(\.representative.originKey))
        if iconStore.multiHostOriginKeys != shared { iconStore.multiHostOriginKeys = shared }
        let next = selected ?? fallback
        if navigation.selectedProjectID != next { navigation.selectedProjectID = next }
        write(iconStore.dueRankRepairs(ProjectMerge.repairs(merged.projects, isReachable: { $0.isAvailable && isReachable(host: $0.owner?.deviceID) })))
    }
    /// A selection can arrive after a newer key press has moved on to another project's row.
    private func showSelection(inProject projectID: String) {
        guard stepController.highlightedID == nil else { return }
        navigation.selectedProjectID = mergedSidebar.mergedID(forMember: projectID)
    }

    private func rememberSelection(_ path: String?) {
        guard let path, let repo = appState.repos.first(where: { $0.worktrees.contains { $0.path == path } }),
              let row = localWorktrees.first(where: { $0.path == path }) else { return }
        remember(row, projectID: localProjectID(repo))
    }
    private func remember(_ row: WorktreePanes, projectID: String) {
        let mergedID = mergedSidebar.mergedID(forMember: projectID)
        navigation.rememberedWorktrees[mergedID] = row.path
        rememberedRowIDs[mergedID] = MergedWorktreeList.identity(row)
    }
    private func rememberRemoteSelection() {
        guard let identity = selectedRemoteIdentity, let path = selectedRemoteWorktreePath,
              let row = remoteMacsModel.worktreePanesByRemote[identity]?.first(where: { $0.path == path }) else { return }
        remember(row, projectID: SidebarProjection.projectID(row))
    }
    private func selectProject(_ project: SidebarProject) {
        onNavigationIntent()
        rememberSelection(selectedLocalWorktreePath)
        rememberRemoteSelection()
        let merged = mergedSidebar
        navigation.showProject(project.id); navigationError = nil
        guard project.isAvailable || iconStore.cloudAgents.unavailableProjects.contains(project.id) else { navigationError = "The owning host is offline. Use Manage Remote Hosts to reconnect."; return }
        let rows = merged.flattenedRows(for: project.id)
        // Choosing a project isn't reason enough to wake its hosts.
        guard let target = rows.first(where: { $0.id == rememberedRowIDs[project.id] }) ?? rows.first,
              target.availability != .wakeable else { return }
        openMergedRow(target)
    }
    private func openMergedRow(_ row: MergedWorktreeRow) {
        switch rowOwner(row) {
        case .local:
            if let index = appState.repos.firstIndex(where: { $0.worktrees.contains { $0.path == row.row.path } }) {
                appState.repos[index].isCollapsed = false
            }
            onSelect(row.row.path)
        case .cloud: onSelectCloudAgent(row.id)
        case .pairedMac(let mac):
            if row.availability == .wakeable { onWakeRemoteWorktree(mac, row.row.path) }
            else { onSelectRemoteWorktree(mac, row.row.path) }
        case .unreachable: break
        }
    }

    // MARK: Command+Up and Command+Down

    private var stepSource: SidebarStepController.Source {
        .init(rows: { stepRows }, selectedID: { selectedRowID },
              currentHold: { rowHold ?? projection.list.sections().hold },
              highlight: { step in
                  if !isShowing(step.projectID) { navigation.showProject(step.projectID) }
                  scroll(to: step)
              },
              returnTo: { id in
                  if let projectID = mergedSidebar.projectID(listing: id), !isShowing(projectID) {
                      navigation.selectedProjectID = projectID
                  }
              },
              open: { step in
                  if !isShowing(step.projectID) {
                      // Showing a project scrolls to its remembered row.
                      rememberedRowIDs[step.projectID] = step.row.id
                      navigation.showProject(step.projectID)
                  }
                  scroll(to: step)
                  openMergedRow(step.row)
              })
    }

    /// Every row on screen or reachable through the rail, in displayed order.
    private var stepRows: [WorktreeStepRow] {
        let list = projection.list
        let currentID = stepController.currentID
        return list.merged.projects.filter { !isCollapsed($0) }.flatMap { project in
            list.sections(projectID: project.id, holding: heldRows)
                .stepRows(projectID: project.id, disclosure: queueDisclosure[project: project.id],
                          expandedPileID: expandedPinnedPile?.expandedPileID(for: project.id),
                          selectedRowID: currentID, localDeviceID: owner.deviceID, dirty: hasLocalEdits)
        }.filter {
            // The list doesn't draw a row it has no route to.
            hasRoute($0.row)
        }
    }

    /// The selected worktree's `MergedWorktreeRow.id`.
    private var selectedRowID: String? {
        if let selectedCloudAgentID { return selectedCloudAgentID }
        let rows = selectedRemoteIdentity.map { remoteMacsModel.worktreePanesByRemote[$0] ?? [] } ?? localWorktrees
        let path = selectedRemoteIdentity == nil ? selectedLocalWorktreePath : selectedRemoteWorktreePath
        return rows.first { $0.path == path }.map(MergedWorktreeList.identity)
    }

    private func isShowing(_ projectID: String) -> Bool {
        mergedSidebar.selectedProjectID(for: navigation.selectedProjectID) == projectID
    }

    /// The rail's shelf sits above the list and never scrolls.
    private func scroll(to step: WorktreeStepRow) {
        stepScrollID = step.row.row.hasPinnedTile ? Self.shelfID(projectID: step.projectID) : step.row.id
    }

    private static func shelfID(projectID: String) -> String { "pinned:" + projectID }

    /// Only the list without the rail can collapse a project.
    private func isCollapsed(_ project: MergedProject) -> Bool {
        guard !showsProjectRail else { return false }
        return localRepo(in: project)?.isCollapsed ?? collapsedMergedFolders.contains(Self.folderKey(project))
    }

    private static func folderKey(_ project: MergedProject) -> String { "project:" + project.id }

    private func hasLocalEdits(_ item: MergedWorktreeRow) -> Bool {
        if item.hostID == owner.deviceID { return statsStore.stats[item.row.path]?.hasUncommittedChanges == true }
        return item.hasLocalEdits
    }

    /// Who a merged row's requests go to.
    private enum SidebarRowOwner { case local, pairedMac(RemoteMac), cloud, unreachable }

    private func rowOwner(_ row: MergedWorktreeRow) -> SidebarRowOwner {
        if row.row.cloud != nil { return .cloud }
        if row.hostID == owner.deviceID { return .local }
        return remoteMacsModel.remoteMac(delivering: row.row).map(SidebarRowOwner.pairedMac) ?? .unreachable
    }

    private func hasRoute(_ row: MergedWorktreeRow) -> Bool {
        if case .unreachable = rowOwner(row) { return false }
        return true
    }

    private func hostedCloudAgent(_ row: MergedWorktreeRow, hostLabel: String?, projection: Projection) -> HostedWorktree {
        let projectID = SidebarProjection.projectID(row.row)
        return HostedWorktree(
            worktree: row.row, context: projection.list.context(for: row.row), displayName: row.relativeName, hostLabel: hostLabel,
            project: projection.projectsByID[projectID]
                ?? SidebarProject(id: projectID, repositoryID: row.row.repositoryID ?? projectID, name: row.row.repoDisplayName),
            isActive: stepController.drawsSelected(row.id, isSelected: selectedCloudAgentID == row.id), isCached: row.availability == .wakeable, theme: theme)
    }
    private func moveProject(_ id: String, _ target: String, _ after: Bool) {
        let merged = mergedSidebar
        let writes = merged.projectMove(id: id, target: target, after: after, changedAt: Date().timeIntervalSinceReferenceDate,
                                        isReachable: { $0.isAvailable && isReachable(host: $0.owner?.deviceID) })
        if !writes.isEmpty { write(writes); return }
        // Every host for this project is asleep, and the order has to be saved
        // somewhere. It only moves once a host has stored it.
        if let project = merged.project(id: id), project.availability == .wakeable,
           let member = project.members.first(where: { $0.id == lastUsedHost(project) }) ?? project.members.first(where: { $0.rank != nil }),
           let mac = remoteMacsModel.savedRemoteMacs.first(where: { $0.id == member.owner?.deviceID }) {
            Task { @MainActor in
                let writes = await SidebarMergedRows.projectMoveAfterWaking(id: id, target: target, after: after, member: member,
                    wake: {
                        guard (try? await remoteMacsModel.wake(mac)) != nil else { return false }
                        // The shared ranks still hold the host's pre-sleep order.
                        await iconStore.refreshHostData(state: $appState, remoteMacsModel: remoteMacsModel)
                        return true
                    }, current: { mergedSidebar })
                guard let writes else { navigationError = "\(mac.label) didn't respond, so the project stayed in place."; return }
                write(writes)
            }
            return
        }
        // No member stores ranks, so this is an older host: keep this device's order.
        guard var state = appState.sidebarNavigation,
              let source = merged.project(id: id)?.members.first?.id,
              let destination = merged.project(id: target)?.members.first?.id,
              state.order.move(source, relativeTo: destination, after: after) else { return }
        state.cachedProjects = state.order.sorted(state.cachedProjects)
        appState.sidebarNavigation = state; iconStore.showLocallyOrderedProjects(state.cachedProjects)
    }
    /// Pull and Remove act on one checkout, so each names its host when the
    /// project has several. Only this Mac's checkout can be removed from here.
    private func addProjectHostActions(to menu: NSMenu, project: SidebarProject, merged: SidebarMergedRows) {
        let mergedProject = merged.project(id: project.id)
        let several = mergedProject?.isOnSeveralHosts ?? false
        let repos = localRepos(in: mergedProject)
        // Two checkouts on this Mac are told apart by path.
        let label = { (repo: RepoEntry) in repos.count > 1 ? "This Mac · \(repo.path)" : "This Mac" }
        for repo in repos {
            menu.addItem(ClosureMenuItem(title: SidebarMergedRows.pullTitle(hostLabel: label(repo), isOnSeveralHosts: several || repos.count > 1)) {
                Task { @MainActor in
                    if let error = await pullDefaultBranch(for: repo) { navigationError = error }
                }
            })
        }
        for member in (mergedProject?.members ?? [])
            where member.owner?.deviceID != owner.deviceID && merged.availability(ofMember: member.id) != .offline {
            guard let mac = remoteMacsModel.remoteMac(delivering: member) else { continue }
            menu.addItem(ClosureMenuItem(title: SidebarMergedRows.pullTitle(hostLabel: member.owner?.deviceLabel ?? mac.label, isOnSeveralHosts: several)) {
                Task { @MainActor in
                    do {
                        // Waking also registers the route a sleeping host's row uses.
                        if mergedSidebar.availability(ofMember: member.id) == .wakeable { try await remoteMacsModel.wake(mac) }
                        guard let route = remoteMacsModel.relayRouter.resolveRepository(member.repositoryID) else {
                            throw RemoteMacsModel.ProjectControlError.unavailable
                        }
                        if case .error(_, let message, _, _) = await remoteMacsModel.pullDefaultBranch(on: mac, repositoryID: route.repositoryID) {
                            navigationError = message
                        }
                    } catch { navigationError = error.localizedDescription }
                }
            })
        }
        for repo in repos {
            menu.addItem(ClosureMenuItem(title: SidebarMergedRows.removeTitle(hostLabel: label(repo), isOnSeveralHosts: several || repos.count > 1)) {
                onRemoveRepo(repo)
            })
        }
    }

    private func localRepos(in project: MergedProject?) -> [RepoEntry] {
        let members = Set(project?.members.map(\.id) ?? [])
        return appState.repos.filter { members.contains(localProjectID($0)) }
    }
    private func localRepo(in project: MergedProject?) -> RepoEntry? { localRepos(in: project).first }

    /// Built lazily at right-click time rather than eagerly on every sidebar render (PERF-1.85).
    private func buildProjectMenu(_ project: SidebarProject, merged: SidebarMergedRows) -> NSMenu {
        let menu = NSMenu()
        guard let repo = localRepo(in: merged.project(id: project.id)) else {
            addProjectHostActions(to: menu, project: project, merged: merged)
            return menu.droppingTrailingSeparator()
        }
        if !repo.isGitTracked {
            menu.addItem(ClosureMenuItem(title: "Initialize Git Repository") { onInitializeGit(repo) })
        }
        if let forge = forgeLink(for: repo) {
            menu.addItem(ClosureMenuItem(title: forge.menuTitle) { NSWorkspace.shared.open(forge.url) })
        }
        menu.addItem(ClosureMenuItem(title: "Choose Project Icon…") { iconStore.chooseIcon(for: repo.id, state: $appState) })
        menu.addItem(ClosureMenuItem(title: "Use Initials") {
            if let index = appState.repos.firstIndex(where: { $0.id == repo.id }) {
                appState.repos[index].iconOverride = .initials(project.displayInitials)
                iconStore.refreshIcons(appState.repos, force: true)
            }
        })
        menu.addItem(ClosureMenuItem(title: "Reset Icon to Automatic") {
            if let index = appState.repos.firstIndex(where: { $0.id == repo.id }) {
                appState.repos[index].iconOverride = nil
                iconStore.refreshIcons(appState.repos, force: true)
            }
        })
        menu.addItem(.separator())
        addProjectHostActions(to: menu, project: project, merged: merged)
        return menu.droppingTrailingSeparator()
    }
    private func remoteSection(projection: Projection, projectFilter: String?, query: String = "",
                               section: SidebarWorktreeSection = .all, singleRow: RemoteMacsSection.SingleRow? = nil) -> RemoteMacsSection {
        // One row only reads its own worktree, and every row builds this view.
        RemoteMacsSection(model: remoteMacsModel, expansion: $remoteSectionExpansion, worktreePanesByRemote: singleRow == nil ? remoteMacsModel.worktreePanesByRemote : [:],
                          selectedRemoteIdentity: selectedRemoteIdentity, selectedRemoteWorktreePath: selectedRemoteWorktreePath,
                          selectedRemotePaneSessionName: selectedRemotePaneSessionName, stepController: stepController, theme: theme,
                          onSelectRemoteMac: onSelectRemoteMac,
                          onSelectRemoteWorktree: { mac, path in ifSettled { onSelectRemoteWorktree(mac, path) } },
                          onSelectRemoteAgent: { mac, path, agentID in
                              ifSettled { onSelectAgent(.init(remoteMac: mac, worktreePath: path, agentID: agentID)) }
                          },
                          onAddRemoteWorktree: { pendingAddWorktree = AddWorktreeRequest(target: .remote($0, $1)) },
                          onDeleteRemoteWorktree: onDeleteRemoteWorktree, onAddRemoteMac: onAddRemoteMac,
                          projectFilter: projectFilter, query: query,
                          showsMacHierarchy: false,
                          showsRepositoryHeaders: !query.isEmpty,
                          editableProjectIDs: projection.editableProjectIDs,
                          projects: projects, projectsByID: projection.projectsByID,
                          projectIcons: iconStore.remoteIcons,
                          drawings: iconStore.remoteDrawingCache.images,
                          section: section, singleRow: singleRow,
                          onDismissRequest: { navigation.dismissRequest(in: $0) },
                          ifSettled: ifSettled,
                          keepsOutOfNeedsYou: { heldRows?.keepsOutOfNeedsYou(projection.routes.reportRow(for: $0)) == true },
                          contextForWorktree: projection.remoteContext,
                          moveDestinations: { worktree, remoteMac in
                              remoteWorktreeMigrationDestinations(worktree, on: remoteMac, merged: projection.list.merged)
                          })
    }

    private var addRepositoryIconButton: some View {
        Button(action: onAddRepo) {
            Image(systemName: "folder.badge.plus")
                .frame(minWidth: 28, minHeight: 32).contentShape(Rectangle())
                .help(ProjectActionLabels.addProject)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(ProjectActionLabels.addProject)
    }

    private var remoteManagementButton: some View {
        Button { showsRemoteManagement.toggle() } label: {
            Image(systemName: "network")
                .frame(minWidth: 28, minHeight: 32).contentShape(Rectangle())
                .help("View and manage remote host connections")
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Manage Remote Hosts")
        .popover(isPresented: $showsRemoteManagement) {
            RemoteMacConnectionsPopover(model: remoteMacsModel, onAddRemoteMac: {
                showsRemoteManagement = false
                onAddRemoteMac()
            }, onUpdateHost: onUpdateHost.map { action in
                { host in showsRemoteManagement = false; action(host) }
            }, cloudWorktree: selectedRemoteIdentity == nil ? selectedLocalWorktreePath.flatMap { appState.worktree(forPath: $0) } : nil,
            onCloud: { presentation in
                showsRemoteManagement = false
                cloud = presentation
            })
        }
    }

    var body: some View {
        // Explicit dependency: the titles live on TerminalManager, while this
        // lightweight observable scopes invalidation to the sidebar.
        let _ = paneTitleInvalidations.generation
        // Each render replaces the last one's copies of the selection and actions.
        let _ = stepController.source = stepSource
        let projection = projection
        let merged = projection.list.merged
        let selectedMergedID = merged.selectedProjectID(for: navigation.selectedProjectID)
        // Nil while the list covers every project.
        let listedProjectID = navigation.query.isEmpty && showsProjectRail ? selectedMergedID : nil
        // Read native chrome height before expanding underneath it.
        Color.clear
            .allowsHitTesting(false)
            .onGeometryChange(for: CGFloat.self) {
                max(WorktreeWashGeometry.quantize($0.safeAreaInsets.top), 40)
            } action: { titleBarSpacerHeight = $0 }
            .overlay(alignment: .topLeading) {
        VStack(spacing: 0) {
        Color.clear
            .frame(height: titleBarSpacerHeight)
            .allowsHitTesting(false)
        searchRow
        HStack(spacing: 0) {
            if showsProjectRail {
                ProjectNavigationRail(projects: projection.railProjects, counts: projection.list.waiting, workingCounts: projection.list.working, icons: mergedProjectIcons(merged),
                                      selectedID: selectedMergedID,
                                      collapsed: $navigation.railCollapsed, expandedWidth: $navigation.railExpandedWidth, selectionColor: theme.foreground.opacity(0.16), onSelect: selectProject,

                                      onMove: moveProject, localDeviceID: owner.deviceID,
                                      aboveManagement: { AnyView(voiceDictationButton(collapsed: navigation.railCollapsed)) },
                                      management: { AnyView(HStack(spacing: 0) {
                                          addRepositoryIconButton
                                          remoteManagementButton
                                      }) })
                    .projectMenu { buildProjectMenu($0, merged: merged) }
                Divider()
            }
            VStack(spacing: 0) {
                if let navigationError {
                    Text(navigationError).font(.caption).foregroundStyle(.red).padding(8)
                }
                    ScrollViewReader { proxy in
                        SidebarWorktreeViewport {
                            // Without the rail, every project carries its own tiles in the list.
                            if navigation.query.isEmpty && showsProjectRail {
                                worktreeRows(section: .pinned, projection: projection, merged: merged)
                                    .padding(.horizontal, 10)
                            }
                        } controls: {
                            if navigation.query.isEmpty && showsProjectRail {
                                selectedProjectAddWorktreeHeader(merged: merged)
                                    .modifier(UnpinWorktreeDropTarget(
                                        projectID: selectedMergedID,
                                        isEnabled: navigation.query.isEmpty && selectedMergedID != nil,
                                        showsHighlight: false,
                                        onHover: { _, _ in
                                            guard let selectedMergedID else { return }
                                            openUnpinPreviewAtTop(for: selectedMergedID, projection: projection)
                                        },
                                        onExit: {
                                            guard let selectedMergedID else { return }
                                            dragPreview.scheduleClearUnpin(for: selectedMergedID)
                                        }
                                    ) { drop in
                                        dragPreview.clearAll()
                                        guard let selectedMergedID else { return false }
                                        return handleUnpinDrop(drop, projectID: selectedMergedID)
                                    })
                            }
                        } content: {
                            if showsProjectRail {
                                ProjectWorktreeColumn(onDoubleClickEmptySpace: addWorktreeToSelectedProject) {
                                    worktreeRows(section: .tasks, projection: projection, merged: merged)
                                }
                                // A list scrolled past the end of the next project's rows would stay blank.
                                // Search results cover every project, so they keep one list.
                                .id(listedProjectID)
                                .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: dragPreview.unpin)
                                .modifier(UnpinWorktreeDropTarget(
                                    projectID: selectedMergedID,
                                    isEnabled: navigation.query.isEmpty && selectedMergedID != nil,
                                    showsHighlight: false,
                                    onHover: { _, _ in
                                        guard let selectedMergedID else { return }
                                        openUnpinPreviewAtEndIfNeeded(for: selectedMergedID, projection: projection)
                                    },
                                    onExit: {
                                        guard let selectedMergedID else { return }
                                        dragPreview.scheduleClearUnpin(for: selectedMergedID)
                                    }
                                ) { drop in
                                    dragPreview.clearAll()
                                    guard let selectedMergedID else { return false }
                                    return handleUnpinDrop(drop, projectID: selectedMergedID)
                                })
                            } else {
                                List { worktreeRows(section: .all, projection: projection, merged: merged) }
                                    .listStyle(.sidebar)
                                    .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: dragPreview.unpin)
                            }
                        }
                        .onReceive(ActiveWorktreeDrag.shared.$current) { current in
                            if current == nil { dragPreview.clearAll() }
                        }
                        .onChange(of: navigation.selectedProjectID) { _, selected in
                            // Opening a pile's host can select the pile's own project.
                            if expandedPinnedPile?.projectID != merged.selectedProjectID(for: selected) { expandedPinnedPile = nil }
                            // Only the rail swaps one project's sections for another's.
                            if showsProjectRail { queueDisclosure = queueDisclosure.keeping(selected: selected, in: merged) }
                            // Rows are identified by host and worktree (LAYOUT-2.233).
                            if let id = stepController.highlightedID
                                ?? navigation.selectedProjectID.flatMap({ rememberedRowIDs[$0] ?? navigation.rememberedWorktrees[$0] }) {
                                proxy.scrollTo(id, anchor: .center)
                            }
                        }
                        .onChange(of: stepScrollID) { _, id in
                            guard let id else { return }
                            proxy.scrollTo(id)
                            stepScrollID = nil
                        }
                        .onChange(of: navigation.query) { _, query in
                            if !query.isEmpty {
                                expandedPinnedPile = nil
                                queueDisclosure = [:]
                            } else if let id = stepController.currentID, let step = stepRows.first(where: { $0.row.id == id }) {
                                // The project's list is drawn anew, from its top.
                                scroll(to: step)
                            }
                        }
                    }
                    .clipped()
                    .onContinuousHover { phase in
                        if case .active = phase { holdRows(projection) } else { releaseRows() }
                    }
                    // This runs with the rows that replace the held ones.
                    .onChange(of: heldRows) { held, hold in
                        if hold == nil, let held, held.isMissingCard(in: projection.list.sections(projectID: listedProjectID)) {
                            pointerGuard.cardArrived()
                        }
                    }
                    .onChange(of: projection.list.waiting) { old, new in
                        // This applies to held rows too: a request adds a status line, which moves the rows below it.
                        pointerGuard.waitingChanged(from: old, to: new, listed: listedProjectID)
                    }
                if !showsProjectRail {
                    Divider()
                    voiceDictationButton(collapsed: false)
                    HStack {
                        Button(action: onAddRepo) { Label(ProjectActionLabels.addProject, systemImage: "plus") }
                        Spacer()
                        remoteManagementButton
                    }.buttonStyle(.plain).font(.caption).padding(10)
                }
            }.frame(minWidth: 220, maxWidth: .infinity)
        }
        }
        // Reserve the native toolbar hit region above the search field.
        // Its compact variant extends to 40 points even with a smaller inset.
        .ignoresSafeArea(.container, edges: .top)
        }
        // The app refreshes host data once per state change; this window's
        // part follows each refresh, so it sees other hosts' projects.
        .onChange(of: iconStore.hostDataRevision, initial: true) { _, revision in
            if revision > 0 { refreshNavigation() }
        }
        .onAppear {
            terminalManager.paneWebURL = { [appState = $appState, webController] terminalID in
                guard let endpoint = webController.endpoints.first else { return nil }
                let (host, port) = (endpoint.host, endpoint.port)
                return Self.paneWebURL(terminalID: terminalID, repos: appState.wrappedValue.repos, host: host, port: port)
            }
        }
        // The source holds this view, which holds the controller.
        .onDisappear { stepController.source = nil }
        // A waking host's rows arrive after its selection, so this follows the row rather than the selection.
        .onChange(of: selectedRowID) { _, id in
            if let id { navigation.recordOpened(id) }
        }
        .onChange(of: selectedLocalWorktreePath) { old, new in
            rememberSelection(old)
            // STATE-2.13: leaving a worktree means its finished turn was seen.
            if let old, old != new { _ = appState.mutateWorktrees(atPath: old) { $0.leaveAttention() } }
            if let new,
               let repo = appState.repos.first(where: { $0.worktrees.contains { $0.path == new } }) {
                showSelection(inProject: localProjectID(repo))
                rememberSelection(new)
            }
        }
        .onRemoteWorktreeSelectionChange(identity: selectedRemoteIdentity, path: selectedRemoteWorktreePath) { previous, current in
            if let previous, let path = previous.worktreePath, previous != current,
               let mac = remoteMacsModel.savedRemoteMacs.first(where: { RemoteMacIdentity($0) == previous.identity }) {
                Task { await remoteMacsModel.acknowledgeLeftFinishedTurn(on: mac, worktreePath: path) }
            }
            rememberRemoteSelection()
            if let identity = selectedRemoteIdentity, let path = selectedRemoteWorktreePath,
               let row = remoteMacsModel.worktreePanesByRemote[identity]?.first(where: { $0.path == path }) {
                showSelection(inProject: SidebarProjection.projectID(row))
            }
        }
        .onChange(of: selectedCloudAgentID) { _, id in
            guard let id, let row = iconStore.cloudAgents.rows.first(where: { MergedWorktreeList.identity($0) == id }) else { return }
            let projectID = SidebarProjection.projectID(row)
            showSelection(inProject: projectID)
            remember(row, projectID: projectID)
        }
        .onChange(of: showsProjectRail) { _, enabled in
            onNavigationIntent()
            navigation.query = ""
            queueDisclosure = [:]
            let delta = navigation.railWidth + 1
            appState.sidebarWidth = max(enabled ? delta + 220 : 220, appState.sidebarWidth + (enabled ? delta : -delta))
        }
        .onChange(of: navigation.railWidth) { previous, current in
            guard showsProjectRail else { return }
            appState.sidebarWidth = max(current + 221, appState.sidebarWidth + current - previous)
        }
        .background(SidebarOutsideInteraction(isObserving: expandedPinnedPile != nil) { expandedPinnedPile = nil })
        .themedSidebarSurface(theme.core)
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            handleDrop(providers)
        }
        .sheet(item: $cloud) { CloudAgentSheet($0) }
        .sheet(item: $pendingAddWorktree) { addWorktreeSheet($0, merged: merged) }
        .sheet(item: $pendingWorktreeMigration) { WorktreeMigrationSheet(request: $0) }
        .sheet(item: $pendingWorktreeMigrationSetup) { setup in
            RemoteProjectSetupSheet(
                host: setup.hostLabel,
                project: setup.projectName,
                originKey: setup.originKey,
                source: setup.source,
                open: { try await openSetupChannel(for: setup.hostID) },
                initialMigrationWorktreePath: setup.initialWorktreePath,
                didMove: { selectMigratedWorktree(on: setup.hostID, path: $0) },
                ready: { repository, _ in
                    let request = WorktreeMigrationSheet.Request(
                        host: setup.hostLabel,
                        source: setup.source,
                        origin: setup.originKey,
                        destination: .checkout(repository.id),
                        initialWorktreePath: setup.initialWorktreePath,
                        open: { try await openSetupChannel(for: setup.hostID) },
                        didMove: { selectMigratedWorktree(on: setup.hostID, path: $0) }
                    )
                    DispatchQueue.main.async { pendingWorktreeMigration = request }
                }
            )
        }
    }

    private func holdRows(_ projection: Projection) {
        guard pointerGuard.moved() else { return }
        rowHold = stepController.hold ?? projection.list.sections().hold
        rowHoldRelease?.cancel()
        rowHoldRelease = Task { @MainActor in
            while let remaining = pointerGuard.remainingHold() {
                do { try await Task.sleep(for: remaining) } catch { return }
            }
            rowHold = nil
        }
    }

    private func releaseRows() {
        pointerGuard.exited()
        rowHoldRelease?.cancel()
        rowHold = nil
    }

    /// Drops a click that a newly arrived card may have moved under the pointer (LAYOUT-2.341).
    private func ifSettled(_ action: () -> Void) {
        if pointerGuard.acceptsClick() { action() }
    }

    /// With the rail, the tiles sit above the list and no card moves them (LAYOUT-2.89).
    private func ifTileSettled(_ action: () -> Void) {
        if showsProjectRail || pointerGuard.acceptsClick() { action() }
    }

    private var searchRow: some View {
        SidebarSearchField(query: $navigation.query)
            .frame(height: 30)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
    }

    private func voiceDictationButton(collapsed: Bool) -> some View {
        VoiceDictationButton(
            controller: voiceDictation,
            target: selectedVoicePaneID.flatMap { terminalManager.handle(for: $0) },
            collapsed: collapsed
        )
    }

    @ViewBuilder
    private func worktreeRows(section: SidebarWorktreeSection,
                              projection: Projection, merged: SidebarMergedRows) -> some View {
        if navigation.query.isEmpty {
            let selected = merged.selectedProjectID(for: navigation.selectedProjectID)
            ForEach(merged.projects.filter { !showsProjectRail || $0.id == selected }) { project in
                mergedProjectSection(project, merged: merged, section: section, projection: projection)
            }
        } else {
            let remote = remoteSection(projection: projection, projectFilter: nil, query: navigation.query)
            remote
            let results = projection.searchResults(query: navigation.query, repos: appState.repos, owner: owner.deviceID)
            let cloudResults = cloudAgentResults(merged: merged)
            ForEach(cloudResults, id: \.project.id) { match in
                WorktreeSearchProjectTitle(match.project.name)
                    .foregroundColor(theme.foreground)
                    .padding(.leading, SidebarWorktreeListStyle.contentInset).padding(.top, 6)
                ForEach(match.rows) { row in
                    CloudAgentSidebarRow(hosted: hostedCloudAgent(row, hostLabel: SidebarMergedRows.hostText(row, isLocal: false), projection: projection),
                                         canBecomeCard: heldRows?.keepsOutOfNeedsYou(row.row) != true,
                                         onOpen: { ifSettled { openMergedRow(row) } })
                }
            }
            if !remote.hasSearchResults, cloudResults.isEmpty, results.values.allSatisfy(\.isEmpty) {
                WorktreeSearchEmptyMessage(query: navigation.query)
                    .foregroundColor(theme.sidebarSecondaryText)
            }
            ForEach(appState.repos.filter { results[$0.id]?.isEmpty == false }) { repo in
                WorktreeSearchProjectTitle(repo.displayName)
                    .foregroundColor(theme.foreground)
                    .padding(.leading, SidebarWorktreeListStyle.contentInset).padding(.top, 6)
                ForEach(results[repo.id] ?? []) { match in
                    worktreeBlock(match.entry, repo: repo, displayName: match.row.displayName,
                        isHeldOutsideNeedsYou: heldRows?.keepsOutOfNeedsYou(match.row) == true,
                        context: projection.list.context(for: match.row),
                        projectsByID: projection.projectsByID,
                        reportContext: {
                            // Reports opened from search carry the qualified name in recent history.
                            var metadata = match.row.sidebar
                            metadata?.folders = []
                            metadata?.folderIDs = nil
                            var row = match.row.with(sidebar: metadata)
                            row.displayName = "\(repo.displayName) / \(match.row.displayName)"
                            return projection.list.context(for: row)
                        })
                }
            }
        }
    }

    private func cloudAgentResults(merged: SidebarMergedRows) -> [(project: MergedProject, rows: [MergedWorktreeRow])] {
        merged.projects.compactMap { project in
            let rows = merged.flattenedRows(for: project.id).filter {
                $0.row.cloud != nil && SidebarInteractionPolicy.matches($0.row, query: navigation.query)
            }
            return rows.isEmpty ? nil : (project, rows)
        }
    }

    /// Builds the eligible-branch list for the Add Worktree sheet,
    /// merging the latest remote-branch snapshot with the repo's
    /// currently-mounted branches (so the picker can dim/disable them)
    /// and any in-flight PR metadata. `filterText` is "" — the
    /// `BranchPicker` does live-filtering against the full list itself.
    private func currentBranchEntries(forRepo repo: RepoEntry) -> [BranchPickerEntry] {
        let snapshot = remoteBranchStore.branchesByRepo[repo.path] ?? RemoteBranchSnapshot()
        var mounted: [String: String] = [:]
        for wt in repo.worktrees where wt.state.hasOnDiskWorktree {
            mounted[wt.branch] = wt.path
        }
        let prs = prStatusStore.prsByRepoBranch[repo.path] ?? [:]
        return BranchPickerViewModel.entries(
            branchSnapshot: snapshot,
            mountedBranchToPath: mounted,
            prsByBranch: prs,
            filterText: ""
        )
    }

    private func pullDefaultBranch(for repo: RepoEntry) async -> String? {
        guard let status = defaultBranchStatus(
            for: repo,
            stats: statsStore.stats[repo.path]
        ) else {
            return nil
        }
        do {
            try await GitDefaultBranchPull.pull(repoPath: repo.path, branchName: status.branchName)
        } catch GitDefaultBranchPull.Error.gitFailed(_, let stderr) {
            return stderr
        } catch {
            return "\(error)"
        }
        let branch = repo.worktrees.first(where: { $0.path == repo.path })?.branch ?? ""
        statsStore.refresh(worktreePath: repo.path, repoPath: repo.path, branch: branch)
        return nil
    }

    /// Title + destination for the repo's "Open on <forge>…"
    /// context-menu item, or nil when the origin is unresolved or
    /// unsupported, in which case the menu omits the item
    /// (PROJECT-2.2).
    private func forgeLink(
        for repo: RepoEntry
    ) -> (menuTitle: String, url: URL)? {
        guard let origin = prStatusStore.originByRepo[repo.path],
              let presentation = ForgePresentation(origin: origin),
              let url = origin.webURL else { return nil }
        return (presentation.menuTitle, url)
    }

    private func mergedProjectIcons(_ merged: SidebarMergedRows) -> [String: Data] {
        let remoteIcons = iconStore.remoteIcons
        var localReposByMemberID: [String: RepoEntry]?
        var result: [String: Data] = [:]
        result.reserveCapacity(merged.projects.count)
        for project in merged.projects {
            guard let member = project.iconMember else { continue }
            if member.owner?.deviceID == owner.deviceID {
                let lookup = localReposByMemberID ?? {
                    let map = Dictionary(appState.repos.map { (localProjectID($0), $0) }, uniquingKeysWith: { first, _ in first })
                    localReposByMemberID = map
                    return map
                }()
                if let repo = lookup[member.id], let data = iconStore.iconData(for: repo) {
                    result[project.id] = data
                }
            } else if let data = remoteIcons[.init(member)] {
                result[project.id] = data
            }
        }
        return result
    }

    @ViewBuilder
    private func mergedProjectSection(_ project: MergedProject, merged: SidebarMergedRows, section: SidebarWorktreeSection,
                                      projection: Projection) -> some View {
        let rows = mergedProjectRows(project, merged: merged, section: section, projection: projection)
        if showsProjectRail {
            rows
        } else if let repo = localRepo(in: project) {
            DisclosureGroup(isExpanded: Binding(
                get: { !repo.isCollapsed },
                set: { expanded in
                    if let index = appState.repos.firstIndex(where: { $0.id == repo.id }) {
                        appState.repos[index].isCollapsed = !expanded
                    }
                }
            )) { rows } label: {
                HStack(spacing: 6) {
                    Text(project.name).foregroundColor(theme.foreground).fontWeight(.semibold)
                    Spacer()
                }
                .rightClickMenu { buildProjectMenu(project.representative, merged: merged) }
            }
        } else {
            let key = Self.folderKey(project)
            DisclosureGroup(isExpanded: Binding(
                get: { !collapsedMergedFolders.contains(key) },
                set: { expanded in
                    if expanded { collapsedMergedFolders.remove(key) } else { collapsedMergedFolders.insert(key) }
                }
            )) { rows } label: {
                Text(project.name).foregroundColor(theme.foreground).fontWeight(.semibold)
            }
        }
    }

    private func activeLiftedPinnedRowID(for projectID: String) -> String? {
        guard let active = ActiveWorktreeDrag.shared.current,
              active.projectID == projectID, active.isPinned else { return nil }
        return active.rowID
    }

    private func openUnpinPreviewAtTop(for projectID: String, projection: Projection) {
        let activity = projection.list.sections(projectID: projectID, holding: heldRows)
        let section: UnpinListDragPreview.Section = if !activity.needsYou.isEmpty {
            .needsYou
        } else if !activity.working.isEmpty {
            .working
        } else if !activity.recent.isEmpty {
            .recent
        } else {
            .empty
        }
        dragPreview.updateUnpin(
            .init(projectID: projectID, section: section, insertionIndex: 0),
            liftedRowID: activeLiftedPinnedRowID(for: projectID)
        )
    }

    private func openUnpinPreviewAtEndIfNeeded(for projectID: String, projection: Projection) {
        if let existing = dragPreview.unpin, existing.projectID == projectID {
            dragPreview.updateUnpin(existing, liftedRowID: activeLiftedPinnedRowID(for: projectID))
            return
        }
        let activity = projection.list.sections(projectID: projectID, holding: heldRows)
        let preview: UnpinListDragPreview = if !activity.recent.isEmpty {
            .init(projectID: projectID, section: .recent, insertionIndex: activity.recent.count)
        } else if !activity.working.isEmpty {
            .init(projectID: projectID, section: .working, insertionIndex: activity.working.count)
        } else if !activity.needsYou.isEmpty {
            .init(projectID: projectID, section: .needsYou, insertionIndex: activity.needsYou.count)
        } else {
            .init(projectID: projectID, section: .empty, insertionIndex: 0)
        }
        dragPreview.updateUnpin(preview, liftedRowID: activeLiftedPinnedRowID(for: projectID))
    }

    private func unpinPlaceholder(projectID: String, section: UnpinListDragPreview.Section, insertionIndex: Int) -> some View {
        WorktreeUnpinDropPlaceholder()
            .modifier(UnpinWorktreeDropTarget(
                projectID: projectID,
                isEnabled: navigation.query.isEmpty,
                showsHighlight: false,
                onHover: { _, _ in
                    dragPreview.updateUnpin(
                        .init(projectID: projectID, section: section, insertionIndex: insertionIndex),
                        liftedRowID: activeLiftedPinnedRowID(for: projectID)
                    )
                },
                onExit: { dragPreview.scheduleClearUnpin(for: projectID) },
                onDrop: { drop in
                    dragPreview.clearAll()
                    return handleUnpinDrop(drop, projectID: projectID)
                }
            ))
            .modifier(MergedRowInsets(projectColumn: showsProjectRail))
    }

    @ViewBuilder
    private func temporarySectionRows(
        _ rows: [MergedWorktreeRow],
        section: UnpinListDragPreview.Section,
        projectID: String,
        projection: Projection
    ) -> some View {
        let previewIndex = (dragPreview.unpin?.projectID == projectID && dragPreview.unpin?.section == section)
            ? dragPreview.unpin?.insertionIndex : nil
        ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
            if previewIndex == index {
                unpinPlaceholder(projectID: projectID, section: section, insertionIndex: index)
            }
            mergedRow(
                row,
                projectID: projectID,
                section: section,
                rowIndex: index,
                sectionCount: rows.count,
                projection: projection
            )
        }
        if previewIndex == rows.count {
            unpinPlaceholder(projectID: projectID, section: section, insertionIndex: rows.count)
        }
    }

    private func sectionHeaderUnpinTarget<Content: View>(
        _ content: Content,
        projectID: String,
        section: UnpinListDragPreview.Section
    ) -> some View {
        content.modifier(UnpinWorktreeDropTarget(
            projectID: projectID,
            isEnabled: navigation.query.isEmpty,
            showsHighlight: false,
            onHover: { _, _ in
                dragPreview.updateUnpin(
                    .init(projectID: projectID, section: section, insertionIndex: 0),
                    liftedRowID: activeLiftedPinnedRowID(for: projectID)
                )
            },
            onExit: { dragPreview.scheduleClearUnpin(for: projectID) },
            onDrop: { drop in
                dragPreview.clearAll()
                return handleUnpinDrop(drop, projectID: projectID)
            }
        ))
    }

    @ViewBuilder
    private func mergedProjectRows(_ project: MergedProject, merged: SidebarMergedRows, section: SidebarWorktreeSection,
                                   projection: Projection) -> some View {
        let projectSections = projection.list.sections(projectID: project.id, holding: heldRows)
        let activity = projectSections.placed(in: section)
        if section != .tasks {
            pinnedTiles(activity.pinned, project: project, projection: projection)
            // Without the rail every project is listed, each with its own line (LAYOUT-2.227).
            if section == .all, let member = addWorktreeTarget(for: project, merged: merged),
               canAddWorktree(to: member, merged: merged) {
                newWorktreeLine(project.name) { presentAddWorktree(member: member, project: project) }
                    .disabled(localRepo(in: project) == nil && remoteProjectOperationInProgress)
                    .modifier(UnpinWorktreeDropTarget(
                        projectID: project.id,
                        isEnabled: navigation.query.isEmpty,
                        showsHighlight: false,
                        onHover: { _, _ in openUnpinPreviewAtTop(for: project.id, projection: projection) },
                        onExit: { dragPreview.scheduleClearUnpin(for: project.id) },
                        onDrop: { drop in
                            dragPreview.clearAll()
                            return handleUnpinDrop(drop, projectID: project.id)
                        }
                    ))
                    .listRowInsets(EdgeInsets(top: 0, leading: -20, bottom: 0, trailing: 0))
            }
        }
        if section != .pinned {
            if dragPreview.unpin?.projectID == project.id && dragPreview.unpin?.section == .empty {
                unpinPlaceholder(projectID: project.id, section: .empty, insertionIndex: 0)
            }
            if !activity.needsYou.isEmpty {
                sectionHeaderUnpinTarget(
                    WorktreeListSectionTitle("Needs you", count: activity.needsYou.count, tone: .attention),
                    projectID: project.id,
                    section: .needsYou
                )
                temporarySectionRows(activity.needsYou, section: .needsYou, projectID: project.id, projection: projection)
            }
            if !activity.working.isEmpty {
                sectionHeaderUnpinTarget(
                    WorktreeListSectionTitle(WorktreeListSectionTitle.workingLabel(count: activity.working.count), tone: .standard(theme.sidebarDimIcon)),
                    projectID: project.id,
                    section: .working
                )
                temporarySectionRows(activity.working, section: .working, projectID: project.id, projection: projection)
            }
            if !activity.recent.isEmpty {
                sectionHeaderUnpinTarget(
                    WorktreeListSectionTitle("Recent", tone: .standard(theme.sidebarDimIcon)),
                    projectID: project.id,
                    section: .recent
                )
                temporarySectionRows(activity.recent, section: .recent, projectID: project.id, projection: projection)
            }
            // Branch restoration needs occupied names from the separate pin shelf too.
            WorktreeQueueSections(sections: projectSections, color: theme.sidebarDimIcon,
                                  disclosure: $queueDisclosure[project: project.id], dirty: hasLocalEdits) { item in
                mergedRow(item, projectID: project.id, section: .recent, rowIndex: 0, sectionCount: 1, projection: projection)
            } branches: { parent in
                await unmountedBranches(on: parent)
            } restore: { parent, name, branch in
                restoreDeletedWorktree(name, branchName: branch, on: parent)
            }
            .id(project.id)
            ForEach(merged.offlineHosts(for: project.id), id: \.self) { host in
                Text("\(host) is offline")
                    .font(.caption).italic()
                    .foregroundColor(theme.sidebarDimIcon)
                    .padding(.horizontal, 8).padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// LAYOUT-2.113: a temporary row dropped on the grid's empty space pins it.
    /// LAYOUT-2.318: matching pinned worktrees across hosts stack into a pile that
    /// fans out inline inside the shelf when clicked.
    /// LAYOUT-2.324: dragging a worktree over the shelf opens a live placeholder slot.
    @ViewBuilder
    private func pinnedTiles(_ rows: [MergedWorktreeRow], project: MergedProject,
                             projection: Projection) -> some View {
        let selectedRowID = rows.first(where: isSelectedPinnedRow)?.id
        let shelf = pinnedTileCache.entry(
            for: projection.list,
            projectID: project.id,
            rows: rows,
            localDeviceID: owner.deviceID,
            selectedRowID: selectedRowID
        )
        let items = shelf.items
        let labels = shelf.labels
        let repo = localRepo(in: project)
        let activePreview = dragPreview.pinned?.projectID == project.id ? dragPreview.pinned : nil
        PinnedTileShelfContent(
            items: items,
            expandedPileID: expandedPinnedPile?.expandedPileID(for: project.id),
            dragPreview: activePreview,
            columns: PinnedTile.macColumns,
            spacing: 6,
            onCollapse: { expandedPinnedPile = nil },
            single: { row in
                pinnedTile(
                    row,
                    projectID: project.id,
                    shelfItems: items,
                    word: labels.words[row.id] ?? row.relativeName,
                    badge: labels.badges[row.id] ?? nil,
                    isAnchor: row.row.isMainCheckout,
                    projection: projection
                )
            },
            pile: { pile in
                pinnedTilePile(pile, project: project, shelfItems: items, localRepo: repo, selectedRowID: selectedRowID, projection: projection)
            },
            fanned: { pile, row in
                pinnedTile(
                    row,
                    projectID: project.id,
                    shelfItems: items,
                    word: pile.hostDisplayName(for: row, localDeviceID: owner.deviceID),
                    badge: pile.fannedSubtitle(for: row),
                    isAnchor: false,
                    hostForLabel: row.hostID == owner.deviceID ? "This Mac" : nil,
                    onSelectOverride: {
                        openMergedRow(row)
                        expandedPinnedPile = nil
                    },
                    projection: projection
                )
            },
            placeholder: {
                pinnedPlaceholderTile(projectID: project.id, items: items, preview: activePreview)
            }
        )
        .pinnedTileShelf()
        .modifier(PinnedWorktreeDropTarget(
            projectID: project.id,
            isEnabled: navigation.query.isEmpty,
            onHover: {
                let lifted = activeLiftedPinnedRowID(for: project.id)
                if let existing = dragPreview.pinned, existing.projectID == project.id, existing.insertionIndex != nil {
                    dragPreview.updatePinned(existing)
                } else {
                    let remaining = PinnedShelfDragPreview.remainingItems(from: items, liftedRowID: lifted)
                    dragPreview.updatePinned(.init(projectID: project.id, liftedRowID: lifted, insertionIndex: remaining.count))
                }
            },
            onExit: {
                dragPreview.scheduleClearPinned(for: project.id, liftedRowID: activeLiftedPinnedRowID(for: project.id))
            },
            onDrop: { drop in
                commitPinnedPreviewDrop(drop, projectID: project.id, items: items)
            }
        ))
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .listRowInsets(EdgeInsets(top: 0, leading: showsProjectRail ? 0 : -12, bottom: 0, trailing: 0))
        .listRowSeparator(.hidden)
        .id(Self.shelfID(projectID: project.id))
    }

    private func pinnedPlaceholderTile(
        projectID: String,
        items: [PinnedTileItem],
        preview: PinnedShelfDragPreview?
    ) -> some View {
        PinnedTileDropPlaceholder(showsPinGlyph: preview?.liftedRowID == nil)
            .modifier(PinnedTileDropTarget(
                projectID: projectID,
                isEnabled: navigation.query.isEmpty,
                onHover: { _ in
                    if let current = dragPreview.pinned, current.projectID == projectID {
                        dragPreview.updatePinned(current)
                    }
                },
                onExit: {
                    dragPreview.scheduleClearPinned(for: projectID, liftedRowID: activeLiftedPinnedRowID(for: projectID))
                },
                onDrop: { drop, _ in
                    commitPinnedPreviewDrop(drop, projectID: projectID, items: items)
                }
            ))
    }

    private func updatePinnedPreview(projectID: String, targetItemID: String, after: Bool, in items: [PinnedTileItem]) {
        let lifted = activeLiftedPinnedRowID(for: projectID)
        let index = PinnedShelfDragPreview.insertionIndex(
            forTargetItemID: targetItemID,
            after: after,
            in: items,
            liftedRowID: lifted
        )
        dragPreview.updatePinned(.init(projectID: projectID, liftedRowID: lifted, insertionIndex: index))
    }

    private func commitPinnedPreviewDrop(_ drop: WorktreeRowDrop, projectID: String, items: [PinnedTileItem]) -> Bool {
        let preview = dragPreview.pinned?.projectID == projectID ? dragPreview.pinned : nil
        dragPreview.clearAll()
        if let preview, let insertionIndex = preview.insertionIndex {
            let destination = PinnedShelfDragPreview.dropDestination(
                forInsertionIndex: insertionIndex,
                in: items,
                liftedRowID: preview.liftedRowID
            )
            return handlePinnedDrop(drop, targetRowID: destination.targetRowID, after: destination.after, projectID: projectID)
        }
        return handlePinnedDrop(drop, targetRowID: nil, after: true, projectID: projectID)
    }

    private func isSelectedPinnedRow(_ row: MergedWorktreeRow) -> Bool {
        stepController.drawsSelected(row.id, isSelected: isOpenPinnedRow(row))
    }

    private func isOpenPinnedRow(_ row: MergedWorktreeRow) -> Bool {
        if let selectedCloudAgentID { return selectedCloudAgentID == row.id }
        if row.hostID == owner.deviceID {
            return selectedRemoteIdentity == nil && selectedLocalWorktreePath == row.row.path
        }
        guard let selectedRemoteIdentity, selectedRemoteWorktreePath == row.row.path,
              let mac = remoteMacsModel.remoteMac(delivering: row.row) else { return false }
        return selectedRemoteIdentity == RemoteMacIdentity(mac)
    }

    private func pinnedTilePile(_ pile: PinnedTilePile, project: MergedProject, shelfItems: [PinnedTileItem],
                                localRepo: RepoEntry?,
                                selectedRowID: String?, projection: Projection) -> some View {
        let rep = pile.representative(selectedRowID: selectedRowID)
        let isSelected = selectedRowID != nil && rep.id == selectedRowID
        let word = PinnedTile.word(for: rep.row)
        let hostBadge = isSelected ? pile.hostDisplayName(for: rep, localDeviceID: owner.deviceID) : nil

        // Resolve each host's delivery/context once for both aggregate state and hover summary.
        var statusesByID: [String: SidebarRowStatus] = [:]
        var statesByID: [String: PinnedTileState] = [:]
        statusesByID.reserveCapacity(pile.rows.count)
        statesByID.reserveCapacity(pile.rows.count)
        for row in pile.rows {
            if row.hostID == owner.deviceID {
                let context = projection.list.context(for: row.row)
                statesByID[row.id] = PinnedTileState.resolve(context: context, isCached: false)
                statusesByID[row.id] = SidebarRowStatus.resolve(context: context, worktree: context.worktree, isCached: false)
            } else if remoteMacsModel.remoteMac(delivering: row.row) != nil {
                let isCached = row.availability == .wakeable
                let context = projection.remoteContext(for: row.row)
                statesByID[row.id] = PinnedTileState.resolve(context: context, isCached: isCached)
                statusesByID[row.id] = SidebarRowStatus.resolve(context: context, worktree: row.row, isCached: isCached)
            } else {
                statesByID[row.id] = .asleep
                statusesByID[row.id] = SidebarRowStatus.none
            }
        }
        let state = pile.aggregateState { statesByID[$0.id] ?? .asleep }

        let repProject: SidebarProject
        let repImageData: Data?
        if rep.hostID == owner.deviceID, let repo = localRepo,
           let worktree = repo.worktrees.first(where: { $0.path == rep.row.path }) {
            let projectID = localProjectID(repo)
            repProject = projection.projectsByID[projectID]
                ?? SidebarProject(id: projectID, repositoryID: repo.id.uuidString, name: repo.displayName)
            repImageData = worktree.path == repo.path ? iconStore.iconData(for: repo) : iconStore.drawingData(for: worktree)
        } else {
            let projectID = SidebarProjection.projectID(rep.row)
            repProject = projection.projectsByID[projectID]
                ?? SidebarProject(id: projectID, repositoryID: rep.row.repositoryID ?? projectID, name: rep.row.repoDisplayName)
            if rep.row.isMainCheckout {
                repImageData = iconStore.remoteIcons[.init(rep.row)]
            } else if case .drawing(let revision, _) = rep.row.iconIdentity {
                repImageData = iconStore.remoteDrawingCache.images[revision]
            } else {
                repImageData = nil
            }
        }

        let expand = {
            ifTileSettled {
                stepController.cancel()
                expandedPinnedPile = PinnedPileSelection(projectID: project.id, pileID: pile.id)
                let openRowID = pile.rows.first(where: isOpenPinnedRow)?.id
                if let row = pile.rowToOpen(openRowID: openRowID, recentRowIDs: navigation.recentlyOpenedRowIDs, hasRoute: hasRoute) {
                    openMergedRow(row)
                }
            }
        }
        let anchor = pile.slotAnchor
        return PinnedTilePileFace(
            identity: rep.row.iconIdentity,
            project: repProject,
            imageData: repImageData,
            word: word,
            hostBadge: hostBadge,
            hostCount: pile.rows.count,
            state: state,
            isSelected: isSelected,
            isAnchor: pile.isMainCheckout
        )
        .overlay {
            WorktreeDragSourceOverlay(payload: nil, onClick: expand)
        }
        .modifier(PinnedTileDropTarget(
            projectID: project.id,
            isEnabled: navigation.query.isEmpty && !anchor.row.state.isInFlight,
            onHover: { after in
                updatePinnedPreview(projectID: project.id, targetItemID: pile.id, after: after, in: shelfItems)
            },
            onExit: {
                dragPreview.scheduleClearPinned(for: project.id, liftedRowID: activeLiftedPinnedRowID(for: project.id))
            }
        ) { drop, after in
            dragPreview.clearAll()
            if handlePinnedDrop(drop, targetRowID: anchor.id, after: after, projectID: project.id) {
                return true
            }
            if case .worktree(let payload) = drop, let repo = localRepo {
                let localMember = pile.rows.first(where: { $0.hostID == owner.deviceID })
                let localTarget = localMember.flatMap { member in
                    repo.worktrees.first {
                        $0.path == member.row.path && SidebarHostNavigation.isPinned($0, in: repo) && !$0.state.isInFlight
                    }
                }
                return WorktreeDropReorder.pin(payload, repoID: repo.id, targetWorktreeID: localTarget?.id,
                                               placement: after ? .after : .before, to: &appState)
            }
            return false
        })
        .help(pile.hoverText(word: word, localDeviceID: owner.deviceID) { statusesByID[$0.id] ?? .none })
        .pinnedTileAccessibility(
            label: pile.accessibilityLabel(word: word, selectedHost: hostBadge, state: state),
            isSelected: isSelected,
            open: expand
        )
    }

    @ViewBuilder
    private func pinnedTile(_ row: MergedWorktreeRow, projectID: String, shelfItems: [PinnedTileItem],
                            word: String, badge: String?,
                            isAnchor: Bool = false,
                            hostForLabel: String? = nil, onSelectOverride: (() -> Void)? = nil,
                            projection: Projection) -> some View {
        if case .cloud = rowOwner(row) {
            CloudAgentSidebarTile(hosted: hostedCloudAgent(row, hostLabel: badge, projection: projection), word: word, host: row.hostLabel,
                                  onOpen: { ifTileSettled(onSelectOverride ?? { openMergedRow(row) }) })
        } else if row.hostID == owner.deviceID,
           let local = localWorktreesByPath[row.row.path] {
            localPinnedTile(local.worktree, repo: local.repo, row: row, mergedProjectID: projectID, shelfItems: shelfItems,
                            word: word, badge: badge, isAnchor: isAnchor, hostForLabel: hostForLabel,
                            onSelectOverride: onSelectOverride, context: projection.list.context(for: row.row),
                            projectsByID: projection.projectsByID)
        } else if let mac = remoteMacsModel.remoteMac(delivering: row.row) {
            remoteSection(projection: projection, projectFilter: nil, singleRow: .init(worktree: row.row, remoteMac: mac, displayName: row.relativeName,
                          hostLabel: badge, isCached: row.availability == .wakeable, isTile: true, isAnchorTile: isAnchor, tileWord: word, projectID: projectID, rowID: row.id,
                          onOpen: { ifTileSettled(onSelectOverride ?? { openMergedRow(row) }) },
                          onOpenPane: { context in Task { _ = await openReport(context) } },
                          onHover: { after in
                              updatePinnedPreview(projectID: projectID, targetItemID: row.id, after: after, in: shelfItems)
                          },
                          onExit: {
                              dragPreview.scheduleClearPinned(for: projectID, liftedRowID: activeLiftedPinnedRowID(for: projectID))
                          },
                          onDrop: { drop, after in
                              dragPreview.clearAll()
                              return handlePinnedDrop(drop, targetRowID: row.id, after: after, projectID: projectID)
                          }))
        } else {
            unreachablePinnedTile(row, word: word, badge: badge, isAnchor: isAnchor, projectsByID: projection.projectsByID)
        }
    }

    /// A pinned agent this Mac can't route to right now keeps its place in the
    /// grid, drawn like a sleeping host's tile, instead of leaving an empty cell.
    private func unreachablePinnedTile(_ row: MergedWorktreeRow, word: String, badge: String?,
                                       isAnchor: Bool = false,
                                       projectsByID: [String: SidebarProject]) -> some View {
        let projectID = SidebarProjection.projectID(row.row)
        let project = projectsByID[projectID]
            ?? SidebarProject(id: projectID, repositoryID: row.row.repositoryID ?? projectID, name: row.row.repoDisplayName)
        let host = row.hostLabel.isEmpty ? nil : row.hostLabel
        return PinnedTileFace(identity: row.row.iconIdentity, project: project, imageData: nil, word: word,
                              hostBadge: badge, state: .asleep, isSelected: false, isAnchor: isAnchor)
            .help(PinnedTile.hoverText(name: row.relativeName, host: host, status: .none) + "\nCan't be opened from this Mac right now")
            .pinnedTileAccessibility(name: row.relativeName, host: host, state: .asleep, isSelected: false) {}
    }

    private func localPinnedTile(_ worktree: WorktreeEntry, repo: RepoEntry, row: MergedWorktreeRow,
                                 mergedProjectID: String, shelfItems: [PinnedTileItem],
                                 word: String, badge: String?,
                                 isAnchor: Bool = false,
                                 hostForLabel: String? = nil, onSelectOverride: (() -> Void)? = nil,
                                 context: SidebarWorktreeContext,
                                 projectsByID: [String: SidebarProject]) -> some View {
        let isActive = stepController.drawsSelected(row.id, isSelected: selectedLocalWorktreePath == worktree.path && selectedRemoteIdentity == nil)
        let status = SidebarRowStatus.resolve(context: context, worktree: context.worktree, isCached: false)
        let state = PinnedTileState.resolve(context: context, isCached: false)
        let isMain = worktree.path == repo.path
        let projectID = localProjectID(repo)
        let project = projectsByID[projectID]
            ?? SidebarProject(id: projectID, repositoryID: repo.id.uuidString, name: repo.displayName)
        let select = { ifTileSettled(onSelectOverride ?? { onSelect(worktree.path) }) }
        return PinnedTileFace(identity: context.worktree.iconIdentity, project: project,
                              imageData: isMain ? iconStore.iconData(for: repo) : iconStore.drawingData(for: worktree),
                              word: word,
                              hostBadge: badge, state: state, isSelected: isActive, isAnchor: isAnchor)
            .rightClickMenu(anchored: { anchor in buildWorktreeMenu(worktree, repo: repo, context: context, window: anchor.window) })
            .overlay {
                WorktreeDragSourceOverlay(
                    payload: WorktreeReorderTarget.canDrag(worktree, in: repo, isEnabled: navigation.query.isEmpty)
                        ? TransferableWorktreeMove(repoID: repo.id, worktreeID: worktree.id) : nil,
                    reference: worktree.state.hasOnDiskWorktree ? WorktreeReference(path: worktree.path, host: nil) : nil,
                    previewLabel: word,
                    dragInfo: .init(projectID: mergedProjectID, rowID: row.id, isPinned: true),
                    onClick: select)
            }
            .modifier(PinnedTileDropTarget(
                projectID: mergedProjectID,
                isEnabled: navigation.query.isEmpty && !worktree.state.isInFlight,
                onHover: { after in
                    updatePinnedPreview(projectID: mergedProjectID, targetItemID: row.id, after: after, in: shelfItems)
                },
                onExit: {
                    dragPreview.scheduleClearPinned(for: mergedProjectID, liftedRowID: activeLiftedPinnedRowID(for: mergedProjectID))
                }
            ) { drop, after in
                dragPreview.clearAll()
                if handlePinnedDrop(drop, targetRowID: row.id, after: after, projectID: mergedProjectID) { return true }
                return drop.apply(repoID: repo.id, targetWorktreeID: worktree.id, placement: after ? .after : .before,
                                  allowsReordering: true, to: &appState) != .rejected
            })
            .modifier(PinnedTileHoverCard(name: row.relativeName, host: hostForLabel, status: status))
            .pinnedTileAccessibility(name: row.relativeName, host: hostForLabel, state: state, isSelected: isActive, open: select)
    }

    /// LAYOUT-2.227: where a new worktree starts, directly under the tiles.
    private func newWorktreeLine(_ projectName: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: "plus").font(.system(size: 12, weight: .medium)).frame(width: 18)
                Text(ProjectActionLabels.addWorktree).font(.system(size: 12))
                Spacer(minLength: 0)
            }
            .foregroundColor(theme.sidebarSecondaryText)
            .padding(.horizontal, 8).padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(ProjectActionLabels.addWorktree(to: projectName))
        .accessibilityLabel(ProjectActionLabels.addWorktree(to: projectName))
    }

    /// One row, drawn by whichever view owns its data: local rows read live
    /// terminal state, remote rows read their host's report.
    @ViewBuilder
    private func mergedRow(_ row: MergedWorktreeRow,
                           projectID: String,
                           section: UnpinListDragPreview.Section,
                           rowIndex: Int,
                           sectionCount: Int,
                           projection: Projection) -> some View {
        let onUnpinHover: @MainActor (Bool) -> Void = { after in
            let index = UnpinListDragPreview.insertionIndex(forRowAt: rowIndex, after: after, count: sectionCount)
            dragPreview.updateUnpin(
                .init(projectID: projectID, section: section, insertionIndex: index),
                liftedRowID: activeLiftedPinnedRowID(for: projectID)
            )
        }
        let onUnpinExit: @MainActor () -> Void = {
            dragPreview.scheduleClearUnpin(for: projectID)
        }
        let onUnpinDrop: @MainActor (WorktreeRowDrop) -> Bool = { drop in
            dragPreview.clearAll()
            return handleUnpinDrop(drop, projectID: projectID)
        }
        if case .cloud = rowOwner(row) {
            CloudAgentSidebarRow(hosted: hostedCloudAgent(row, hostLabel: SidebarMergedRows.hostText(row, isLocal: false), projection: projection),
                                 canBecomeCard: heldRows == nil || section == .needsYou,
                                 onOpen: { ifSettled { openMergedRow(row) } })
                .modifier(MergedRowInsets(projectColumn: showsProjectRail))
        } else if row.hostID == owner.deviceID,
           let local = localWorktreesByPath[row.row.path] {
            worktreeBlock(local.worktree, repo: local.repo, displayName: row.relativeName,
                          hostLabel: SidebarMergedRows.hostText(row, isLocal: true), scrollID: row.id,
                          isHeldOutsideNeedsYou: heldRows != nil && section != .needsYou,
                          dragProjectID: projectID,
                          dragRowID: row.id,
                          onUnpinHover: onUnpinHover,
                          onUnpinExit: onUnpinExit,
                          onUnpinDrop: onUnpinDrop,
                          context: projection.list.context(for: row.row),
                          projectsByID: projection.projectsByID)
                .modifier(MergedRowInsets(projectColumn: showsProjectRail))
        } else if let mac = remoteMacsModel.remoteMac(delivering: row.row) {
            remoteSection(projection: projection, projectFilter: nil, singleRow: .init(worktree: row.row, remoteMac: mac, displayName: row.relativeName,
                          hostLabel: SidebarMergedRows.hostText(row, isLocal: false), isCached: row.availability == .wakeable,
                          projectID: projectID, rowID: row.id, isHeldOutsideNeedsYou: heldRows != nil && section != .needsYou,
                          onOpen: { ifSettled { openMergedRow(row) } },
                          onOpenPane: { context in ifSettled { Task { _ = await openReport(context) } } },
                          onDrop: { drop, after in
                              dragPreview.clearAll()
                              return handlePinnedDrop(drop, targetRowID: row.id, after: after, projectID: projectID)
                          },
                          onUnpinHover: onUnpinHover,
                          onUnpinExit: onUnpinExit,
                          onUnpinDrop: onUnpinDrop))
                .modifier(MergedRowInsets(projectColumn: showsProjectRail))
        }
    }

    private func resolveDroppedRow(_ drop: WorktreeRowDrop, in rows: [MergedWorktreeRow]) -> MergedWorktreeRow? {
        switch drop {
        case .worktree(let payload):
            let path = appState.repos.first { $0.id == payload.repoID }?.worktrees.first { $0.id == payload.worktreeID }?.path
            return rows.first { $0.hostID == owner.deviceID && $0.row.path == path }
        case .remote(let payload):
            return rows.first {
                $0.row.path == payload.path
                    && ($0.hostID == payload.deviceID || remoteMacsModel.remoteMac(delivering: $0.row)?.id == payload.deviceID)
            }
        }
    }

    /// Handles drops onto the pinned shelf (`targetRowID == nil`) or a pinned tile
    /// (`targetRowID != nil`): reorders pinned rows and pins eligible temporary rows
    /// across local and remote hosts (LAYOUT-2.113, LAYOUT-2.206, LAYOUT-2.323, LAYOUT-2.324).
    private func handlePinnedDrop(_ drop: WorktreeRowDrop, targetRowID: String?,
                                  after: Bool, projectID: String) -> Bool {
        let merged = mergedSidebar
        let rows = merged.flattenedRows(for: projectID)
        guard let sourceRow = resolveDroppedRow(drop, in: rows) else { return false }
        let targetRow = targetRowID.flatMap { id in rows.first { $0.id == id } }
        if targetRowID != nil, targetRow == nil { return false }

        if sourceRow.row.isMainCheckout || sourceRow.row.sidebar?.isPinned == true {
            guard let targetRow else { return false }
            guard let move = merged.pinnedMove(source: sourceRow.id, target: targetRow.id, after: after, projectID: projectID,
                                               isWritable: { row in
                                                   row.row.sidebar?.pinnedRank != nil && (isReachable(host: row.hostID) || row.id == sourceRow.id)
                                               }) else { return true }
            apply(move)
            return true
        }

        guard let pinAction = merged.pinnedPin(source: sourceRow.id, target: targetRow?.id, after: after, projectID: projectID,
                                               isWritable: { row in
                                                   row.row.sidebar?.pinnedRank != nil && isReachable(host: row.hostID)
                                               }) else { return false }
        apply(pinAction)
        return true
    }

    /// Handles dropping a pinned linked worktree out of Pinned Agents into its
    /// project's temporary worktree area to unpin it (LAYOUT-2.321, LAYOUT-2.323).
    private func handleUnpinDrop(_ drop: WorktreeRowDrop, projectID: String) -> Bool {
        let merged = mergedSidebar
        let rows = merged.flattenedRows(for: projectID)
        guard let sourceRow = resolveDroppedRow(drop, in: rows),
              let moving = merged.pinnedUnpin(source: sourceRow.id, projectID: projectID) else { return false }
        expandedPinnedPile = nil
        if moving.hostID == owner.deviceID, let repositoryID = moving.row.repositoryID {
            return SidebarHostNavigation.unpinWorktree(in: &appState, repositoryID: repositoryID, worktreeID: moving.row.path)
        }
        if let mac = remoteMacsModel.remoteMac(delivering: moving.row) {
            Task { @MainActor in
                do {
                    if moving.availability == .wakeable { try await remoteMacsModel.wake(mac) }
                    try await remoteMacsModel.setWorktreePinned(false, rank: nil, worktree: moving.row, on: mac)
                } catch { navigationError = error.localizedDescription }
            }
            return true
        }
        return false
    }

    private func apply(_ pin: SidebarMergedRows.PinnedPinAction) {
        if pin.source.hostID == owner.deviceID, let repositoryID = pin.source.row.repositoryID {
            SidebarHostNavigation.setWorktreePinned(true, repositoryID: repositoryID, worktreeID: pin.source.row.path, rank: pin.rank, in: &appState)
        } else if let mac = remoteMacsModel.remoteMac(delivering: pin.source.row) {
            Task { @MainActor in
                do {
                    if pin.source.availability == .wakeable { try await remoteMacsModel.wake(mac) }
                    try await remoteMacsModel.setWorktreePinned(true, rank: pin.rank, worktree: pin.source.row, on: mac)
                } catch { navigationError = error.localizedDescription }
            }
        }
        if !pin.rebalanced.isEmpty {
            apply(.ranks(pin.rebalanced))
        }
    }

    private func handleRowDrop(_ drop: WorktreeRowDrop, target: String, targetHost: RemoteDeviceID, after: Bool) -> Bool {
        let merged = mergedSidebar
        // Not the selected project: without the rail, every project is on screen.
        guard let projectID = merged.projectID(holdingRowAt: target, on: targetHost),
              let targetRow = merged.flattenedRows(for: projectID).first(where: { $0.hostID == targetHost && $0.row.path == target }) else { return false }
        return handlePinnedDrop(drop, targetRowID: targetRow.id, after: after, projectID: projectID)
    }

    private func isReachable(host: RemoteDeviceID?) -> Bool {
        host == owner.deviceID || remoteMacsModel.savedRemoteMacs.contains {
            let identity = RemoteMacIdentity($0)
            return remoteMacsModel.connectionState(for: identity) == .connected
                && ($0.id == host || (remoteMacsModel.paneFeedFailure(for: identity) == nil
                    && remoteMacsModel.worktreePanesByRemote[identity]?.contains(where: { $0.origin?.deviceID == host }) == true))
        }
    }

    private func apply(_ move: SidebarMergedRows.PinnedMove) {
        switch move {
        case .legacy(let source, let target, let after):
            guard let mac = remoteMacsModel.remoteMac(delivering: source.row) else { return }
            Task { @MainActor in
                do {
                    if source.availability == .wakeable { try await remoteMacsModel.wake(mac) }
                    try await remoteMacsModel.moveWorktree(source.row, relativeTo: target.row, after: after, on: mac)
                } catch { navigationError = error.localizedDescription }
            }
        case .ranks(let writes):
            for write in writes {
                if write.row.hostID == owner.deviceID, let repositoryID = write.row.row.repositoryID {
                    SidebarHostNavigation.setPinnedRank(write.rank, worktreeID: write.row.row.path, repositoryID: repositoryID, in: &appState)
                } else if let mac = remoteMacsModel.remoteMac(delivering: write.row.row) {
                    Task { @MainActor in
                        do {
                            // Moving a sleeping host's row needs that host, so it wakes.
                            if write.row.availability == .wakeable { try await remoteMacsModel.wake(mac) }
                            try await remoteMacsModel.setPinnedRank(write.rank, worktree: write.row.row, on: mac)
                        } catch { navigationError = error.localizedDescription }
                    }
                }
            }
        }
    }

    private func write(_ writes: [(member: SidebarProject, rank: String, changedAt: Double)]) {
        for write in writes {
            if write.member.owner?.deviceID == owner.deviceID {
                SidebarHostNavigation.setProjectRank(write.rank, changedAt: write.changedAt, repositoryID: write.member.repositoryID, in: &appState)
            } else {
                Task { @MainActor in
                    do { try await remoteMacsModel.setProjectRank(write.rank, changedAt: write.changedAt, for: write.member) }
                    catch { navigationError = error.localizedDescription }
                }
            }
        }
    }

    private func unmountedBranches(on parent: MergedWorktreeRow) async -> [String]? {
        guard let id = parent.row.repositoryID else { return nil }
        if parent.hostID == owner.deviceID {
            if remoteBranchStore.branchesByRepo[id] == nil {
                await withCheckedContinuation { continuation in
                    remoteBranchStore.refresh(repoPath: id) { continuation.resume() }
                }
            }
            guard let repo = appState.repos.first(where: { $0.path == id }) else { return nil }
            return currentBranchEntries(forRepo: repo).filter { $0.source == .local && $0.mountedWorktreePath == nil }.map(\.name)
        }
        guard let mac = remoteMacsModel.remoteMac(delivering: parent.row),
              let repos = try? await remoteMacsModel.repositories(on: mac, includeRelayed: true) else { return nil }
        return repos.first { $0.id == id }?.branches.filter { $0.source == .local && $0.mountedWorktreeID == nil }.map(\.name)
    }

    private func restoreDeletedWorktree(_ name: String, branchName: String, on parent: MergedWorktreeRow) {
        guard let repositoryID = parent.row.repositoryID else { return }
        Task { @MainActor in
            let branch = BranchSelection.useExisting(name: branchName, source: .local)
            var agent = WorktreeAgentConfiguration()
            agent.launchAgent = false
            if parent.hostID == owner.deviceID, let repo = appState.repos.first(where: { $0.path == repositoryID }) {
                navigationError = await onAddWorktree(repo, name, branch, agent)
            } else if let mac = remoteMacsModel.remoteMac(delivering: parent.row) {
                let result = await remoteMacsModel.createWorktree(on: mac, repositoryID: repositoryID,
                                                                 worktreeName: name, branch: branch, agent: agent)
                if case .created = result { return }
                navigationError = result.errorMessage ?? "Could not restore this branch."
            } else {
                navigationError = "The owning host is unavailable."
            }
        }
    }

    private func presentAddWorktree(for repo: RepoEntry) {
        remoteBranchStore.pulse()
        prStatusStore.pulse()
        pendingAddWorktree = AddWorktreeRequest(target: .local(repo))
    }

    @ViewBuilder
    private func selectedProjectAddWorktreeHeader(merged: SidebarMergedRows) -> some View {
        if navigation.query.isEmpty,
           let project = addWorktreeTarget(in: merged),
           canAddWorktree(to: project, merged: merged) {
            let repo = appState.repos.first { localProjectID($0) == project.id }
            // The glass shelf above already ends the pinned group, so no rule (LAYOUT-2.242).
            VStack(spacing: 0) {
                newWorktreeLine(merged.project(id: merged.mergedID(forMember: project.id))?.name ?? project.name,
                                action: addWorktreeToSelectedProject)
                    .disabled(repo == nil && remoteProjectOperationInProgress)
                    .padding(.horizontal, 6).padding(.vertical, 4)
            }
        }
    }

    /// The checkout Add worktree targets in the selected project.
    private func addWorktreeTarget(in merged: SidebarMergedRows) -> SidebarProject? {
        merged.project(id: merged.selectedProjectID(for: navigation.selectedProjectID)).flatMap { addWorktreeTarget(for: $0, merged: merged) }
    }

    private func addWorktreeTarget(for project: MergedProject, merged: SidebarMergedRows) -> SidebarProject? {
        guard let choice = AddWorktreeHostChoice.defaultChoice(addWorktreeChoices(project, merged: merged), lastUsedID: lastUsedHost(project))?.choice else {
            return setupChoices(project).isEmpty ? nil : project.members.first(where: { $0.supportsWorktreeEditing == true })
        }
        return project.members.first { $0.id == choice.id }
    }

    /// One sheet for every host, so choosing another host swaps the
    /// request instead of waiting for one presenter to dismiss.
    @ViewBuilder private func addWorktreeSheet(_ request: AddWorktreeRequest, merged: SidebarMergedRows) -> some View {
        let hostContext = hostContext(request, merged: merged)?.presenting(request)
        switch request.target {
        case .chooseHost:
            AddWorktreeSheet(repoDisplayName: hostContext?.projectName ?? "Project",
                             onSubmit: { _, _, _ in "Choose a host to create this worktree." },
                             onCancel: { pendingAddWorktree.dismiss(request.id) }, draft: request.draft, hostContext: hostContext)
        case .local(let repo):
            AddWorktreeSheet(
                repoDisplayName: repo.displayName,
                initialWorktreeName: request.prefill,
                branchEntries: currentBranchEntries(forRepo: repo),
                reservedWorktreeNames: repo.reservedWorktreeNames,
                defaultBranchStatus: defaultBranchStatus(for: repo, stats: statsStore.stats[repo.path]),
                onPullDefaultBranch: { await pullDefaultBranch(for: repo) },
                onSubmit: { worktreeName, branch, agent in
                    let err = await onAddWorktree(repo, worktreeName, branch, agent)
                    if err == nil {
                        hostContext?.onCreated()
                        pendingAddWorktree.dismiss(request.id)
                    }
                    return err
                },
                onCancel: { pendingAddWorktree.dismiss(request.id) },
                draft: request.draft,
                hostContext: hostContext,
                defaultProvider: AgentPreference.currentHostDefault(),
                installedAgents: InstalledAgents.shared.latest.map { Set($0.map(\.rawValue)) },
                loadModels: { await AgentModelDiscovery.shared.models(for: $0) }
            )
        case .remote(let mac, let repository):
            AddWorktreeSheet(
                repoDisplayName: "\(repository.displayName) on \(mac.label)",
                initialWorktreeName: request.prefill,
                branchEntries: repository.branches.map {
                    BranchPickerEntry(name: $0.name, source: $0.source == .local ? .local : .remoteOnly,
                                      lastCommitDate: $0.lastCommitDate, mountedWorktreePath: $0.mountedWorktreeID,
                                      pr: $0.pullRequest.map { .init(number: $0.number, title: $0.title) })
                },
                reservedWorktreeNames: repository.reservedWorktreeNames ?? [],
                namingRepository: repository.displayName,
                defaultBranchStatus: repository.defaultBranchStatus.map {
                    .init(branchName: $0.branchName, remoteRef: $0.remoteRef, behindCount: $0.behindCount)
                },
                onPullDefaultBranch: {
                    await remoteMacsModel.pullDefaultBranch(on: mac, repositoryID: repository.id).errorMessage
                },
                onSubmit: { worktreeName, branch, agent in
                    let response = await remoteMacsModel.createWorktree(on: mac, repositoryID: repository.id,
                        worktreeName: worktreeName, branch: branch, agent: agent)
                    if case .created = response {
                        hostContext?.onCreated()
                        pendingAddWorktree.dismiss(request.id)
                        return nil
                    }
                    return response.errorMessage ?? "The remote host returned an unexpected response."
                },
                onCancel: { pendingAddWorktree.dismiss(request.id) },
                draft: request.draft,
                hostContext: hostContext,
                defaultProvider: repository.defaultAgentProvider,
                installedAgents: repository.installedAgents,
                loadModels: AgentModelPicker.remote(target: repository.id) { request in
                    try await remoteMacsModel.sendWorktreeManagement(identity: RemoteMacIdentity(mac), request: request)
                }
            )
        }
    }

    private func lastUsedHost(_ project: MergedProject) -> String? {
        UserDefaults.standard.string(forKey: "addWorktree.lastHost.\(project.id)")
    }

    private func addWorktreeChoices(_ project: MergedProject, merged: SidebarMergedRows) -> [AddWorktreeHostChoice] {
        project.members.filter { $0.supportsWorktreeEditing == true || $0.owner?.deviceID == owner.deviceID }.map { member in
            let isLocal = member.owner?.deviceID == owner.deviceID
            return AddWorktreeHostChoice(
                id: member.id,
                host: isLocal ? "This Mac" : member.owner?.deviceLabel ?? member.name,
                path: isLocal ? member.repositoryID : remoteMacsModel.relayRouter.resolveRepository(member.repositoryID)?.repositoryID,
                availability: merged.availability(ofMember: member.id), owner: member.owner?.deviceID)
        }
    }

    private func setupChoices(_ project: MergedProject) -> [AddWorktreeHostChoice] {
        var candidates = remoteMacsModel.savedRemoteMacs.compactMap { host -> AddWorktreeHostChoice? in
            let state = remoteMacsModel.connectionState(for: RemoteMacIdentity(host))
            guard state != .needsPairing else { return nil }
            return .init(setupHost: host.id, host: host.label, availability: state == .connected ? .reachable : .offline)
        }
        if localSetupChannel != nil {
            candidates.append(.init(setupHost: owner.deviceID, host: "This Mac", availability: .reachable))
        }
        return AddWorktreeHostChoice.missing(candidates, choice: \.self, existing: Set(project.members.compactMap { $0.owner?.deviceID }))
    }

    private func hostContext(_ request: AddWorktreeRequest, merged: SidebarMergedRows) -> AddWorktreeHostContext? {
        func member(_ mac: RemoteMac, _ repository: RemoteRepositoryInfo, in merged: SidebarMergedRows) -> SidebarProject? {
            merged.projects.lazy.flatMap(\.members).first {
                let route = remoteMacsModel.relayRouter.resolveRepository($0.repositoryID)
                return route?.identity == RemoteMacIdentity(mac) && route?.repositoryID == repository.id
            }
        }
        let currentID: String?
        switch request.target {
        case .chooseHost: currentID = nil
        case .local(let repo): currentID = localProjectID(repo)
        case .remote(let mac, let repo): currentID = member(mac, repo, in: merged)?.id
        }
        guard let projectID = currentID.map({ merged.mergedID(forMember: $0) }) ?? request.projectID,
              let project = merged.project(id: projectID) else { return nil }
        var choices = addWorktreeChoices(project, merged: merged) + setupChoices(project)
        var selectedID = currentID ?? ""
        // The setup reply can arrive before the checkout's first sidebar snapshot.
        if currentID == nil, case .remote(let host, let repo) = request.target {
            selectedID = request.id
            choices.removeAll { $0.setupHost == host.id }
            choices.append(.init(id: selectedID, host: host.label, path: repo.id, availability: .reachable))
        }
        guard choices.count > 1 || selectedID.isEmpty || request.loadingHostID != nil || request.hostLoadError != nil else { return nil }
        let hosts = remoteMacsModel.savedRemoteMacs
        let labeled = AddWorktreeHostChoice.labeled(choices)
        let checkouts = migrationCheckouts(for: project, choices: labeled, target: request.target, requestID: request.id)
        let sourceCheckout = selectedID.isEmpty && checkouts.count == 1 ? checkouts.first : checkouts.first { $0.id == selectedID }
        let originKey = project.representative.originKey
        let source = sourceCheckout.flatMap { checkout -> RemoteProjectSetupSheet.CopySource? in
            guard originKey != nil else { return nil }
            return .init(name: checkout.label, repositoryID: checkout.repository, open: { try await openSetupChannel(for: checkout.host) })
        }
        let runnerSource: (name: String, supportsPlugins: Bool, defaultProvider: TeamHookRuntime?, copy: @MainActor (TeamHookRuntime?, Bool) async throws -> [ClaudeProfileSkippedSkill])?
        if case .remote(let runner, let repo) = request.target, (repo.supportsRunnerClaudeProfile == true || repo.supportsRunnerEnvironment == true),
           let local = checkouts.first(where: { $0.host == owner.deviceID }), let originKey {
            let parent = RemoteProjectSetupSheet.CopySource(name: local.label, repositoryID: local.repository) { try await openSetupChannel(for: local.host) }
            runnerSource = (local.label, repo.supportsRunnerEnvironment == true, repo.defaultAgentProvider, { provider, overwrite in
                try await RemoteProjectSetupSheet.configure(to: repo, from: parent, origin: originKey,
                    providers: provider.map { [$0] } ?? [], copyClaude: provider == .claude && repo.supportsRunnerClaudeProfile == true,
                    overwriteExistingSkills: overwrite, destination: openSetupChannel(for: runner.id))
            })
        } else { runnerSource = nil }
        return AddWorktreeHostContext(projectName: project.name, choices: labeled, selectedID: selectedID,
            onSelect: { id, draft in
                guard let next = project.members.first(where: { $0.id == id }) else { return }
                presentAddWorktree(member: next, project: project, draft: draft)
            }, originKey: originKey, copySource: source, migrationTargets: checkouts.filter { $0.host != sourceCheckout?.host },
            openSetup: openSetupChannel, onSetup: { id, repository, draft in
                guard pendingAddWorktree?.id == request.id else { return }
                if id == owner.deviceID, let local = appState.repos.first(where: { $0.path == repository.id }) {
                    pendingAddWorktree = AddWorktreeRequest(target: .local(local), projectID: project.id, draft: draft)
                } else if let host = hosts.first(where: { $0.id == id }) {
                    pendingAddWorktree = AddWorktreeRequest(target: .remote(host, repository), projectID: project.id, draft: draft)
                }
            }, onMigrated: { id, path in
                guard pendingAddWorktree?.id == request.id else { return }
                pendingAddWorktree.dismiss(request.id)
                selectMigratedWorktree(on: id, path: path)
            }, runnerConfigurationSource: runnerSource, onCreated: {
                var id = currentID
                if id == nil, case .remote(let mac, let repo) = request.target { id = AddWorktreeHostChoice.checkoutID(mac.id, repo.id) }
                if let id { UserDefaults.standard.set(id, forKey: "addWorktree.lastHost.\(project.id)") }
            })
    }

    private func openSetupChannel(for id: RemoteDeviceID) async throws -> ProjectSetupSend {
        if id == owner.deviceID, let localSetupChannel { return try await localSetupChannel() }
        guard let host = remoteMacsModel.savedRemoteMacs.first(where: { $0.id == id }) else {
            throw RemoteMacsModel.ProjectControlError.unavailable
        }
        let identity = RemoteMacIdentity(host)
        if remoteMacsModel.connectionState(for: identity) != .connected { try await remoteMacsModel.connectHost(host) }
        return try await remoteMacsModel.openProjectSetupChannel(identity: identity)
    }

    private func selectMigratedWorktree(on hostID: RemoteDeviceID, path: String) {
        if hostID == owner.deviceID {
            onSelect(path)
        } else if let host = remoteMacsModel.savedRemoteMacs.first(where: { $0.id == hostID }) {
            onSelectRemoteWorktree(host, path)
        }
    }

    private func migrationCheckouts(
        for project: MergedProject,
        choices: [AddWorktreeHostChoice],
        target: AddWorktreeRequest.Target? = nil,
        requestID: String? = nil
    ) -> [AddWorktreeHostContext.Checkout] {
        let hosts = remoteMacsModel.savedRemoteMacs
        return choices.compactMap { choice -> AddWorktreeHostContext.Checkout? in
            guard choice.setupHost == nil, let repository = choice.path else { return nil }
            if let member = project.members.first(where: { $0.id == choice.id }) {
                if member.owner?.deviceID == owner.deviceID {
                    guard localSetupChannel != nil, appState.repos.contains(where: { $0.path == repository && $0.isGitTracked }) else { return nil }
                    return .init(id: choice.id, host: owner.deviceID, label: choice.label, repository: repository)
                }
                guard let route = remoteMacsModel.relayRouter.resolveRepository(member.repositoryID), route.downstreamOwnerID == nil,
                      member.owner?.deviceID == route.identity.id, hosts.contains(where: { RemoteMacIdentity($0) == route.identity }) else { return nil }
                return .init(id: choice.id, host: route.identity.id, label: choice.label, repository: repository)
            }
            // The setup receipt can precede the destination's sidebar snapshot.
            if case .remote(let host, let repo) = target, choice.id == requestID, (repo.origin?.relayDepth ?? 0) == 0 {
                return .init(id: choice.id, host: host.id, label: choice.label, repository: repository)
            }
            return nil
        }
    }

    private func localWorktreeMigrationDestinations(_ worktree: WorktreeEntry, repo: RepoEntry, merged: SidebarMergedRows) -> [WorktreeMigrationMenu.Destination] {
        guard repo.isGitTracked, worktree.state.hasOnDiskWorktree else { return [] }
        let memberID = localProjectID(repo)
        return worktreeMigrationDestinations(
            worktreePath: worktree.path,
            sourceMemberID: memberID,
            sourceHostID: owner.deviceID,
            merged: merged
        )
    }

    private func remoteWorktreeMigrationDestinations(_ worktree: WorktreePanes, on remoteMac: RemoteMac, merged: SidebarMergedRows) -> [WorktreeMigrationMenu.Destination] {
        guard worktree.state.hasOnDiskWorktree, (worktree.origin?.relayDepth ?? 0) == 0 else { return [] }
        let memberID = SidebarProjection.projectID(worktree)
        return worktreeMigrationDestinations(
            worktreePath: worktree.path,
            sourceMemberID: memberID,
            sourceHostID: remoteMac.id,
            merged: merged
        )
    }

    private func worktreeMigrationDestinations(
        worktreePath: String,
        sourceMemberID: String,
        sourceHostID: RemoteDeviceID,
        merged: SidebarMergedRows
    ) -> [WorktreeMigrationMenu.Destination] {
        guard let project = merged.project(id: merged.mergedID(forMember: sourceMemberID)),
              let originKey = project.representative.originKey else { return [] }
        let allChoices = AddWorktreeHostChoice.labeled(addWorktreeChoices(project, merged: merged) + setupChoices(project))
        let checkouts = migrationCheckouts(for: project, choices: allChoices)
        guard let sourceCheckout = checkouts.first(where: { $0.id == sourceMemberID && $0.host == sourceHostID }) else { return [] }
        let copySource = RemoteProjectSetupSheet.CopySource(name: sourceCheckout.label, repositoryID: sourceCheckout.repository) {
            try await openSetupChannel(for: sourceCheckout.host)
        }
        let existingDestinations = checkouts
            .filter { $0.host != sourceHostID }
            .map { target in
                WorktreeMigrationMenu.Destination(label: target.label, needsProjectSetup: false) {
                    pendingWorktreeMigration = WorktreeMigrationSheet.Request(
                        host: target.label,
                        source: copySource,
                        origin: originKey,
                        destination: .checkout(target.repository),
                        initialWorktreePath: worktreePath,
                        open: { try await openSetupChannel(for: target.host) },
                        didMove: { selectMigratedWorktree(on: target.host, path: $0) }
                    )
                }
            }
        let setupDestinations = allChoices.compactMap { choice -> WorktreeMigrationMenu.Destination? in
            guard let setupHostID = choice.setupHost, setupHostID != sourceHostID else { return nil }
            return WorktreeMigrationMenu.Destination(label: choice.host, needsProjectSetup: true) {
                pendingWorktreeMigrationSetup = SidebarWorktreeMigrationSetup(
                    hostID: setupHostID,
                    hostLabel: choice.host,
                    projectName: project.name,
                    originKey: originKey,
                    source: copySource,
                    initialWorktreePath: worktreePath
                )
            }
        }
        return existingDestinations + setupDestinations
    }

    private func presentAddWorktree(member: SidebarProject, project: MergedProject, draft: AddWorktreeFormController? = nil) {
        if let repo = appState.repos.first(where: { localProjectID($0) == member.id }) {
            guard SidebarMenuVisibility.showsAddWorktree(repo: repo) else { return }
            remoteBranchStore.pulse()
            prStatusStore.pulse()
            pendingAddWorktree = AddWorktreeRequest(target: .local(repo), projectID: project.id, draft: draft)
            return
        }
        if mergedSidebar.availability(ofMember: member.id) == .offline, !setupChoices(project).isEmpty {
            pendingAddWorktree = AddWorktreeRequest(target: .chooseHost(project.id), projectID: project.id, draft: draft)
            return
        }
        guard !remoteProjectOperationInProgress else { return }
        remoteProjectOperationInProgress = true
        navigationError = nil
        // The host may take seconds to wake. The open sheet waits, with
        // Create disabled, so nothing is created on the old host meanwhile.
        let replacing = pendingAddWorktree?.id
        pendingAddWorktree.beginLoading(host: member.id)
        Task { @MainActor in
            defer { remoteProjectOperationInProgress = false }
            do {
                // Choosing a sleeping host wakes it to load its branches.
                if mergedSidebar.availability(ofMember: member.id) == .wakeable,
                   let sleeping = remoteMacsModel.savedRemoteMacs.first(where: { $0.id == member.owner?.deviceID }) {
                    try await remoteMacsModel.wake(sleeping)
                }
                var target = member
                target.isAvailable = true
                let (mac, repository) = try await remoteMacsModel.addWorktreeRepository(for: target)
                let next = AddWorktreeRequest(target: .remote(mac, repository), projectID: project.id, draft: draft)
                pendingAddWorktree.finishLoading(replacing, host: member.id, with: next)
            } catch {
                if let replacing {
                    pendingAddWorktree.failLoading(replacing, host: member.id, message: error.localizedDescription)
                } else if !setupChoices(project).isEmpty {
                    let picker = AddWorktreeRequest(target: .chooseHost(project.id), projectID: project.id,
                                                    draft: draft, hostLoadError: error.localizedDescription)
                    pendingAddWorktree.open(picker)
                } else if pendingAddWorktree == nil {
                    navigationError = error.localizedDescription
                }
            }
        }
    }

    private func canAddWorktree(to project: SidebarProject, merged: SidebarMergedRows) -> Bool {
        if let repo = appState.repos.first(where: { localProjectID($0) == project.id }) {
            return SidebarMenuVisibility.showsAddWorktree(repo: repo)
        }
        // Opening the sheet wakes a sleeping host to load its branches.
        if merged.availability(ofMember: project.id) == .wakeable { return project.supportsWorktreeEditing == true }
        if merged.availability(ofMember: project.id) == .offline, project.supportsWorktreeEditing == true,
           let group = merged.project(id: merged.mergedID(forMember: project.id)) { return !setupChoices(group).isEmpty }
        return remoteMacsModel.editableRepositoryTarget(for: project) != nil
    }

    private func addWorktreeToSelectedProject() {
        let merged = mergedSidebar
        guard navigation.query.isEmpty, let member = addWorktreeTarget(in: merged),
              let project = merged.project(id: merged.mergedID(forMember: member.id)) else { return }
        presentAddWorktree(member: member, project: project)
    }

    /// Renders a worktree and its status line as one block, with a single
    /// rounded highlight when it's active.
    @ViewBuilder
    private func worktreeBlock(
        _ worktree: WorktreeEntry,
        repo: RepoEntry,
        displayName: String,
        hostLabel: String? = nil,
        scrollID: String? = nil,
        isHeldOutsideNeedsYou: Bool = false,
        dragProjectID: String? = nil,
        dragRowID: String? = nil,
        onUnpinHover: (@MainActor (Bool) -> Void)? = nil,
        onUnpinExit: (@MainActor () -> Void)? = nil,
        onUnpinDrop: (@MainActor (WorktreeRowDrop) -> Bool)? = nil,
        context: SidebarWorktreeContext,
        projectsByID: [String: SidebarProject]? = nil,
        reportContext: (() -> SidebarWorktreeContext)? = nil
    ) -> some View {
        let isActive = stepController.drawsSelected(MergedWorktreeList.identity(context.worktree),
                                                    isSelected: selectedLocalWorktreePath == worktree.path && selectedRemoteIdentity == nil)
        let status = SidebarRowStatus.resolve(context: context, worktree: context.worktree, isCached: false)
        let projectID = localProjectID(repo)
        let project = projectsByID?[projectID]
            ?? projects.first { $0.id == projectID }
            ?? SidebarProject(id: projectID, repositoryID: repo.id.uuidString, name: repo.displayName)
        let prBadge = prStatusStore.infos[worktree.path].map {
            PRBadge(number: $0.number, state: $0.state, checks: $0.checks,
                    mergeable: $0.mergeable, url: $0.url)
        }
        let onCard = status.needsAttention && context.worktree.sidebarQueue == nil && !isHeldOutsideNeedsYou
        let rowEntry = {
            var entry = worktree
            entry.creationProgress = status.creationProgress(for: context.worktree)
            return entry
        }()
        let heading = WorktreeRow(
            entry: rowEntry,
            isActive: isActive,
            displayName: displayName,
            isMainCheckout: worktree.path == repo.path,
            theme: theme,
            stats: statsStore.stats[worktree.path],
            baseRef: statsStore.baseRef(
                worktreePath: worktree.path,
                repoPath: repo.path
            ),
            prBadge: prBadge,
            hostLabel: hostLabel,
            onRemove: { window in onDeleteWorktree(worktree.path, window) }, onCard: onCard
        )
        let headingView = HStack(spacing: 0) {
            heading
            SleepingWorktreeIndicator(state: terminalManager.worktreeSleepState, path: worktree.path)
        }
        .frame(minHeight: 24)
        .contentShape(Rectangle())
        let identityView = WorktreeRowIdentitySlot(entry: worktree, displayName: displayName, isMainCheckout: worktree.path == repo.path, theme: theme,
                prBadge: prBadge, project: project, projectIconData: iconStore.iconData(for: repo),
                drawingData: iconStore.drawingData(for: worktree),
                identityMenu: worktree.path == repo.path ? nil : { anchor in
                    WorktreeEmojiMenu.build(hasEmoji: worktree.emoji != nil,
                                            onChange: { editWorktreeEmoji(worktree, anchoredTo: anchor) },
                                            onClear: { SidebarHostNavigation.clearEmoji(worktreeID: worktree.id, in: &appState.repos) })
                })
        WorktreeBlock(
            worktree: worktree, repoID: repo.id, isActive: isActive,
            theme: theme, appState: $appState,
            reorderingEnabled: navigation.query.isEmpty,
            onSelect: { ifSettled { onSelect(worktree.path) } },
            menu: { anchor in buildWorktreeMenu(worktree, repo: repo, context: reportContext?() ?? context, window: anchor.window) },
            needsAttention: onCard, isWorking: status.isWorking,
            wash: onCard ? identityView.wash : nil, cardRemovalButton: heading.cardRemovalButton,
            onClearAttention: { ifSettled { dismissRequest(context) } },
            dragProjectID: dragProjectID,
            dragRowID: dragRowID,
            onDrop: { drop, placement in
                handleRowDrop(drop, target: worktree.path, targetHost: owner.deviceID, after: placement == .after)
            },
            onUnpinHover: onUnpinHover,
            onUnpinExit: onUnpinExit,
            onUnpinDrop: onUnpinDrop,
            scrollID: scrollID,
            logos: AgentLogo.logos(in: context, isCached: false),
            agentPreview: { logo in
                AnyView(AgentCardPreview(context: reportContext?() ?? context, logo: logo, foreground: theme.foreground, background: theme.background))
            },
            onSelectAgent: { agentID in
                ifSettled { onSelectAgent(.init(remoteMac: nil, worktreePath: worktree.path, agentID: agentID)) }
            }
        ) {
            identityView
        } heading: {
            headingView
        } status: {
            let target = SidebarWorktreeStatusTarget(status: status, secondary: theme.foreground.opacity(0.68), onCard: onCard) {
                ifSettled { Task { _ = await openReport(reportContext?() ?? context) } }
            }
            // An empty stack would still occupy a slot in the block, so only a
            // divergence brings one.
            if worktree.queue?.blocker != nil {
                WorktreeQueueStatus(context.worktree)
            } else if worktree.queue == .archived && statsStore.stats[worktree.path]?.hasUncommittedChanges == true {
                Text("Local edits").font(.caption).foregroundStyle(.orange)
            } else if onCard {
                target
                heading.statusLineDivergence
            } else if let divergence = heading.statusLineDivergence {
                // DIVERGE-1.1: the status line truncates before the divergence.
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    target.frame(maxWidth: .infinity, alignment: .leading)
                    divergence.padding(.trailing, 8)
                }
            } else {
                target
            }
        }
    }

    private func dismissRequest(_ context: SidebarWorktreeContext) {
        navigation.dismissRequest(in: context)
        SidebarAttentionDismissalMenu.acknowledge(
            SidebarAttentionDismissal.requests(for: context, supportsExactAcknowledgement: true), in: &appState)
    }

    /// Worktree row's right-click menu. Built as `NSMenu` (not a
    /// SwiftUI `.contextMenu`) for the List-row hoisting reason
    /// `.rightClickMenu` documents. Reordering is drag-only and the
    /// emoji identity has its own menu on the identity slot
    /// (LAYOUT-2.96), so neither appears here.
    private func buildWorktreeMenu(_ worktree: WorktreeEntry, repo: RepoEntry, context: SidebarWorktreeContext,
                                   window: NSWindow?) -> NSMenu {
        let menu = NSMenu()
        SidebarAttentionDismissalMenu.add(to: menu, context: context, dismiss: dismissRequest)
        // In-flight rows have nothing the menu actions can act on
        // safely — Open-in-Finder, Stop, and Delete-Worktree would all
        // either error or race the flow that owns the placeholder.
        if worktree.state.isInFlight {
            return menu.droppingTrailingSeparator()
        }
        menu.addItem(ClosureMenuItem(title: "Rename Worktree…") {
            let name = SidebarWorktreeLabel.text(for: worktree, inRepoAtPath: repo.path,
                                                 siblingPaths: repo.worktrees.map(\.path),
                                                 defaultBranch: remoteBranchStore.resolvedDefaultBranch(forRepoAt: repo.path, hint: repo.defaultBranchHint))
            DisplayNamePrompt.present(title: "Rename Worktree", name: name, in: window) { name in
                try GrafttyApp.renameWorktree(target: worktree.path, name: name, expectedID: worktree.id, appState: $appState)
            }
        })
        WorktreeMigrationMenu.add(to: menu, destinations: localWorktreeMigrationDestinations(worktree, repo: repo, merged: mergedSidebar))
        if worktree.path != repo.path, worktree.state.hasOnDiskWorktree {
            for action in WorktreeQueueAction.menu(for: worktree.queue) {
                menu.addItem(ClosureMenuItem(title: action.title) {
                    do {
                        let previousQueue = appState.worktree(forPath: worktree.path)?.queue
                        try appState.applyMenuAction(action, path: worktree.path, repository: repo.path, entryID: worktree.id)
                        GrafttyApp.persistAppState(appState)
                        let updatedQueue = appState.worktree(forPath: worktree.path)?.queue
                        if let dispatcher = teamEventDispatcher {
                            let repos = appState.repos
                            let worktreePath = worktree.path
                            OffMainIO.enqueue {
                                try? dispatcher.dispatchWorktreeQueueTransition(
                                    worktreePath: worktreePath,
                                    before: previousQueue,
                                    after: updatedQueue,
                                    action: action,
                                    repos: repos
                                )
                            }
                        }
                    } catch { navigationError = error.localizedDescription }
                })
            }
        }
        var hasPinnedActions = false
        if worktree.path != repo.path && (worktree.isPinned || worktree.state.hasOnDiskWorktree) {
            menu.addItem(ClosureMenuItem(title: worktree.isPinned ? "Unpin Agent" : "Pin Agent") {
                SidebarHostNavigation.setPinned(!worktree.isPinned, worktreeID: worktree.id, in: &appState.repos)
            })
            hasPinnedActions = true
        }
        if SidebarMenuVisibility.showsEditRoleInstructions(worktree: worktree, repo: repo) {
            let key = InstructionKey.key(worktreePath: worktree.path, repoPath: repo.path,
                defaultBranch: remoteBranchStore.resolvedDefaultBranch(forRepoAt: repo.path, hint: repo.defaultBranchHint))
            menu.addItem(ClosureMenuItem(title: "Edit Role Instructions…") {
                editRoleInstructions(key: key, worktree: worktree, repo: repo)
            })
            hasPinnedActions = true
        }
        if let title = GitAutoTracking.menuTitle(worktree: worktree, repo: repo) {
            let item = ClosureMenuItem(title: title) {
                GrafttyApp.setAutoTracking(!worktree.autoTrackEnabled, repositoryID: repo.path, worktreeID: worktree.path,
                                           appState: $appState, statsStore: statsStore)
            }
            item.state = worktree.autoTrackEnabled ? .on : .off
            menu.addItem(item)
            hasPinnedActions = true
        }
        if hasPinnedActions { menu.addItem(.separator()) }
        if worktree.state != .stale {
            menu.addItem(ClosureMenuItem(title: "Open Worktree in Finder...") {
                NSWorkspace.shared.open(URL(fileURLWithPath: worktree.path))
            })
            menu.addItem(.separator())
        }
        if worktree.state == .running {
            let keepsAwake = WorktreeSleepPreferences.keepsAwake(worktree.path)
            let awakeItem = ClosureMenuItem(title: "Keep Awake") {
                WorktreeSleepPreferences.setKeepsAwake(!keepsAwake, path: worktree.path)
                _ = terminalManager.wakeWorktree(worktree.path)
            }
            awakeItem.state = keepsAwake ? .on : .off
            menu.addItem(awakeItem)
            menu.addItem(ClosureMenuItem(title: "Stop") { [self] in
                onStopWorktree(worktree.path)
            })
        }
        if worktree.state == .stale {
            menu.addItem(ClosureMenuItem(title: "Dismiss") {
                Task { await dismissWorktree(worktree) }
            })
        }
        // git refuses to remove the main checkout, so hiding the item
        // there avoids a guaranteed error path.
        if SidebarMenuVisibility.showsDeleteWorktree(worktree: worktree, repo: repo)
            && worktree.state != .stale {
            menu.addItem(ClosureMenuItem(title: "Delete Worktree") { [self] in
                guard let window else { return }
                onDeleteWorktree(worktree.path, window)
            })
        }
        // TEAM-7.2: every tracked repository is a team, so each worktree
        // row opens its repository's activity-log window.
        menu.addItem(.separator())
        let teamWindowID = TeamActivityLogWindowID(
            teamID: TeamLookup.id(forRepoPath: repo.path),
            teamName: repo.displayName
        )
        let openWindow = self.openWindow
        menu.addItem(ClosureMenuItem(title: "Show Team Activity…") {
            openWindow(id: TeamActivityLogWindowID.windowGroupID, value: teamWindowID)
        })
        return menu
    }

    private func editRoleInstructions(key: String?, worktree: WorktreeEntry, repo: RepoEntry) {
        Task { @MainActor in
            do {
                let url = try await InstructionStore.prepareRoleFile(key: key, repoPath: repo.path, worktreePath: worktree.path)
                guard let path = SidebarMenuVisibility.roleEditorDestination(worktree: worktree, repo: repo, state: appState) else {
                    navigationError = "This pinned worktree changed while opening its role instructions. Try again."
                    return
                }
                onSelect(path)
                guard let current = appState.worktree(forPath: path), current.state == .running,
                      let source = current.focusedPaneSlotID.flatMap({ current.splitTree.containsLeaf($0) ? $0 : nil })
                        ?? current.splitTree.allLeaves.first,
                      terminalManager.openURL(url.absoluteString, from: source) else {
                    navigationError = "Could not open role instructions at \(url.path)."
                    return
                }
            } catch {
                navigationError = "Could not open role instructions: \(error.localizedDescription)"
            }
        }
    }

    /// LAYOUT-2.97: the native emoji palette, anchored at the identity slot.
    private func editWorktreeEmoji(_ worktree: WorktreeEntry, anchoredTo anchor: NSView) {
        WorktreeEmojiPaletteCapture.present(anchoredTo: anchor) { chosen in
            guard !SidebarHostNavigation.setManualEmoji(chosen, worktreeID: worktree.id, in: &appState.repos) else { return }
            let error = NSAlert()
            error.messageText = "Choose one unused emoji"
            error.runModal()
        }
    }


    /// The terminal menu's Copy web URL (LAYOUT-2.7): the surface has no way to
    /// know its session name without the repositories this view holds.
    static func paneWebURL(terminalID: PaneSlotID, repos: [RepoEntry], host: String, port: Int) -> String? {
        guard let session = repos.lazy.flatMap(\.worktrees).compactMap({ $0.paneSessions[terminalID] }).first else { return nil }
        return WebURLComposer.url(session: ZmxLauncher.sessionName(for: session), host: host, port: port)
    }

    private func dismissWorktree(_ worktree: WorktreeEntry) async {
        await StaleWorktreeDismissal.dismiss(
            worktreeID: worktree.id,
            appState: $appState,
            destroySurfaces: {
                terminalManager.destroySurfaces(terminalIDs: $0, endingProcesses: true)
            },
            clearPRStatus: {
                prStatusStore.clear(worktreePath: $0)
            },
            clearStats: {
                statsStore.clear(worktreePath: $0)
                terminalManager.displayOwnershipStore?.removeWorktree(atPath: $0)
            }
        )
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        for provider in providers {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { data, _ in
                guard let data = data as? Data,
                      let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                let path = url.path
                DispatchQueue.main.async {
                    onAddPath(path)
                }
            }
        }
        return true
    }
}

extension View {
    func onRemoteWorktreeSelectionChange(
        identity: RemoteMacIdentity?,
        path: String?,
        perform action: @escaping (_ previous: RemoteMacSidebarSelection?, _ current: RemoteMacSidebarSelection?) -> Void
    ) -> some View {
        let selection = identity.map {
            RemoteMacSidebarSelection(identity: $0, worktreePath: path)
        }
        return onChange(of: selection) { previous, current in action(previous, current) }
    }
}

/// Worktree rows use a compact List outdent relative to their parent. Keep
/// that treatment on leaf rows at every depth: a folder owns a native
/// disclosure column, while its worktree children should advance by the same
/// visual amount that a direct worktree advances beneath a repository.
/// Matches the outdent nested rows have always had in the project-less list.
struct MergedRowInsets: ViewModifier {
    let projectColumn: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if projectColumn {
            content
        } else {
            content.listRowInsets(EdgeInsets(top: 0, leading: -20, bottom: 0, trailing: 0)).listRowSeparator(.hidden)
        }
    }
}

/// An agent chosen from a sidebar row's logo stack (LAYOUT-2.254).
struct SidebarAgentSelection {
    /// Nil for a worktree on this Mac.
    let remoteMac: RemoteMac?
    let worktreePath: String
    let agentID: String
}
