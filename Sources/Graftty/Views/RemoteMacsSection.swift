import SwiftUI
import AppKit
import GrafttyKit
import GrafttyProtocol
import GrafttyCommandUI
import CoreTransferable
import UniformTypeIdentifiers

struct RemoteWorktreeDragPayload: Codable, Equatable, Transferable {
    static let contentType = UTType(exportedAs: "com.graftty.remote-worktree-move", conformingTo: .data)
    /// Self-describing dynamic UTType fallback for unbundled runs without LaunchServices registration.
    static let unbundledContentType = UTType(tag: "graftty-remote-worktree-move", tagClass: .filenameExtension, conformingTo: .data) ?? contentType
    static let contentTypes = [contentType, unbundledContentType]
    let deviceID: RemoteDeviceID
    let fingerprint: RemoteIdentityFingerprint
    let path: String

    init(identity: RemoteMacIdentity, path: String) {
        self.deviceID = identity.id
        self.fingerprint = identity.fingerprint
        self.path = path
    }

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: contentType)
        CodableRepresentation(contentType: unbundledContentType)
    }

    func resolve(on identity: RemoteMacIdentity, in worktrees: [WorktreePanes]) -> WorktreePanes? {
        guard identity.id == deviceID, identity.fingerprint == fingerprint else { return nil }
        return worktrees.first { $0.path == path }
    }
}

enum RemoteWorktreeReorderPolicy {
    static func allows(_ worktree: WorktreePanes, editableProjectIDs: Set<String>, query: String) -> Bool {
        query.isEmpty && !worktree.isMainCheckout && !worktree.state.isInFlight
            && editableProjectIDs.contains(SidebarProjection.projectID(worktree))
            && isPinned(worktree)
    }

    /// A sleeping host has no connection to check. Dropping the row wakes it.
    static func allowsWhileAsleep(_ worktree: WorktreePanes, query: String) -> Bool {
        query.isEmpty && !worktree.isMainCheckout && !worktree.state.isInFlight && isPinned(worktree)
    }

    /// Pin changes allow dragging eligible temporary worktrees into Pinned Agents
    /// as well as dragging pinned worktrees to reorder or unpin them.
    static func allowsDrag(_ worktree: WorktreePanes, editableProjectIDs: Set<String>, query: String) -> Bool {
        query.isEmpty && !worktree.isMainCheckout && !worktree.state.isInFlight
            && editableProjectIDs.contains(SidebarProjection.projectID(worktree))
            && (isPinned(worktree) || worktree.state.hasOnDiskWorktree)
    }

    static func allowsDragWhileAsleep(_ worktree: WorktreePanes, query: String) -> Bool {
        query.isEmpty && !worktree.isMainCheckout && !worktree.state.isInFlight
            && (isPinned(worktree) || worktree.state.hasOnDiskWorktree)
    }

    static func areSiblings(_ source: WorktreePanes, _ target: WorktreePanes) -> Bool {
        source.repositoryID == target.repositoryID && isPinned(source) == isPinned(target)
    }

    private static func isPinned(_ worktree: WorktreePanes) -> Bool {
        worktree.sidebar?.isPinned == true
            || (worktree.isMainCheckout && worktree.sidebar?.isPinned != nil)
    }
}

private struct RemoteLegacyRowDropTarget: ViewModifier {
    let isEnabled: Bool
    let onDrop: @MainActor (WorktreeRowDrop, Bool) -> Bool
    @State private var rowHeight: CGFloat = 28
    @State private var isTargeted = false

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { rowHeight = $0 }
            .onDrop(of: WorktreeRowDrop.contentTypes, delegate: WorktreeMoveDropDelegate(
                isEnabled: isEnabled,
                acceptsActiveDrag: { _ in true },
                isTargeted: $isTargeted,
                onHover: nil,
                onExit: nil,
                onDrop: { value, location in
                    _ = onDrop(value, location.y > rowHeight / 2)
                }
            ))
    }
}

struct RemoteMacsSidebarProjection: Equatable {
    enum Action: Equatable {
        case addRemoteMac
    }

    enum RowLevel: Equatable {
        case remoteMac
        case worktree
        case pane
    }

    struct Row: Identifiable, Equatable {
        enum ID: Hashable {
            case remoteMac(RemoteMacIdentity)
            case worktree(RemoteMacIdentity, String)
            case pane(RemoteMacIdentity, String, String)
        }

        let id: ID
        var remoteIdentity: RemoteMacIdentity
        var worktreePath: String?
        var sessionName: String?
        var level: RowLevel
        var title: String
        var subtitle: String?
        var connectionState: RemoteMacConnectionState
        var isSelected: Bool
    }

    var title: String
    var rows: [Row]
    var addAction: Action

    var isVisible: Bool {
        true
    }

