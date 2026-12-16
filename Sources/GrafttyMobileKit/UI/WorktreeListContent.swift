#if canImport(UIKit)
import GrafttyProtocol
import GrafttyRemoteClient
import GrafttyCommandUI
import SwiftUI

public struct WorktreeListContent: View {
    public static let iPadRowTrailingInset: CGFloat = 2
    /// The system's default row padding makes a single line about 74 points tall.
    private static let projectsCardRowInsets = EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16)
    static let iPadRowLeadingInset: CGFloat = 10

    @State private var isAddSheetPresented: Bool = false
    @State private var pendingDelete: PendingWorktreeDelete?
    @State private var pendingRename: MobileRenameRequest?
    @State private var pendingForceDelete: PendingForceDelete?
    @State private var errorToast: String?
    @State private var errorToastTask: Task<Void, Never>?
    @State private var openingWorktrees: [String: UInt64] = [:]
    /// Creation, navigation intent and the last opened worktree are shared
    /// with the app's other worktree lists; a local session stands in when
    /// none is provided.
    private let providedSession: MobileWorktreeListSession?
    @State private var localSession = MobileWorktreeListSession()
    private var session: MobileWorktreeListSession { providedSession ?? localSession }
    private var worktreeCreation: MobileWorktreeCreation {
        get { session.creation }
        nonmutating set { session.creation = newValue }
    }
    private var selectionIntentGeneration: UInt64 {
        get { session.selectionGeneration }
        nonmutating set { session.selectionGeneration = newValue }
    }
    private var lastOpenedWorktree: WorktreePanes? {
        get { session.lastOpenedWorktree }
        nonmutating set { session.lastOpenedWorktree = newValue }
    }

    @Bindable private var navigation: SidebarNavigationState
    @Environment(WorktreeDecisionStore.self) private var decisionStore: WorktreeDecisionStore?
    /// The project New worktree was tapped in, so the sheet starts there.
    @State private var newWorktreeProjectID: String?
    /// Shared with the screens pushed above the list, so their headers draw
    /// the same images; a local cache stands in when none is provided.
    @Environment(\.projectIconCache) private var sharedProjectIconCache
    @Environment(\.worktreeDrawingCache) private var sharedWorktreeDrawingCache
    @State private var localProjectIconCache = ProjectIconCache(diskCacheDirectory: DiskRevisionCache.defaultIconsDirectory)
    @State private var localWorktreeDrawingCache = WorktreeDrawingCache(diskCacheDirectory: DiskRevisionCache.defaultDrawingsDirectory)
    private var projectIconCache: ProjectIconCache { sharedProjectIconCache ?? localProjectIconCache }
    private var worktreeDrawingCache: WorktreeDrawingCache { sharedWorktreeDrawingCache ?? localWorktreeDrawingCache }
    private var projectIcons: [ProjectIconCache.Key: Data] { projectIconCache.icons }
    @State private var listEditMode: EditMode = .inactive
    /// A row's merged identity: paths alone can repeat across hosts.
    @State private var reportWorktreeID: String?
    /// Holds rows still while someone is reaching for one, so a row doesn't
    /// move out from under a finger, report, or delete confirmation when activity arrives.
    @State private var rowHold: WorktreeActivitySections.Hold?
    @State private var heldWorkingAgents: [WorkingAgent]?
    @State private var isTouchingList = false
    @State private var showsAllProjectsNeedingYou = false
    /// Asks whose Explain more prompt is on its way, so a second tap doesn't type it twice.
    @State private var explainingAsks: Set<String> = []
    @State private var orderMutationID: UUID?
    @AppStorage(SidebarLayoutPolicy.projectRailSettingKey) private var showsProjectRail = true
    @State private var worktreeScrollSpace = UUID()
    @State private var restoringWorktreeScroll = false
    @State private var restoredWorktreeProjectID: String?
    @State private var expandedPinnedPile: PinnedPileSelection?
    @State private var pendingMigration: WorktreeMigrationSheet.Request?
    @State private var pendingMigrationSetup: MobileWorktreeMigrationSetup?
    private var orderMutationInFlight: Bool { orderMutationID != nil }

    private struct MobileWorktreeMigrationSetup: Identifiable {
        let id = UUID()
        let route: AddWorktreeSheetView.Route
        let hostLabel: String
        let projectName: String
        let originKey: String
        let source: RemoteProjectSetupSheet.CopySource
        let initialWorktreePath: String
    }
    /// The iPad sidebar paints a themed background that system colors don't follow.
    var sectionTitleColor: Color { theme?.sidebarSecondaryText ?? .secondary }
    private var isHoldingRows: Bool {
        isTouchingList || reportWorktreeID != nil || pendingDelete != nil || listEditMode.isEditing
    }
    // NavigationSplitView gives its narrow sidebar a compact size class even
    // when RootView chose the iPad layout. Follow the navigation container.
    private let isSidebar: Bool
    private var navigationWindowWidth: Double
    private var isPhone: Bool { UIDevice.current.userInterfaceIdiom == .phone }

    private struct WorkingAgent: Identifiable {
        let item: SidebarActivityItem
        let worktree: WorktreePanes

        var id: String { MergedWorktreeList.identity(worktree) + "\u{0}" + item.id }
    }

    private func deleteConfirmation(_ wt: WorktreePanes, anchor: PendingWorktreeDelete.Anchor) -> WorktreeDeleteConfirmation {
        WorktreeDeleteConfirmation(pending: $pendingDelete, worktree: wt, anchor: anchor) { request in
            Task { await performDelete(worktree: request.worktree, force: false) }
        }
    }

    private func requestDelete(_ wt: WorktreePanes, action: WorktreePickerSwipeAction, hasRemoveButton: Bool) {
        pendingDelete = PendingWorktreeDelete(
            worktree: wt,
            action: action,
            anchor: PendingWorktreeDelete.anchor(for: wt, hasRemoveButton: hasRemoveButton)
        )
    }

    private struct DeleteRequestContext {
        let host: Host
        let remoteConnectionProvider: RemoteConnectionProvider?
    }

    private struct PendingForceDelete: Identifiable {
        let id = UUID()
        let worktreePath: String
        let stderr: String
        let shortStatus: String
        let requestContext: DeleteRequestContext
    }

    public let feed: MultiHostFeed
    /// A compact navigation destination, independent of shared sidebar selection.
    let project: SidebarProject?
    /// Ghostty palette for theming row text. nil keeps the system colors
    /// in use on the compact (iPhone) path, where the List renders against
    /// the standard grouped-list background; the iPad sidebar paints a
    /// themed background so it supplies a non-nil theme here.
    public let theme: GhosttyThemeColors?
    /// The selected worktree. A path alone can repeat across hosts.
    public let selectedHostID: UUID?
    public let selectedWorktreePath: String?
    public let onSelect: (Host, WorktreePanes) -> Void
    public let onSelectPane: (Host, WorktreePanes, PaneLayoutNode.Leaf) -> Void
    private let onSelectWorktreeDetail: ((Host, WorktreePanes) -> Void)?
    private let onSelectPaneTakingControl: ((Host, WorktreePanes, PaneLayoutNode.Leaf) -> Void)?

    public init(
        feed: MultiHostFeed,
        isSidebar: Bool = false,
        theme: GhosttyThemeColors? = nil,
        selectedHostID: UUID? = nil,
        selectedWorktreePath: String? = nil,
        onSelect: @escaping (Host, WorktreePanes) -> Void,
        onSelectPane: @escaping (Host, WorktreePanes, PaneLayoutNode.Leaf) -> Void,
        navigation: SidebarNavigationState? = nil,
        navigationWindowWidth: Double = 1100,
        project: SidebarProject? = nil,
        onSelectWorktreeDetail: ((Host, WorktreePanes) -> Void)? = nil,
        onSelectPaneTakingControl: ((Host, WorktreePanes, PaneLayoutNode.Leaf) -> Void)? = nil,
        session: MobileWorktreeListSession? = nil
    ) {
        self.providedSession = session
        self.feed = feed
        self.isSidebar = isSidebar
        self.project = project
        self.theme = theme
        self.selectedHostID = selectedHostID
        self.selectedWorktreePath = selectedWorktreePath
        self.onSelect = onSelect
        self.onSelectPane = onSelectPane
        self.onSelectWorktreeDetail = onSelectWorktreeDetail
        self.onSelectPaneTakingControl = onSelectPaneTakingControl
        self.navigation = navigation ?? SidebarNavigationState(prefix: "sidebar.mobile", collapsed: true)
        self.navigationWindowWidth = navigationWindowWidth
    }

    private struct ProjectionInputs: Equatable {
        let feed: MultiHostFeedState
        let creation: MobileWorktreeCreation
        let attention: UUID
    }

    @MainActor
    private final class MobileProjection {
        let list: SidebarListProjection
        lazy var workingAgents = WorktreeListContent.workingAgents(in: list)
        lazy var workingCounts = list.merged.rekeyed(Dictionary(grouping: workingAgents, by: \.item.projectID).mapValues(\.count))

        init(list: SidebarListProjection) { self.list = list }
    }

    @State private var projectionCache = SidebarProjectionCache<ProjectionInputs, MobileProjection>()

    private var mobileProjection: MobileProjection {
        let inputs = ProjectionInputs(feed: feed.state, creation: worktreeCreation, attention: navigation.contextVersion)
        return projectionCache.value(for: inputs) {
            let rows = inputs.creation.isEmpty ? nil : inputs.creation.rows(in: inputs.feed.rows)
            return MobileProjection(list: SidebarListProjection(merged: inputs.feed.merged(localDeviceID: nil, rows: rows),
                                         live: inputs.feed.liveRows, context: navigation.contextBuilder()))
        }
    }

    private var projection: SidebarListProjection { mobileProjection.list }
    private var merged: SidebarMergedRows { projection.merged }

    /// A compact destination can name one host's project, from a context link
    /// or a restored selection. Rows are grouped under the merged project.
    private func destinationProjectID(in merged: SidebarMergedRows) -> String? {
        project.map { merged.selectedProjectID(for: $0.id) ?? $0.id }
    }

    /// Pass a `merged` already built for this render: building it groups every row.
    private func selectedMergedID(in merged: SidebarMergedRows) -> String? {
        merged.selectedProjectID(for: navigation.selectedProjectID)
    }

    private var selectedMergedID: String? { selectedMergedID(in: merged) }

    private var state: LoadState {
        let rows = feed.state.rows
        if !rows.isEmpty || feed.hasSettled {
            if rows.isEmpty, !feed.hosts.isEmpty, feed.hosts.allSatisfy({ !feed.state.isLive($0.id) }) {
                return .error("None of your paired hosts could be reached.")
            }
            return .loaded(rows)
        }
        return .loading
    }

    /// The row's own host, and how to reach it: a relayed row's path means
    /// nothing to any other host.
    private func route(for worktree: WorktreePanes) -> (host: Host, provider: RemoteConnectionProvider)? {
        feed.host(for: worktree).map { ($0, feed.provider(for: $0)) }
    }

    /// Hides the request here at once, then has the owning Mac retire it so
    /// every client stops showing it (LAYOUT-2.218).
    private func dismissRequest(_ worktree: WorktreePanes) {
        let context = navigation.worktreeContext(worktree)
        navigation.dismissRequest(in: context)
        let supportsExact = feed.state.projects
            .first { $0.id == SidebarProjection.projectID(worktree) }?.supportsWorktreeEditing == true
        let requests = SidebarAttentionDismissal.requests(for: context, supportsExactAcknowledgement: supportsExact)
        guard !requests.isEmpty, let provider = route(for: worktree)?.provider else { return }
        Task {
            do {
                if let message = try await SidebarAttentionDismissal.retire(requests, send: {
                    try await RelayedWorktreeManagementClient.send($0, using: provider)
                }) { showErrorToast(message) }
            } catch {
                showErrorToast("Couldn't dismiss this request on the owning host.")
            }
        }
    }

    private func askDeckEntries(_ rows: [MergedWorktreeRow], projection: SidebarListProjection) -> [MobileAskDeck.Entry] {
        rows.compactMap { row in
            guard row.availability != .wakeable else { return nil }
            let context = projection.context(for: row.row)
            guard let card = AttentionAskCard(context: context) else { return nil }
            let project = projection.merged.project(id: projection.merged.mergedID(forMember: SidebarProjection.projectID(row.row)))?.name
            let worktree = row.row.isMainCheckout ? nil : row.row.displayName
            let source = [project, worktree, SidebarMergedRows.hostText(row, isLocal: false)].compactMap { $0 }.joined(separator: " · ")
            return .init(row: row, context: context, card: card, source: source,
                         time: WorktreeActivitySections.rowDate(row.row, context: context))
        }
    }

    private func openQuestion(_ item: SidebarActivityItem) {
        Task {
            if await openReportTarget(item, worktrees: feed.state.rows) {
                decisionStore?.openFromSidebar(item)
            }
        }
    }

    private func openAsk(_ entry: MobileAskDeck.Entry, takesControl: Bool) {
        if isPhone && takesControl {
            Task { await openReportTarget(entry.card.openTarget, worktrees: feed.state.rows, takesControl: true) }
        } else {
            openQuestion(entry.card.openTarget)
        }
    }

    /// Types the catch-up prompt into a stopped agent, then opens its terminal
    /// at once so the explanation is read as it arrives (IOS-13.20, IOS-13.21).
    private func explainAsk(_ entry: MobileAskDeck.Entry) {
        guard !explainingAsks.contains(entry.id) else { return }
        if case .sendPrompt(let paneID) = entry.card.explain, let provider = route(for: entry.row.row)?.provider {
            let request = WorktreeManagementRequest.explainRequest(worktreeID: entry.row.row.path, paneID: paneID)
            explainingAsks.insert(entry.id)
            Task {
                defer { explainingAsks.remove(entry.id) }
                do {
                    if case .error(let code, let message, _, _) = try await RelayedWorktreeManagementClient.send(request, using: provider) {
                        // A host from before explain_request can't decode it.
                        showErrorToast(code == "malformed-request" ? "Update Graftty on the host to use Explain more." : message)
                    }
                } catch {
                    showErrorToast("Couldn't ask the agent to explain.")
                }
            }
        }
        Task { await openReportTarget(entry.card.openTarget, worktrees: feed.state.rows) }
    }

    private func isSelected(_ worktree: WorktreePanes) -> Bool {
        worktree.path == selectedWorktreePath && feed.state.hostID(for: worktree) == selectedHostID
    }

    private func isOpening(_ worktree: WorktreePanes) -> Bool {
        openingWorktrees[MergedWorktreeList.identity(worktree)] != nil
    }

    private struct PendingWorktreeRouteKey: Hashable {
        let item: SidebarActivityItem?
        let loaded: Bool
    }

    private var isLoaded: Bool {
        if case .loaded = state { return true }
        return false
    }

    enum LoadState: Equatable {
        case loading
        case loaded([WorktreePanes])
        case error(String)
    }

    public var body: some View {
        presentedContent
        .onChange(of: feed.state) { _, _ in rowsChanged() }
        .task(id: selectedMergedID) { syncNavigation() }
        .task(id: PendingWorktreeRouteKey(item: session.pendingRoute, loaded: isLoaded)) {
            consumePendingWorktreeRoute()
        }
        .onChange(of: selectedWorktreePath) { _, path in
            selectionIntentGeneration &+= 1
            if path != nil, case .loaded(let rows) = state, let worktree = rows.first(where: isSelected) {
                rememberWorktree(worktree)
            }
        }
        .onChange(of: isHoldingRows) { _, holding in
            rowHold = holding ? projection.sections().hold : nil
            heldWorkingAgents = holding && isPhone && !isSidebar && showsProjectRail && destinationProjectID(in: merged) == nil
                ? mobileProjection.workingAgents : nil
        }
        .onChange(of: navigation.query) { _, query in
            closeReport()
            pendingDelete = nil
            if !query.isEmpty { expandedPinnedPile = nil }
        }
        .onChange(of: navigation.selectedProjectID) { _, _ in
            closeReport()
            pendingDelete = nil
            expandedPinnedPile = nil
        }
        .onDisappear {
            session.supersedeOpens(keepingCreations: true)
            errorToastTask?.cancel()
            closeReport()
            pendingDelete = nil
        }
        .environment(\.editMode, $listEditMode)
    }

    private var loadContent: some View {
        Group {
            switch state {
            case .loading:
                // Fills the column: the sidebar's measured width is persisted.
                WorktreeLoadingView(hostLabel: feed.hosts.first?.label ?? "", stage: .connecting)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .error(let msg):
                ContentUnavailableView {
                    Label("Couldn't load worktrees", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(msg)
                } actions: {
                    Button("Retry") { Task { await feed.retry() } }
                        .buttonStyle(.borderedProminent)
                }
            case .loaded:
                navigationContent()
            }
        }
    }

    private var presentedContent: some View {
        loadContent
        .onChange(of: showsProjectRail) { _, _ in
            selectionIntentGeneration &+= 1
            navigation.resetSelection()
        }
        .confirmationDialog(
            "Could not delete worktree",
            isPresented: Binding(
                get: {
                    pendingForceDelete != nil
                },
                set: { if !$0 { pendingForceDelete = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingForceDelete
        ) { pending in
            Button("Force Delete", role: .destructive) {
                Task { await performForceDelete(pending) }
            }
            Button("Cancel", role: .cancel) { }
        } message: { pending in
            Text(pending.stderr + (pending.shortStatus.isEmpty ? "" : "\n\n" + pending.shortStatus))
        }
        .overlay(alignment: .bottom) {
            if let msg = errorToast {
                Text(msg)
                    .font(.caption)
                    .fontWeight(.semibold)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.red)
                    .foregroundStyle(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        // The caller owns the title: the compact path sets one for its push,
        // and the iPad sidebar shows none.
        .toolbar {
            // A project's own list has New worktree under its tiles (LAYOUT-2.227).
            if !isSidebar && destinationProjectID(in: merged) == nil {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        newWorktreeProjectID = nil
                        isAddSheetPresented = true
                    } label: {
                        Label("Add Worktree", systemImage: "plus")
                    }
                    .accessibilityLabel("Add Worktree")
                }
            }
        }
        .sheet(item: $pendingRename) { MobileRenameSheet(request: $0) }
        .sheet(item: $pendingMigration) { WorktreeMigrationSheet(request: $0) }
        .sheet(item: $pendingMigrationSetup) { setup in
            RemoteProjectSetupSheet(
                host: setup.hostLabel,
                project: setup.projectName,
                originKey: setup.originKey,
                source: setup.source,
                open: { try await openSetupChannel(for: setup.route) },
                initialMigrationWorktreePath: setup.initialWorktreePath,
                didMove: { openMigratedWorktree(on: setup.route.host, path: $0) },
                ready: { repository, _ in
                    let request = WorktreeMigrationSheet.Request(
                        host: setup.hostLabel,
                        source: setup.source,
                        origin: setup.originKey,
                        destination: .checkout(repository.id),
                        initialWorktreePath: setup.initialWorktreePath,
                        open: { try await openSetupChannel(for: setup.route) },
                        didMove: { openMigratedWorktree(on: setup.route.host, path: $0) }
                    )
                    DispatchQueue.main.async { pendingMigration = request }
                }
            )
        }
        .sheet(isPresented: $isAddSheetPresented) {
            AddWorktreeSheetView(targets: addWorktreeTargets,
                initialProjectID: newWorktreeProjectID ?? destinationProjectID(in: merged) ?? (isSidebar ? selectedMergedID : nil),
                onMigrated: openMigratedWorktree, onSubmit: beginCreatingWorktree)
        }
    }

    private var addWorktreeTargets: [AddWorktreeSheetView.Target] {
        let merged = merged
        let paired = feed.hosts.compactMap { host -> AddWorktreeSheetView.Route? in
            guard let id = host.remoteDeviceID else { return nil }
            return .init(choice: .init(setupHost: id, host: host.label, availability: feed.state.availability(of: host.id)),
                         host: host, provider: feed.provider(for: host), repositoryID: nil)
        }
        return merged.projects.compactMap { project in
            let routes = project.members.compactMap { member -> AddWorktreeSheetView.Route? in
                guard let host = feed.host(for: member) else { return nil }
                let direct = (member.owner?.relayDepth ?? 0) == 0
                    && (host.remoteDeviceID == nil || member.owner == nil || member.owner?.deviceID == host.remoteDeviceID)
                return AddWorktreeSheetView.Route(
                    choice: AddWorktreeHostChoice(id: member.id, host: member.owner?.deviceLabel ?? host.label,
                        path: direct ? member.repositoryID : nil,
                        availability: merged.availability(ofMember: member.id), owner: member.owner?.deviceID),
                    host: host, provider: feed.provider(for: host), repositoryID: member.repositoryID)
            }
            guard !routes.isEmpty else { return nil }
            let existing = Set(project.members.compactMap { $0.owner?.deviceID })
            let missing = AddWorktreeHostChoice.missing(paired, choice: \.choice, existing: existing)
            return AddWorktreeSheetView.Target(id: project.id, name: project.name, routes: routes + missing, originKey: project.representative.originKey)
        }
    }

    private func openSetupChannel(for route: AddWorktreeSheetView.Route) async throws -> ProjectSetupSend {
        guard let link = await route.provider() else {
            throw RelayedWorktreeManagementClient.ClientError.pairedConnectionUnavailable
        }
        return try await link.openProjectSetupChannel()
    }

    private func moveTargets(for worktree: WorktreePanes, in merged: SidebarMergedRows) -> [MobileWorktreeMoveTarget] {
        guard !worktree.state.isInFlight, worktree.state.hasOnDiskWorktree, (worktree.origin?.relayDepth ?? 0) == 0 else { return [] }
        let memberID = SidebarProjection.projectID(worktree)
        let projectID = merged.mergedID(forMember: memberID)
        guard let target = addWorktreeTargets.first(where: { $0.id == projectID }),
              let originKey = target.originKey,
              let sourceRoute = target.routes.first(where: { $0.isDirectCheckout && $0.choice.id == memberID }),
              let sourceRepoID = sourceRoute.repositoryID else { return [] }
        let choices = AddWorktreeHostChoice.labeled(target.routes.map(\.choice))
        let sourceLabel = choices.first { $0.id == sourceRoute.id }?.label ?? sourceRoute.choice.host
        let copySource = RemoteProjectSetupSheet.CopySource(name: sourceLabel, repositoryID: sourceRepoID) {
            try await openSetupChannel(for: sourceRoute)
        }
        let existing = AddWorktreeSheetView.migrationDestinations(in: target.routes, from: sourceRoute).compactMap { route -> MobileWorktreeMoveTarget? in
            guard let destinationRepoID = route.repositoryID else { return nil }
            let label = choices.first { $0.id == route.id }?.label ?? route.choice.host
            return MobileWorktreeMoveTarget(id: route.id, label: label, needsProjectSetup: false) {
                pendingMigration = WorktreeMigrationSheet.Request(
                    host: label,
                    source: copySource,
                    origin: originKey,
                    destination: .checkout(destinationRepoID),
                    initialWorktreePath: worktree.path,
                    open: { try await openSetupChannel(for: route) },
                    didMove: { openMigratedWorktree(on: route.host, path: $0) }
                )
            }
        }
        let setup = target.routes.compactMap { route -> MobileWorktreeMoveTarget? in
            guard route.choice.setupHost != nil, route.host.remoteDeviceID != sourceRoute.host.remoteDeviceID else { return nil }
            return MobileWorktreeMoveTarget(id: route.id, label: route.choice.host, needsProjectSetup: true) {
                pendingMigrationSetup = MobileWorktreeMigrationSetup(
                    route: route,
                    hostLabel: route.choice.host,
                    projectName: target.name,
                    originKey: originKey,
                    source: copySource,
                    initialWorktreePath: worktree.path
                )
            }
        }
        return existing + setup
    }

    /// Keeps saved reports, cards and icons in step with what hosts report.
    private func syncNavigation() {
        let rows = feed.state.rows
        let merged = merged
        let liveHosts = Set(feed.state.hostIDs.filter(feed.state.isLive))
        let liveProjects = liveHosts.flatMap { feed.state.snapshot(of: $0)?.projects ?? [] }
        let authoritativeProjectIDs = Set(liveProjects.filter(\.isAvailable).map(\.id))
        navigation.reconcile(worktrees: rows, projects: feed.state.projects, authoritativeProjectIDs: authoritativeProjectIDs)
        let selected = selectedMergedID(in: merged)
        if selected == nil {
            navigation.selectedProjectID = rows.first(where: isSelected).map { merged.mergedID(forMember: SidebarProjection.projectID($0)) }
                ?? merged.projects.first?.id
        } else if navigation.selectedProjectID != selected {
            navigation.selectedProjectID = selected
        }
        let members = merged.projects.compactMap(\.iconMember)
        projectIconCache.reconcile(members)
        // Answering hosts speak for themselves and for the hosts they relay.
        projectIconCache.retain(members, reportedBy: Set(feed.hosts.filter { liveHosts.contains($0.id) }.compactMap(\.remoteDeviceID)
            + liveProjects.compactMap { $0.owner?.deviceID }))
        worktreeDrawingCache.retain(rows)
        // Each image comes from the host that reported it, and only a host
        // that's answering now: a fetch must not wake a sleeping one.
        let feed = feed
        Self.loadProjectIcons(members.filter { merged.availability(ofMember: $0.id) == .reachable },
                              into: projectIconCache) { member, revision in
            guard let host = feed.host(for: member) else { return nil }
            return await Self.fetchIcon(.projectIcon(repositoryID: member.repositoryID, revision: revision),
                                        using: feed.provider(for: host, wake: .never))
        }
        Self.loadDrawings(rows.filter { feed.state.hostID(for: $0).map(feed.state.isLive) == true },
                          into: worktreeDrawingCache) { worktree, revision in
            guard let host = feed.host(for: worktree) else { return nil }
            return await Self.fetchWorktreeDrawing(
                worktreeID: worktree.path,
                revision: revision,
                using: feed.provider(for: host, wake: .never)
            )
        }
    }

    private func rowsChanged() {
        let list = feed.state.rows
        if let reportWorktreeID, !list.contains(where: { MergedWorktreeList.identity($0) == reportWorktreeID }) { closeReport() }
        pendingDelete = PendingWorktreeDelete.reconciled(pendingDelete, in: list)
        syncNavigation()
        if let created = worktreeCreation.takeReadySelection(in: list, generation: selectionIntentGeneration) {
            rememberWorktree(created)
            if let host = feed.host(for: created) { onSelect(host, created) }
        }
    }

    private func rememberWorktree(_ worktree: WorktreePanes) {
        let id = merged.mergedID(forMember: SidebarProjection.projectID(worktree))
        navigation.rememberedWorktrees[id] = MergedWorktreeList.identity(worktree)
        navigation.selectedProjectID = id
    }

    private func consumePendingWorktreeRoute() {
        let merged = merged
        guard isSidebar || !showsProjectRail || destinationProjectID(in: merged) == selectedMergedID(in: merged),
              let item = session.pendingRoute,
              case .loaded(let rows) = state,
              rows.contains(where: { $0.path == item.worktreeID && SidebarProjection.projectID($0) == item.projectID }) else { return }
        session.pendingRoute = nil
        // Consuming the route changes the task identity. Keep opening outside
        // that task so its cancellation cannot interrupt navigation.
        Task { await openReportTarget(item, worktrees: rows) }
    }

    @ViewBuilder
    private func navigationContent() -> some View {
        let mobile = mobileProjection
        let projection = mobile.list
        let merged = projection.merged
        let projects = merged.projects.map(\.representative)
        let working = projection.working
        let counts = projection.waiting
        let icons = mergedIcons(merged)
        if !isSidebar, let projectID = destinationProjectID(in: merged) {
            projectDetail(projection: projection, projectID: projectID)
        } else if !showsProjectRail {
            worktreeList(projection: projection, projectIDs: merged.projects.map(\.id))
        } else if isSidebar {
            HStack(spacing: 0) {
                ProjectNavigationRail(projects: projects, counts: counts, workingCounts: working, icons: icons,
                                      selectedID: selectedMergedID(in: merged),
                                      collapsed: Binding(get: {
                    SidebarLayoutPolicy.railCollapsed(preference: navigation.railCollapsed, isMobile: true, windowWidth: navigationWindowWidth)
                }, set: { navigation.railCollapsed = $0 }),
                                      expandedWidth: $navigation.railExpandedWidth,
                                      allowsReordering: !orderMutationInFlight,
                                      canExpand: navigationWindowWidth >= 1100,
                                      selectionColor: theme?.foreground.opacity(0.16) ?? .primary.opacity(0.12),
                                      onSelect: { project in selectProject(project) },
                                      onMove: moveProject)
                Divider()
                projectDetail(projection: projection)
                    .frame(minWidth: 220, maxWidth: .infinity)
            }
        } else {
            let runningAgents = isPhone ? (heldWorkingAgents ?? mobile.workingAgents) : []
            let projectWorking = isPhone
                ? (heldWorkingAgents.map { merged.rekeyed(Dictionary(grouping: $0, by: \.item.projectID).mapValues(\.count)) } ?? mobile.workingCounts)
                : working
            List {
                pendingCreationRows()
                let needingYou = projection.sections(holding: rowHold).needsYou
                let askEntries = askDeckEntries(needingYou, projection: projection)
                if !isPhone, !askEntries.isEmpty {
                    Section {
                        projectAskDeck(askEntries)
                    } header: {
                        WorktreeListSectionTitle("Waiting on you", count: askEntries.count, tone: .attention).padding(.bottom, 4)
                    }
                }
                let askIDs = Set(askEntries.map(\.id))
                let notices = needingYou.filter { !askIDs.contains($0.id) }
                let showsDeckInSection = isPhone && !askEntries.isEmpty
                if showsDeckInSection || !notices.isEmpty {
                    let preview = WorktreeActivitySections.preview(notices, showsAll: showsAllProjectsNeedingYou,
                                                                    limit: showsDeckInSection ? 0 : 2)
                    Section {
                        if showsDeckInSection { projectAskDeck(askEntries) }
                        ForEach(preview.rows) { row in worktreeRow(row, projection: projection, namesProject: true) }
                        if preview.hidden > 0 {
                            let title = showsDeckInSection
                                ? (preview.hidden == 1 ? "Show 1 update" : "Show \(preview.hidden) updates")
                                : "\(preview.hidden) more"
                            Button(title) { showsAllProjectsNeedingYou = true }
                                .font(.caption).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .listRowInsets(Self.projectsCardRowInsets)
                        }
                    } header: {
                        WorktreeListSectionTitle("Needs you", count: isPhone ? needingYou.count : notices.count,
                                                 tone: .attention).padding(.bottom, 4)
                    }
                }
                if !runningAgents.isEmpty {
                    Section {
                        ForEach(runningAgents) { agent in workingAgentRow(agent) }
                    } header: {
                        WorktreeListSectionTitle("Working", count: runningAgents.count,
                                                 tone: .standard(sectionTitleColor)).padding(.bottom, 4)
                    }
                }
                Section {
                    ForEach(projects) { project in
                        NavigationLink(value: ProjectStep(project: project)) {
                            HStack(spacing: 10) {
                                ProjectIdentityView(project: project, imageData: icons[project.id])
                                Text(project.name)
                                Spacer()
                                if let status = project.ownerSubtitle(localDeviceID: nil) { Text(status).font(.caption) }
                                HStack(spacing: 4) {
                                    SidebarActivityBadge(projectWorking[project.id, default: 0], kind: .working)
                                    SidebarActivityBadge(counts[project.id, default: 0])
                                }
                            }.frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        .listRowInsets(Self.projectsCardRowInsets)
                    }.onMove { offsets, destination in
                        guard let source = offsets.first, source != destination, source + 1 != destination else { return }
                        let target = destination > source ? destination - 1 : destination
                        guard projects.indices.contains(target) else { return }
                        moveProject(projects[source].id, projects[target].id, destination > source)
                    }.moveDisabled(orderMutationInFlight)
                } header: {
                    if !needingYou.isEmpty || !runningAgents.isEmpty {
                        WorktreeListSectionTitle("All projects", tone: .standard(sectionTitleColor)).padding(.bottom, 4)
                    }
                }
            }
            .background(ListTouchTracker(isTouching: $isTouchingList))
            .toolbar { listOptions }
            // This screen has no search of its own. A query left behind would
            // filter the next list opened, with that list's search field hidden.
            .onAppear { if !navigation.query.isEmpty { navigation.query = "" } }
        }
    }

    private func projectAskDeck(_ entries: [MobileAskDeck.Entry]) -> some View {
        MobileAskDeck(entries: entries, onExplain: explainAsk, onOpen: openAsk,
                      onDismiss: { dismissRequest($0.row.row) })
            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 8, trailing: 0))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }

    private static func workingAgents(in projection: SidebarListProjection) -> [WorkingAgent] {
        projection.live.filter { $0.state == .running }.flatMap { worktree -> [WorkingAgent] in
            let items = SidebarProjection.activity([worktree]).filter(\.isBusy)
            guard !items.isEmpty else { return [] }
            // A stop can arrive before pane liveness catches up. Other panes can still be busy.
            let stoppedPane = worktree.sidebar?.unseenAgentStop.flatMap { _ in
                let context = projection.context(for: worktree)
                return context.isRunning ? nil : context.agentPaneID
            }
            let leaves = worktree.layout?.leaves ?? []
            return items.compactMap { item in
                guard let paneID = item.paneID, paneID != stoppedPane,
                      let leaf = leaves.first(where: { $0.sessionName == paneID }) else { return nil }
                var target = item
                target.title = leaf.displayTitle
                target.occurrence = nil
                return WorkingAgent(item: target, worktree: worktree)
            }
        }
    }

    private func workingAgentRow(_ agent: WorkingAgent) -> some View {
        let item = agent.item
        let source = [item.projectName, item.worktreeName, agent.worktree.origin?.deviceLabel]
            .compactMap { $0 }.joined(separator: " · ")
        return Button {
            Task { await openReportTarget(item, worktrees: [agent.worktree]) }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                Text(source).font(.caption).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(item.title)
        .accessibilityValue(source)
        .listRowInsets(Self.projectsCardRowInsets)
        .moveDisabled(true)
    }

    private func sectionTitle(_ title: String, count: Int? = nil, tone: WorktreeListSectionTitle.Tone) -> some View {
        WorktreeListSectionTitle(title, count: count, tone: tone)
            .listRowInsets(SidebarWorktreeListStyle.projectRowInsets)
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .moveDisabled(true)
    }

    /// Reordering is occasional, so it stays out of the way until asked for.
    /// While it's on, its way out has to be visible.
    @ToolbarContentBuilder
    private var listOptions: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            if listEditMode.isEditing {
                Button("Done") { withAnimation { listEditMode = .inactive } }
            } else {
                Menu {
                    Button("Edit", systemImage: "pencil") { withAnimation { listEditMode = .active } }
                } label: {
                    Label("More", systemImage: "ellipsis.circle")
                }
            }
        }
    }

    private func mergedIcons(_ merged: SidebarMergedRows) -> [String: Data] {
        var result: [String: Data] = [:]
        for project in merged.projects {
            if let member = project.iconMember { result[project.id] = projectIcons[.init(member)] }
        }
        return result
    }

    private func projectDetail(projection: SidebarListProjection, projectID: String? = nil) -> some View {
        let merged = projection.merged
        let selectedProjectID = projectID ?? selectedMergedID(in: merged)
        return VStack(spacing: 0) {
            if !isSidebar {
                pendingCreationRows(excludingProjectID: selectedProjectID)
                    .padding(.horizontal, 10)
            }
            if let selected = merged.project(id: selectedProjectID), !selected.representative.isAvailable {
                Text("Every host for this project is offline.").font(.caption).foregroundStyle(.secondary)
            }
            worktreeList(projection: projection, projectIDs: selectedProjectID.map { [$0] } ?? [])
        }
    }

    /// Compact navigation may still show the project picker or another
    /// project's detail while the requested worktree is being created.
    private func pendingCreationRows(excludingProjectID: String? = nil) -> some View {
        let snapshot = feed.state.rows
        return ForEach(worktreeCreation.pendingRows(in: snapshot).filter {
            merged.mergedID(forMember: SidebarProjection.projectID($0)) != excludingProjectID
        }, id: \.path) { worktree in
            Button { beginSelectingWorktree(worktree) } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(worktree.repoDisplayName).font(.caption).foregroundStyle(.secondary)
                    SidebarWorktreeRowLayout {
                        WorktreeBlockIdentity(worktree: worktree, project: nil, projectIconData: nil,
                                              theme: theme, status: .none, isOpening: false)
                    } content: {
                        WorktreeRowContent(worktree: worktree, theme: theme, isActive: false, isOpening: false)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
            .buttonStyle(.plain)
            .disabled(!worktree.showsCreationProgress)
        }
    }

    private func moveProject(_ id: String, _ target: String, _ after: Bool) {
        let merged = merged
        let reachable: (SidebarProject) -> Bool = { merged.availability(ofMember: $0.id) == .reachable }
        let writes = merged.projectMove(id: id, target: target, after: after, changedAt: Date().timeIntervalSinceReferenceDate, isReachable: reachable)
        if !writes.isEmpty {
            performOrderMutations(writes.compactMap { write in
                feed.host(for: write.member).map { ($0, .setProjectRank(repositoryID: write.member.repositoryID, rank: write.rank, changedAt: write.changedAt)) }
            })
            return
        }
        guard let project = merged.project(id: id) else { return }
        // Every host for this project needs reconnection. A rank needs somewhere to be
        // stored, so wake one; it only moves once that host has it.
        if project.availability == .wakeable, let member = project.members.first(where: { $0.rank != nil }), let host = feed.host(for: member) {
            Task { @MainActor in
                guard let writes = await SidebarMergedRows.projectMoveAfterWaking(id: id, target: target, after: after, member: member,
                        wake: { await feed.wake(host) }, current: { self.merged }) else {
                    showErrorToast("\(host.label) didn't respond, so the project stayed in place.")
                    return
                }
                performOrderMutations(writes.map { (host, .setProjectRank(repositoryID: $0.member.repositoryID, rank: $0.rank, changedAt: $0.changedAt)) })
            }
            return
        }
        // Older hosts order their own projects.
        if let source = project.members.first, let destination = merged.project(id: target)?.members.first(where: { $0.owner?.deviceID == source.owner?.deviceID }),
           let host = feed.host(for: source) {
            performOrderMutations([(host, .moveProject(id: source.id, relativeTo: destination.id, after: after))])
        }
    }

    private func movePinned(source: String, target: String, after: Bool, projectID: String) {
        let merged = merged
        guard let move = merged.pinnedMove(source: source, target: target, after: after, projectID: projectID, isWritable: { row in
            row.row.sidebar?.pinnedRank != nil && (row.availability == .reachable || row.id == source)
        }) else { return }
        switch move {
        case let .legacy(from, to, after):
            guard let host = feed.host(for: from.row), let repositoryID = from.row.repositoryID else { return }
            performOrderMutations([(host, .moveWorktree(repositoryID: repositoryID, worktreeID: from.row.path, relativeTo: to.row.path, after: after))])
        case let .ranks(writes):
            performOrderMutations(writes.compactMap { write in
                guard let host = feed.host(for: write.row.row), let repositoryID = write.row.row.repositoryID else { return nil }
                return (host, .setPinnedRank(repositoryID: repositoryID, worktreeID: write.row.row.path, rank: write.rank))
            })
        }
    }

    /// Each request goes to one host; a provider dial wakes a sleeping one.
    private func performOrderMutations(_ requests: [(Host, WorktreeManagementRequest)]) {
        guard !orderMutationInFlight, !requests.isEmpty else { return }
        let mutationID = UUID()
        orderMutationID = mutationID
        Task {
            defer { if orderMutationID == mutationID { orderMutationID = nil } }
            for (host, request) in requests {
                do {
                    let response = try await RelayedWorktreeManagementClient.send(request, using: feed.provider(for: host))
                    if case .error(_, let message, _, _) = response { showErrorToast(message) }
                } catch {
                    showErrorToast("Couldn't save the order on \(host.label). Reconnect and try again.")
                }
            }
        }
    }

    private func showReport(_ worktree: WorktreePanes) {
        guard reportWorktreeID == nil, case .loaded = state else { return }
        selectionIntentGeneration &+= 1
        reportWorktreeID = MergedWorktreeList.identity(worktree)
    }

    private func closeReport() {
        guard reportWorktreeID != nil else { return }
        selectionIntentGeneration &+= 1
        reportWorktreeID = nil
    }

    private func openReportTarget(_ item: SidebarActivityItem, worktrees: [WorktreePanes],
                                  takesControl: Bool = false) async -> Bool {
        let token = navigation.beginOpening(item)
        let succeeded = await openAttention(item, worktrees: worktrees, takesControl: takesControl)
        navigation.finishOpening(token, succeeded: succeeded, navigateToProject: true)
        return succeeded
    }

    private func selectProject(_ project: SidebarProject) {
        // A sidebar pick opens one of the project's worktrees; an iPhone pick
        // only shows the project's list.
        Self.applyProjectSelection(project, navigation: navigation, session: session, keepsCreations: !isSidebar)
        if selectedWorktreePath != nil, let previous = feed.state.rows.first(where: isSelected) {
            navigation.rememberedWorktrees[merged.mergedID(forMember: SidebarProjection.projectID(previous))] = MergedWorktreeList.identity(previous)
        }
        guard isSidebar, project.isAvailable else { return }
        let rows = merged.flattenedRows(for: project.id)
        // Choosing a project isn't reason enough to wake its hosts.
        if let target = rows.first(where: { $0.id == navigation.rememberedWorktrees[project.id] }) ?? rows.first,
           target.availability != .wakeable {
            beginSelectingWorktree(target.row)
        }
    }

    private func openAttention(_ item: SidebarActivityItem, worktrees: [WorktreePanes], takesControl: Bool = false) async -> Bool {
        // The project tells apart worktrees at the same path on different hosts.
        guard let listed = worktrees.first(where: { $0.path == item.worktreeID && SidebarProjection.projectID($0) == item.projectID }),
              listed.state.hasOnDiskWorktree else {
            showErrorToast("This worktree is no longer available."); return false
        }
        guard let route = route(for: listed) else {
            showErrorToast("The owning host is offline."); return false
        }
        selectionIntentGeneration &+= 1
        let generation = selectionIntentGeneration
        do {
            let host = route.host
            let provider: RemoteConnectionProvider? = feed.provider(for: host)
            var target = try await feed.ensureWorktree(listed, on: host)
            guard generation == selectionIntentGeneration else { return false }
            if target.state == .closed {
                let response = try await RelayedWorktreeManagementClient.send(.open(worktreeID: target.path), using: provider)
                guard generation == selectionIntentGeneration else { return false }
                guard response == .ok else { showErrorToast("Couldn't open the worktree."); return false }
                func checkCurrent() throws {
                    guard generation == selectionIntentGeneration else { throw CancellationError() }
                }
                func fetch() async throws -> [WorktreePanes] {
                    let list = try await feed.fetchRows(on: host)
                    try checkCurrent()
                    return list
                }
                let path = target.path
                if let running = try await WorktreeLayoutAwait.poll(rows: try await fetch(), fetch: fetch, checkCurrent: checkCurrent,
                        ready: { rows in rows.first { $0.path == path && $0.layout != nil } }) {
                    target = running
                }
            }
            guard generation == selectionIntentGeneration, target.layout != nil else { return false }
            var currentItem = item
            currentItem.worktreeID = target.path
            let resolvedPaneID = SidebarProjection.attentionPaneRoute(for: item, in: target)
            let paneID = resolvedPaneID ?? (item.paneID == nil ? target.layout?.leaves.first?.sessionName : nil)
            let leaf = target.layout?.leaves.first { $0.sessionName == paneID }
            guard item.paneID == nil || leaf != nil else {
                showErrorToast("This pane is no longer available."); return false
            }
            // A stopped recap routes to a pane but remains worktree-scoped for acknowledgement.
            if item.paneID != nil { currentItem.paneID = paneID }
            let supportsExactAcknowledgement = feed.state.projects
                .first(where: { $0.id == item.projectID })?.supportsWorktreeEditing == true
            guard generation == selectionIntentGeneration else { return false }
            if let leaf {
                if takesControl, MobilePaneAttention.canTakeControl(of: resolvedPaneID, for: item), let onSelectPaneTakingControl {
                    onSelectPaneTakingControl(host, target, leaf)
                } else {
                    onSelectPane(host, target, leaf)
                }
            } else if let onSelectWorktreeDetail { onSelectWorktreeDetail(host, target) }
            else { onSelect(host, target) }
            // The visit has occurred. A delayed acknowledgement must not consume
            // an unopened request or later replace a newer navigation choice.
            if let request = SidebarInteractionPolicy.acknowledgementOnOpen(
                for: currentItem, supportsExactAcknowledgement: supportsExactAcknowledgement
            ) {
                Task {
                    do {
                        let response = try await RelayedWorktreeManagementClient.send(request, using: provider)
                        if case .error(let code, let message, _, _) = response, code != "occurrence-changed" { showErrorToast(message) }
                    } catch {
                        showErrorToast("Couldn't mark this request as viewed.")
                    }
                }
            }
            return true
        } catch {
            // A newer selection supersedes silently; a connection-layer
            // cancellation still reports the failure.
            guard generation == selectionIntentGeneration else { return false }
            showErrorToast("Couldn't open this request on the owning host.")
            return false
        }
    }

    @ViewBuilder
    private func worktreeList(projection: SidebarListProjection, projectIDs: [String]) -> some View {
        let merged = projection.merged
        let searching = !navigation.query.isEmpty
        let scrollKey = searching ? nil : SidebarLayoutPolicy.projectFilter(selectedID: selectedMergedID(in: merged), showsProjectRail: showsProjectRail)
        ScrollViewReader { proxy in
                    List {
                        if searching {
                            ForEach(merged.projects) { project in
                                let ordered = projection.orderedRows(for: project.id)
                                let rows = (ordered.pinned + ordered.temporary).filter { projection.context(for: $0.row).matches(query: navigation.query) }
                                if !rows.isEmpty {
                                    Section {
                                        ForEach(rows) { row in worktreeRow(row, projection: projection) }
                                    } header: {
                                        Text(project.name).foregroundColor(theme?.sidebarPrimaryText(isActive: false))
                                    }
                                }
                            }
                        } else {
                            ForEach(projectIDs, id: \.self) { projectID in
                                let sections = projection.sections(projectID: projectID, holding: rowHold)
                                Section {
                                    if !sections.pinned.isEmpty {
                                        pinnedTiles(sections.pinned, projectID: projectID, projection: projection)
                                    }
                                    if merged.project(id: projectID)?.representative.isAvailable == true {
                                        newWorktreeRow(projectID: projectID, merged: merged)
                                    }
                                    if !sections.needsYou.isEmpty {
                                        sectionTitle("Needs you", count: sections.needsYou.count, tone: .attention)
                                        ForEach(sections.needsYou) { row in worktreeRow(row, projection: projection).moveDisabled(true) }
                                    }
                                    if !sections.working.isEmpty {
                                        sectionTitle("Working", count: sections.working.count, tone: .standard(sectionTitleColor))
                                        ForEach(sections.working) { row in worktreeRow(row, projection: projection).moveDisabled(true) }
                                    }
                                    if !sections.recent.isEmpty {
                                        sectionTitle("Recent", tone: .standard(sectionTitleColor))
                                        ForEach(sections.recent) { row in worktreeRow(row, projection: projection).moveDisabled(true) }
                                    }
                                    ForEach(merged.offlineHosts(for: projectID), id: \.self) { host in
                                        Text("\(host) is offline").font(.caption).italic().foregroundStyle(.secondary)
                                            .listRowSeparator(.hidden).listRowBackground(Color.clear)
                                    }
                                } header: {
                                    if !showsProjectRail && project == nil {
                                        Text(merged.project(id: projectID)?.name ?? "").foregroundColor(theme?.sidebarPrimaryText(isActive: false))
                                    }
                                }
                            }
                        }
                    }
                    // Use the flat project column on iPhone and iPad.
                    .modifier(SidebarWorktreeListStyle(projectColumn: true))
                    .scrollContentBackground(.hidden)
                    .refreshable { await feed.refresh() }
                    .searchable(text: $navigation.query, placement: .navigationBarDrawer(displayMode: .automatic),
                                prompt: "Find any project or worktree")
                    .toolbar { listOptions }
                    .background(ListTouchTracker(isTouching: $isTouchingList))
                    .coordinateSpace(name: worktreeScrollSpace)
                    .onPreferenceChange(SidebarWorktreeViewportPreference.self) { positions in
                        guard !restoringWorktreeScroll, let scrollKey, restoredWorktreeProjectID == scrollKey,
                              let anchor = SidebarWorktreeViewportRow.topVisible(in: positions.filter { $0.projectID == scrollKey }) else { return }
                        navigation.scrollAnchors[scrollKey] = anchor
                    }
                    .task(id: scrollKey) {
                        restoringWorktreeScroll = true
                        defer {
                            restoringWorktreeScroll = false
                            if !Task.isCancelled { restoredWorktreeProjectID = scrollKey }
                        }
                        guard let scrollKey, let anchor = navigation.scrollAnchors[scrollKey] else { return }
                        // List installs its new row IDs after the project changes.
                        // Restore through ScrollViewReader; List does not consume
                        // the ScrollView-only scrollPosition binding.
                        await Task.yield()
                        guard !Task.isCancelled else { return }
                        proxy.scrollTo(anchor, anchor: .top)
                        await Task.yield()
                    }
        }
    }

    private func recordViewedStop(_ worktree: WorktreePanes) {
        // STATE-2.13: moving on from the last opened worktree means its
        // finished turn was seen; its owning host retires it.
        if let previous = lastOpenedWorktree, MergedWorktreeList.identity(previous) != MergedWorktreeList.identity(worktree) {
            retireFinishedTurn(previous)
        }
        lastOpenedWorktree = worktree
        if let stop = SidebarProjection.activity([worktree]).first(where: { $0.agentStop != nil }) {
            navigation.opened(stop)
        }
    }

    private func retireFinishedTurn(_ worktree: WorktreePanes) {
        let current = feed.state.rows.first { MergedWorktreeList.identity($0) == MergedWorktreeList.identity(worktree) } ?? worktree
        guard let stop = SidebarProjection.activity([current]).first(where: { $0.agentStop != nil }) else { return }
        let supportsExact = feed.state.projects.first { $0.id == stop.projectID }?.supportsWorktreeEditing == true
        guard let request = SidebarInteractionPolicy.acknowledgementOnLeave(for: stop, supportsExactAcknowledgement: supportsExact),
              let provider = route(for: current)?.provider else { return }
        Task { _ = try? await RelayedWorktreeManagementClient.send(request, using: provider) }
    }

    /// Pinned agents as bare tiles on one glass shelf (LAYOUT-2.242, LAYOUT-2.225, LAYOUT-2.318):
    /// matching pinned worktrees across hosts stack into a pile that fans out inline when tapped;
    /// a long press offers the row's menu, and dragging one onto another reorders.
    private func pinnedTiles(_ rows: [MergedWorktreeRow], projectID: String, projection: SidebarListProjection) -> some View {
        let items = PinnedTilePile.items(from: rows, localDeviceID: nil)
        let selectedRowID = rows.first(where: { isSelected($0.row) })?.id
        let labels = PinnedTilePile.singleTileLabels(for: items, selectedRowID: selectedRowID)
        let spacing: CGFloat = 8
        let minimumWidth: CGFloat = isPhone ? 72 : PinnedTile.minimumWidth
        // Limit the available width to five columns even on a landscape phone.
        let maximumWidth: CGFloat = isPhone ? 5 * 86 + 4 * spacing : .infinity
        let columns = [GridItem(.adaptive(minimum: minimumWidth), spacing: spacing)]
        return PinnedTileShelfContent(
            items: items,
            expandedPileID: expandedPinnedPile?.expandedPileID(for: projectID),
            columns: columns,
            spacing: spacing,
            onCollapse: { expandedPinnedPile = nil },
            single: { row in
                pinnedTile(row, word: labels.words[row.id] ?? row.relativeName, badge: labels.badges[row.id] ?? nil,
                           context: projection.context(for: row.row))
                    .draggable(row.id)
                    .dropDestination(for: String.self) { ids, _ in
                        handlePinnedTileDrop(ids: ids, targetID: row.id, rows: rows, projectID: projectID)
                    }
            },
            pile: { pile in
                pinnedTilePile(pile, projectID: projectID, selectedRowID: selectedRowID, projection: projection)
                    .dropDestination(for: String.self) { ids, _ in
                        handlePinnedTileDrop(ids: ids, targetID: pile.slotAnchor.id, rows: rows, projectID: projectID)
                    }
            },
            fanned: { pile, row in
                pinnedTile(
                    row,
                    word: pile.hostDisplayName(for: row, localDeviceID: nil),
                    badge: pile.fannedSubtitle(for: row),
                    context: projection.context(for: row.row),
                    onDidSelect: { expandedPinnedPile = nil }
                )
                .draggable(row.id)
                .dropDestination(for: String.self) { ids, _ in
                    handlePinnedTileDrop(ids: ids, targetID: row.id, rows: rows, projectID: projectID)
                }
            }
        )
        .pinnedTileShelf()
        .frame(maxWidth: maximumWidth)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
        .listRowInsets(SidebarWorktreeListStyle.projectRowInsets)
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .moveDisabled(true)
    }

    private func handlePinnedTileDrop(ids: [String], targetID: String, rows: [MergedWorktreeRow], projectID: String) -> Bool {
        guard let source = ids.first, source != targetID, !orderMutationInFlight,
              let from = rows.firstIndex(where: { $0.id == source }),
              let to = rows.firstIndex(where: { $0.id == targetID }) else { return false }
        movePinned(source: source, target: targetID, after: from < to, projectID: projectID)
        return true
    }

    private func pinnedTilePile(_ pile: PinnedTilePile, projectID: String, selectedRowID: String?,
                                projection: SidebarListProjection) -> some View {
        let rep = pile.representative(selectedRowID: selectedRowID)
        let wt = rep.row
        let memberID = SidebarProjection.projectID(wt)
        let project = feed.state.projects.first { $0.id == memberID }
            ?? SidebarProject(id: memberID, repositoryID: wt.repositoryID ?? memberID, name: wt.repoDisplayName)
        let state = pile.aggregateState {
            PinnedTileState.resolve(context: projection.context(for: $0.row), isCached: $0.availability == .wakeable)
        }
        let isSelected = selectedRowID != nil && rep.id == selectedRowID
        let word = PinnedTile.word(for: wt)
        let hostBadge = isSelected ? pile.hostDisplayName(for: rep, localDeviceID: nil) : nil
        let opening = pile.rows.contains { isOpening($0.row) }
        let expand = { expandedPinnedPile = PinnedPileSelection(projectID: projectID, pileID: pile.id) }
        return PinnedTilePileFace(
            identity: wt.iconIdentity,
            project: project,
            imageData: MobileWorktreeIdentity.iconData(for: wt, in: projectIcons, drawings: worktreeDrawingCache.images),
            word: word,
            hostBadge: hostBadge,
            hostCount: pile.rows.count,
            state: state,
            isSelected: isSelected,
            isOpening: opening
        )
        .onTapGesture(perform: expand)
        .pinnedTileAccessibility(
            label: pile.accessibilityLabel(word: word, selectedHost: hostBadge, state: state),
            isSelected: isSelected,
            open: expand
        )
        .accessibilityValue(opening ? "Opening" : "")
    }

    private func pinnedTile(_ row: MergedWorktreeRow, word: String, badge: String?, context: SidebarWorktreeContext,
                            onDidSelect: (() -> Void)? = nil) -> some View {
        let wt = row.row
        let isCached = row.availability == .wakeable
        let state = PinnedTileState.resolve(context: context, isCached: isCached)
        let memberID = SidebarProjection.projectID(wt)
        let project = feed.state.projects.first { $0.id == memberID }
            ?? SidebarProject(id: memberID, repositoryID: wt.repositoryID ?? memberID, name: wt.repoDisplayName)
        let host = row.showsHostLabel ? row.hostLabel : nil
        let opening = isOpening(wt)
        let open = {
            if !opening {
                beginSelectingWorktree(wt)
                onDidSelect?()
            }
        }
        return PinnedTileFace(identity: wt.iconIdentity, project: project,
                              imageData: MobileWorktreeIdentity.iconData(for: wt, in: projectIcons, drawings: worktreeDrawingCache.images),
                              word: word,
                              hostBadge: badge, state: state, isSelected: isSelected(wt), isOpening: opening)
            .onTapGesture(perform: open)
            .contextMenu {
                if !wt.state.isInFlight {
                    MobileWorktreeRowMenu(context: context, onReport: { showReport(wt) }, onDismiss: { dismissRequest(wt) },
                                          onRename: row.availability == .reachable ? { rename(wt) } : nil,
                                          moveTargets: moveTargets(for: wt, in: merged))
                }
                // A tile has no swipe, so the row's swipe action lives here.
                if let action = WorktreePickerGrouping.swipeAction(for: wt) {
                    Button(role: .destructive) {
                        requestDelete(wt, action: action, hasRemoveButton: false)
                    } label: {
                        Label(action.buttonLabel, systemImage: action == .dismiss ? "eye.slash" : "trash")
                    }
                }
            }
            .modifier(reportPopover(wt, context: context))
            .modifier(deleteConfirmation(wt, anchor: .row))
            .pinnedTileAccessibility(name: row.relativeName, host: host, state: state, isSelected: isSelected(wt), open: open)
            .accessibilityValue(opening ? "Opening" : "")
            .id(row.id)
    }

    /// LAYOUT-2.227: where a new worktree starts, directly under the tiles.
    private func newWorktreeRow(projectID: String, merged: SidebarMergedRows) -> some View {
        Button {
            newWorktreeProjectID = projectID
            isAddSheetPresented = true
        } label: {
            Label("New worktree", systemImage: "plus")
                .font(.subheadline)
                .foregroundStyle(sectionTitleColor)
                .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("New worktree in \(merged.project(id: projectID)?.name ?? "this project")")
        .listRowInsets(SidebarWorktreeListStyle.projectRowInsets)
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .moveDisabled(true)
    }

    private func reportPopover(_ wt: WorktreePanes, context: SidebarWorktreeContext) -> ReportPopover {
        let reportID = MergedWorktreeList.identity(wt)
        return ReportPopover(isPresented: Binding(
            get: { reportWorktreeID == reportID },
            set: { if !$0, reportWorktreeID == reportID { closeReport() } }
        )) {
            MobileWorktreeReportContent(context: context, onOpen: {
                await openReportTarget(MobilePaneAttention.openTarget(for: navigation.worktreeContext(wt)), worktrees: feed.state.rows)
            }, onDismiss: {
                dismissRequest(wt)
                closeReport()
            },
            onClose: { if reportWorktreeID == reportID { closeReport() } },
            host: feed.host(for: wt), remoteConnectionProvider: feed.host(for: wt).map { feed.provider(for: $0) })
        }
    }

    @ViewBuilder
    private func worktreeRow(_ row: MergedWorktreeRow, projection: SidebarListProjection, namesProject: Bool = false) -> some View {
        let merged = projection.merged
        let context = projection.context(for: row.row)
        let wt = row.row
        let memberID = SidebarProjection.projectID(wt)
        let member = feed.state.projects.first { $0.id == memberID }
        WorktreeBlock(
            worktree: wt,
            project: member,
            projectIconData: MobileWorktreeIdentity.iconData(for: wt, in: projectIcons, drawings: worktreeDrawingCache.images),
            theme: theme,
            isActive: isSelected(wt),
            isOpening: isOpening(wt),
            isSidebar: isSidebar,
            projectColumn: true,
            context: context,
            onSelect: { beginSelectingWorktree(wt) },
            onOpenQuestion: openQuestion,
            isCached: row.availability == .wakeable,
            hostText: namesProject ? nil : SidebarMergedRows.hostText(row, isLocal: false),
            eyebrow: namesProject
                ? [merged.project(id: merged.mergedID(forMember: memberID))?.name, SidebarMergedRows.hostText(row, isLocal: false)]
                    .compactMap { $0 }.joined(separator: " · ")
                : nil,
            onReport: { showReport(wt) },
            onRemove: { requestDelete(wt, action: .delete, hasRemoveButton: true) },
            removeConfirmation: deleteConfirmation(wt, anchor: .removeButton),
            onRename: row.availability == .reachable ? { rename(wt) } : nil,
            moveTargets: moveTargets(for: wt, in: merged),
            onDismissRequest: { dismissRequest(wt) },
            onSelectAgent: { logo in
                // Opening an agent from the logo stack follows the same route as opening its report.
                Task { _ = await openReportTarget(logo.activityItem(in: wt), worktrees: feed.state.rows) }
            }
        )
        .modifier(reportPopover(wt, context: context))
        .modifier(deleteConfirmation(wt, anchor: .row))
        .id(wt.sidebar?.id ?? wt.path)
        .background(GeometryReader { geometry in
            let frame = geometry.frame(in: .named(worktreeScrollSpace))
            Color.clear.preference(key: SidebarWorktreeViewportPreference.self, value: [
                SidebarWorktreeViewportRow(id: wt.sidebar?.id ?? wt.path, minY: frame.minY, maxY: frame.maxY,
                                           projectID: merged.mergedID(forMember: memberID))
            ])
        })
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if !isOpening(wt), let action = WorktreePickerGrouping.swipeAction(for: wt) {
                // Avoid `role: .destructive` here: UIKit treats a destructive swipe
                // action as an immediate row deletion and dismisses the confirmation
                // popover as the swipe closes (IOS-13.37).
                Button {
                    requestDelete(wt, action: action, hasRemoveButton: true)
                } label: {
                    Label(action.buttonLabel, systemImage: action == .dismiss ? "eye.slash" : "trash")
                }
                .tint(.red)
            }
        }
        .listRowBackground(isSidebar ? Color.clear : nil)
    }

    private func beginSelectingWorktree(_ worktree: WorktreePanes) {
        guard let route = route(for: worktree) else {
            showErrorToast("The host for this worktree isn't connected.")
            return
        }
        rememberWorktree(worktree)
        selectionIntentGeneration &+= 1
        let generation = selectionIntentGeneration
        let selectionHost = route.host
        if worktree.showsCreationProgress {
            onSelect(selectionHost, worktree)
            return
        }
        let routeOpeningID = MergedWorktreeList.identity(worktree)
        openingWorktrees[routeOpeningID] = generation
        Task {
            defer {
                if openingWorktrees[routeOpeningID] == generation {
                    openingWorktrees.removeValue(forKey: routeOpeningID)
                }
            }
            do {
                let target = try await feed.ensureWorktree(worktree, on: selectionHost)
                guard generation == selectionIntentGeneration else { return }
                await selectWorktree(target, generation: generation,
                    selectionHost: selectionHost, provider: feed.provider(for: selectionHost))
            } catch is CancellationError { return }
            catch {
                guard generation == selectionIntentGeneration else { return }
                showErrorToast(error.localizedDescription)
            }
        }
    }

    /// Closed worktrees shared over the authenticated management channel
    /// have no pane layout yet. Start the owning Mac's worktree, then poll
    /// until the authoritative running layout arrives before navigating.
    private func selectWorktree(
        _ worktree: WorktreePanes,
        generation: UInt64,
        selectionHost: Host,
        provider: RemoteConnectionProvider?
    ) async {
        func selectionIsCurrent() -> Bool {
            Self.shouldApplySelectionIntent(
                    capturedGeneration: generation,
                    currentGeneration: selectionIntentGeneration
                )
        }
        guard Self.requiresManagementOpen(
            worktree,
            includesRemoteWorktrees: true,
            providerAvailable: provider != nil
        ) else {
            if selectionIsCurrent() {
                onSelect(selectionHost, worktree)
                recordViewedStop(worktree)
            }
            return
        }
        let openingID = MergedWorktreeList.identity(worktree)
        let insertedHere = openingWorktrees[openingID] == nil
        guard insertedHere || openingWorktrees[openingID] == generation else { return }
        openingWorktrees[openingID] = generation
        defer {
            if insertedHere, openingWorktrees[openingID] == generation {
                openingWorktrees.removeValue(forKey: openingID)
            }
        }

        do {
            let response = try await RelayedWorktreeManagementClient.send(
                .open(worktreeID: worktree.path),
                using: provider
            )
            guard selectionIsCurrent() else { return }
            guard response == .ok else {
                if case let .error(_, message, _, _) = response {
                    showErrorToast(message)
                } else {
                    showErrorToast(
                        "The remote host returned an unexpected response."
                    )
                }
                return
            }

            func checkCurrent() throws {
                guard !Task.isCancelled, selectionIsCurrent() else { throw CancellationError() }
            }
            func fetch() async throws -> [WorktreePanes] {
                let list = try await feed.fetchRows(on: selectionHost)
                try checkCurrent()
                return list
            }
            if let opened = try await WorktreeLayoutAwait.poll(rows: try await fetch(), fetch: fetch, checkCurrent: checkCurrent,
                    ready: { rows in rows.first { $0.path == worktree.path && $0.state == .running && $0.layout != nil } }) {
                onSelect(selectionHost, opened)
                recordViewedStop(opened)
                return
            }
            showErrorToast("The worktree started, but its panes are not ready.")
        } catch is CancellationError {
            return
        } catch {
            if selectionIsCurrent() {
                showErrorToast("Couldn't reach the remote host.")
            }
        }
    }

    private func openMigratedWorktree(on host: Host, path: String) {
        closeReport()
        selectionIntentGeneration &+= 1
        let generation = selectionIntentGeneration
        navigation.query = ""
        isAddSheetPresented = false
        Task {
            do {
                let target = try await WorktreeLayoutAwait.poll(rows: feed.state.rawRows(of: host.id),
                    fetch: { try await feed.fetchRows(on: host) },
                    checkCurrent: { if generation != selectionIntentGeneration { throw CancellationError() } },
                    ready: { $0.first { $0.path == path && ($0.origin?.relayDepth ?? 0) == 0 } })
                guard let target else {
                    showErrorToast("The worktree was moved, but its row has not appeared on \(host.label).")
                    return
                }
                rememberWorktree(target)
                await selectWorktree(target, generation: generation, selectionHost: host, provider: feed.provider(for: host))
            } catch is CancellationError {
            } catch {
                if generation == selectionIntentGeneration { showErrorToast(error.localizedDescription) }
            }
        }
    }

    /// Own the request outside the sheet so dismissal never cancels creation.
    private func beginCreatingWorktree(_ submission: AddWorktreeSheetView.Submission) {
        let provider: RemoteConnectionProvider? = submission.route.provider
        let request = submission.request
        let repository = submission.repository
        let rows = feed.state.rows
        let targetProject = feed.state.projects.first {
            $0.repositoryID == repository.id && $0.owner?.deviceID == repository.origin?.deviceID
        }
        let temporaryID = "creating-" + UUID().uuidString
        let placeholder = WorktreePanes(
            path: temporaryID,
            displayName: (request.worktreeName as NSString).lastPathComponent,
            repoDisplayName: repository.displayName,
            repositoryID: repository.id,
            displayBranch: request.branchName, state: .creating,
            isMainCheckout: false, prBadge: nil, stats: nil,
            attentionText: nil, layout: nil, origin: repository.origin,
            sidebar: targetProject.map {
                SidebarWorktreeMetadata(id: temporaryID, projectID: $0.id, isPinned: false)
            }
        )
        closeReport()
        selectionIntentGeneration &+= 1
        let id = worktreeCreation.begin(
            placeholder: placeholder,
            // A path on another host says nothing about this one.
            knownPaths: Set(rows.filter { repository.origin == nil || $0.origin?.deviceID == repository.origin?.deviceID }.map(\.path)),
            generation: selectionIntentGeneration
        )
        // Reveal the destination project without selecting its unfinished row.
        navigation.selectedProjectID = merged.mergedID(forMember: targetProject?.id ?? SidebarProjection.projectID(placeholder))
        navigation.query = ""
        isAddSheetPresented = false
        Task {
            do {
                let worktreePath: String
                let result = try await RelayedWorktreeManagementClient.send(
                    .create(repositoryID: request.repoPath,
                            worktreeName: request.worktreeName,
                            branchName: request.branchName,
                            existingSource: submission.existingSource,
                            launchDefaultAgent: request.agent.launchAgent,
                            agent: request.agent),
                    using: provider
                )
                switch result {
                case let .created(worktreeID, _):
                    worktreePath = worktreeID
                case let .error(_, message, _, _):
                    throw CreateWorktreeClient.CreateError.serverInternal(message)
                default:
                    throw CreateWorktreeClient.CreateError.serverInternal("The remote host returned an unexpected response.")
                }
                worktreeCreation.complete(id, worktreePath: worktreePath)
                // A pushed frame may already have delivered the ready layout
                // while the management response was still in flight.
                rowsChanged()
                await feed.refresh()
            } catch {
                worktreeCreation.fail(id)
                let message = (error as? CreateWorktreeClient.CreateError)?.userMessage
                    ?? CreateWorktreeClient.CreateError.transport.userMessage
                showErrorToast("Could not create worktree: " + message)
                await feed.refresh()
            }
        }
    }

    /// Issue the delete request; on success refresh in place, on
    /// forceable failure surface the Force Delete confirmation, on
    /// any other failure surface a transient error toast.
    private func performDelete(worktree: WorktreePanes, force: Bool) async {
        guard let route = route(for: worktree) else {
            showErrorToast("The host for this worktree isn't connected.")
            return
        }
        await sendDelete(
            worktreePath: worktree.path,
            force: force,
            requestContext: DeleteRequestContext(host: route.host, remoteConnectionProvider: route.provider)
        )
    }

    private func rename(_ worktree: WorktreePanes) {
        pendingRename = MobileRenameRequest(title: "Rename Worktree", name: worktree.displayName) { name in
            guard let current = feed.state.liveRows.first(where: { MergedWorktreeList.isSameWorktree($0, worktree) }),
                  let host = feed.host(for: current) else {
                throw MobileRenameError(message: "This worktree is no longer reachable.")
            }
            let response = try await RelayedWorktreeManagementClient.send(
                .rename(worktreeID: current.path, name: name), using: feed.provider(for: host, wake: .never))
            try response.checkRenameResult()
            await feed.refresh()
        }
    }

    /// User confirmed Force Delete on a force-allowed error — re-issue
    /// with `force: true` against the host the first attempt targeted.
    private func performForceDelete(_ pending: PendingForceDelete) async {
        await sendDelete(
            worktreePath: pending.worktreePath,
            force: true,
            requestContext: pending.requestContext
        )
    }

    private func sendDelete(
        worktreePath: String,
        force: Bool,
        requestContext: DeleteRequestContext
    ) async {
        do {
            let response = try await RelayedWorktreeManagementClient.send(
                .delete(worktreeID: worktreePath, force: force),
                using: requestContext.remoteConnectionProvider
            )
            guard case .deleted = response else {
                handleRemoteDeleteResponse(
                    response,
                    worktreePath: worktreePath,
                    requestContext: requestContext
                )
                return
            }
            await feed.refresh()
        } catch {
            showErrorToast("Couldn't reach the server.")
        }
    }

    private func handleRemoteDeleteResponse(
        _ response: WorktreeManagementResponse,
        worktreePath: String,
        requestContext: DeleteRequestContext
    ) {
        switch Self.deleteFailure(for: response) {
        case let .confirmForce(stderr, shortStatus):
            pendingForceDelete = PendingForceDelete(
                worktreePath: worktreePath,
                stderr: stderr,
                shortStatus: shortStatus,
                requestContext: requestContext
            )
        case let .toast(message):
            showErrorToast(message)
        }
    }

    private func showErrorToast(_ message: String) {
        errorToastTask?.cancel()
        withAnimation { errorToast = message }
        errorToastTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if !Task.isCancelled {
                await MainActor.run {
                    withAnimation { errorToast = nil }
                }
            }
        }
    }

}

struct PendingWorktreeDelete: Equatable {
    enum Anchor: Equatable {
        case row
        case removeButton
    }

    let worktree: WorktreePanes
    let action: WorktreePickerSwipeAction
    let anchor: Anchor

    static func anchor(for worktree: WorktreePanes, hasRemoveButton: Bool) -> Anchor {
        hasRemoveButton && SidebarMergedWorktreeRemoval.isAvailable(
            prState: worktree.prBadge?.state,
            isMainCheckout: worktree.isMainCheckout,
            state: worktree.state
        ) ? .removeButton : .row
    }

    /// Clears a pending confirmation whose row vanished, changed swipe action,
    /// or lost its trailing remove button, so `isHoldingRows` cannot stay stuck.
    static func reconciled(_ pending: Self?, in rows: [WorktreePanes]) -> Self? {
        guard let pending,
              let current = rows.first(where: { MergedWorktreeList.isSameWorktree(pending.worktree, $0) }),
              WorktreePickerGrouping.swipeAction(for: current) == pending.action else {
            return nil
        }
        if pending.anchor == .removeButton {
            let keepsRemoveButton = current.sidebar?.isPinned != true
                && SidebarMergedWorktreeRemoval.isAvailable(
                    prState: current.prBadge?.state,
                    isMainCheckout: current.isMainCheckout,
                    state: current.state
                )
            guard keepsRemoveButton else { return nil }
        }
        return pending
    }
}

/// Presents the delete or dismiss confirmation from the row, tile, or merged
/// trash icon that owns it, so its popover points at the right target on iPad
/// and iOS 26 (IOS-13.29, IOS-13.36).
struct WorktreeDeleteConfirmation: ViewModifier {
    @Binding var pending: PendingWorktreeDelete?
    let worktree: WorktreePanes
    let anchor: PendingWorktreeDelete.Anchor
    let perform: (PendingWorktreeDelete) -> Void

    private var isPresented: Bool {
        pending?.anchor == anchor && MergedWorktreeList.isSameWorktree(pending?.worktree, worktree)
    }

    func body(content: Content) -> some View {
        let presented = isPresented ? pending : nil
        content.confirmationDialog(
            presented?.action.dialogTitle ?? "",
            isPresented: Binding(
                get: { isPresented },
                set: { if !$0, isPresented { pending = nil } }
            ),
            titleVisibility: .visible,
            presenting: presented
        ) { request in
            Button(request.action.buttonLabel, role: .destructive) { perform(request) }
            Button("Cancel", role: .cancel) { }
        } message: { request in
            Text(request.action.dialogBody)
        }
    }
}

#endif
