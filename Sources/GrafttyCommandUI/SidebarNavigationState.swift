import Foundation
import Observation
import GrafttyProtocol

@Observable @MainActor
public final class SidebarNavigationState {
    public var selectedProjectID: String?
    public var filter: SidebarActivityFilter = .needsYou
    public var query = ""
    public var rememberedWorktrees: [String: String] = [:]
    public var scrollAnchors: [String: String] = [:]
    public var compactShowsProjects = true
    public var railCollapsed: Bool { didSet { defaults.set(railCollapsed, forKey: prefix + ".collapsed") } }
    public var railExpandedWidth: Double {
        didSet { defaults.set(railExpandedWidth, forKey: prefix + ".railWidth") }
    }
    public var railWidth: Double {
        SidebarLayoutPolicy.railWidth(collapsed: railCollapsed, expandedWidth: railExpandedWidth)
    }
    public var history: SidebarRecentHistory { attention.history }
    public private(set) var selectedAttentionID: String?
    private struct Opening {
        let item: SidebarActivityItem
        let previousSelection: String?
        var noticeAcknowledged = false
    }
    private let attention: SidebarAttentionStorage
    private var opening: [UUID: Opening] = [:]
    private var selectionOpeningID: UUID?
    private let defaults: UserDefaults
    private let prefix: String
    public init(prefix: String, defaults: UserDefaults = .standard, collapsed: Bool = false,
                sharingAttentionWith: SidebarNavigationState? = nil) {
        self.prefix = prefix; self.defaults = defaults
        railCollapsed = defaults.object(forKey: prefix + ".collapsed") == nil ? collapsed : defaults.bool(forKey: prefix + ".collapsed")
        railExpandedWidth = SidebarLayoutPolicy.clampedRailWidth(
            (defaults.object(forKey: prefix + ".railWidth") as? Double) ?? 196)
        attention = sharingAttentionWith?.attention ?? SidebarAttentionStorage(prefix: prefix, defaults: defaults)
    }
    public func opened(_ item: SidebarActivityItem) {
        guard !attention.workspace.isDismissed(item) else { return }
        updateAttentionItems([item])
        attention.history.open(item)
        attention.persistHistory()
    }
    public func beginOpening(_ item: SidebarActivityItem) -> UUID {
        let id = UUID()
        opening[id] = Opening(item: item, previousSelection: selectedAttentionID)
        selectedAttentionID = item.id
        selectionOpeningID = id
        return id
    }
    public func finishOpening(_ id: UUID, succeeded: Bool, navigateToProject: Bool = false) {
        guard let visit = opening.removeValue(forKey: id) else { return }
        let isCurrentSelection = selectionOpeningID == id
        if succeeded {
            if !visit.noticeAcknowledged { opened(visit.item) }
            if isCurrentSelection {
                rememberedWorktrees[visit.item.projectID] = visit.item.worktreeID
                selectedProjectID = visit.item.projectID
                if navigateToProject { showProject(visit.item.projectID) }
                else {
                    selectionOpeningID = nil
                    if visit.noticeAcknowledged { selectedAttentionID = nil }
                }
            }
        } else if isCurrentSelection {
            selectedAttentionID = visit.previousSelection
            selectionOpeningID = nil
        }
    }
    public var contextVersion: UUID { attention.contextVersion }

    /// Keep lazily drawn rows on the same attention snapshot as their counts.
    public func contextBuilder() -> (WorktreePanes) -> SidebarWorktreeContext {
        let reports = attention.retainedReportIndex
        let workspace = attention.workspace
        let history = attention.history
        return { row in
            SidebarWorktreeContext(worktree: row, retained: reports.reports(for: row)) { item in
                workspace.isDismissed(item) || (item.occurrence?.source != .agentStop
                    && history.entries.contains { $0.id == item.id && $0.item.occurrence == item.occurrence })
            }
        }
    }

    public func worktreeContext(_ worktree: WorktreePanes) -> SidebarWorktreeContext {
        contextBuilder()(worktree)
    }

