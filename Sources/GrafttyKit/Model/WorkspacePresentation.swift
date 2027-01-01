import Foundation
import GrafttyProtocol

public extension WorktreeEntry {
    /// Canvas zoom must never mount a drawer or a hidden tab a second time.
    var canvasTree: SplitTree {
        guard let layout = workspaceLayout else { return splitTree }
        let tree = layout.visibleSplitTree
        return tree.withZoom(splitTree.zoomed.flatMap {
            tree.containsLeaf($0) && (focusedPaneSlotID == nil || focusedPaneSlotID == $0) ? $0 : nil
        })
    }

    func newlyClosedAgent(viewedAgentID: String?, previousAgents: [ManagedAgent]) -> ManagedAgent? {
        guard let viewedAgentID else { return nil }
        return agents.first { agent in
            guard agent.id == viewedAgentID, agent.status == .closed,
                  let previous = previousAgents.first(where: { $0.id == agent.id }) else { return false }
            return previous.status != .closed
        }
    }

    /// Commands target the visible presentation, which may have no live process.
    var presentationPane: PaneSlotID? {
        if let layout = workspaceLayout, let focused = layout.focusedSession,
           layout.visibleSplitTree.containsLeaf(focused) || (layout.drawerVisible && layout.selectedTerminal == focused) {
            return focused
        }
        if let focusedPaneSlotID {
            if let group = workspaceLayout?.group(containing: focusedPaneSlotID) { return group.selected }
            if splitTree.containsLeaf(focusedPaneSlotID) { return focusedPaneSlotID }
        }
        return workspaceLayout?.lastAgent ?? splitTree.allLeaves.first
    }

    /// `presentationPane` can be a shell in the hidden drawer. A command that
    /// ends work must not reach a pane that nobody can see.
    var shownPresentationPane: PaneSlotID? {
        presentationPane.flatMap { workspaceLayout?.isShown($0) == false ? nil : $0 }
    }

    func hasCompletedContent(in slot: PaneSlotID) -> Bool {
        agents.contains { $0.presentationSlotID == slot && ($0.completion != nil || $0.status == .closed) }
    }

    /// The pane's key in this device's `AgentViewState`.
    func agentTab(_ slot: PaneSlotID) -> AgentTabKey {
        AgentTabKey(worktreePath: path, slot: slot)
    }

    /// The pane's agent can show Chat. The drawer shows only terminals, so an
    /// agent started in one of its shells stays there.
    func offersChat(in slot: PaneSlotID) -> Bool {
        workspaceLayout?.terminals.contains(slot) != true
            && agents.contains { $0.presentationSlotID == slot && AgentChatHost.offers($0) }
    }

    /// The tab shows this viewer's Chat in place of its terminal.
    func showsChat(in slot: PaneSlotID, views: AgentViewState) -> Bool {
        views.showsChat(agentTab(slot), chatAvailable: offersChat(in: slot))
    }

    private var slotsOnStage: Set<PaneSlotID> {
        guard let layout = workspaceLayout else { return [] }
        return visiblePaneSlots.filter(layout.isOnStage)
    }

    /// The tabs on stage. A shell counts, because an agent can start in it.
    var tabsOnStage: Set<AgentTabKey> { Set(slotsOnStage.map(agentTab)) }

    /// The slots whose Chat is on screen.
    func chatSlotsOnStage(views: AgentViewState) -> Set<PaneSlotID> {
        slotsOnStage.filter { showsChat(in: $0, views: views) }
    }

    /// The slot shows something other than a live terminal, so its terminal
    /// must not take the keyboard.
    func showsNonTerminalContent(in slot: PaneSlotID, views: AgentViewState) -> Bool {
        hasCompletedContent(in: slot) || showsChat(in: slot, views: views)
    }

    @discardableResult
    mutating func showAgentTab(_ id: String) -> PaneSlotID? {
        guard let slot = agents.first(where: { $0.id == id })?.presentationSlotID else { return nil }
        ensureWorkspaceLayout()
        let agentSlots = Set(agents.compactMap(\.presentationSlotID))
        if workspaceLayout?.sessions.contains(slot) != true { workspaceLayout?.addAgent(slot, isAgent: agentSlots.contains) }
        workspaceLayout?.stage(slot)
        workspaceLayout?.returnHiddenShellsToDrawer(isAgent: agentSlots.contains)
        return slot
    }

    @discardableResult
    mutating func dismissCompletedTab(_ slot: PaneSlotID) -> Bool {
        // Callers try every worktree, so leave one that does not hold this tab alone.
        guard hasCompletedContent(in: slot) else { return false }
        // An end not recorded as shown yet would bring the tab back.
        ensureWorkspaceLayout()
        guard workspaceLayout?.sessions.contains(slot) == true else { return false }
        workspaceLayout?.remove(slot)
        return true
    }

    var visiblePaneSlots: Set<PaneSlotID> {
        let canvas = canvasTree
        var slots = Set(canvas.zoomed.map { [$0] } ?? canvas.allLeaves)
        if let layout = workspaceLayout, layout.drawerVisible, let tab = layout.selectedDrawerTab {
            slots.formUnion(tab.sessions)
        }
        return slots
    }

    /// Pane slots currently presenting a live terminal surface (excludes
    /// hidden tabs, zoomed-out siblings, closed drawer, and slots showing
    /// Chat or completed-agent content).
    func visibleTerminalSlots(views: AgentViewState) -> Set<PaneSlotID> {
        visiblePaneSlots.filter { !showsNonTerminalContent(in: $0, views: views) }
    }

