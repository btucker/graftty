import Foundation
import GrafttyProtocol

/// A report is retained context; only live occurrences can request attention.
public struct SidebarWorktreeContext: Equatable {
    public let worktree: WorktreePanes
    public let item: SidebarActivityItem
    /// Requests and notifications that currently belong in Needs you.
    public let pending: [SidebarActivityItem]
    /// Results stay available for review even while their agent works again.
    let unreadNotices: [SidebarActivityItem]
    public let question: String?
    public let questionPaneID: String?
    /// The pending request `question` comes from, so opening it lands on the asking pane.
    public let questionItem: SidebarActivityItem?
    /// The agent's catch-up for `question`, when it stopped with one.
    public let questionCatchUp: String?
    /// The choices the agent offered for `question`; empty unless it stopped with them.
    public let questionOptions: [AttentionRecap.Option]
    /// The files the agent named for `question`; empty unless it stopped with them.
    public let questionFiles: [String]
    /// The preview collection its host linked to `question`; nil from older hosts.
    public let questionPreviewID: UUID?
    /// The request an answer targets, so the host can refuse a stale one.
    public var questionOccurrence: SidebarAttentionOccurrence? { question == nil ? nil : questionItem?.occurrence }
    /// True when `question` came from a stopped turn, so the agent is at its
    /// own input; false for a harness prompt such as a permission request.
    public var questionIsStoppedTurn: Bool { questionItem?.agentStop != nil }
    /// The session of the pane whose agent last stopped, where its transcript scrolls.
    public let agentPaneID: String?
    public let isRunning: Bool
    /// A finished turn the person hasn't opened or dismissed, while nothing runs.
    public let hasUnseenStop: Bool
    public let brief: WorktreeBrief?

    /// An unread stop overrides lagging liveness in its own pane.
    var workingPanes: [PaneLayoutNode.Leaf] {
        Self.workingPanes(in: worktree, hasUnseenStop: hasUnseenStop)
    }

    private static func workingPanes(in worktree: WorktreePanes, hasUnseenStop: Bool) -> [PaneLayoutNode.Leaf] {
        let busy = (worktree.layout?.leaves ?? []).filter(\.isBusy)
        guard hasUnseenStop else { return busy }
        guard let stoppedSlot = worktree.sidebar?.unseenAgentStop?.paneSlotID,
              let slots = worktree.sidebar?.paneIDs else { return [] }
        return busy.filter { slots[$0.sessionName].map { $0 != stoppedSlot } ?? false }
    }

    /// A retained report can outlive its pane, such as after closing a reviewer tab.
    public var transcriptPaneID: String? {
        if let agentPaneID { return agentPaneID }
        let active = agentPanes(withStatus: [.running, .waiting])
        return active.count == 1 ? active.first : nil
    }

    /// Unread results no card can show: their pane is gone or was never an agent's (CONTEXT-104).
    public func notices(outside cardSessions: Set<String>) -> [SidebarActivityItem] {
        unreadNotices.filter { item in
            guard let route = SidebarProjection.attentionPaneRoute(for: item, in: worktree) else { return true }
            return !cardSessions.contains(route)
        }
    }

    /// Resolve the notice's pane slot the same way as a question's (LAYOUT-2.271).
    public func notices(session: String) -> [SidebarActivityItem] {
        unreadNotices.filter { SidebarProjection.attentionPaneRoute(for: $0, in: worktree) == session }
    }

    /// Rails belong to the displayed terminals, even when another tab last reported.
    /// The Mac gutter narrows its terminal, so a pane keeps its rail from launch until
    /// cleanup rather than resizing a live provider when it reports in or finishes.
    public var scrollbackPaneIDs: Set<String> {
        var panes = agentPanes(withStatus: [.starting, .running, .waiting, .awaitingCleanup])
        if let agentPaneID { panes.insert(agentPaneID) }
        return panes
    }

    private func agentPanes(withStatus statuses: Set<AgentAssignmentStatus>) -> Set<String> {
        guard worktree.state == .running, let agents = worktree.agents, let layout = worktree.layout else { return [] }
        let panes = Set(layout.leaves.map(\.sessionName))
        return Set(agents.compactMap { agent -> String? in
            guard statuses.contains(agent.recordedStatus), agent.processObservation != .exited,
                  let session = agent.sessionName, panes.contains(session) else { return nil }
            return session
        })
    }

