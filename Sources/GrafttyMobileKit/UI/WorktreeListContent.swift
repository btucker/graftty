#if canImport(UIKit)
import GrafttyProtocol
import GrafttyRemoteClient
import GrafttyCommandUI
import SwiftUI
import UniformTypeIdentifiers

public struct WorktreeListContent: View {
    /// The system's default row padding makes a single line about 74 points tall.
    private static let projectsCardRowInsets = EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16)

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
    @Environment(\.remoteConnectionCoordinator) private var coordinator
    @Environment(\.retainedMobilePanes) private var retainedPanes
    /// The project Add worktree was tapped in, so the sheet starts there.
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
    /// A waiting worktree can have both a tile and a row on screen.
    private struct ReportTarget: Equatable {
        let worktreeID: String
        let fromTile: Bool
    }
    @State private var reportTarget: ReportTarget?
    /// Holds rows still while someone is reaching for one, so a row doesn't
    /// move out from under a finger, report, or delete confirmation when activity arrives.
    @State private var rowHold: WorktreeActivitySections.Hold?
    /// Moves through these rows with Command+Up and Command+Down. Nil on iPhone.
    private let stepController: SidebarStepController?
    /// The scroll identity a step moved to, until its rows can move again.
    @State private var stepScrollID: String?
    /// Keyboard stepping keeps the rows in place too (KBD-6.9).
    private var heldRows: WorktreeActivitySections.Hold? { stepController?.hold ?? rowHold }
    /// Open queue sections and archive filter, by merged project ID.
    @State private var queueDisclosure: [String: WorktreeQueueDisclosure] = [:]
    @State private var pointerGuard = SidebarPointerGuard()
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
    @StateObject private var dragPreview = SidebarDragPreviewState()
    @State private var activeMobileDrag: MobileActiveWorktreeDrag?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pendingMigration: WorktreeMigrationSheet.Request?
    @State private var pendingMigrationSetup: MobileWorktreeMigrationSetup?
    private var orderMutationInFlight: Bool { orderMutationID != nil }

    private struct MobileActiveWorktreeDrag: Equatable {
        let projectID: String
        let rowID: String
        let isPinned: Bool
    }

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
        isTouchingList || reportTarget != nil || pendingDelete != nil || listEditMode.isEditing
            || dragPreview.pinned != nil || dragPreview.unpin != nil
    }
    // NavigationSplitView gives its narrow sidebar a compact size class even
    // when RootView chose the iPad layout. Follow the navigation container.
    private let isSidebar: Bool
    private let onShowHosts: (() -> Void)?
    private var navigationWindowWidth: Double
    private var isPhone: Bool { UIDevice.current.userInterfaceIdiom == .phone }

    private struct WorkingAgent: Identifiable {
        let item: SidebarActivityItem
        let worktree: WorktreePanes

        var id: String { MergedWorktreeList.identity(worktree) + "\u{0}" + item.id }
    }

    private func deleteConfirmation(_ wt: WorktreePanes, anchor: PendingWorktreeDelete.Anchor) -> WorktreeDeleteConfirmation {
        WorktreeDeleteConfirmation(pending: $pendingDelete, worktree: wt, anchor: anchor) { request, endProcesses in
            Task { await performDelete(worktree: request.worktree, force: false, endProcesses: endProcesses) }
        }
    }

    private func requestDelete(_ wt: WorktreePanes, action: WorktreePickerSwipeAction, fromTile: Bool) {
        let request = PendingWorktreeDelete(
            worktree: wt,
            action: action,
            anchor: PendingWorktreeDelete.anchor(for: wt, fromTile: fromTile),
            preview: action == .dismiss ? .answered(nil) : .asking
        )
        pendingDelete = request
        guard request.preview == .asking else { return }
        // Looking is not worth waking a sleeping host.
        let provider = feed.host(for: wt).map { feed.provider(for: $0, wake: .never) }
        Task {
            let preview = await WorktreeDeletionPreview.fetch(worktreeID: wt.path) {
                try await RelayedWorktreeManagementClient.send($0, using: provider)
            }
            pendingDelete = PendingWorktreeDelete.answered(request, with: preview, pending: pendingDelete)
        }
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
        let endProcesses: [DetachedProcess]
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
    /// Opens an agent in its terminal, whatever the mode.
    public typealias ShowTerminal = (Host, WorktreePanes, PaneLayoutNode.Leaf, AgentTerminalVisit.Reason) -> Void
    private let onShowTerminal: ShowTerminal?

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
        onShowTerminal: ShowTerminal? = nil,
        onShowHosts: (() -> Void)? = nil,
        session: MobileWorktreeListSession? = nil,
        stepController: SidebarStepController? = nil
    ) {
        self.stepController = stepController
        self.onShowHosts = onShowHosts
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
        self.onShowTerminal = onShowTerminal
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
        let attention: UUID
        let list: SidebarListProjection
        lazy var workingAgents = WorktreeListContent.workingAgents(in: list)
        lazy var workingCounts = list.merged.rekeyed(Dictionary(grouping: workingAgents, by: \.item.projectID).mapValues(\.count))

        init(attention: UUID, list: SidebarListProjection) {
            self.attention = attention
            self.list = list
        }
    }

    @State private var projectionCache = SidebarProjectionCache<ProjectionInputs, MobileProjection>()

    private var mobileProjection: MobileProjection {
        let inputs = ProjectionInputs(feed: feed.state, creation: worktreeCreation, attention: navigation.contextVersion)
        return projectionCache.value(for: inputs) { previous in
            let rows = inputs.creation.isEmpty ? nil : inputs.creation.rows(in: inputs.feed.rows)
            return MobileProjection(
                attention: inputs.attention,
                list: SidebarListProjection(
                    merged: inputs.feed.merged(localDeviceID: nil, rows: rows),
                    live: inputs.feed.liveRows,
                    reusing: previous?.attention == inputs.attention ? previous?.list : nil,
                    context: navigation.contextBuilder()
                )
            )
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

    /// Nil while the list covers every project.
    private var listedProjectID: String? {
        guard navigation.query.isEmpty else { return nil }
        if !isSidebar, let projectID = destinationProjectID(in: merged) { return projectID }
        return isSidebar && showsProjectRail ? selectedMergedID : nil
    }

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
        let supportsEditing = feed.state.projects
            .first { $0.id == SidebarProjection.projectID(worktree) }?.supportsWorktreeEditing == true
        let requests = SidebarAttentionDismissal.remoteRequests(for: context, supportsWorktreeEditing: supportsEditing)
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
            let wt = row.row
            let memberID = SidebarProjection.projectID(wt)
            let project = projection.merged.project(id: projection.merged.mergedID(forMember: memberID))?.name
            let source = [project, SidebarMergedRows.hostText(row, isLocal: false)].compactMap { $0 }.joined(separator: " · ")
            return .init(row: row, context: context, card: card, source: source,
                         time: WorktreeActivitySections.rowDate(wt, context: context),
                         project: feed.state.projects.first { $0.id == memberID },
                         iconData: MobileWorktreeIdentity.iconData(for: wt, in: projectIcons, drawings: worktreeDrawingCache.images),
                         report: reportPopover(wt, context: context),
                         onSelectAgent: { openAgent($0, in: wt) })
        }
    }

    private func openApproval(_ entry: HostApprovalsModel.Entry) {
        if pointerGuard.acceptsClick() { feed.approvals.open(entry) }
    }

    private func openAgent(_ logo: AgentLogo, in worktree: WorktreePanes) {
        Task { _ = await openReportTarget(logo.activityItem(in: worktree), worktrees: feed.state.rows) }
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
        explainAsk(id: entry.id, worktree: entry.row.row, card: entry.card)
    }

    private func explainHomeDecision(_ item: MobileHomeDecisionItem) {
        explainAsk(id: item.id, worktree: item.row.row, card: item.card)
    }

    private func openHomeDecision(_ item: MobileHomeDecisionItem) {
        openQuestion(item.card.openTarget)
    }

    private func openHomeAgent(_ item: MobileHomeDecisionItem, inTerminal: Bool) {
        Task { _ = await openReportTarget(item.card.openTarget, worktrees: feed.state.rows, inTerminal: inTerminal) }
    }

    /// Zero-poll check of cached preview offers on this host for a Home attachment.
    /// Invoked lazily by `MobileHomeHub.build` only after a preview hint already matched.
    private func confirmedPreviewFilename(for host: Host, context: SidebarWorktreeContext) -> String? {
        guard let coordinator else { return nil }
        let key = ResourceOfferPolls.key(hostID: host.id, worktree: context.worktree.path)
        guard let offers = coordinator.resourceOfferPolls.snapshot(for: key)?.offers else { return nil }
        return MobileHomePreviewReference(filename: nil, isConfirmed: false)
            .offer(in: offers, for: context)?.filename
    }

    private func explainAsk(id: String, worktree: WorktreePanes, card: AttentionAskCard) {
        guard !explainingAsks.contains(id) else { return }
        if case .sendPrompt(let paneID) = card.explain, let provider = route(for: worktree)?.provider {
            let request = WorktreeManagementRequest.explainRequest(worktreeID: worktree.path, paneID: paneID)
            explainingAsks.insert(id)
            Task {
                defer { explainingAsks.remove(id) }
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
        Task { await openReportTarget(card.openTarget, worktrees: feed.state.rows) }
    }

    private func dragReference(for row: MergedWorktreeRow) -> WorktreeReference? {
        guard isSidebar, row.row.state.hasOnDiskWorktree, row.row.path.hasPrefix("/") else { return nil }
        return WorktreeReference(path: row.row.path, host: row.hostID)
    }

    private func isSelected(_ worktree: WorktreePanes) -> Bool {
        worktree.path == selectedWorktreePath && feed.state.hostID(for: worktree) == selectedHostID
    }

    private func drawsSelected(_ worktree: WorktreePanes) -> Bool {
        stepController?.drawsSelected(MergedWorktreeList.identity(worktree), isSelected: isSelected(worktree)) ?? isSelected(worktree)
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

    // MARK: Command+Up and Command+Down

    private var stepSource: SidebarStepController.Source {
        .init(rows: { stepRows }, selectedID: { feed.state.rows.first(where: isSelected).map(MergedWorktreeList.identity) },
              currentHold: { rowHold ?? projection.sections().hold },
              highlight: { reveal($0) },
              returnTo: { id in
                  guard let projectID = merged.projectID(listing: id), selectedMergedID != projectID else { return }
                  // Its list goes back to where it was scrolled, not to the row that was highlighted.
                  stepScrollID = nil
                  navigation.selectedProjectID = projectID
              },
              open: { step in
                  reveal(step)
                  beginSelectingWorktree(step.row.row)
              })
    }

    /// Every row on screen or reachable through the rail, in displayed order.
    private var stepRows: [WorktreeStepRow] {
        let projection = projection
        let currentID = stepController?.currentID
        return projection.merged.projects.flatMap { project in
            projection.sections(projectID: project.id, holding: heldRows)
                .stepRows(projectID: project.id, disclosure: queueDisclosure[project: project.id],
                          expandedPileID: expandedPinnedPile?.expandedPileID(for: project.id),
                          selectedRowID: currentID, localDeviceID: nil,
                          dirty: \.hasLocalEdits)
        }
    }

    private func reveal(_ step: WorktreeStepRow) {
        if selectedMergedID != step.projectID { navigation.showProject(step.projectID) }
        stepScrollID = step.row.row.hasPinnedTile ? Self.shelfID(projectID: step.projectID) : Self.scrollID(step.row.row)
    }

    private static func shelfID(projectID: String) -> String { "pinned:" + projectID }
    private static func scrollID(_ worktree: WorktreePanes) -> String { worktree.sidebar?.id ?? worktree.path }

    public var body: some View {
        // Each render replaces the last one's copies of the selection and actions.
        let _ = stepController?.source = stepSource
        presentedContent
        .background {
            if isSidebar {
                SidebarOutsideTouch(isObserving: expandedPinnedPile != nil) { expandedPinnedPile = nil }
            }
        }
        .onChange(of: feed.state) { _, _ in rowsChanged() }
        .task(id: selectedMergedID) { syncNavigation() }
        .task(id: PendingWorktreeRouteKey(item: session.pendingRoute, loaded: isLoaded)) {
            consumePendingWorktreeRoute()
        }
        .onChange(of: selectedWorktreePath) { _, path in
            session.selectionMoved(to: path)
            if path != nil, case .loaded(let rows) = state, let worktree = rows.first(where: isSelected) {
                rememberWorktree(worktree)
            }
        }
        // This applies to held rows too: a request adds a status line, which moves the rows below it.
        .onChange(of: projection.waiting) { old, new in
            pointerGuard.waitingChanged(from: old, to: new, listed: listedProjectID)
        }
        .onChange(of: feed.approvals.entries.map(\.id)) { _, _ in pointerGuard.cardArrived() }
        .onChange(of: isHoldingRows) { _, holding in
            if !holding, let rowHold, rowHold.isMissingCard(in: projection.sections(projectID: listedProjectID)) {
                pointerGuard.cardArrived()
            }
            rowHold = holding ? stepController?.hold ?? projection.sections().hold : nil
            heldWorkingAgents = holding && isPhone && !isSidebar && showsProjectRail && destinationProjectID(in: merged) == nil
                ? mobileProjection.workingAgents : nil
        }
        .onChange(of: stepController?.hold) { held, hold in
            guard hold == nil else { return }
            stepScrollID = nil
            if rowHold == nil, let held, held.isMissingCard(in: projection.sections(projectID: listedProjectID)) {
                pointerGuard.cardArrived()
            }
        }
        .onChange(of: navigation.query) { _, query in
            closeReport()
            pendingDelete = nil
            if !query.isEmpty {
                expandedPinnedPile = nil
                queueDisclosure = [:]
            }
        }
        .onChange(of: navigation.selectedProjectID) { _, selected in
            closeReport()
            pendingDelete = nil
            // Opening a pile's host can select the pile's own project.
            if expandedPinnedPile?.projectID != merged.selectedProjectID(for: selected) { expandedPinnedPile = nil }
            // Only the rail swaps one project's sections for another's.
            if showsProjectRail {
                // A pushed project stays on screen whatever is selected.
                let listed = (isSidebar ? nil : destinationProjectID(in: merged)) ?? selected
                queueDisclosure = queueDisclosure.keeping(selected: listed, in: merged)
            }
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
            queueDisclosure = [:]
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
        .toolbar {
            if let onShowHosts, !showsProjectRail || !isLoaded {
                ToolbarItem(placement: .topBarLeading) { hostsButton(onShowHosts) }
            }
            // The Projects screen can create a worktree in any project.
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
        let feed = self.feed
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
        if let reportTarget, !list.contains(where: {
            MergedWorktreeList.identity($0) == reportTarget.worktreeID && (!reportTarget.fromTile || $0.hasPinnedTile)
        }) { closeReport() }
        pendingDelete = PendingWorktreeDelete.reconciled(pendingDelete, in: list)
        syncNavigation()
        if let created = worktreeCreation.takeReadySelection(in: list, generation: selectionIntentGeneration) {
            stepController?.cancel()
            rememberWorktree(created)
            if let host = feed.host(for: created) { onSelect(host, created) }
        }
    }

    private func rememberWorktree(_ worktree: WorktreePanes) {
        let id = merged.mergedID(forMember: SidebarProjection.projectID(worktree))
        navigation.rememberedWorktrees[id] = MergedWorktreeList.identity(worktree)
        navigation.recordOpened(MergedWorktreeList.identity(worktree))
        // A selection can arrive after a newer key press has moved on to another project's row.
        if stepController?.highlightedID == nil { navigation.selectedProjectID = id }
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

    private func hostsButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "server.rack").frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Hosts")
        .foregroundStyle(theme?.foreground ?? .primary)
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
                .safeAreaInset(edge: .top, spacing: 0) {
                    if let onShowHosts { hostsButton(onShowHosts) }
                }
                .background(Color.black.opacity(0.10))
                Divider()
                projectDetail(projection: projection)
                    .navigationBarTitleDisplayMode(.inline)
                    .frame(minWidth: 220, maxWidth: .infinity)
            }
        } else if isPhone {
            let runningAgents = heldWorkingAgents ?? mobile.workingAgents
            let projectWorking = heldWorkingAgents.map {
                merged.rekeyed(Dictionary(grouping: $0, by: \.item.projectID).mapValues(\.count))
            } ?? mobile.workingCounts
            MobileHomeHubView(
                projection: projection,
                projects: projects,
                icons: icons,
                needingYou: projection.sections(holding: rowHold).needsYou,
                approvals: feed.approvals.entries,
                onOpenApproval: openApproval,
                workingAgents: runningAgents.map { .init(id: $0.id, item: $0.item, worktree: $0.worktree) },
                projectWorkingCounts: projectWorking,
                listEditMode: listEditMode,
                orderMutationInFlight: orderMutationInFlight,
                isTouchingList: $isTouchingList,
                hostForWorktree: { feed.host(for: $0) },
                confirmedPreviewFilename: confirmedPreviewFilename,
                reportPopover: { reportPopover($0, context: $1) },
                onOpenAsk: { if pointerGuard.acceptsClick() { openHomeDecision($0) } },
                onOpenTerminal: { if pointerGuard.acceptsClick() { openHomeAgent($0, inTerminal: true) } },
                onOpenFromSheet: openHomeAgent,
                onExplainAsk: explainHomeDecision,
                onDismissWorktree: dismissRequest,
                onOpenWorktree: { if pointerGuard.acceptsClick() { beginSelectingWorktree($0) } },
                onOpenWorkingAgent: { agent in
                    Task { await openReportTarget(agent.item, worktrees: [agent.worktree]) }
                },
                onMoveProject: moveProject,
                pendingCreationRows: { pendingCreationRows() }
            )
            .toolbar { listOptions() }
            // This screen has no search of its own. A query left behind would
            // filter the next list opened, with that list's search field hidden.
            .onAppear { if !navigation.query.isEmpty { navigation.query = "" } }
        } else {
            List {
                pendingCreationRows()
                let needingYou = projection.sections(holding: rowHold).needsYou
                let askEntries = askDeckEntries(needingYou, projection: projection)
                let approvals = feed.approvals.entries
                if !askEntries.isEmpty || !approvals.isEmpty {
                    Section {
                        HostApprovalRows(entries: approvals, onOpen: openApproval)
                        if !askEntries.isEmpty { projectAskDeck(askEntries) }
                    } header: {
                        WorktreeListSectionTitle("Waiting on you", count: approvals.count + askEntries.count,
                                                 tone: .attention).padding(.bottom, 4)
                    }
                    .listSectionSeparator(.hidden)
                }
                let askIDs = Set(askEntries.map(\.id))
                let notices = needingYou.filter { !askIDs.contains($0.id) }
                if !notices.isEmpty {
                    let preview = WorktreeActivitySections.preview(notices, showsAll: showsAllProjectsNeedingYou, limit: 2)
                    Section {
                        ForEach(preview.rows) { row in worktreeRow(row, projection: projection, namesProject: true) }
                        if preview.hidden > 0 {
                            Button("\(preview.hidden) more") { showsAllProjectsNeedingYou = true }
                                .font(.caption).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .listRowInsets(Self.projectsCardRowInsets)
                                .listRowSeparator(.hidden)
                        }
                    } header: {
                        WorktreeListSectionTitle("Needs you", count: notices.count,
                                                 tone: .attention).padding(.bottom, 4)
                    }
                    .listSectionSeparator(.hidden)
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
                                    SidebarActivityBadge(working[project.id, default: 0], kind: .working)
                                    SidebarActivityBadge(counts[project.id, default: 0])
                                }
                            }.frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        .listRowInsets(Self.projectsCardRowInsets)
                        .listRowSeparator(.hidden)
                    }.onMove { offsets, destination in
                        guard let source = offsets.first, source != destination, source + 1 != destination else { return }
                        let target = destination > source ? destination - 1 : destination
                        guard projects.indices.contains(target) else { return }
                        moveProject(projects[source].id, projects[target].id, destination > source)
                    }.moveDisabled(orderMutationInFlight)
                } header: {
                    if !needingYou.isEmpty || !approvals.isEmpty {
                        WorktreeListSectionTitle("All projects", tone: .standard(sectionTitleColor)).padding(.bottom, 4)
                    }
                }
                .listSectionSeparator(.hidden)
            }
            .listStyle(.plain)
            .background(ListTouchTracker(isTouching: $isTouchingList))
            .toolbar { listOptions() }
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
            let items = SidebarProjection.activity([worktree], activeOnly: true).filter(\.isBusy)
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

    private func sectionTitle(_ title: String, count: Int? = nil, tone: WorktreeListSectionTitle.Tone,
                              projectID: String, section: UnpinListDragPreview.Section) -> some View {
        WorktreeListSectionTitle(title, count: count, tone: tone)
            .modifier(mobileUnpinTarget(projectID: projectID, section: section, insertionIndex: 0))
            .listRowInsets(SidebarWorktreeListStyle.projectRowInsets)
            .listRowSeparator(.hidden)
            .listRowBackground(theme?.sidebarBackground ?? Color.clear)
            .moveDisabled(true)
    }

    /// Reordering is occasional, so it stays out of the way until asked for.
    /// While it's on, its way out has to be visible.
    @ToolbarContentBuilder
    private func listOptions(projectName: String? = nil) -> some ToolbarContent {
        // Share one button for the name and menu so a narrow sidebar still
        // has room for Search, New, and the system sidebar toggle.
        ToolbarItem(placement: projectName == nil ? .primaryAction : .topBarLeading) {
            if listEditMode.isEditing {
                Button("Done") { withAnimation { listEditMode = .inactive } }
            } else {
                Menu {
                    Button("Edit", systemImage: "pencil") { withAnimation { listEditMode = .active } }
                } label: {
                    if let projectName {
                        HStack(spacing: 4) {
                            Text(projectName).lineLimit(1).minimumScaleFactor(0.8)
                            Image(systemName: "chevron.down").font(.caption2)
                        }
                        .accessibilityLabel("More")
                        .accessibilityValue(projectName)
                    } else {
                        Label("More", systemImage: "ellipsis.circle")
                    }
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
        .toolbar {
            if !listEditMode.isEditing {
                ToolbarItemGroup(placement: .primaryAction) {
                    if let id = selectedProjectID, let selected = merged.project(id: id), selected.representative.isAvailable {
                        newWorktreeButton(projectID: id, projectName: selected.name, compact: true, projection: projection)
                    }
                }
            }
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
                                              theme: theme, isOpening: false)
                    } content: {
                        WorktreeRowContent(worktree: worktree, theme: theme, isActive: false, isOpening: false)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
            .buttonStyle(.plain)
            .disabled(!worktree.showsCreationProgress)
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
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

    private func activeLiftedPinnedRowID(for projectID: String) -> String? {
        guard let active = activeMobileDrag, active.projectID == projectID, active.isPinned else { return nil }
        return active.rowID
    }

    private func clearMobileDragState() {
        dragPreview.clearAll()
        activeMobileDrag = nil
    }

    private func applyPinMutations(_ mutations: [MobileWorktreePinDrop.Mutation]) -> Bool {
        let requests = mutations.compactMap { mutation in
            feed.host(for: mutation.row).map { ($0, mutation.request) }
        }
        guard !requests.isEmpty else { return false }
        performOrderMutations(requests)
        return true
    }

    private func pinHandler(for row: MergedWorktreeRow) -> ((Bool) -> Void)? {
        guard !orderMutationInFlight else { return nil }
        return { pinned in
            let projectID = merged.mergedID(forMember: SidebarProjection.projectID(row.row))
            if pinned {
                _ = handlePinnedDrop(sourceID: row.id, targetID: nil, after: nil, projectID: projectID)
            } else {
                _ = handleUnpinDrop(sourceID: row.id, projectID: projectID)
            }
        }
    }

    private func handlePinnedDrop(sourceID: String, targetID: String?, after: Bool?, projectID: String) -> Bool {
        clearMobileDragState()
        guard !orderMutationInFlight else { return false }
        let mutations = MobileWorktreePinDrop.pinnedDropMutations(
            sourceID: sourceID,
            targetID: targetID,
            after: after,
            projectID: projectID,
            merged: merged
        )
        return applyPinMutations(mutations)
    }

    private func commitPinnedPreviewDrop(sourceID: String, projectID: String, items: [PinnedTileItem]) -> Bool {
        let preview = dragPreview.pinned?.projectID == projectID ? dragPreview.pinned : nil
        clearMobileDragState()
        guard !orderMutationInFlight else { return false }
        let targetID: String?
        let after: Bool?
        if let preview, let insertionIndex = preview.insertionIndex {
            let destination = PinnedShelfDragPreview.dropDestination(
                forInsertionIndex: insertionIndex,
                in: items,
                liftedRowID: preview.liftedRowID
            )
            targetID = destination.targetRowID
            after = destination.after
        } else {
            targetID = nil
            after = true
        }
        let mutations = MobileWorktreePinDrop.pinnedDropMutations(
            sourceID: sourceID,
            targetID: targetID,
            after: after,
            projectID: projectID,
            merged: merged
        )
        return applyPinMutations(mutations)
    }

    private func handleUnpinDrop(sourceID: String, projectID: String) -> Bool {
        clearMobileDragState()
        guard !orderMutationInFlight else { return false }
        let mutations = MobileWorktreePinDrop.unpinDropMutations(
            sourceID: sourceID,
            projectID: projectID,
            merged: merged
        )
        guard applyPinMutations(mutations) else { return false }
        expandedPinnedPile = nil
        return true
    }

    private func openMobileUnpinPreviewAtTop(for projectID: String, sections: WorktreeActivitySections) {
        let section: UnpinListDragPreview.Section = if !sections.needsYou.isEmpty {
            .needsYou
        } else if !sections.working.isEmpty {
            .working
        } else if !sections.recent.isEmpty {
            .recent
        } else {
            .empty
        }
        dragPreview.updateUnpin(
            .init(projectID: projectID, section: section, insertionIndex: 0),
            liftedRowID: activeLiftedPinnedRowID(for: projectID)
        )
    }

    private func updateMobilePinnedPreview(projectID: String, targetItemID: String, after: Bool, in items: [PinnedTileItem]) {
        let lifted = activeLiftedPinnedRowID(for: projectID)
        let index = PinnedShelfDragPreview.insertionIndex(
            forTargetItemID: targetItemID,
            after: after,
            in: items,
            liftedRowID: lifted
        )
        dragPreview.updatePinned(.init(projectID: projectID, liftedRowID: lifted, insertionIndex: index))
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
                    if case .setWorktreePinned = request {
                        showErrorToast("Couldn't update worktree pins on \(host.label). Reconnect and try again.")
                    } else {
                        showErrorToast("Couldn't save the order on \(host.label). Reconnect and try again.")
                    }
                }
            }
        }
    }

    private func showReport(_ target: ReportTarget) {
        guard reportTarget == nil, case .loaded = state else { return }
        selectionIntentGeneration &+= 1
        reportTarget = target
    }

    private func closeReport() {
        guard reportTarget != nil else { return }
        selectionIntentGeneration &+= 1
        reportTarget = nil
    }

    private func openReportTarget(_ item: SidebarActivityItem, worktrees: [WorktreePanes],
                                  takesControl: Bool = false, inTerminal: Bool = false) async -> Bool {
        stepController?.cancel()
        let token = navigation.beginOpening(item)
        let succeeded = await openAttention(item, worktrees: worktrees, takesControl: takesControl, inTerminal: inTerminal)
        navigation.finishOpening(token, succeeded: succeeded, navigateToProject: true)
        return succeeded
    }

    private func selectProject(_ project: SidebarProject) {
        stepController?.cancel()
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

    private func openAttention(_ item: SidebarActivityItem, worktrees: [WorktreePanes], takesControl: Bool = false,
                               inTerminal: Bool = false) async -> Bool {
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
                } else if inTerminal, let onShowTerminal {
                    let needsInput = navigation.worktreeContext(target).needsInput(session: leaf.sessionName)
                    onShowTerminal(host, target, leaf, needsInput ? .prompt : .chosen)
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
                            let results = merged.projects.map { project in
                                let ordered = projection.orderedRows(for: project.id)
                                return (project: project, rows: (ordered.pinned + ordered.temporary)
                                    .filter { projection.context(for: $0.row).matches(query: navigation.query) })
                            }.filter { !$0.rows.isEmpty }
                            if results.isEmpty {
                                WorktreeSearchEmptyMessage(query: navigation.query)
                                    .foregroundStyle(sectionTitleColor)
                                    .listRowSeparator(.hidden)
                                    .listRowBackground(Color.clear)
                            }
                            ForEach(results, id: \.project.id) { result in
                                Section {
                                    ForEach(result.rows) { row in worktreeRow(row, projection: projection) }
                                } header: {
                                    Text(result.project.name).foregroundColor(theme?.sidebarPrimaryText(isActive: false))
                                }
                                .listSectionSeparator(.hidden)
                            }
                        } else {
                            if project == nil, !feed.approvals.entries.isEmpty {
                                Section {
                                    HostApprovalRows(entries: feed.approvals.entries, theme: theme, onOpen: openApproval)
                                } header: {
                                    WorktreeListSectionTitle("Waiting on you", count: feed.approvals.entries.count, tone: .attention)
                                }
                                .listSectionSeparator(.hidden)
                            }
                            ForEach(projectIDs, id: \.self) { projectID in
                                let sections = projection.sections(projectID: projectID, holding: heldRows)
                                Section {
                                    if !sections.pinned.isEmpty {
                                        pinnedTiles(sections.pinned, projectID: projectID, projection: projection)
                                    }
                                    if !showsProjectRail, project == nil,
                                       let selected = merged.project(id: projectID), selected.representative.isAvailable {
                                        newWorktreeButton(projectID: projectID, projectName: selected.name, compact: false, projection: projection)
                                            .listRowInsets(SidebarWorktreeListStyle.projectRowInsets)
                                            .listRowSeparator(.hidden)
                                            .listRowBackground(Color.clear)
                                            .moveDisabled(true)
                                    }
                                    // When every linked row is pinned, there is no section header to drop on.
                                    let editingPinsOnly = listEditMode.isEditing && sections.needsYou.isEmpty
                                        && sections.working.isEmpty && sections.recent.isEmpty
                                        && sections.pinned.contains { MobileWorktreePinDrop.canDrag($0, searching: false) }
                                    if editingPinsOnly || (dragPreview.unpin?.projectID == projectID && dragPreview.unpin?.section == .empty) {
                                        mobileUnpinPlaceholder(projectID: projectID, section: .empty, insertionIndex: 0)
                                    }
                                    if !sections.needsYou.isEmpty {
                                        sectionTitle("Needs you", count: sections.needsYou.count, tone: .attention,
                                                     projectID: projectID, section: .needsYou)
                                        mobileTemporarySectionRows(sections.needsYou, section: .needsYou, projectID: projectID, projection: projection)
                                    }
                                    if !sections.working.isEmpty {
                                        sectionTitle(WorktreeListSectionTitle.workingLabel(count: sections.working.count), tone: .standard(sectionTitleColor),
                                                     projectID: projectID, section: .working)
                                        mobileTemporarySectionRows(sections.working, section: .working, projectID: projectID, projection: projection)
                                    }
                                    if !sections.recent.isEmpty {
                                        sectionTitle("Recent", tone: .standard(sectionTitleColor),
                                                     projectID: projectID, section: .recent)
                                        mobileTemporarySectionRows(sections.recent, section: .recent, projectID: projectID, projection: projection)
                                    }
                                    WorktreeQueueSections(sections: sections, color: sectionTitleColor, isSidebar: isSidebar,
                                                          disclosure: $queueDisclosure[project: projectID]) { item in
                                        worktreeRow(item, projection: projection, inQueue: true)
                                    } branches: { parent in
                                        await unmountedBranches(on: parent.row)
                                    } restore: { parent, name, branch in
                                        guard let repositoryID = parent.row.repositoryID else { return }
                                        var agent = WorktreeAgentConfiguration()
                                        agent.launchAgent = false
                                        sendRowRequest(.create(repositoryID: repositoryID, worktreeName: name,
                                                                 branchName: branch, existingSource: .local,
                                                                 launchDefaultAgent: false, agent: agent), for: parent.row)
                                    }
                                    .listRowInsets(SidebarWorktreeListStyle.projectRowInsets)
                                    .listRowSeparator(.hidden)
                                    .listRowBackground(Color.clear)
                                    ForEach(merged.offlineHosts(for: projectID), id: \.self) { host in
                                        Text("\(host) is offline").font(.caption).italic().foregroundStyle(.secondary)
                                            .listRowSeparator(.hidden).listRowBackground(Color.clear)
                                    }
                                } header: {
                                    if !showsProjectRail && project == nil {
                                        Text(merged.project(id: projectID)?.name ?? "").foregroundColor(theme?.sidebarPrimaryText(isActive: false))
                                    }
                                }
                                .listSectionSeparator(.hidden)
                            }
                        }
                    }
                    // Use the flat project column on iPhone and iPad.
                    .modifier(SidebarWorktreeListStyle(projectColumn: true))
                    .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: dragPreview.unpin)
                    .scrollContentBackground(.hidden)
                    .refreshable { await feed.refresh() }
                    .modifier(WorktreeSearch(query: $navigation.query, singleProject: showsProjectRail || project != nil))
                    .toolbar {
                        listOptions(projectName: isSidebar && showsProjectRail ? merged.project(id: projectIDs.first)?.name : nil)
                    }
                    .background(ListTouchTracker(isTouching: $isTouchingList))
                    .coordinateSpace(name: worktreeScrollSpace)
                    .onPreferenceChange(SidebarWorktreeViewportPreference.self) { positions in
                        guard !restoringWorktreeScroll, let scrollKey, restoredWorktreeProjectID == scrollKey,
                              let anchor = SidebarWorktreeViewportRow.topVisible(in: positions.filter { $0.projectID == scrollKey }) else { return }
                        navigation.scrollAnchors[scrollKey] = anchor
                    }
                    .onChange(of: stepScrollID) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                    .task(id: scrollKey) {
                        restoringWorktreeScroll = true
                        defer {
                            restoringWorktreeScroll = false
                            if !Task.isCancelled { restoredWorktreeProjectID = scrollKey }
                        }
                        // A step into this project shows the row it moved to.
                        guard let scrollKey, let anchor = stepScrollID ?? navigation.scrollAnchors[scrollKey] else { return }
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
        let selectedRowID = rows.first(where: { drawsSelected($0.row) })?.id
        let labels = PinnedTilePile.singleTileLabels(for: items, selectedRowID: selectedRowID)
        let spacing = PinnedTile.mobileSpacing
        // Limit the available width to five columns even on a landscape phone.
        let maximumWidth: CGFloat = isPhone ? 5 * 86 + 4 * spacing : .infinity
        let columns = PinnedTile.mobileColumns(isPhone: isPhone)
        let activePreview = dragPreview.pinned?.projectID == projectID ? dragPreview.pinned : nil
        return PinnedTileShelfContent(
            items: items,
            expandedPileID: expandedPinnedPile?.expandedPileID(for: projectID),
            dragPreview: activePreview,
            columns: columns,
            spacing: spacing,
            onCollapse: { expandedPinnedPile = nil },
            single: { row in
                pinnedTile(row, word: labels.words[row.id] ?? row.relativeName, badge: labels.badges[row.id] ?? nil,
                           isAnchor: row.row.isMainCheckout,
                           context: projection.context(for: row.row))
                    .modifier(OptionalMobileWorktreeDraggable(
                        id: MobileWorktreePinDrop.canDrag(row, searching: false) ? row.id : nil,
                        reference: dragReference(for: row),
                        onBegin: { activeMobileDrag = .init(projectID: projectID, rowID: row.id, isPinned: true) }
                    ))
                    .modifier(MobilePinnedTileDropTarget(
                        isEnabled: !orderMutationInFlight,
                        acceptsActiveDrag: { activeMobileDrag == nil || activeMobileDrag?.projectID == projectID },
                        onHover: { after in
                            updateMobilePinnedPreview(projectID: projectID, targetItemID: row.id, after: after, in: items)
                        },
                        onExit: {
                            dragPreview.scheduleClearPinned(for: projectID, liftedRowID: activeLiftedPinnedRowID(for: projectID))
                        },
                        onDrop: { sourceID, after in
                            _ = handlePinnedDrop(sourceID: sourceID, targetID: row.id, after: after, projectID: projectID)
                        }
                    ))
            },
            pile: { pile in
                pinnedTilePile(pile, projectID: projectID, selectedRowID: selectedRowID, projection: projection)
                    .modifier(MobilePinnedTileDropTarget(
                        isEnabled: !orderMutationInFlight,
                        acceptsActiveDrag: { activeMobileDrag == nil || activeMobileDrag?.projectID == projectID },
                        onHover: { after in
                            updateMobilePinnedPreview(projectID: projectID, targetItemID: pile.id, after: after, in: items)
                        },
                        onExit: {
                            dragPreview.scheduleClearPinned(for: projectID, liftedRowID: activeLiftedPinnedRowID(for: projectID))
                        },
                        onDrop: { sourceID, after in
                            _ = handlePinnedDrop(sourceID: sourceID, targetID: pile.slotAnchor.id, after: after, projectID: projectID)
                        }
                    ))
            },
            fanned: { pile, row in
                pinnedTile(
                    row,
                    word: pile.hostDisplayName(for: row, localDeviceID: nil),
                    badge: pile.fannedSubtitle(for: row),
                    isAnchor: false,
                    context: projection.context(for: row.row),
                    onDidSelect: { expandedPinnedPile = nil }
                )
                .modifier(OptionalMobileWorktreeDraggable(
                    id: MobileWorktreePinDrop.canDrag(row, searching: false) ? row.id : nil,
                    reference: dragReference(for: row),
                    onBegin: { activeMobileDrag = .init(projectID: projectID, rowID: row.id, isPinned: true) }
                ))
                .modifier(MobilePinnedTileDropTarget(
                    isEnabled: !orderMutationInFlight,
                    acceptsActiveDrag: { activeMobileDrag == nil || activeMobileDrag?.projectID == projectID },
                    onHover: { after in
                        updateMobilePinnedPreview(projectID: projectID, targetItemID: row.id, after: after, in: items)
                    },
                    onExit: {
                        dragPreview.scheduleClearPinned(for: projectID, liftedRowID: activeLiftedPinnedRowID(for: projectID))
                    },
                    onDrop: { sourceID, after in
                        _ = handlePinnedDrop(sourceID: sourceID, targetID: row.id, after: after, projectID: projectID)
                    }
                ))
            },
            placeholder: {
                PinnedTileDropPlaceholder(showsPinGlyph: activePreview?.liftedRowID == nil)
                    .modifier(MobilePinnedTileDropTarget(
                        isEnabled: !orderMutationInFlight,
                        acceptsActiveDrag: { activeMobileDrag == nil || activeMobileDrag?.projectID == projectID },
                        onHover: { _ in
                            if let current = dragPreview.pinned, current.projectID == projectID {
                                dragPreview.updatePinned(current)
                            }
                        },
                        onExit: {
                            dragPreview.scheduleClearPinned(for: projectID, liftedRowID: activeLiftedPinnedRowID(for: projectID))
                        },
                        onDrop: { sourceID, _ in
                            _ = commitPinnedPreviewDrop(sourceID: sourceID, projectID: projectID, items: items)
                        }
                    ))
            }
        )
        .pinnedTileShelf()
        .onDrop(of: [MobileWorktreeDrag.moveType], delegate: MobileWorktreeDropDelegate(
            isEnabled: !orderMutationInFlight,
            acceptsActiveDrag: { activeMobileDrag == nil || activeMobileDrag?.projectID == projectID },
            onHover: { _ in
                let lifted = activeLiftedPinnedRowID(for: projectID)
                if let existing = dragPreview.pinned, existing.projectID == projectID, existing.insertionIndex != nil {
                    dragPreview.updatePinned(existing)
                } else {
                    let remaining = PinnedShelfDragPreview.remainingItems(from: items, liftedRowID: lifted)
                    dragPreview.updatePinned(.init(projectID: projectID, liftedRowID: lifted, insertionIndex: remaining.count))
                }
            },
            onExit: {
                dragPreview.scheduleClearPinned(for: projectID, liftedRowID: activeLiftedPinnedRowID(for: projectID))
            },
            onDrop: { sourceID, _ in
                _ = commitPinnedPreviewDrop(sourceID: sourceID, projectID: projectID, items: items)
            }
        ))
        .frame(maxWidth: maximumWidth)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
        .listRowInsets(SidebarWorktreeListStyle.projectRowInsets)
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .moveDisabled(true)
        .id(Self.shelfID(projectID: projectID))
    }

    @ViewBuilder
    private func mobileTemporarySectionRows(
        _ rows: [MergedWorktreeRow],
        section: UnpinListDragPreview.Section,
        projectID: String,
        projection: SidebarListProjection
    ) -> some View {
        let previewIndex = (dragPreview.unpin?.projectID == projectID && dragPreview.unpin?.section == section)
            ? dragPreview.unpin?.insertionIndex : nil
        ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
            if previewIndex == index {
                mobileUnpinPlaceholder(projectID: projectID, section: section, insertionIndex: index)
            }
            worktreeRow(
                row,
                projection: projection,
                dragProjectID: projectID,
                unpinSection: section,
                rowIndex: index,
                sectionCount: rows.count
            ).moveDisabled(true)
        }
        if previewIndex == rows.count {
            mobileUnpinPlaceholder(projectID: projectID, section: section, insertionIndex: rows.count)
        }
    }

    private func mobileUnpinPlaceholder(projectID: String, section: UnpinListDragPreview.Section, insertionIndex: Int) -> some View {
        WorktreeUnpinDropPlaceholder(height: 44)
            .modifier(mobileUnpinTarget(projectID: projectID, section: section, insertionIndex: insertionIndex))
            .listRowInsets(SidebarWorktreeListStyle.projectRowInsets)
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .moveDisabled(true)
    }

    private func mobileUnpinTarget(
        projectID: String,
        section: UnpinListDragPreview.Section,
        insertionIndex: Int
    ) -> MobileUnpinRowDropTarget {
        MobileUnpinRowDropTarget(
            isEnabled: !orderMutationInFlight,
            acceptsActiveDrag: {
                guard let active = activeMobileDrag else { return true }
                return active.isPinned && active.projectID == projectID
            },
            onHover: { _ in
                dragPreview.updateUnpin(
                    .init(projectID: projectID, section: section, insertionIndex: insertionIndex),
                    liftedRowID: activeLiftedPinnedRowID(for: projectID)
                )
            },
            onExit: { dragPreview.scheduleClearUnpin(for: projectID) },
            onDrop: { sourceID in _ = handleUnpinDrop(sourceID: sourceID, projectID: projectID) }
        )
    }

    /// One project's tiles lead its list, so only another project's card can move them.
    private var tileHasSettled: Bool { listedProjectID != nil || pointerGuard.acceptsClick() }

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
        let expand = {
            if tileHasSettled {
                stepController?.cancel()
                let openRowID = pile.rows.first { self.isSelected($0.row) }?.id
                if !opening, let row = pile.rowToOpen(openRowID: openRowID, recentRowIDs: navigation.recentlyOpenedRowIDs) {
                    beginSelectingWorktree(row.row)
                }
                expandedPinnedPile = PinnedPileSelection(projectID: projectID, pileID: pile.id)
            }
        }
        return PinnedTilePileFace(
            identity: wt.iconIdentity,
            project: project,
            imageData: MobileWorktreeIdentity.iconData(for: wt, in: projectIcons, drawings: worktreeDrawingCache.images),
            word: word,
            hostBadge: hostBadge,
            hostCount: pile.rows.count,
            state: state,
            isSelected: isSelected,
            isAnchor: pile.isMainCheckout,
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

    private func pinnedTile(_ row: MergedWorktreeRow, word: String, badge: String?,
                            isAnchor: Bool = false,
                            context: SidebarWorktreeContext,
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
            if !opening, tileHasSettled {
                beginSelectingWorktree(wt)
                onDidSelect?()
            }
        }
        let report = reportPopover(wt, context: context, fromTile: true)
        // List promotes a context menu to the whole shelf row. Keep each
        // tile's long press and primary tap bound to the same worktree.
        return Menu {
            if !wt.state.isInFlight {
                if row.availability == .reachable, !wt.isMainCheckout, wt.state.hasOnDiskWorktree, wt.sidebar?.entryID != nil {
                    ForEach(WorktreeQueueAction.menu(for: wt.sidebar?.queue), id: \.self) { action in
                        Button(action.title) { changeQueue(action, for: wt) }
                    }
                }
                MobileWorktreeRowMenu(context: context, onReport: { report.isPresented = true }, onDismiss: { dismissRequest(wt) },
                                      onSetPinned: pinHandler(for: row),
                                      onSetAutoTrack: row.availability == .reachable ? { setAutoTrack($0, for: wt) } : nil,
                                      onRename: row.availability == .reachable ? { rename(wt) } : nil,
                                      moveTargets: moveTargets(for: wt, in: merged))
            }
            // A tile has no swipe, so the row's swipe action lives here.
            if let action = WorktreePickerGrouping.swipeAction(for: wt) {
                Button(role: .destructive) {
                    requestDelete(wt, action: action, fromTile: true)
                } label: {
                    Label(action.buttonLabel, systemImage: action == .dismiss ? "eye.slash" : "trash")
                }
            }
        } label: {
            PinnedTileFace(identity: wt.iconIdentity, project: project,
                           imageData: MobileWorktreeIdentity.iconData(for: wt, in: projectIcons, drawings: worktreeDrawingCache.images),
                           word: word,
                           hostBadge: badge, state: state, isSelected: drawsSelected(wt), isAnchor: isAnchor, isOpening: opening)
        } primaryAction: {
            open()
        }
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .modifier(report)
        .modifier(deleteConfirmation(wt, anchor: .tile))
        .pinnedTileAccessibility(name: row.relativeName, host: host, state: state, isSelected: drawsSelected(wt), open: open)
        .accessibilityValue(opening ? "Opening" : "")
        .id(row.id)
    }

    private func newWorktreeButton(projectID: String, projectName: String, compact: Bool,
                                   projection: SidebarListProjection) -> some View {
        Button {
            newWorktreeProjectID = projectID
            isAddSheetPresented = true
        } label: {
            if compact {
                Label("New", systemImage: "plus").labelStyle(.iconOnly)
            } else {
                Label(ProjectActionLabels.addWorktree, systemImage: "plus")
                    .font(.subheadline)
                    .foregroundStyle(sectionTitleColor)
                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                    .contentShape(Rectangle())
            }
        }
        .accessibilityLabel(ProjectActionLabels.addWorktree(to: projectName))
        .modifier(MobileUnpinRowDropTarget(
            isEnabled: !orderMutationInFlight,
            acceptsActiveDrag: {
                guard let active = activeMobileDrag else { return true }
                return active.isPinned && active.projectID == projectID
            },
            onHover: { _ in
                openMobileUnpinPreviewAtTop(for: projectID, sections: projection.sections(projectID: projectID, holding: heldRows))
            },
            onExit: { dragPreview.scheduleClearUnpin(for: projectID) },
            onDrop: { sourceID in _ = handleUnpinDrop(sourceID: sourceID, projectID: projectID) }
        ))
    }

    /// Shows a message in its agent's terminal, and only scrolls one that is
    /// already on screen. Otherwise the agent opens in its terminal first, and
    /// its rows take a moment to arrive.
    private func revealInTerminal(_ request: TerminalRevealRequest,
                                  onScreen reveal: (TerminalRevealRequest) async -> Bool) async -> Bool {
        // This window's own terminal: another window can show the same agent.
        func onScreen(_ host: Host) -> TerminalInputContainerView? {
            let terminal = retainedPanes?.cached(.init(hostID: host.id, sessionName: request.paneID))?.container
            return terminal?.window == nil ? nil : terminal
        }
        let host = feed.host(for: request.worktree)
        if let host, let terminal = onScreen(host) {
            return await terminal.reveal(eventID: request.eventID, messages: request.messages)
        }
        guard let onShowTerminal, let host,
              let leaf = request.worktree.layout?.leaves.first(where: { $0.sessionName == request.paneID })
        else { return await reveal(request) }
        closeReport()
        // A pending KBD-6.4 step must not open its worktree over this one.
        stepController?.cancel()
        onShowTerminal(host, request.worktree, leaf, .chosen)
        return await StagedMessageReveal.reveal(request) { onScreen(host) }
    }

    private func reportPopover(_ wt: WorktreePanes, context: SidebarWorktreeContext, fromTile: Bool = false) -> ReportPopover {
        let target = ReportTarget(worktreeID: MergedWorktreeList.identity(wt), fromTile: fromTile)
        return ReportPopover(isPresented: Binding(
            get: { reportTarget == target },
            set: { presented in
                if presented { showReport(target) }
                else if reportTarget == target { closeReport() }
            }
        ), reveal: revealInTerminal) {
            MobileWorktreeReportContent(context: context, onOpen: {
                await openReportTarget(MobilePaneAttention.openTarget(for: navigation.worktreeContext(wt)), worktrees: feed.state.rows)
            }, onDismiss: {
                dismissRequest(wt)
                closeReport()
            },
            onClose: { if reportTarget == target { closeReport() } },
            host: feed.host(for: wt), remoteConnectionProvider: feed.host(for: wt).map { feed.provider(for: $0) })
        }
    }

    @ViewBuilder
    private func worktreeRow(
        _ row: MergedWorktreeRow,
        projection: SidebarListProjection,
        namesProject: Bool = false,
        inQueue: Bool = false,
        dragProjectID: String? = nil,
        unpinSection: UnpinListDragPreview.Section? = nil,
        rowIndex: Int = 0,
        sectionCount: Int = 0
    ) -> some View {
        let merged = projection.merged
        let context = projection.context(for: row.row)
        let wt = row.row
        let memberID = SidebarProjection.projectID(wt)
        let member = feed.state.projects.first { $0.id == memberID }
        let report = reportPopover(wt, context: context)
        WorktreeBlock(
            worktree: wt,
            project: member,
            projectIconData: MobileWorktreeIdentity.iconData(for: wt, in: projectIcons, drawings: worktreeDrawingCache.images),
            theme: theme,
            isActive: drawsSelected(wt),
            isOpening: isOpening(wt),
            isSidebar: isSidebar,
            inNeedsYou: inQueue ? false : unpinSection.map { $0 == .needsYou },
            context: context,
            onSelect: { if pointerGuard.acceptsClick() { beginSelectingWorktree(wt) } },
            onOpenQuestion: { if pointerGuard.acceptsClick() { openQuestion($0) } },
            isCached: row.availability == .wakeable,
            hostText: namesProject ? nil : SidebarMergedRows.hostText(row, isLocal: false),
            eyebrow: namesProject
                ? [merged.project(id: merged.mergedID(forMember: memberID))?.name, SidebarMergedRows.hostText(row, isLocal: false)]
                    .compactMap { $0 }.joined(separator: " · ")
                : nil,
            onReport: { report.isPresented = true },
            onRemove: { requestDelete(wt, action: .delete, fromTile: false) },
            removeConfirmation: deleteConfirmation(wt, anchor: .removeButton),
            onSetPinned: pinHandler(for: row),
            onSetAutoTrack: row.availability == .reachable ? { setAutoTrack($0, for: wt) } : nil,
            onRename: row.availability == .reachable ? { rename(wt) } : nil,
            onQueueChange: row.availability == .reachable ? { changeQueue($0, for: wt) } : nil,
            moveTargets: moveTargets(for: wt, in: merged),
            onDismissRequest: { dismissRequest(wt) },
            onSelectAgent: { if pointerGuard.acceptsClick() { openAgent($0, in: wt) } }
        )
        .modifier(report)
        .modifier(deleteConfirmation(wt, anchor: .row))
        .modifier(OptionalMobileWorktreeDraggable(
            // A waiting pin moves from its tile. Its card can still supply a terminal reference.
            id: dragProjectID != nil && !wt.hasPinnedTile && MobileWorktreePinDrop.canDrag(row, searching: false) ? row.id : nil,
            reference: dragReference(for: row),
            onBegin: {
                if let dragProjectID {
                    activeMobileDrag = .init(projectID: dragProjectID, rowID: row.id, isPinned: false)
                }
            }
        ))
        .modifier(OptionalMobileUnpinDropTarget(
            projectID: dragProjectID,
            isEnabled: !orderMutationInFlight,
            acceptsActiveDrag: {
                guard let dragProjectID else { return false }
                guard let active = activeMobileDrag else { return true }
                return active.isPinned && active.projectID == dragProjectID
            },
            onHover: { after in
                guard let dragProjectID, let unpinSection else { return }
                let index = UnpinListDragPreview.insertionIndex(forRowAt: rowIndex, after: after, count: sectionCount)
                dragPreview.updateUnpin(
                    .init(projectID: dragProjectID, section: unpinSection, insertionIndex: index),
                    liftedRowID: activeLiftedPinnedRowID(for: dragProjectID)
                )
            },
            onExit: {
                if let dragProjectID { dragPreview.scheduleClearUnpin(for: dragProjectID) }
            },
            onDrop: { sourceID, projectID in
                _ = handleUnpinDrop(sourceID: sourceID, projectID: projectID)
            }
        ))
        .id(Self.scrollID(wt))
        .background(GeometryReader { geometry in
            let frame = geometry.frame(in: .named(worktreeScrollSpace))
            Color.clear.preference(key: SidebarWorktreeViewportPreference.self, value: [
                SidebarWorktreeViewportRow(id: Self.scrollID(wt), minY: frame.minY, maxY: frame.maxY,
                                           projectID: merged.mergedID(forMember: memberID))
            ])
        })
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if !isOpening(wt), !wt.state.isInFlight, !inQueue,
               SidebarRowStatus.resolve(context: context, worktree: wt, isCached: row.availability == .wakeable).waitsForUser {
                Button {
                    dismissRequest(wt)
                } label: {
                    Label("Clear", systemImage: "checkmark.circle")
                }
                .accessibilityLabel("Clear attention")
                .tint(.blue)
            }
            if !isOpening(wt), let action = WorktreePickerGrouping.swipeAction(for: wt) {
                // Avoid `role: .destructive` here: UIKit treats a destructive swipe
                // action as an immediate row deletion and dismisses the confirmation
                // popover as the swipe closes (IOS-13.37).
                Button {
                    requestDelete(wt, action: action, fromTile: false)
                } label: {
                    Label(action.buttonLabel, systemImage: action == .dismiss ? "eye.slash" : "trash")
                }
                .tint(.red)
            }
        }
        // Apply the row traits after swipe and drop wrappers, on the List's direct child.
        .listRowInsets(SidebarWorktreeListStyle.projectRowInsets)
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
    }

    private func unmountedBranches(on row: WorktreePanes) async -> [String]? {
        guard let route = route(for: row),
              let response = try? await RelayedWorktreeManagementClient.send(.listRepositories, using: route.provider),
              case .repositories(let repos) = response else { return nil }
        return repos.first { $0.id == row.repositoryID }?.branches.filter {
            $0.source == .local && $0.mountedWorktreeID == nil
        }.map(\.name)
    }

    private func changeQueue(_ action: WorktreeQueueAction, for worktree: WorktreePanes) {
        guard let repositoryID = worktree.repositoryID, let entryID = worktree.sidebar?.entryID else { return }
        sendRowRequest(.setWorktreeQueue(repositoryID: repositoryID, worktreeID: worktree.path, entryID: entryID, action: action), for: worktree)
    }

    private func setAutoTrack(_ isEnabled: Bool, for worktree: WorktreePanes) {
        guard let repositoryID = worktree.repositoryID else { return }
        sendRowRequest(.setWorktreeAutoTrack(repositoryID: repositoryID, worktreeID: worktree.path, isEnabled: isEnabled), for: worktree)
    }
    private func sendRowRequest(_ request: WorktreeManagementRequest, for worktree: WorktreePanes) {
        guard let route = route(for: worktree) else {
            showErrorToast("The owning host isn't connected.")
            return
        }
        Task {
            do {
                switch try await RelayedWorktreeManagementClient.send(request, using: route.provider) {
                case .created, .ok: break
                case .error(_, let message, _, _): showErrorToast(message)
                default: showErrorToast("Unexpected response from the owning host.")
                }
                await feed.refresh()
            } catch { showErrorToast(error.localizedDescription) }
        }
    }

    private func beginSelectingWorktree(_ worktree: WorktreePanes) {
        stepController?.cancel()
        // A pushed agent covers the list, so no touch beside it can close the pile.
        if !isSidebar { expandedPinnedPile = nil }
        guard let route = route(for: worktree) else {
            showErrorToast("The host for this worktree isn't connected.")
            return
        }
        rememberWorktree(worktree)
        let generation = session.choose(whileShowing: selectedWorktreePath)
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
        stepController?.cancel()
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
        stepController?.cancel()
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
            generation: selectionIntentGeneration,
            agent: request.agent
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
    private func performDelete(worktree: WorktreePanes, force: Bool, endProcesses: [DetachedProcess]) async {
        guard let route = route(for: worktree) else {
            showErrorToast("The host for this worktree isn't connected.")
            return
        }
        await sendDelete(
            worktreePath: worktree.path,
            force: force,
            endProcesses: endProcesses,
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
            endProcesses: pending.endProcesses,
            requestContext: pending.requestContext
        )
    }

    private func sendDelete(
        worktreePath: String,
        force: Bool,
        endProcesses: [DetachedProcess],
        requestContext: DeleteRequestContext
    ) async {
        do {
            let response = try await RelayedWorktreeManagementClient.send(
                .delete(worktreeID: worktreePath, force: force, endProcesses: endProcesses),
                using: requestContext.remoteConnectionProvider
            )
            guard case .deleted = response else {
                handleRemoteDeleteResponse(
                    response,
                    worktreePath: worktreePath,
                    endProcesses: endProcesses,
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
        endProcesses: [DetachedProcess],
        requestContext: DeleteRequestContext
    ) {
        switch Self.deleteFailure(for: response) {
        case let .confirmForce(stderr, shortStatus):
            pendingForceDelete = PendingForceDelete(
                worktreePath: worktreePath,
                stderr: stderr,
                shortStatus: shortStatus,
                endProcesses: endProcesses,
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
        case tile
        case row
        case removeButton
    }

    /// The confirmation waits for the host to say what the deletion takes along.
    enum Preview: Equatable {
        case asking
        case answered(WorktreeDeletionPreview?)
    }

    let id = UUID()
    let worktree: WorktreePanes
    let action: WorktreePickerSwipeAction
    let anchor: Anchor
    var preview: Preview = .answered(nil)

    var knownPreview: WorktreeDeletionPreview? {
        if case .answered(let preview) = preview { preview } else { nil }
    }

    /// `pending` once the host has answered `request`. Nothing changes if the user
    /// left the list or asked about another worktree meanwhile.
    static func answered(_ request: Self, with preview: WorktreeDeletionPreview?, pending: Self?) -> Self? {
        guard pending?.id == request.id else { return pending }
        var answered = request
        answered.preview = .answered(preview)
        return answered
    }

    static func anchor(for worktree: WorktreePanes, fromTile: Bool) -> Anchor {
        if fromTile { return .tile }
        return SidebarMergedWorktreeRemoval.isAvailable(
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
        if pending.anchor == .tile && !current.hasPinnedTile { return nil }
        if pending.anchor == .removeButton {
            guard current.hasPinnedTile == pending.worktree.hasPinnedTile,
                  anchor(for: current, fromTile: false) == .removeButton else { return nil }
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
    let perform: (PendingWorktreeDelete, [DetachedProcess]) -> Void

    private var isPresented: Bool {
        guard let pending, pending.preview != .asking else { return false }
        return pending.anchor == anchor && MergedWorktreeList.isSameWorktree(pending.worktree, worktree)
    }

    func body(content: Content) -> some View {
        let presented = isPresented ? pending : nil
        content.confirmationDialog(
            presented.map { $0.action.dialogTitle(for: $0.worktree) } ?? "",
            isPresented: Binding(
                get: { isPresented },
                set: { if !$0, isPresented { pending = nil } }
            ),
            titleVisibility: .visible,
            presenting: presented
        ) { request in
            let processes = request.knownPreview?.detachedProcesses ?? []
            Button(request.action.buttonLabel, role: .destructive) { perform(request, []) }
            if !processes.isEmpty {
                Button("Delete and End \(processes.count) Background Process\(processes.count == 1 ? "" : "es")", role: .destructive) {
                    perform(request, processes)
                }
            }
            Button("Cancel", role: .cancel) { }
        } message: { request in
            Text(request.action.dialogBody(for: request.worktree, preview: request.knownPreview))
        }
    }
}

/// The sidebar identity contains a NUL separator. Keep it out of text drops.
enum MobileWorktreeDrag {
    // Dynamic, process-local types keep private move IDs out of file staging.
    static let moveType = UTType(tag: "graftty-mobile-worktree-move", tagClass: .filenameExtension, conformingTo: .data)!
    static let referenceType = UTType(tag: "graftty-mobile-worktree-reference", tagClass: .filenameExtension, conformingTo: .data)!

    static func address(_ data: Data, for host: RemoteDeviceID?) -> String? {
        let reference = try? JSONDecoder().decode(WorktreeReference.self, from: data)
        return reference?.address(for: host)
    }

    static func provider(id: String?, reference: WorktreeReference?) -> NSItemProvider {
        let provider = NSItemProvider()
        func register(_ data: Data, as type: UTType) {
            provider.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .ownProcess) { completion in
                completion(data, nil)
                return nil
            }
        }
        if let id { register(Data(id.utf8), as: moveType) }
        if let reference, let data = try? JSONEncoder().encode(reference) { register(data, as: referenceType) }
        return provider
    }
}

private struct OptionalMobileWorktreeDraggable: ViewModifier {
    let id: String?
    let reference: WorktreeReference?
    let onBegin: @MainActor () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if id != nil || reference != nil {
            content.onDrag {
                if id != nil { MainActor.assumeIsolated { onBegin() } }
                return MobileWorktreeDrag.provider(id: id, reference: reference)
            }
        } else {
            content
        }
    }
}

private struct MobileWorktreeDropDelegate: DropDelegate {
    let isEnabled: Bool
    let acceptsActiveDrag: @MainActor () -> Bool
    let onHover: (@MainActor (CGPoint) -> Void)?
    let onExit: (@MainActor () -> Void)?
    let onDrop: @MainActor (String, CGPoint) -> Void

    private func isValid(_ info: DropInfo) -> Bool {
        guard isEnabled, info.hasItemsConforming(to: [MobileWorktreeDrag.moveType]) else { return false }
        return MainActor.assumeIsolated { acceptsActiveDrag() }
    }

    func validateDrop(info: DropInfo) -> Bool { isValid(info) }

    func dropEntered(info: DropInfo) {
        guard isValid(info) else { return }
        MainActor.assumeIsolated { onHover?(info.location) }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard isValid(info) else {
            MainActor.assumeIsolated { onExit?() }
            return DropProposal(operation: .forbidden)
        }
        MainActor.assumeIsolated { onHover?(info.location) }
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        MainActor.assumeIsolated { onExit?() }
    }

    func performDrop(info: DropInfo) -> Bool {
        guard isValid(info),
              let provider = info.itemProviders(for: [MobileWorktreeDrag.moveType]).first else { return false }
        let location = info.location
        let onDrop = self.onDrop
        _ = provider.loadDataRepresentation(forTypeIdentifier: MobileWorktreeDrag.moveType.identifier) { data, _ in
            guard let data, let id = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor in onDrop(id, location) }
        }
        return true
    }
}

private struct MobilePinnedTileDropTarget: ViewModifier {
    let isEnabled: Bool
    let acceptsActiveDrag: @MainActor () -> Bool
    let onHover: @MainActor (Bool) -> Void
    let onExit: @MainActor () -> Void
    let onDrop: @MainActor (String, Bool) -> Void
    @State private var width: CGFloat = PinnedTile.minimumWidth

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .onDrop(of: [MobileWorktreeDrag.moveType], delegate: MobileWorktreeDropDelegate(
                isEnabled: isEnabled,
                acceptsActiveDrag: acceptsActiveDrag,
                onHover: { location in onHover(location.x > width / 2) },
                onExit: onExit,
                onDrop: { id, location in onDrop(id, location.x > width / 2) }
            ))
    }
}

private struct WorktreeSearch: ViewModifier {
    @Binding var query: String
    let singleProject: Bool

    func body(content: Content) -> some View {
        let prompt = "Find any project or worktree"
        if #available(iOS 26, *), singleProject {
            content.searchable(text: $query, prompt: prompt)
                .searchToolbarBehavior(.minimize)
                .toolbar { DefaultToolbarItem(kind: .search, placement: .topBarTrailing) }
        } else {
            content.searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: prompt)
        }
    }
}

private struct MobileUnpinRowDropTarget: ViewModifier {
    let isEnabled: Bool
    let acceptsActiveDrag: @MainActor () -> Bool
    let onHover: @MainActor (Bool) -> Void
    let onExit: @MainActor () -> Void
    let onDrop: @MainActor (String) -> Void
    @State private var height: CGFloat = 44

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            .onDrop(of: [MobileWorktreeDrag.moveType], delegate: MobileWorktreeDropDelegate(
                isEnabled: isEnabled,
                acceptsActiveDrag: acceptsActiveDrag,
                onHover: { location in onHover(location.y >= height / 2) },
                onExit: onExit,
                onDrop: { id, _ in onDrop(id) }
            ))
    }
}

private struct OptionalMobileUnpinDropTarget: ViewModifier {
    let projectID: String?
    let isEnabled: Bool
    let acceptsActiveDrag: @MainActor () -> Bool
    let onHover: @MainActor (Bool) -> Void
    let onExit: @MainActor () -> Void
    let onDrop: @MainActor (String, String) -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if let projectID {
            content.modifier(MobileUnpinRowDropTarget(
                isEnabled: isEnabled,
                acceptsActiveDrag: acceptsActiveDrag,
                onHover: onHover,
                onExit: onExit,
                onDrop: { sourceID in onDrop(sourceID, projectID) }
            ))
        } else {
            content
        }
    }
}

#endif