    static func make(
        savedRemoteMacs: [RemoteMac],
        worktreePanesByRemote: [RemoteMacIdentity: [WorktreePanes]] = [:],
        selectedRemoteIdentity: RemoteMacIdentity?,
        selectedRemoteWorktreePath: String? = nil,
        selectedRemotePaneSessionName: String? = nil,
        connectionState: (RemoteMacIdentity) -> RemoteMacConnectionState
    ) -> RemoteMacsSidebarProjection {
        let rows = savedRemoteMacs.flatMap { remoteMac -> [Row] in
            let identity = RemoteMacIdentity(remoteMac)
            var rows = [
                Row(
                    id: .remoteMac(identity),
                    remoteIdentity: identity,
                    worktreePath: nil,
                    sessionName: nil,
                    level: .remoteMac,
                    title: remoteMac.label,
                    subtitle: remoteMac.lastKnownBaseURL?.host,
                    connectionState: connectionState(identity),
                    isSelected: selectedRemoteIdentity == identity
                        && selectedRemoteWorktreePath == nil
                        && selectedRemotePaneSessionName == nil
                )
            ]

            for worktree in worktreePanesByRemote[identity] ?? [] {
                rows.append(
                    Row(
                        id: .worktree(identity, worktree.path),
                        remoteIdentity: identity,
                        worktreePath: worktree.path,
                        sessionName: nil,
                        level: .worktree,
                        title: worktree.displayName,
                        subtitle: worktree.displayBranch.isEmpty ? nil : worktree.displayBranch,
                        connectionState: connectionState(identity),
                        isSelected: selectedRemoteIdentity == identity
                            && selectedRemoteWorktreePath == worktree.path
                            && selectedRemotePaneSessionName == nil
                    )
                )

                for leaf in worktree.layout?.leaves ?? [] {
                    rows.append(
                        Row(
                            id: .pane(identity, worktree.path, leaf.sessionName),
                            remoteIdentity: identity,
                            worktreePath: worktree.path,
                            sessionName: leaf.sessionName,
                            level: .pane,
                            title: leaf.displayTitle,
                            subtitle: nil,
                            connectionState: connectionState(identity),
                            isSelected: selectedRemoteIdentity == identity
                                && selectedRemoteWorktreePath == worktree.path
                                && selectedRemotePaneSessionName == leaf.sessionName
                        )
                    )
                }
            }

            return rows
        }
        return RemoteMacsSidebarProjection(
            title: "Remote Hosts",
            rows: rows,
            addAction: .addRemoteMac
        )
    }
}

struct RemoteMacSidebarSelection: Equatable {
    var identity: RemoteMacIdentity
    var worktreePath: String?
    var paneSessionName: String?
}

struct RemoteMacSidebarSelectionState: Equatable {
    var selectedWorktreePath: String? = nil
    var selectedRemoteIdentity: RemoteMacIdentity? = nil
    var selectedRemoteWorktreePath: String? = nil
    var selectedRemotePaneSessionName: String? = nil
}

enum RemoteMacSidebarSelectionReducer {
    static func selectRemote(
        _ identity: RemoteMacIdentity,
        state: inout RemoteMacSidebarSelectionState
    ) {
        state.selectedWorktreePath = nil
        state.selectedRemoteIdentity = identity
        state.selectedRemoteWorktreePath = nil
        state.selectedRemotePaneSessionName = nil
    }

    static func selectRemoteWorktree(
        _ identity: RemoteMacIdentity,
        worktreePath: String,
        state: inout RemoteMacSidebarSelectionState
    ) {
        let sameWorktree = state.selectedRemoteIdentity == identity && state.selectedRemoteWorktreePath == worktreePath
        state.selectedWorktreePath = nil
        state.selectedRemoteIdentity = identity
        state.selectedRemoteWorktreePath = worktreePath
        if !sameWorktree { state.selectedRemotePaneSessionName = nil }
    }

    static func selectRemotePane(
        _ identity: RemoteMacIdentity,
        worktreePath: String,
        sessionName: String,
        state: inout RemoteMacSidebarSelectionState
    ) {
        state.selectedWorktreePath = nil
        state.selectedRemoteIdentity = identity
        state.selectedRemoteWorktreePath = worktreePath
        state.selectedRemotePaneSessionName = sessionName
    }

    static func selectLocalWorktree(
        _ path: String,
        state: inout RemoteMacSidebarSelectionState
    ) {
        state.selectedWorktreePath = path
        state.selectedRemoteIdentity = nil
        state.selectedRemoteWorktreePath = nil
        state.selectedRemotePaneSessionName = nil
    }

    static func reconcileRemoteSelection(
        worktreePanesByRemote: [RemoteMacIdentity: [WorktreePanes]],
        state: inout RemoteMacSidebarSelectionState
    ) {
        guard
            let identity = state.selectedRemoteIdentity,
            let worktreePath = state.selectedRemoteWorktreePath
        else {
            return
        }

        guard
            let worktree = worktreePanesByRemote[identity]?.first(where: { $0.path == worktreePath })
        else {
            state.selectedRemoteWorktreePath = nil
            state.selectedRemotePaneSessionName = nil
            return
        }

        if let sessionName = state.selectedRemotePaneSessionName,
           worktree.layout?.leaves.contains(where: { $0.sessionName == sessionName }) != true {
            state.selectedRemotePaneSessionName = nil
        }
    }
}