    public init(worktree: WorktreePanes, retained: [SidebarActivityItem] = [],
                isViewed: (SidebarActivityItem) -> Bool = { _ in false }) {
        self.worktree = worktree
        let projectID = SidebarProjection.projectID(worktree)
        let stableID = worktree.sidebar?.id ?? "\(projectID):\(worktree.path)"
        let live = SidebarProjection.activity([worktree])
        let saved = retained.filter { Self.matchesRetainedReport($0, worktree: worktree) }
        let stop = ([worktree.sidebar?.unseenAgentStop, worktree.sidebar?.lastAgentStop].compactMap { $0 }
            + saved.compactMap(\.agentStop)).max { $0.timestamp < $1.timestamp }
        self.brief = worktree.sidebar?.brief ?? stop.flatMap { stop in
            stop.recap.flatMap { recap in
                recap.contextUpdate == nil ? WorktreeBrief(recap: recap, at: stop.stoppedAt) : nil
            }
        }
        var target = live.first ?? SidebarActivityItem(id: stableID, projectID: projectID,
            worktreeID: worktree.path, paneID: nil, projectName: worktree.repoDisplayName,
            worktreeName: worktree.displayName, title: worktree.displayName, occurrence: nil, isBusy: false)
        if let stop {
            target = SidebarActivityItem(id: stableID + ":stop", projectID: projectID,
                worktreeID: worktree.path, paneID: nil, projectName: worktree.repoDisplayName,
                worktreeName: worktree.displayName, title: stop.title, occurrence: stop.occurrence,
                isBusy: false, agentStop: stop)
        }
        target.branchName = worktree.displayBranch
        target.worktreeEmoji = worktree.effectiveEmoji
        target.isMainCheckout = worktree.isMainCheckout
        target.prBadge = worktree.prBadge
        let route = SidebarProjection.attentionPaneRoute(for: target, in: worktree)
        self.agentPaneID = route
        let progress = worktree.sidebar?.agentProgressTimes
        let resumed = stop?.hasResumed(in: progress) ?? false
        // A live stopped turn takes precedence over lagging pane liveness.
        // Provider progress is the authoritative signal that it resumed.
        let hasCurrentStop = stop != nil && worktree.sidebar?.unseenAgentStop?.occurrence == target.occurrence
        let busy = worktree.state == .running
            && (resumed || (!hasCurrentStop && worktree.layout?.leaves.first(where: { $0.sessionName == route })?.isBusy == true))
        target.isBusy = busy
        self.item = target
        self.isRunning = busy
        let unseen = worktree.sidebar?.unseenAgentStop
        let hasStop = unseen != nil && !busy && !(hasCurrentStop && isViewed(target))
        lazy var working = worktree.state == .running && !Self.workingPanes(in: worktree, hasUnseenStop: hasStop).isEmpty

        // A closed pane can leave both a notice and a separate routine stop.
        // A missing route alone is inconclusive while sessions reconnect.
        func deferClosedPaneResult(_ stop: SidebarAgentStop?) -> Bool {
            guard let slot = stop?.paneSlotID, stop?.question == nil,
                  let slots = worktree.sidebar?.paneSlotIDs, !slots.contains(slot),
                  worktree.sidebar?.paneIDs?.values.contains(slot) == false else { return false }
            return working
        }

        self.hasUnseenStop = hasStop && !deferClosedPaneResult(unseen)
        self.unreadNotices = live.filter { $0.agentStop?.notice != nil }
        self.pending = live.filter { candidate in
            let candidateResumed = candidate.agentStop?.hasResumed(in: progress) ?? false
            if candidate.agentStop?.notice != nil {
                if deferClosedPaneResult(candidate.agentStop) { return false }
                // Progress can outlive a turn, and pane liveness can lag a stop.
                // Require both signals from the reporting agent before hiding its notice.
                guard candidateResumed, worktree.state == .running,
                      stop?.providerSessionKey != candidate.agentStop?.providerSessionKey || resumed,
                      let pane = SidebarProjection.attentionPaneRoute(for: candidate, in: worktree) else { return true }
                return !live.contains { $0.paneID == pane && $0.isBusy }
            }
            let superseded = candidate.agentStop.map { request in
                request.timestamp < (stop?.timestamp ?? -.infinity)
                    && (request.providerSessionKey == stop?.providerSessionKey || request.providerSessionKey == nil || stop?.providerSessionKey == nil)
            } ?? false
            return candidate.needsAttention && !candidate.isBusy && !isViewed(candidate) && !candidateResumed && !superseded
        }
        let stopRequest = pending.first { $0.agentStop?.question != nil }
        let stoppedQuestion = stopRequest?.agentStop?.question
        let providerRequest = pending.first { $0.agentStop == nil && $0.occurrence?.source == .agentStop }
        self.question = stoppedQuestion ?? providerRequest?.occurrence?.text
        self.questionPaneID = stoppedQuestion != nil
            ? stopRequest.flatMap { SidebarProjection.attentionPaneRoute(for: $0, in: worktree) }
            : providerRequest?.paneID
        self.questionItem = stoppedQuestion != nil ? stopRequest : providerRequest
        self.questionCatchUp = stopRequest?.agentStop?.recap?.catchUp
        self.questionOptions = stopRequest?.agentStop?.recap?.options ?? []
        self.questionFiles = stopRequest?.agentStop?.recap?.files ?? []
        self.questionPreviewID = stopRequest?.agentStop?.questionPreviewID
    }

