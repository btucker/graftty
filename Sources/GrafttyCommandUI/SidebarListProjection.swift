import GrafttyProtocol

/// Keeps only the current input snapshot. SwiftUI can read it repeatedly without
/// publishing changes to the view that owns it.
@MainActor
public final class SidebarProjectionCache<Input: Equatable, Output> {
    private var cached: (input: Input, output: Output)?

    public init() {}

    public func value(for input: Input, build: () -> Output) -> Output {
        if let cached, cached.input == input {
            // Equal arrays can have different storage. Keep the caller's latest
            // buffers so the next equality check can take the identity fast path.
            self.cached = (input, cached.output)
            return cached.output
        }
        let output = build()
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
    public private(set) lazy var waiting = merged.rekeyed(SidebarWaitingCounts.byProject(live, context: context))
    private let placementRow: (WorktreePanes) -> WorktreePanes
    private let buildContext: (WorktreePanes) -> SidebarWorktreeContext
    private var contexts: [String: [SidebarWorktreeContext]] = [:]
    private var ordered: [String: (pinned: [MergedWorktreeRow], temporary: [MergedWorktreeRow])] = [:]
    private var activity: [String?: (hold: WorktreeActivitySections.Hold?, sections: WorktreeActivitySections)] = [:]

    public init(merged: SidebarMergedRows, live: [WorktreePanes], activityItems: [SidebarActivityItem]? = nil,
                placementRow: @escaping (WorktreePanes) -> WorktreePanes = { $0 },
                context: @escaping (WorktreePanes) -> SidebarWorktreeContext) {
        self.merged = merged
        self.live = live
        working = merged.rekeyed(SidebarActivityCounts(items: activityItems ?? SidebarProjection.activity(live, activeOnly: true)).workingByProject)
        self.placementRow = placementRow
        buildContext = context
    }

    public func context(for row: WorktreePanes) -> SidebarWorktreeContext {
        // A raw row and its promoted route share an identity, but their pane
        // sessions differ. A pending mobile creation can also mask a live row.
        let id = MergedWorktreeList.identity(row)
        if let context = contexts[id]?.first(where: { $0.worktree == row }) { return context }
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
            context: { context(for: placementRow($0)) }, holding: hold, pullsWaitingPins: projectID == nil)
        activity[projectID] = (hold, sections)
        return sections
    }
}