struct RemoteSidebarExpansion {
    struct RepositoryKey: Hashable {
        let identity: RemoteMacIdentity
        let id: String
    }
    var collapsedMacs: Set<RemoteMacIdentity> = []
    var collapsedRepositories: Set<RepositoryKey> = []
}

/// @spec REMOTE-13.8: While a Remote Mac is connected and the project column is disabled, the sidebar shall
/// render Mac → repository → worktree → pane hierarchy using the same
/// WorktreeRow and status line presentation components as local worktrees.
/// @spec LAYOUT-2.233
/// A list row's view identity: its host and worktree, never its path alone,
/// because two hosts can have worktrees at the same path.
enum SidebarRowIdentity {
    static func id(for worktree: WorktreePanes) -> String { MergedWorktreeList.identity(worktree) }
}

struct RemoteMacsSection: View {
    var model: RemoteMacsModel
    @Binding var expansion: RemoteSidebarExpansion
    var worktreePanesByRemote: [RemoteMacIdentity: [WorktreePanes]] = [:]
    let selectedRemoteIdentity: RemoteMacIdentity?
    var selectedRemoteWorktreePath: String?
    var selectedRemotePaneSessionName: String?
    let theme: GhosttyTheme
    let onSelectRemoteMac: (RemoteMac) -> Void
    var onSelectRemoteWorktree: (RemoteMac, String) -> Void = { _, _ in }
    /// Opens a remote worktree with one of its agents on stage, from its logo stack (LAYOUT-2.254).
    var onSelectRemoteAgent: (RemoteMac, String, String) -> Void = { _, _, _ in }
    var onAddRemoteWorktree: (RemoteMac, RemoteRepositoryInfo) -> Void = {
        _, _ in
    }
    var onDeleteRemoteWorktree: (RemoteMac, WorktreePanes) -> Void = {
        _, _ in
    }
    let onAddRemoteMac: () -> Void

    var projectFilter: String? = nil
    var query: String = ""
    var showsMacHierarchy = true
    var showsRepositoryHeaders = true
    var editableProjectIDs: Set<String> = []
    var projects: [SidebarProject] = []
    var projectsByID: [String: SidebarProject]? = nil
    var projectIcons: [ProjectIconCache.Key: Data] = [:]
    var drawings: [String: Data] = [:]
    var section: SidebarWorktreeSection = .all
    struct SingleRow {
        let worktree: WorktreePanes
        let remoteMac: RemoteMac
        let displayName: String
        let hostLabel: String?
        let isCached: Bool
        /// Draws the pinned agent as a tile in the grid instead of a row.
        var isTile = false
        /// Styles the pinned tile as the shelf's leading default-branch anchor (LAYOUT-2.330).
        var isAnchorTile = false
        /// The tile's word, chosen with its neighbours so no two clash.
        var tileWord: String? = nil
        /// Merged project ID for active drag hover filtering.
        var projectID: String? = nil
        /// Merged row ID (`MergedWorktreeRow.id`) for live shelf lifting.
        var rowID: String? = nil
        /// True while a held list keeps the row out of Needs you, even if it asks something.
        var isHeldOutsideNeedsYou = false
        let onOpen: () -> Void
        /// Clicking a status line that names a pane.
        let onOpenPane: (SidebarWorktreeContext) -> Void
        var onHover: (@MainActor (Bool) -> Void)? = nil
        var onExit: (@MainActor () -> Void)? = nil
        let onDrop: @MainActor (WorktreeRowDrop, Bool) -> Bool
        /// Live hover and drop when a pinned worktree is dragged over this list row.
        var onUnpinHover: (@MainActor (Bool) -> Void)? = nil
        var onUnpinExit: (@MainActor () -> Void)? = nil
        var onUnpinDrop: (@MainActor (WorktreeRowDrop) -> Bool)? = nil
    }
    /// Renders one row for the merged sidebar instead of whole sections.
    var singleRow: SingleRow? = nil
    var onDismissRequest: (SidebarWorktreeContext) -> Void = { _ in }
    /// Runs the Clear attention button's action, unless the click came too soon.
    var ifSettled: (() -> Void) -> Void = { $0() }
    /// Whether a held search row must not become a card yet. `singleRow` carries its own answer.
    var keepsOutOfNeedsYou: (WorktreePanes) -> Bool = { _ in false }
    var contextForWorktree: (WorktreePanes) -> SidebarWorktreeContext = { .init(worktree: $0) }
    var moveDestinations: (WorktreePanes, RemoteMac) -> [WorktreeMigrationMenu.Destination] = { _, _ in [] }

    @ViewBuilder
    var body: some View {
        if let singleRow, singleRow.isTile {
            remoteTile(singleRow)
        } else if let singleRow {
            remoteWorktreeBlock(singleRow.worktree, remoteMac: singleRow.remoteMac, displayName: singleRow.displayName, hostLabel: singleRow.hostLabel)
        } else {
            ObservedRemoteMacsBody(section: self, model: model)
        }
    }

    @ViewBuilder
    fileprivate var multiRowBody: some View {
        if section != .pinned || !displayedRemoteMacs.isEmpty {
            if showsMacHierarchy {
                Section {
                    remoteContents
                } header: {
                    Text(verbatim: "Remote Hosts").font(.caption).foregroundStyle(.secondary)
                }
            } else {
                remoteContents
            }
        }
    }