    private init(
        worktree: WorktreePanes,
        item: SidebarActivityItem,
        pending: [SidebarActivityItem],
        unreadNotices: [SidebarActivityItem],
        question: String?,
        questionPaneID: String?,
        questionItem: SidebarActivityItem?,
        questionCatchUp: String?,
        questionOptions: [AttentionRecap.Option],
        questionFiles: [String],
        questionPreviewID: UUID?,
        agentPaneID: String?,
        isRunning: Bool,
        hasUnseenStop: Bool,
        brief: WorktreeBrief?
    ) {
        self.worktree = worktree
        self.item = item
        self.pending = pending
        self.unreadNotices = unreadNotices
        self.question = question
        self.questionPaneID = questionPaneID
        self.questionItem = questionItem
        self.questionCatchUp = questionCatchUp
        self.questionOptions = questionOptions
        self.questionFiles = questionFiles
        self.questionPreviewID = questionPreviewID
        self.agentPaneID = agentPaneID
        self.isRunning = isRunning
        self.hasUnseenStop = hasUnseenStop
        self.brief = brief
    }

    /// Returns a copy carrying a cold-detail-hydrated `WorktreePanes` row
    /// while preserving retained reports, dismissal state, and routed pane IDs.
    public func replacingWorktree(_ hydrated: WorktreePanes) -> SidebarWorktreeContext {
        guard hydrated != worktree else { return self }
        return SidebarWorktreeContext(
            worktree: hydrated,
            item: item,
            pending: pending,
            unreadNotices: unreadNotices,
            question: question,
            questionPaneID: questionPaneID,
            questionItem: questionItem,
            questionCatchUp: questionCatchUp,
            questionOptions: questionOptions,
            questionFiles: questionFiles,
            questionPreviewID: questionPreviewID,
            agentPaneID: agentPaneID,
            isRunning: isRunning,
            hasUnseenStop: hasUnseenStop,
            brief: hydrated.sidebar?.brief ?? brief
        )
    }

    /// The sidebar and workspace tabs derive input state from the same live requests.
    public func needsInput(session: String) -> Bool {
        worktree.sidebar?.hasCoveredPrompt(session: session) == true ||
        (question != nil && questionPaneID == session) || pending.contains {
            $0.paneID == session && $0.agentStop == nil && $0.occurrence?.source == .agentStop
        }
    }

    /// What one agent is asking, when several may ask at once: the worktree's
    /// question when it is this agent's, else this agent's own pending request.
    public func question(session: String) -> String? {
        if question != nil, questionPaneID == session { return question }
        return pending.first { $0.paneID == session && $0.agentStop == nil && $0.occurrence?.source == .agentStop }?.occurrence?.text
    }

    public func matches(query: String) -> Bool {
        let briefFields = brief.map { brief in
            [brief.title, brief.context, brief.completed, brief.next].compactMap { $0 } + brief.decisions
        } ?? []
        if let blocker = worktree.sidebar?.queue?.blocker,
           blocker.reason?.localizedCaseInsensitiveContains(query) == true
            || blocker.checkMessage?.localizedCaseInsensitiveContains(query) == true { return true }
        return SidebarInteractionPolicy.matches(worktree, query: query)
            || !SidebarActivityFilter.all.apply(to: [item] + pending, query: query).isEmpty
            || !SidebarActivityFilter.all.apply(to: unreadNotices, query: query).isEmpty
            || briefFields.joined(separator: " ").localizedCaseInsensitiveContains(query)
    }

    static func matchesRetainedReport(_ item: SidebarActivityItem, worktree: WorktreePanes) -> Bool {
        if let id = worktree.sidebar?.id { return item.id == id + ":stop" }
        return item.projectID == SidebarProjection.projectID(worktree) && item.worktreeID == worktree.path
    }
}

extension SidebarNavigationState {
    /// `isCurrent` tells the current row apart from another host's row at
    /// the same path. When no row there is current, the first row at the
    /// path stands in, so the search still continues past it.
    public func nextPendingWorktree(in worktrees: [WorktreePanes], projectID: String?, after path: String?,
                                    isCurrent: (WorktreePanes) -> Bool = { _ in true }) -> SidebarActivityItem? {
        var seen: Set<String> = []
        let rows = worktrees.filter {
            let project = SidebarProjection.projectID($0)
            let identity = "\(project.utf8.count):\(project)\($0.path)"
            return (projectID == nil || project == projectID) && $0.state.hasOnDiskWorktree && seen.insert(identity).inserted
        }
        guard !rows.isEmpty else { return nil }
        let start = path.flatMap { path in
            rows.firstIndex { $0.path == path && isCurrent($0) } ?? rows.firstIndex { $0.path == path }
        }.map { $0 + 1 } ?? 0
        for offset in 0..<rows.count {
            let context = worktreeContext(rows[(start + offset) % rows.count])
            if let item = context.pending.first { return item }
        }
        return nil
    }
}
