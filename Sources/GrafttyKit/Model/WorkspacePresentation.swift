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

    /// The tab shows this viewer's Chat in place of its terminal.
    func showsChat(in slot: PaneSlotID) -> Bool {
        workspaceLayout?.showsChat(slot) == true
            && agents.contains { $0.presentationSlotID == slot && AgentChatHost.offers($0) }
    }

    /// The slots whose Chat is on screen.
    var chatSlotsOnStage: Set<PaneSlotID> {
        guard let layout = workspaceLayout else { return [] }
        return visiblePaneSlots.filter { layout.isOnStage($0) && showsChat(in: $0) }
    }

    /// The slot shows something other than a live terminal, so its terminal
    /// must not take the keyboard.
    func showsNonTerminalContent(in slot: PaneSlotID) -> Bool {
        hasCompletedContent(in: slot) || showsChat(in: slot)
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
        if let layout = workspaceLayout, layout.drawerVisible, let terminal = layout.selectedTerminal {
            slots.insert(terminal)
        }
        return slots
    }

    /// Pane slots currently presenting a live terminal surface (excludes
    /// hidden tabs, zoomed-out siblings, closed drawer, and slots showing
    /// Chat or completed-agent content).
    var visibleTerminalSlots: Set<PaneSlotID> {
        visiblePaneSlots.filter { !showsNonTerminalContent(in: $0) }
    }

    func ownsManagedAgent(in slot: PaneSlotID) -> Bool {
        agents.contains { $0.paneSlotID == slot && $0.status != .closed }
    }

    var navigationTree: SplitTree {
        guard let layout = workspaceLayout, !layout.sessions.isEmpty else { return splitTree }
        let canvas = layout.visibleSplitTree
        guard layout.drawerVisible, let terminal = layout.selectedTerminal else { return canvas }
        guard let root = canvas.root else { return SplitTree(root: .leaf(terminal)) }
        return SplitTree(root: .split(.init(direction: .vertical, ratio: 0.7, left: root, right: .leaf(terminal))))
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