    private struct ObservedRemoteMacsBody: View {
        let section: RemoteMacsSection
        @ObservedObject var model: RemoteMacsModel

        var body: some View {
            section.multiRowBody
        }
    }

    private func includes(_ worktree: WorktreePanes) -> Bool {
        (projectFilter == nil || SidebarProjection.projectID(worktree) == projectFilter)
            && contextForWorktree(worktree).matches(query: query)
    }

    private func includesRepository(_ worktrees: [WorktreePanes]) -> Bool {
        let matching = worktrees.filter(includes)
        return !matching.isEmpty && (section != .pinned || SidebarWorktreeSections(matching).hasPinMetadata)
    }

    /// Whether a search has anything to show in this section.
    var hasSearchResults: Bool { !query.isEmpty && !displayedRemoteMacs.isEmpty }

    private var displayedRemoteMacs: [RemoteMac] {
        model.savedRemoteMacs.filter { mac in
            if section != .pinned && projectFilter == nil && query.isEmpty { return true }
            return groupedRepositories(for: RemoteMacIdentity(mac)).contains { includesRepository($0.worktrees) }
        }
    }

    @ViewBuilder
    private var remoteContents: some View {
        ForEach(displayedRemoteMacs) { remoteMac in
            if showsMacHierarchy { remoteMacGroup(remoteMac) }
            else { repositories(for: remoteMac) }
        }

        if showsMacHierarchy && section != .pinned {
            Button(action: onAddRemoteMac) {
                Label("Add Remote Host…", systemImage: "plus")
                    .foregroundColor(theme.sidebarPrimaryText(isActive: false))
            }
            .buttonStyle(.plain)
            .help("Add Remote Host")
        }
    }

