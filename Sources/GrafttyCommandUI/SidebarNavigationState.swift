import Foundation
import Observation
import GrafttyProtocol
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

@Observable @MainActor
public final class SidebarNavigationState {
    public var selectedProjectID: String?
    public var filter: SidebarActivityFilter = .needsYou
    public var query = ""
    public var rememberedWorktrees: [String: String] = [:]
    public var scrollAnchors: [String: String] = [:]
    /// `MergedWorktreeRow.id`s, newest first. Every window of the app shares them.
    public var recentlyOpenedRowIDs: [String] {
        defaults.stringArray(forKey: prefix + ".recentlyOpenedRows") ?? []
    }
    static let recentlyOpenedLimit = 200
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
                sharingAttentionWith: SidebarNavigationState? = nil,
                persistenceDebounce: Duration? = nil) {
        self.prefix = prefix; self.defaults = defaults
        railCollapsed = defaults.object(forKey: prefix + ".collapsed") == nil ? collapsed : defaults.bool(forKey: prefix + ".collapsed")
        railExpandedWidth = SidebarLayoutPolicy.clampedRailWidth(
            (defaults.object(forKey: prefix + ".railWidth") as? Double) ?? 196)
        let resolvedDebounce = persistenceDebounce
            ?? (defaults === UserDefaults.standard ? .milliseconds(300) : .zero)
        attention = sharingAttentionWith?.attention
            ?? SidebarAttentionStorage(prefix: prefix, defaults: defaults, persistenceDebounce: resolvedDebounce)
    }
    public func flushPersistence() {
        attention.flushPersistence()
    }
    public func recordOpened(_ rowID: String) {
        let previous = recentlyOpenedRowIDs
        guard previous.first != rowID else { return }
        defaults.set(Array(([rowID] + previous.filter { $0 != rowID }).prefix(Self.recentlyOpenedLimit)),
                     forKey: prefix + ".recentlyOpenedRows")
    }
    public func opened(_ item: SidebarActivityItem) {
        guard !attention.workspace.isDismissed(item) else { return }
        updateAttentionItems([item])
        attention.openHistory(item)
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
        let snapshot = attention.contextSnapshot()
        let reports = snapshot.reports
        let workspace = snapshot.workspace
        let history = snapshot.history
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
        let stopItems = Self.stopItemsForRetention(worktrees: worktrees, reports: attention.retainedReportIndex)
        attention.retainReports(stopItems, worktrees: worktrees,
                      authoritativeProjectIDs: availableProjectIDs)
        var cards = attention.workspace
        cards.reconcile(worktrees: worktrees, availableProjectIDs: availableProjectIDs)
        if !opening.isEmpty || selectedAttentionID != nil {
            let deletedIDs = Set(attention.workspace.items.map(\.id)).subtracting(cards.items.map(\.id))
            if !opening.isEmpty {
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
            }
            if let selectedAttentionID,
               selectionOpeningID.map({ opening[$0] == nil }) ?? deletedIDs.contains(selectedAttentionID) {
                self.selectedAttentionID = nil
                selectionOpeningID = nil
            }
        }
        attention.storeWorkspace(cards)
        var next = history
        next.reconcile(worktrees: worktrees, availableProjectIDs: availableProjectIDs)
        attention.updateHistory(next)
    }

    /// Builds only the `:stop` activity items needed by `retainReports` without
    /// running a full `SidebarWorktreeContext` / `SidebarProjection.activity` pass
    /// per worktree.
    private static func stopItemsForRetention(
        worktrees: [WorktreePanes],
        reports: SidebarRetainedReportIndex
    ) -> [SidebarActivityItem] {
        var result: [SidebarActivityItem] = []
        for worktree in worktrees {
            let unseen = worktree.sidebar?.unseenAgentStop
            let last = worktree.sidebar?.lastAgentStop
            let saved = reports.reports(for: worktree)
            if unseen == nil && last == nil && saved.isEmpty { continue }
            var newest: SidebarAgentStop? = unseen
            if let last, newest == nil || last.timestamp > newest!.timestamp {
                newest = last
            }
            for item in saved {
                guard let candidate = item.agentStop else { continue }
                if newest == nil || candidate.timestamp > newest!.timestamp {
                    newest = candidate
                }
            }
            guard let stop = newest else { continue }
            let projectID = SidebarProjection.projectID(worktree)
            let stableID = worktree.sidebar?.id ?? "\(projectID):\(worktree.path)"
            var target = SidebarActivityItem(
                id: stableID + ":stop",
                projectID: projectID,
                worktreeID: worktree.path,
                paneID: nil,
                projectName: worktree.repoDisplayName,
                worktreeName: worktree.displayName,
                title: stop.title,
                occurrence: stop.occurrence,
                isBusy: false,
                agentStop: stop
            )
            target.branchName = worktree.displayBranch
            target.worktreeEmoji = worktree.effectiveEmoji
            target.isMainCheckout = worktree.isMainCheckout
            target.prBadge = worktree.prBadge
            let route = SidebarProjection.attentionPaneRoute(for: target, in: worktree)
            let resumed = stop.hasResumed(in: worktree.sidebar?.agentProgressTimes)
            let hasCurrentStop = worktree.sidebar?.unseenAgentStop?.occurrence == target.occurrence
            target.isBusy = worktree.state == .running
                && (resumed || (!hasCurrentStop && worktree.layout?.leaves.first(where: { $0.sessionName == route })?.isBusy == true))
            result.append(target)
        }
        return result
    }

    public func forget(_ id: String) {
        var next = attention.workspace
        let target = next.items.first { $0.id == id }
        let forgotten = next.items.filter { $0.worktreeIdentity == target?.worktreeIdentity }.map(\.id)
        next.dismiss(id)
        attention.storeWorkspace(next)
        attention.removeHistory(forgotten)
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

private final class NotificationObserverToken: @unchecked Sendable {
    private let token: any NSObjectProtocol
    init(token: any NSObjectProtocol) { self.token = token }
    deinit { NotificationCenter.default.removeObserver(token) }
}

@Observable @MainActor
final class SidebarAttentionStorage {
    private enum PersistenceKind: CaseIterable {
        case workspace, reports, history
    }

    private(set) var contextVersion = UUID()
    private(set) var history: SidebarRecentHistory
    private(set) var workspace: SidebarAttentionWorkspace
    private var retainedReports: [SidebarActivityItem] = []
    private(set) var retainedReportIndex = SidebarRetainedReportIndex()

    private struct BackgroundPersistRequest: Sendable {
        let workspace: (SidebarAttentionWorkspace, UInt64)?
        let reports: ([SidebarActivityItem], UInt64)?
        let history: (SidebarRecentHistory, UInt64)?
    }

    private struct BackgroundPersistResult: Sendable {
        let workspace: (Data?, UInt64)?
        let reports: (Data?, UInt64)?
        let history: (Data?, UInt64)?
    }

    private let prefix: String
    private let defaults: UserDefaults
    private let persistenceDebounce: Duration
    private let encodeBatch: @Sendable (BackgroundPersistRequest) -> BackgroundPersistResult
    private var dirtyKinds: Set<PersistenceKind> = []
    private var persistenceGenerations: [PersistenceKind: UInt64] = [:]
    private var persistedGenerations: [PersistenceKind: UInt64] = [:]
    private var debounceToken: UInt64 = 0
    private var debounceTask: Task<Void, Never>?
    private var backgroundPersistInFlight = false
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private var terminationObserver: NotificationObserverToken?

    convenience init(prefix: String, defaults: UserDefaults, persistenceDebounce: Duration) {
        self.init(prefix: prefix, defaults: defaults, persistenceDebounce: persistenceDebounce, encodeHook: nil)
    }

    init(
        prefix: String,
        defaults: UserDefaults,
        persistenceDebounce: Duration,
        encodeHook: (@Sendable () -> Void)? = nil
    ) {
        self.prefix = prefix
        self.defaults = defaults
        self.persistenceDebounce = persistenceDebounce
        self.encodeBatch = { request in
            encodeHook?()
            return BackgroundPersistResult(
                workspace: request.workspace.map { (try? JSONEncoder.shared.encode($0.0), $0.1) },
                reports: request.reports.map { (try? JSONEncoder.shared.encode($0.0), $0.1) },
                history: request.history.map { (try? JSONEncoder.shared.encode($0.0), $0.1) }
            )
        }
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
        if persistenceDebounce > .zero {
            #if os(macOS)
            let token = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.flushPersistence() }
            }
            terminationObserver = NotificationObserverToken(token: token)
            #elseif canImport(UIKit)
            let token = NotificationCenter.default.addObserver(
                forName: UIApplication.willResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.flushPersistence() }
            }
            terminationObserver = NotificationObserverToken(token: token)
            #endif
        }
    }

    func storeWorkspace(_ next: SidebarAttentionWorkspace) {
        guard next != workspace else { return }
        let stopsChanged = !Self.retainedStopsEqual(workspace.items, next.items)
        let dismissalsChanged = !workspace.hasSameDismissals(as: next)
        workspace = next
        if stopsChanged {
            rebuildRetainedReportIndex()
        } else if dismissalsChanged {
            contextVersion = UUID()
        }
        schedulePersist(.workspace)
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
        let stopsChanged = !Self.retainedStopsEqual(retainedReports, next)
        retainedReports = next
        if stopsChanged {
            rebuildRetainedReportIndex()
        }
        schedulePersist(.reports)
    }

    func openHistory(_ item: SidebarActivityItem) {
        var next = history
        next.open(item)
        updateHistory(next)
    }

    func removeHistory(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        var next = history
        for id in ids { next.remove(id) }
        updateHistory(next)
    }

    func updateHistory(_ next: SidebarRecentHistory) {
        guard next != history else { return }
        let viewedChanged = !Self.nonStopViewedEqual(history, next)
        history = next
        if viewedChanged { contextVersion = UUID() }
        schedulePersist(.history)
    }

    func contextSnapshot() -> (reports: SidebarRetainedReportIndex, workspace: SidebarAttentionWorkspace, history: SidebarRecentHistory) {
        _ = contextVersion
        return (_retainedReportIndex, _workspace, _history)
    }

    func flushPersistence() {
        debounceToken &+= 1
        debounceTask?.cancel()
        debounceTask = nil
        dirtyKinds.removeAll()
        for kind in PersistenceKind.allCases where persistedGenerations[kind, default: 0] != persistenceGenerations[kind, default: 0] {
            let nextGen = persistenceGenerations[kind, default: 0] &+ 1
            persistenceGenerations[kind] = nextGen
            persistSynchronously(kind)
            persistedGenerations[kind] = nextGen
        }
        resumeIdleWaitersIfIdle()
    }

    private func schedulePersist(_ kind: PersistenceKind) {
        let nextGen = persistenceGenerations[kind, default: 0] &+ 1
        persistenceGenerations[kind] = nextGen
        guard persistenceDebounce > .zero else {
            persistSynchronously(kind)
            persistedGenerations[kind] = nextGen
            return
        }
        dirtyKinds.insert(kind)
        debounceToken &+= 1
        let token = debounceToken
        debounceTask?.cancel()
        let delay = persistenceDebounce
        debounceTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.debounceToken == token else { return }
            self.dispatchBackgroundPersist()
        }
    }

    private func dispatchBackgroundPersist() {
        debounceTask = nil
        // Serialize background encodes: if one is already running, keep
        // `dirtyKinds` pending so its completion drains the newest coalesced
        // state in a single trailing pass instead of spawning concurrent tasks.
        guard !backgroundPersistInFlight else { return }
        let pending = dirtyKinds.filter {
            persistedGenerations[$0, default: 0] != persistenceGenerations[$0, default: 0]
        }
        dirtyKinds.removeAll()
        guard !pending.isEmpty else {
            resumeIdleWaitersIfIdle()
            return
        }

        let request = BackgroundPersistRequest(
            workspace: pending.contains(.workspace) ? (workspace, persistenceGenerations[.workspace, default: 0]) : nil,
            reports: pending.contains(.reports) ? (retainedReports, persistenceGenerations[.reports, default: 0]) : nil,
            history: pending.contains(.history) ? (history, persistenceGenerations[.history, default: 0]) : nil
        )
        backgroundPersistInFlight = true
        let encode = encodeBatch

        Task.detached(priority: .utility) { [weak self] in
            let encoded = encode(request)
            await MainActor.run { [weak self] in
                self?.finishBackgroundPersist(encoded)
            }
        }
    }

    private func finishBackgroundPersist(_ encoded: BackgroundPersistResult) {
        backgroundPersistInFlight = false
        if let (data, gen) = encoded.workspace, persistenceGenerations[.workspace, default: 0] == gen {
            defaults.set(data, forKey: prefix + ".attentionWorkspace")
            persistedGenerations[.workspace] = gen
        }
        if let (data, gen) = encoded.reports, persistenceGenerations[.reports, default: 0] == gen {
            defaults.set(data, forKey: prefix + ".worktreeReports")
            persistedGenerations[.reports] = gen
        }
        if let (data, gen) = encoded.history, persistenceGenerations[.history, default: 0] == gen {
            defaults.set(data, forKey: prefix + ".recent")
            persistedGenerations[.history] = gen
        }
        if !dirtyKinds.isEmpty, debounceTask == nil {
            dispatchBackgroundPersist()
        } else {
            resumeIdleWaitersIfIdle()
        }
    }

    private func resumeIdleWaitersIfIdle() {
        guard !backgroundPersistInFlight, debounceTask == nil, dirtyKinds.isEmpty else { return }
        let waiters = idleWaiters
        idleWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    func waitForBackgroundPersistenceForTesting() async {
        guard backgroundPersistInFlight || debounceTask != nil || !dirtyKinds.isEmpty else { return }
        await withCheckedContinuation { continuation in
            idleWaiters.append(continuation)
        }
    }

    private func persistSynchronously(_ kind: PersistenceKind) {
        switch kind {
        case .workspace:
            defaults.set(try? JSONEncoder.shared.encode(workspace), forKey: prefix + ".attentionWorkspace")
        case .reports:
            defaults.set(try? JSONEncoder.shared.encode(retainedReports), forKey: prefix + ".worktreeReports")
        case .history:
            defaults.set(try? JSONEncoder.shared.encode(history), forKey: prefix + ".recent")
        }
    }

    private func rebuildRetainedReportIndex() {
        contextVersion = UUID()
        retainedReportIndex = SidebarRetainedReportIndex(sources: [workspace.items, retainedReports])
    }

    private static func retainedStopsEqual(_ lhs: [SidebarActivityItem], _ rhs: [SidebarActivityItem]) -> Bool {
        var leftIndex = lhs.startIndex
        var rightIndex = rhs.startIndex
        while true {
            while leftIndex < lhs.endIndex && lhs[leftIndex].agentStop == nil { lhs.formIndex(after: &leftIndex) }
            while rightIndex < rhs.endIndex && rhs[rightIndex].agentStop == nil { rhs.formIndex(after: &rightIndex) }
            if leftIndex == lhs.endIndex && rightIndex == rhs.endIndex { return true }
            guard leftIndex < lhs.endIndex, rightIndex < rhs.endIndex else { return false }
            let left = lhs[leftIndex]
            let right = rhs[rightIndex]
            guard left.id == right.id,
                  left.projectID == right.projectID,
                  left.worktreeID == right.worktreeID,
                  left.agentStop == right.agentStop else { return false }
            lhs.formIndex(after: &leftIndex)
            rhs.formIndex(after: &rightIndex)
        }
    }

    private static func nonStopViewedEqual(_ lhs: SidebarRecentHistory, _ rhs: SidebarRecentHistory) -> Bool {
        var leftIndex = lhs.entries.startIndex
        var rightIndex = rhs.entries.startIndex
        while true {
            while leftIndex < lhs.entries.endIndex && lhs.entries[leftIndex].item.occurrence?.source == .agentStop {
                lhs.entries.formIndex(after: &leftIndex)
            }
            while rightIndex < rhs.entries.endIndex && rhs.entries[rightIndex].item.occurrence?.source == .agentStop {
                rhs.entries.formIndex(after: &rightIndex)
            }
            if leftIndex == lhs.entries.endIndex && rightIndex == rhs.entries.endIndex { return true }
            guard leftIndex < lhs.entries.endIndex, rightIndex < rhs.entries.endIndex else { return false }
            let left = lhs.entries[leftIndex]
            let right = rhs.entries[rightIndex]
            guard left.id == right.id && left.item.occurrence == right.item.occurrence else { return false }
            lhs.entries.formIndex(after: &leftIndex)
            rhs.entries.formIndex(after: &rightIndex)
        }
    }
}