    public func hasViewed(_ item: SidebarActivityItem) -> Bool {
        attention.workspace.isDismissed(item) || history.entries.contains { $0.id == item.id && $0.item.occurrence == item.occurrence }
    }
    public func isSelectedAttention(_ item: SidebarActivityItem) -> Bool {
        guard let selectedAttentionID else { return false }
        if item.id == selectedAttentionID { return true }
        return attention.workspace.items.first { $0.id == selectedAttentionID }?.worktreeIdentity == item.worktreeIdentity
    }
    public func resetSelection() {
        selectedAttentionID = nil
        selectionOpeningID = nil
        query = ""
    }
    public func showProject(_ id: String) {
        resetSelection()
        selectedProjectID = id
        compactShowsProjects = false
    }
    public func attentionItems(live: [SidebarActivityItem], projects: [SidebarProject]) -> [SidebarActivityItem] {
        var current = attention.workspace
        current.merge(opening.values.filter { !$0.noticeAcknowledged }.map(\.item))
        current.merge(live)
        var rows = current.items
        if filter != .needsYou {
            let retainedIDs = Set(rows.map(\.id))
            rows += SidebarActivityFilter.all.apply(to: live).filter {
                !retainedIDs.contains($0.id) && !current.isDismissed($0)
            }
        }
        if filter == .running {
            let runningWorktrees = Set(live.filter(\.isBusy).map(\.worktreeIdentity))
            rows = rows.filter { $0.isBusy && runningWorktrees.contains($0.worktreeIdentity) }
        }
        rows = SidebarAttentionWorkspace.newestFirst(SidebarAttentionWorkspace.cards(from: rows))
        // Search filters the newest-first order without re-ranking matches.
        let matching = Set(SidebarActivityFilter.all.apply(to: rows, query: query).map(\.id))
        // Mobile shares navigation storage across hosts. Keep other hosts' cards
        // stored without offering routes through the currently connected host.
        let projectIDs = Set(projects.map(\.id))
        return rows.filter { matching.contains($0.id) && projectIDs.contains($0.projectID) }
    }
    public func updateAttentionItems(_ live: [SidebarActivityItem]) {
        attention.retainReports(live)
        var next = attention.workspace
        next.merge(live)
        attention.storeWorkspace(next)
    }

    public func beginOpeningWorktreeRequest(_ item: SidebarActivityItem, projects: [SidebarProject],
                                            items: [SidebarActivityItem]) -> UUID {
        updateAttentionItems(items)
        showProject(item.projectID)
        return beginOpening(item)
    }
    public func reconcile(worktrees: [WorktreePanes], projects: [SidebarProject], authoritativeProjectIDs: Set<String>? = nil) {
        let availableProjectIDs = Set(projects.filter(\.isAvailable).map(\.id))
            .intersection(authoritativeProjectIDs ?? Set(projects.map(\.id)))
        let context = contextBuilder()
        attention.retainReports(worktrees.map { context($0).item }, worktrees: worktrees,
                      authoritativeProjectIDs: availableProjectIDs)
        var cards = attention.workspace
        cards.reconcile(worktrees: worktrees, availableProjectIDs: availableProjectIDs)
        let deletedIDs = Set(attention.workspace.items.map(\.id)).subtracting(cards.items.map(\.id))
        opening = opening.compactMapValues { visit in
            let item = visit.item
            guard !attention.workspace.isDismissed(item) else { return nil }
            guard availableProjectIDs.contains(item.projectID) else { return visit }
            let target = worktrees.first { worktree in
                if item.agentStop != nil && item.id.hasSuffix(":stop") {
                    return SidebarWorktreeContext.matchesRetainedReport(item, worktree: worktree)
                }
                return worktree.path == item.worktreeID && SidebarProjection.projectID(worktree) == item.projectID
            }
            guard let target else { return nil }
            if item.agentStop?.notice != nil, let notices = target.sidebar?.unreadAgentNotices,
               !notices.contains(where: { $0.occurrence == item.occurrence }) {
                var acknowledged = visit
                acknowledged.noticeAcknowledged = true
                return acknowledged
            }
            return visit
        }
        if let selectedAttentionID,
           selectionOpeningID.map({ opening[$0] == nil }) ?? deletedIDs.contains(selectedAttentionID) {
            self.selectedAttentionID = nil
            selectionOpeningID = nil
        }
        attention.storeWorkspace(cards)
        var next = history
        next.reconcile(worktrees: worktrees, availableProjectIDs: availableProjectIDs)
        if next != history { attention.history = next; attention.persistHistory() }
    }
    public func forget(_ id: String) {
        var next = attention.workspace
        let target = next.items.first { $0.id == id }
        let forgotten = next.items.filter { $0.worktreeIdentity == target?.worktreeIdentity }.map(\.id)
        next.dismiss(id)
        attention.storeWorkspace(next)
        for forgottenID in forgotten { attention.history.remove(forgottenID) }
        attention.persistHistory()
    }
    public func dismissRequest(in context: SidebarWorktreeContext) {
        updateAttentionItems(context.pending)
        var next = attention.workspace
        for item in context.pending {
            next.dismissOccurrence(item)
        }
        if context.hasUnseenStop { next.dismissFinishedTurn(context.item) }
        attention.storeWorkspace(next)
    }
}

