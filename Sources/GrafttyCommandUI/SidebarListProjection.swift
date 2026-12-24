import GrafttyProtocol

/// Keeps only the current input snapshot. SwiftUI can read it repeatedly without
/// publishing changes to the view that owns it.
@MainActor
public final class SidebarProjectionCache<Input: Equatable, Output> {
    private var cached: (input: Input, output: Output)?

    public init() {}

    public func value(for input: Input, build: () -> Output) -> Output {
        value(for: input) { _ in build() }
    }

    /// Rebuilds on cache miss while handing the previous output to `build` so
    /// incremental projections can carry forward unchanged per-row state.
    public func value(for input: Input, build: (_ previous: Output?) -> Output) -> Output {
        if let cached, cached.input == input {
            // Equal arrays can have different storage. Keep the caller's latest
            // buffers so the next equality check can take the identity fast path.
            self.cached = (input, cached.output)
            return cached.output
        }
        let output = build(cached?.output)
        cached = (input, output)
        return output
    }
}

/// One render snapshot. Project sections are built on demand because a window
/// with a project rail usually displays only one of them.
@MainActor
public final class SidebarListProjection {
    public let merged: SidebarMergedRows
    public let live: [WorktreePanes]
    public let working: [String: Int]
    public private(set) lazy var waiting: [String: Int] = {
        var counts: [String: Int] = [:]
        var seen: Set<String> = []
        seen.reserveCapacity(live.count)
        for row in live where row.sidebarQueue == nil && seen.insert(MergedWorktreeList.identity(row)).inserted {
            guard Self.canWaitForUser(row) else { continue }
            let rowContext = context(for: row)
            guard SidebarRowStatus.resolve(context: rowContext, worktree: row, isCached: false).waitsForUser else { continue }
            counts[SidebarProjection.projectID(row), default: 0] += 1
        }
        return merged.rekeyed(counts)
    }()
    private let placementRow: (WorktreePanes) -> WorktreePanes
    private let buildContext: (WorktreePanes) -> SidebarWorktreeContext
    private let previousContexts: [String: [SidebarWorktreeContext]]
    private var contexts: [String: [SidebarWorktreeContext]] = [:]
    private var ordered: [String: (pinned: [MergedWorktreeRow], temporary: [MergedWorktreeRow])] = [:]
    private var activity: [String?: (hold: WorktreeActivitySections.Hold?, sections: WorktreeActivitySections)] = [:]

    public init(merged: SidebarMergedRows, live: [WorktreePanes], activityItems: [SidebarActivityItem]? = nil,
                placementRow: @escaping (WorktreePanes) -> WorktreePanes = { $0 },
                reusing previous: SidebarListProjection? = nil,
                context: @escaping (WorktreePanes) -> SidebarWorktreeContext) {
        self.merged = merged
        self.live = live
        let rawWorking = activityItems.map { SidebarActivityCounts(items: $0).workingByProject }
            ?? Self.workingByProject(in: live)
        working = merged.rekeyed(rawWorking)
        self.placementRow = placementRow
        self.previousContexts = previous?.contexts ?? [:]
        buildContext = context
    }

    public func context(for row: WorktreePanes) -> SidebarWorktreeContext {
        // A raw row and its promoted route share an identity, but their pane
        // sessions differ. A pending mobile creation can also mask a live row.
        let id = MergedWorktreeList.identity(row)
        if let context = contexts[id]?.first(where: { $0.worktree == row }) { return context }
        if let reused = previousContexts[id]?.first(where: { $0.worktree == row }) {
            contexts[id, default: []].append(reused)
            return reused
        }
        let context = buildContext(row)
        contexts[id, default: []].append(context)
        return context
    }

    public func orderedRows(for projectID: String) -> (pinned: [MergedWorktreeRow], temporary: [MergedWorktreeRow]) {
        if let rows = ordered[projectID] { return rows }
        let rows = merged.sections(for: projectID)
        ordered[projectID] = rows
        return rows
    }

    public func sections(projectID: String? = nil, holding hold: WorktreeActivitySections.Hold? = nil) -> WorktreeActivitySections {
        if let cached = activity[projectID], cached.hold == hold { return cached.sections }
        let parts: (pinned: [MergedWorktreeRow], temporary: [MergedWorktreeRow])
        if let projectID {
            parts = orderedRows(for: projectID)
        } else {
            let projects = merged.projects.map { orderedRows(for: $0.id) }
            parts = (projects.flatMap(\.pinned), projects.flatMap(\.temporary))
        }
        let sections = WorktreeActivitySections.make(pinned: parts.pinned, temporary: parts.temporary,
            context: { context(for: placementRow($0)) }, holding: hold)
        activity[projectID] = (hold, sections)
        return sections
    }

    /// True only when a row has a live signal that can resolve to a waiting
    /// status (`question` or `notification`). Rows without unseen stops, unread
    /// notices, worktree attention, or pane attention cannot wait for the user,
    /// so `waiting` skips building their `SidebarWorktreeContext` (PERF-1.86).
    nonisolated static func canWaitForUser(_ row: WorktreePanes) -> Bool {
        if let cloud = row.cloud { return SidebarRowStatus.cloudAgent(cloud, isCached: false).waitsForUser }
        if row.sidebar?.unseenAgentStop != nil { return true }
        if let notices = row.sidebar?.unreadAgentNotices, !notices.isEmpty { return true }
        if row.attention != nil { return true }
        if let layout = row.layout, hasLeafAttention(layout) { return true }
        return false
    }

    private nonisolated static func hasLeafAttention(_ node: PaneLayoutNode) -> Bool {
        switch node {
        case let .leaf(_, _, attentionText, _, _, _):
            return attentionText != nil
        case let .split(_, _, left, right):
            return hasLeafAttention(left) || hasLeafAttention(right)
        }
    }

    /// Computes busy-pane counts directly from pane layouts without allocating
    /// full `SidebarActivityItem` arrays across all worktrees (PERF-1.86).
    private static func workingByProject(in rows: [WorktreePanes]) -> [String: Int] {
        var counts: [String: Int] = [:]
        var seen: Set<String> = []
        for wt in rows where wt.sidebarQueue == nil {
            if let cloud = wt.cloud {
                if seen.insert(MergedWorktreeList.identity(wt)).inserted, SidebarRowStatus.cloudAgent(cloud, isCached: false).isWorking {
                    counts[SidebarProjection.projectID(wt), default: 0] += 1
                }
                continue
            }
            guard let layout = wt.layout else { continue }
            var projectID: String?
            var stable: String?
            let paneIDs = wt.sidebar?.paneIDs
            func visit(_ node: PaneLayoutNode) {
                switch node {
                case let .leaf(sessionName, _, attentionText, isBusy, _, _):
                    guard isBusy || attentionText != nil else { return }
                    let resolvedProjectID = projectID ?? {
                        let id = SidebarProjection.projectID(wt)
                        projectID = id
                        return id
                    }()
                    let resolvedStable = stable ?? {
                        let id = wt.sidebar?.id ?? "\(resolvedProjectID):\(wt.path)"
                        stable = id
                        return id
                    }()
                    let itemID = "\(resolvedStable):\(paneIDs?[sessionName] ?? sessionName)"
                    guard seen.insert(itemID).inserted else { return }
                    if isBusy { counts[resolvedProjectID, default: 0] += 1 }
                case let .split(_, _, left, right):
                    visit(left)
                    visit(right)
                }
            }
            visit(layout)
        }
        return counts
    }
}