    func ownsManagedAgent(in slot: PaneSlotID) -> Bool {
        agents.contains { $0.paneSlotID == slot && $0.status != .closed }
    }

    var navigationTree: SplitTree {
        guard let layout = workspaceLayout, !layout.sessions.isEmpty else { return splitTree }
        let canvas = layout.visibleSplitTree
        return layout.drawerVisible ? canvas.above(drawer: layout.drawerSplitTree) : canvas
    }

    mutating func ensureWorkspaceLayout() {
        var layout = workspaceLayout ?? .preserving(splitTree)
        let hadTerminals = !layout.terminals.isEmpty
        let currentAgents = agents
        let retainedSlots = Set(currentAgents.compactMap(\.presentationSlotID))
        for slot in currentAgents.filter({ $0.launchOperationID != nil && $0.status != .closed }).compactMap(\.paneSlotID) where layout.terminals.contains(slot) {
            layout.remove(slot)
            layout.addAgent(slot, isAgent: retainedSlots.contains)
            // The drawer opened for this pane before its agent was known.
            if layout.terminals.isEmpty { layout.drawerVisible = false }
        }
        layout.reconcile(
            live: splitTree.allLeaves,
            agents: Set(currentAgents.compactMap(\.paneSlotID)),
            retained: retainedSlots,
            completed: Set(currentAgents.filter { $0.completion != nil || $0.status == .closed }.compactMap(\.presentationSlotID)),
            ended: currentAgents.filter {
                AgentSessionEnding.showsPage($0.ending, recovery: exitRecovery(for: $0))
            }.compactMap(\.presentationSlotID),
            preservingSelection: true
        )
        if !hadTerminals { layout.showDrawerForLoneShell() }
        workspaceLayout = layout
    }
}

public extension WorkspaceLayout where Session == PaneSlotID {
    static func preserving(_ tree: SplitTree) -> Self {
        let groups = tree.allLeaves.map { Group(id: $0.id, sessions: [$0], selected: $0) }
        return Self(root: tree.root.map { presentationNode($0) { $0.id } }, groups: groups)
    }

    var visibleSplitTree: SplitTree {
        func render(_ node: Node) -> SplitTree.Node? {
            switch node {
            case .group(let id): return groups.first(where: { $0.id == id }).map { .leaf($0.selected) }
            case .split(let vertical, let ratio, let first, let second):
                let a = render(first), b = render(second)
                if let a, let b { return .split(.init(direction: vertical ? .vertical : .horizontal,
                    ratio: ratio, left: a, right: b)) }
                return a ?? b
            }
        }
        return SplitTree(root: root.flatMap(render))
    }

    /// The panes of the drawer's selected tab.
    var drawerSplitTree: SplitTree {
        SplitTree(root: selectedDrawerTab.flatMap { SplitTree.Node($0) { $0 } })
    }

    mutating func updateGeometry(from tree: SplitTree) {
        guard Set(tree.allLeaves) == Set(groups.map(\.selected)) else { return }
        let groupIDs = Dictionary(uniqueKeysWithValues: groups.map { ($0.selected, $0.id) })
        root = tree.root.map { Self.presentationNode($0) { groupIDs[$0]! } }
    }

    private static func presentationNode(_ node: SplitTree.Node, groupID: (PaneSlotID) -> UUID) -> Node {
        switch node {
        case .leaf(let slot): .group(groupID(slot))
        case .split(let split): .split(vertical: split.direction == .vertical, ratio: split.ratio,
            first: presentationNode(split.left, groupID: groupID), second: presentationNode(split.right, groupID: groupID))
        }
    }
}

public extension SplitTree {
    /// The page's panes with the open drawer beneath them, for moving between panes.
    func above(drawer: SplitTree) -> SplitTree {
        guard let drawerRoot = drawer.root else { return self }
        guard let root else { return drawer }
        return SplitTree(root: .split(.init(direction: .vertical, ratio: 0.7, left: root, right: drawerRoot)))
    }
}

public extension SplitTree.Node {
    /// Leaves out shells that have no slot here yet.
    init?<Session>(_ tab: WorkspaceLayout<Session>.DrawerTab, slot: (Session) -> PaneSlotID?) {
        switch tab {
        case .terminal(let session):
            guard let id = slot(session) else { return nil }
            self = .leaf(id)
        case .split(let vertical, let ratio, let first, let second):
            let left = Self(first, slot: slot), right = Self(second, slot: slot)
            guard let left, let right else {
                guard let only = left ?? right else { return nil }
                self = only
                return
            }
            self = .split(.init(direction: vertical ? .vertical : .horizontal, ratio: ratio, left: left, right: right))
        }
    }
}

public extension WorkspaceLayout {
    /// Saves the ratios of a drawer tab the user resized.
    mutating func updateDrawerGeometry(from tree: SplitTree, session: (PaneSlotID) -> Session?) {
        func tab(_ node: SplitTree.Node) -> DrawerTab? {
            switch node {
            case .leaf(let slot): return session(slot).map { .terminal($0) }
            case .split(let split):
                guard let first = tab(split.left), let second = tab(split.right) else { return nil }
                return .split(vertical: split.direction == .vertical, ratio: split.ratio, first: first, second: second)
            }
        }
        if let resized = tree.root.flatMap(tab) { updateDrawerTab(resized) }
    }
}

public extension AgentTabKey {
    /// A pane on this Mac.
    init(worktreePath: String, slot: PaneSlotID) {
        self.init(host: nil, worktreePath: worktreePath, session: slot.id.uuidString)
    }
}