@Observable @MainActor
private final class SidebarAttentionStorage {
    private(set) var contextVersion = UUID()
    var history: SidebarRecentHistory { didSet { contextVersion = UUID() } }
    private(set) var workspace: SidebarAttentionWorkspace
    private var retainedReports: [SidebarActivityItem] = []
    private(set) var retainedReportIndex = SidebarRetainedReportIndex()

    private let prefix: String
    private let defaults: UserDefaults

    init(prefix: String, defaults: UserDefaults) {
        self.prefix = prefix
        self.defaults = defaults
        history = defaults.data(forKey: prefix + ".recent").flatMap { try? JSONDecoder().decode(SidebarRecentHistory.self, from: $0) } ?? .init()
        workspace = defaults.data(forKey: prefix + ".attentionWorkspace").flatMap {
            try? JSONDecoder().decode(SidebarAttentionWorkspace.self, from: $0)
        } ?? .init()
        if defaults.data(forKey: prefix + ".attentionWorkspace") == nil {
            workspace.merge(history.entries.map(\.item))
        }
        retainedReports = defaults.data(forKey: prefix + ".worktreeReports").flatMap {
            try? JSONDecoder().decode([SidebarActivityItem].self, from: $0)
        } ?? workspace.items.filter { $0.agentStop != nil }
        let retainedCount = retainedReports.count
        retainedReports.removeAll { $0.agentStop?.notice != nil && !$0.id.hasSuffix(":stop") }
        if retainedReports.count != retainedCount {
            defaults.set(try? JSONEncoder().encode(retainedReports), forKey: prefix + ".worktreeReports")
        }
        rebuildRetainedReportIndex()
    }

    func storeWorkspace(_ next: SidebarAttentionWorkspace) {
        guard next != workspace else { return }
        workspace = next
        rebuildRetainedReportIndex()
        defaults.set(try? JSONEncoder().encode(next), forKey: prefix + ".attentionWorkspace")
    }

    func retainReports(_ items: [SidebarActivityItem], worktrees: [WorktreePanes]? = nil,
                               authoritativeProjectIDs: Set<String> = []) {
        var next = retainedReports
        var indexByID: [String: Int] = [:]
        indexByID.reserveCapacity(next.count)
        for (index, item) in next.enumerated() where indexByID[item.id] == nil {
            indexByID[item.id] = index
        }
        for item in items where item.agentStop != nil && (item.agentStop?.notice == nil || item.id.hasSuffix(":stop")) {
            if let index = indexByID[item.id] {
                if item.agentStop!.timestamp >= (next[index].agentStop?.timestamp ?? -.infinity) { next[index] = item }
            } else {
                indexByID[item.id] = next.count
                next.append(item)
            }
        }
        if let worktrees, !next.isEmpty, !authoritativeProjectIDs.isEmpty {
            var stopIDs: Set<String> = []
            stopIDs.reserveCapacity(worktrees.count)
            var fallbackPathsByProject: [String: Set<String>] = [:]
            for worktree in worktrees {
                if let id = worktree.sidebar?.id {
                    stopIDs.insert(id + ":stop")
                } else {
                    fallbackPathsByProject[SidebarProjection.projectID(worktree), default: []].insert(worktree.path)
                }
            }
            next.removeAll { item in
                guard authoritativeProjectIDs.contains(item.projectID) else { return false }
                if stopIDs.contains(item.id) { return false }
                return fallbackPathsByProject[item.projectID]?.contains(item.worktreeID) != true
            }
        }
        guard next != retainedReports else { return }
        retainedReports = next
        rebuildRetainedReportIndex()
        defaults.set(try? JSONEncoder().encode(next), forKey: prefix + ".worktreeReports")
    }

    func persistHistory() {
        defaults.set(try? JSONEncoder().encode(history), forKey: prefix + ".recent")
    }

    private func rebuildRetainedReportIndex() {
        contextVersion = UUID()
        retainedReportIndex = SidebarRetainedReportIndex(sources: [workspace.items, retainedReports])
    }
}