    @ViewBuilder
    private func remoteMacGroup(_ remoteMac: RemoteMac) -> some View {
        let identity = RemoteMacIdentity(remoteMac)
        let kind = model.pairedKind(for: remoteMac)
        let state = model.connectionState(for: identity)
        DisclosureGroup(
            isExpanded: Binding(
                get: { !expansion.collapsedMacs.contains(identity) },
                set: { expanded in
                    if expanded {
                        expansion.collapsedMacs.remove(identity)
                    } else {
                        expansion.collapsedMacs.insert(identity)
                    }
                }
            )
        ) {
            repositories(for: remoteMac)
        } label: {
            Button {
                onSelectRemoteMac(remoteMac)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: state.systemImage(for: kind))
                        .foregroundStyle(iconColor(for: state))
                        .frame(width: 16)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(remoteMac.label)
                            .lineLimit(1)
                            .foregroundColor(theme.sidebarPrimaryText(
                                isActive: selectedRemoteIdentity == identity
                                    && selectedRemoteWorktreePath == nil
                            ))
                        if let failure = model.paneFeedFailure(for: identity) {
                            Text("Worktree feed unavailable").font(.caption).foregroundStyle(.orange).help(failure)
                        } else if kind != nil || remoteMac.lastKnownBaseURL?.host != nil {
                            Text([kind?.displayLabel, remoteMac.lastKnownBaseURL?.host].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption)
                                .lineLimit(1)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
            .buttonStyle(.plain)
            .rightClickMenu(anchored: { anchor in
                let menu = NSMenu()
                menu.addItem(ClosureMenuItem(title: "Rename Remote Host…") { [weak window = anchor.window] in
                    DisplayNamePrompt.present(title: "Rename Remote Host", name: remoteMac.label, in: window) { name in
                        try await model.renameSavedRemote(identity: identity, name: name)
                    }
                })
                return menu
            })
        }
    }

    private func repositories(for remoteMac: RemoteMac) -> some View {
        ForEach(groupedRepositories(for: RemoteMacIdentity(remoteMac)).filter { repository in
            includesRepository(repository.worktrees)
        }, id: \.id) { repository in
            repositoryGroup(
                repository,
                worktrees: repository.worktrees,
                remoteMac: remoteMac
            )
        }
    }

    @ViewBuilder
    private func repositoryGroup(
        _ repositoryGroup: RemoteRepositoryGroup,
        worktrees: [WorktreePanes],
        remoteMac: RemoteMac
    ) -> some View {
        let identity = RemoteMacIdentity(remoteMac)
        let key = RemoteSidebarExpansion.RepositoryKey(
            identity: identity,
            id: repositoryGroup.id
        )
        let rows = Group {
            SidebarWorktreeRows(worktrees: worktrees.filter(includes), rowInsets: showsMacHierarchy ? EdgeInsets(top: 0, leading: -20, bottom: 0, trailing: 0) : nil,
               folderIndent: showsMacHierarchy ? 0 : 16, showsSections: query.isEmpty, section: section) { worktree in
                remoteWorktreeBlock(worktree, remoteMac: remoteMac)
                    .listRowInsets(
                        showsMacHierarchy ? EdgeInsets(top: 0, leading: -20, bottom: 0, trailing: 0) : nil
                    )
                    .listRowSeparator(.hidden)
            }
        }
        if showsRepositoryHeaders {
            DisclosureGroup(isExpanded: Binding(
                get: { !expansion.collapsedRepositories.contains(key) },
                set: { expanded in
                    if expanded { expansion.collapsedRepositories.remove(key) }
                    else { expansion.collapsedRepositories.insert(key) }
                }
            )) {
                rows
            } label: {
                HStack(spacing: 6) {
                    Text(repositoryGroup.displayName).foregroundColor(theme.foreground).fontWeight(.semibold)
                    Spacer()
                    addWorktreeButton(repositoryGroup, remoteMac: remoteMac, showsLabel: false)
                }
            }
        } else {
            rows
        }
    }

    @ViewBuilder
    private func addWorktreeButton(_ group: RemoteRepositoryGroup, remoteMac: RemoteMac, showsLabel: Bool) -> some View {
        if let repository = model.repositoriesByRemote[RemoteMacIdentity(remoteMac)]?.first(where: { $0.id == group.id }) {
            Button { onAddRemoteWorktree(remoteMac, repository) } label: {
                HStack(spacing: 5) {
                    Image(systemName: "plus")
                    if showsLabel { Text("Add worktree") }
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(theme.sidebarDimIcon)
                .frame(minWidth: 18, minHeight: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Add worktree to \(group.displayName) on \(remoteMac.label)")
            .accessibilityLabel("Add worktree to \(group.displayName) on \(remoteMac.label)")
        }
    }

    @ViewBuilder
    private func remoteWorktreeBlock(
        _ worktree: WorktreePanes,
        remoteMac: RemoteMac,
        displayName: String? = nil,
        hostLabel: String? = nil
    ) -> some View {
        let identity = RemoteMacIdentity(remoteMac)
        let isActive = selectedRemoteIdentity == identity
            && selectedRemoteWorktreePath == worktree.path
        let context = contextForWorktree(worktree)
        let isCached = singleRow?.isCached == true
        let status = SidebarRowStatus.resolve(context: context, worktree: worktree, isCached: isCached)
        let projectID = SidebarProjection.projectID(worktree)
        let project = projectsByID?[projectID]
            ?? projects.first { $0.id == projectID }
            ?? SidebarProject(id: projectID, repositoryID: worktree.repositoryID ?? projectID, name: worktree.repoDisplayName)
        let entry = Self.sidebarEntry(for: worktree, status: status)
        let resolvedDisplayName = displayName ?? worktree.displayName
        let onCard = status.needsAttention && worktree.sidebarQueue == nil
            && !(singleRow?.isHeldOutsideNeedsYou ?? keepsOutOfNeedsYou(worktree))
        let row = WorktreeRow(
            entry: entry,
            isActive: isActive,
            displayName: resolvedDisplayName,
            isMainCheckout: worktree.isMainCheckout,
            theme: theme,
            stats: Self.sidebarStats(for: worktree),
            baseRef: worktree.stats?.baseRef,
            prBadge: worktree.prBadge,
            hostLabel: hostLabel,
            brief: context.brief,
            onRemove: { _ in onDeleteRemoteWorktree(remoteMac, worktree) }, onCard: onCard
        )
        let divergence = row.statusLineDivergence
        let heading = row
        .frame(minHeight: 24)
        .contentShape(Rectangle())
        // DIVERGE-1.1: the status line truncates before the divergence.
        let statusLine = HStack(alignment: .firstTextBaseline, spacing: 6) {
            SidebarStatusLine(status: status, secondary: theme.foreground.opacity(0.68), onCard: onCard)
                .frame(maxWidth: .infinity, alignment: .leading)
            if !onCard { divergence }
        }
            .padding(.top, onCard ? 0 : SidebarStatusLine.macTopInset)
            .padding(.trailing, onCard ? 0 : 8).padding(.bottom, onCard ? 0 : SidebarStatusLine.macBottomInset(status))
        let identityView = WorktreeRowIdentitySlot(entry: entry, displayName: resolvedDisplayName,
            isMainCheckout: worktree.isMainCheckout, theme: theme, prBadge: worktree.prBadge,
            project: project, projectIconData: projectIcons[.init(worktree)],
            drawingData: drawingData(for: worktree), identity: worktree.iconIdentity)
        let openRow = {
            if let singleRow { singleRow.onOpen() } else { onSelectRemoteWorktree(remoteMac, worktree.path) }
        }
        let isPinnedRow = worktree.isMainCheckout || worktree.sidebar?.isPinned == true
        let isPinnedCard = isPinnedRow && singleRow?.onUnpinDrop != nil
        let dragPayload: RemoteWorktreeDragPayload? = !isPinnedCard && canDrag(worktree, on: remoteMac)
            ? .init(identity: identity, path: worktree.path) : nil
        let dragInfo = singleRow?.projectID.map {
            ActiveWorktreeDrag.Info(projectID: $0, rowID: singleRow?.rowID ?? MergedWorktreeList.identity(worktree), isPinned: isPinnedRow)
        }
        let block = MacWorktreeRowLayout(blocker: worktree.sidebar?.queue?.blocker, needsAttention: onCard,
            isWorking: status.isWorking, wash: onCard ? identityView.wash : nil, cardRemovalButton: row.cardRemovalButton,
            menu: { _ in remoteWorktreeMenu(worktree, context: context, remoteMac: remoteMac) },
            theme: theme, isActive: isActive,
            onClearAttention: {
                ifSettled { dismissRequest(context, worktree: worktree, remoteMac: remoteMac) }
            }) {
            Button(action: openRow) {
                identityView.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .rightClickMenu {
                remoteWorktreeMenu(worktree, context: context, remoteMac: remoteMac)
            }
        } logos: {
            AgentLogoStack(logos: AgentLogo.logos(in: context, isCached: isCached), background: theme.background, preview: { logo in
                let hydrated = model.hydrated(context.worktree, identity: identity, cacheWorktreePath: worktree.path)
                let previewContext = context.replacingWorktree(hydrated)
                return AnyView(
                    AgentCardPreview(context: previewContext, logo: logo, foreground: theme.foreground, background: theme.background)
                        .task(id: "\(identity.id.value)\u{0}\(worktree.path)\u{0}\(worktree.sidebar?.detailRevision ?? "")") {
                            await model.ensureDetailLoaded(for: worktree, identity: identity)
                        }
                )
            }) { agentID in
                onSelectRemoteAgent(remoteMac, worktree.path, agentID)
            }
            .anchorPreference(key: WorktreeControlAnchors.self, value: .bounds) { [.agentLogos: $0] }
        } heading: {
            Button(action: openRow) {
                heading
            }
            .buttonStyle(.plain)
            .id(SidebarRowIdentity.id(for: worktree))
            .rightClickMenu {
                remoteWorktreeMenu(worktree, context: context, remoteMac: remoteMac)
            }
        } status: {
            if worktree.sidebar?.queue?.blocker != nil || (worktree.sidebar?.queue == .archived && worktree.stats?.hasUncommittedChanges == true) {
                WorktreeQueueStatus(worktree)
                    .rightClickMenu { remoteWorktreeMenu(worktree, context: context, remoteMac: remoteMac) }
            } else if status != .none || divergence != nil {
                Button {
                    if let singleRow {
                        if status.opensPane { singleRow.onOpenPane(context) } else { singleRow.onOpen() }
                    } else {
                        onSelectRemoteWorktree(remoteMac, worktree.path)
                    }
                } label: {
                    statusLine.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .rightClickMenu {
                    remoteWorktreeMenu(worktree, context: context, remoteMac: remoteMac)
                }
                .anchorPreference(key: WorktreeControlAnchors.self, value: .bounds) {
                    status.opensPane ? [.question: $0] : [:]
                }
                if onCard { divergence }
            }
        }
        .opacity(isCached ? 0.55 : 1)
        .overlayPreferenceValue(WorktreeControlAnchors.self) { anchors in
            GeometryReader { proxy in
                RemoteWorktreeDragSourceOverlay(
                    payload: dragPayload,
                    reference: worktree.state.hasOnDiskWorktree ? WorktreeReference(path: worktree.path, host: identity.id) : nil,
                    previewLabel: resolvedDisplayName,
                    dragInfo: dragInfo,
                    excludedRects: anchors.values.map { proxy[$0] },
                    onClick: openRow
                )
            }
        }

        Group {
            if let singleRow {
                if let onUnpinDrop = singleRow.onUnpinDrop {
                    block.modifier(UnpinWorktreeDropTarget(
                        projectID: singleRow.projectID,
                        isEnabled: query.isEmpty && !worktree.state.isInFlight,
                        showsHighlight: singleRow.onUnpinHover == nil,
                        onHover: singleRow.onUnpinHover.map { handler in
                            { location, height in handler(location.y >= height / 2) }
                        },
                        onExit: singleRow.onUnpinExit,
                        onDrop: onUnpinDrop
                    ))
                } else {
                    block
                }
            } else {
                block.modifier(RemoteLegacyRowDropTarget(
                    isEnabled: query.isEmpty && !worktree.state.isInFlight
                        && editableProjectIDs.contains(SidebarProjection.projectID(worktree)),
                    onDrop: { value, after in
                        guard case .remote(let payload) = value,
                              let source = payload.resolve(on: identity, in: worktreePanesByRemote[identity] ?? []),
                              canReorder(source, on: remoteMac), source.path != worktree.path,
                              RemoteWorktreeReorderPolicy.areSiblings(source, worktree),
                              !worktree.isMainCheckout || after else { return false }
                        moveRemoteWorktree(source, relativeTo: worktree, after: after, remoteMac: remoteMac)
                        return true
                    }
                ))
            }
        }
        .padding(.vertical, SidebarWorktreeListStyle.macRowOuterInset)
    }

    /// A pinned agent on another host, as a tile with that host's badge.
    private func remoteTile(_ tile: SingleRow) -> some View {
        let worktree = tile.worktree
        let identity = RemoteMacIdentity(tile.remoteMac)
        let isActive = selectedRemoteIdentity == identity && selectedRemoteWorktreePath == worktree.path
        let context = contextForWorktree(worktree)
        let status = SidebarRowStatus.resolve(context: context, worktree: worktree, isCached: tile.isCached)
        let state = PinnedTileState.resolve(context: context, isCached: tile.isCached)
        let projectID = SidebarProjection.projectID(worktree)
        let project = projectsByID?[projectID]
            ?? projects.first { $0.id == projectID }
            ?? SidebarProject(id: projectID, repositoryID: worktree.repositoryID ?? projectID, name: worktree.repoDisplayName)
        // The tile names its host only when told to (another agent shares its name);
        // hover and VoiceOver always do.
        let badge = tile.hostLabel.flatMap { $0.isEmpty ? nil : $0 }
        let originLabel = worktree.origin?.deviceLabel
        let host = (originLabel?.isEmpty == false ? originLabel : nil)
            ?? (tile.remoteMac.label.isEmpty ? nil : tile.remoteMac.label)
        let face = PinnedTileFace(identity: worktree.iconIdentity, project: project,
                                  imageData: worktree.isMainCheckout ? projectIcons[.init(worktree)] : drawingData(for: worktree),
                                  word: tile.tileWord ?? PinnedTile.word(for: worktree, displayName: tile.displayName),
                                  hostBadge: badge, state: state, isSelected: isActive, isAnchor: tile.isAnchorTile)
        let payload: RemoteWorktreeDragPayload? = canDrag(worktree, on: tile.remoteMac)
            ? .init(identity: identity, path: worktree.path) : nil
        return face
            .rightClickMenu { remoteWorktreeMenu(worktree, context: context, remoteMac: tile.remoteMac) }
            .overlay {
                RemoteWorktreeDragSourceOverlay(
                    payload: payload,
                    reference: worktree.state.hasOnDiskWorktree ? WorktreeReference(path: worktree.path, host: identity.id) : nil,
                    previewLabel: tile.tileWord ?? tile.displayName,
                    dragInfo: tile.projectID.map {
                        ActiveWorktreeDrag.Info(projectID: $0, rowID: tile.rowID ?? MergedWorktreeList.identity(worktree), isPinned: true)
                    },
                    onClick: tile.onOpen
                )
            }
            .modifier(PinnedTileDropTarget(
                projectID: tile.projectID,
                isEnabled: query.isEmpty && !worktree.state.isInFlight,
                onHover: tile.onHover,
                onExit: tile.onExit,
                onDrop: tile.onDrop
            ))
            .modifier(PinnedTileHoverCard(name: tile.displayName, host: host, status: status))
            .pinnedTileAccessibility(name: tile.displayName, host: host, state: state, isSelected: isActive, open: tile.onOpen)
    }

    private func groupedRepositories(
        for identity: RemoteMacIdentity
    ) -> [RemoteRepositoryGroup] {
        var order: [String] = []
        var groups: [String: [WorktreePanes]] = [:]
        var displayNames: [String: String] = [:]
        for worktree in worktreePanesByRemote[identity] ?? [] {
            // A direct Remote Mac may publish its own one-hop entries through
            // V2. The desktop subtree intentionally shows only that Mac's
            // local rows.
            guard worktree.origin?.relayDepth ?? 0 == 0 else { continue }
            let repositoryID = worktree.repositoryID
                ?? "legacy:\(worktree.repoDisplayName)"
            if groups[repositoryID] == nil {
                order.append(repositoryID)
                displayNames[repositoryID] = worktree.repoDisplayName
            }
            groups[repositoryID, default: []].append(worktree)
        }
        return order.map {
            RemoteRepositoryGroup(
                id: $0,
                displayName: displayNames[$0] ?? $0,
                worktrees: groups[$0] ?? []
            )
        }
    }

    private struct RemoteRepositoryGroup {
        let id: String
        let displayName: String
        let worktrees: [WorktreePanes]
    }

    private func drawingData(for worktree: WorktreePanes) -> Data? {
        guard case .drawing(let revision, _) = worktree.iconIdentity else { return nil }
        return drawings[revision]
    }

    /// The row draws this entry, which carries no agents, so the status is resolved here.
    static func sidebarEntry(for worktree: WorktreePanes, status: SidebarRowStatus) -> WorktreeEntry {
        var entry = WorktreeEntry(
            path: worktree.path,
            branch: worktree.displayBranch,
            state: WorktreeState(worktree.state)
        )
        entry.creationProgress = status.creationProgress(for: worktree)
        entry.emoji = worktree.sidebar?.emoji
        return entry
    }

    static func sidebarStats(for worktree: WorktreePanes) -> WorktreeStats? {
        worktree.stats.map {
            WorktreeStats(
                ahead: $0.ahead,
                behind: $0.behind,
                insertions: $0.insertions ?? 0,
                deletions: $0.deletions ?? 0,
                hasUncommittedChanges: $0.hasUncommittedChanges,
                mergeInProgress: $0.mergeInProgress == true
            )
        }
    }

    private func canReorder(_ worktree: WorktreePanes, on remoteMac: RemoteMac) -> Bool {
        if singleRow?.isCached == true { return RemoteWorktreeReorderPolicy.allowsWhileAsleep(worktree, query: query) }
        return model.connectionState(for: RemoteMacIdentity(remoteMac)) == .connected
            && RemoteWorktreeReorderPolicy.allows(worktree, editableProjectIDs: editableProjectIDs, query: query)
    }

    private func canDrag(_ worktree: WorktreePanes, on remoteMac: RemoteMac) -> Bool {
        if singleRow?.isCached == true { return RemoteWorktreeReorderPolicy.allowsDragWhileAsleep(worktree, query: query) }
        return model.connectionState(for: RemoteMacIdentity(remoteMac)) == .connected
            && RemoteWorktreeReorderPolicy.allowsDrag(worktree, editableProjectIDs: editableProjectIDs, query: query)
    }

    private func moveRemoteWorktree(_ source: WorktreePanes, relativeTo target: WorktreePanes, after: Bool, remoteMac: RemoteMac) {
        guard canReorder(source, on: remoteMac), !target.state.isInFlight,
              let repositoryID = source.repositoryID else { return }
        Task {
            guard await model.sidebarSnapshot(for: remoteMac)?.supportsNavigationEditing == true else {
                let alert = NSAlert()
                alert.messageText = "Couldn't reorder worktrees"
                alert.informativeText = "The owning host no longer advertises worktree editing. Reconnect to a supported version of Graftty."
                alert.runModal()
                return
            }
            do {
                let response = try await model.sendWorktreeManagement(identity: RemoteMacIdentity(remoteMac),
                    request: .moveWorktree(repositoryID: repositoryID, worktreeID: source.path, relativeTo: target.path, after: after))
                if case .error(_, let message, _, _) = response {
                    let alert = NSAlert(); alert.messageText = "Couldn't reorder worktrees"; alert.informativeText = message; alert.runModal()
                }
            } catch {
                let alert = NSAlert(); alert.messageText = "Couldn't reach the owning host"; alert.informativeText = error.localizedDescription; alert.runModal()
            }
        }
    }

    private func remoteWorktreeMenu(
        _ worktree: WorktreePanes,
        context: SidebarWorktreeContext,
        remoteMac: RemoteMac
    ) -> NSMenu {
        let menu = NSMenu()
        SidebarAttentionDismissalMenu.add(to: menu, context: context) { context in
            dismissRequest(context, worktree: worktree, remoteMac: remoteMac)
        }
        guard !worktree.state.isInFlight else { return menu.droppingTrailingSeparator() }
        if model.connectionState(for: RemoteMacIdentity(remoteMac)) == .connected {
            if worktree.state.hasOnDiskWorktree && !worktree.isMainCheckout && worktree.sidebar?.entryID != nil {
                for action in WorktreeQueueAction.menu(for: worktree.sidebar?.queue) {
                    menu.addItem(ClosureMenuItem(title: action.title) {
                        Task { @MainActor in
                            do { try await model.setWorktreeQueue(action, worktree: worktree, on: remoteMac) }
                            catch { NSAlert(error: error).runModal() }
                        }
                    })
                }
            }
            menu.addItem(ClosureMenuItem(title: "Rename Worktree…") {
                DisplayNamePrompt.present(title: "Rename Worktree", name: worktree.displayName, in: NSApp.keyWindow) { name in
                    try await model.renameWorktree(worktree, name: name, on: remoteMac)
                }
            })
        }
        if worktree.state.hasOnDiskWorktree {
            WorktreeMigrationMenu.add(to: menu, destinations: moveDestinations(worktree, remoteMac))
        }
        guard !worktree.isMainCheckout else {
            return menu.droppingTrailingSeparator()
        }
        menu.addItem(ClosureMenuItem(
            title: worktree.state == .stale
                ? "Dismiss"
                : "Delete Worktree"
        ) {
            onDeleteRemoteWorktree(remoteMac, worktree)
        })
        return menu
    }

    /// LAYOUT-2.218: the owning Mac retires the request, so every client stops showing it.
    private func dismissRequest(_ context: SidebarWorktreeContext, worktree: WorktreePanes, remoteMac: RemoteMac) {
        onDismissRequest(context)
        let requests = SidebarAttentionDismissal.remoteRequests(for: context,
            supportsWorktreeEditing: editableProjectIDs.contains(SidebarProjection.projectID(worktree)))
        guard !requests.isEmpty else { return }
        Task { @MainActor in
            let alert = NSAlert()
            do {
                guard let message = try await SidebarAttentionDismissal.retire(requests, send: {
                    try await model.retireRequest($0, on: remoteMac)
                }) else { return }
                alert.messageText = "Couldn't dismiss this request on \(remoteMac.label)"
                alert.informativeText = message
            } catch {
                alert.messageText = "Couldn't reach the owning host"
                alert.informativeText = error.localizedDescription
            }
            alert.runModal()
        }
    }

    private func iconColor(for state: RemoteMacConnectionState) -> Color {
        switch state {
        case .connected, .discovered:
            .green
        case .connecting:
            .accentColor
        case .failed, .needsPairing:
            .orange
        case .offline:
            .secondary
        }
    }
}

private extension WorktreeState {
    init(_ state: WorktreeWireState) {
        switch state {
        case .closed: self = .closed
        case .running: self = .running
        case .stale: self = .stale
        case .creating: self = .creating
        case .deleting: self = .deleting
        }
    }
}
