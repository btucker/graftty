import Foundation

public extension WorkspaceLayout {
    /// LAYOUT-2.361: with nothing on stage, a worktree's first shell would
    /// otherwise sit in a hidden drawer behind an empty page.
    mutating func showDrawerForLoneShell() {
        if groups.isEmpty, !terminals.isEmpty { drawerVisible = true }
    }

    /// The open drawer has a shell to show and nothing is on stage above it.
    var drawerFillsStage: Bool { root == nil && drawerVisible && selectedTerminal != nil }
}

public extension WorkspaceLayout where Session == String {
    static func initial(for worktree: WorktreePanes) -> Self {
        guard let agents = worktree.agents else {
            guard let inventory = worktree.layout else { return Self() }
            var groups: [Group] = []
            func convert(_ node: PaneLayoutNode) -> Node {
                switch node {
                case .leaf(let session, _, _, _, _, _):
                    let group = Group(sessions: [session], selected: session)
                    groups.append(group)
                    return .group(group.id)
                case .split(let direction, let ratio, let first, let second):
                    return .split(vertical: direction == .vertical, ratio: ratio, first: convert(first), second: convert(second))
                }
            }
            let root = convert(inventory)
            return Self(root: root, groups: groups)
        }
        var layout = Self()
        // Seed a new viewer even when the last pane is gone. Later reconciliation respects Dismiss.
        for agent in agents where agent.isCompleted && agent.sidebarAction != nil {
            if let session = agent.presentationSessionName { layout.addAgent(session) }
        }
        layout.reconcile(live: worktree.layout?.leaves.map(\.sessionName) ?? [],
            agents: Set(agents.compactMap(\.sessionName)), retained: Set(agents.compactMap(\.presentationSessionName)),
            failed: failedLaunches(agents))
        layout.drawerVisible = worktree.layout != nil && layout.groups.isEmpty
        return layout
    }

    private static func failedLaunches(_ agents: [AgentSessionInfo]) -> [String] {
        agents.filter { $0.exitRecovery == .retryTask }.compactMap(\.presentationSessionName)
    }

    /// Applies a host snapshot's pane and agent inventory.
    mutating func reconcile(with worktree: WorktreePanes, preservingSelection: Bool) {
        let agents = worktree.agents ?? []
        let hadTerminals = !terminals.isEmpty
        reconcile(live: worktree.layout?.leaves.map(\.sessionName) ?? [],
            agents: Set(agents.compactMap(\.sessionName)),
            retained: Set(agents.compactMap(\.presentationSessionName)),
            completed: Set(agents.filter(\.isCompleted).compactMap(\.presentationSessionName)),
            launched: Set(agents.filter { $0.launched == true }.compactMap(\.sessionName)),
            failed: Self.failedLaunches(agents),
            preservingSelection: preservingSelection)
        if !hadTerminals { showDrawerForLoneShell() }
    }

    func visiblePaneLayout(in inventory: PaneLayoutNode?, retainedAgents: [AgentSessionInfo] = []) -> PaneLayoutNode? {
        let leaves = inventory?.leaves ?? []
        func render(_ node: Node) -> PaneLayoutNode? {
            switch node {
            case .group(let id):
                guard let selected = groups.first(where: { $0.id == id })?.selected else { return nil }
                if let agent = retainedAgents.first(where: { $0.presentationSessionName == selected && $0.isCompleted }) {
                    return .leaf(sessionName: selected, title: agent.name, attentionText: nil, isBusy: false, attentionSource: nil)
                }
                guard let leaf = leaves.first(where: { $0.sessionName == selected }) else { return nil }
                return .leaf(sessionName: leaf.sessionName, title: leaf.title, attentionText: leaf.attentionText,
                    isBusy: leaf.isBusy, attentionSource: leaf.attentionSource, attentionTimestamp: leaf.attentionTimestamp)
            case .split(let vertical, let ratio, let first, let second):
                let a = render(first), b = render(second)
                if let a, let b { return .split(direction: vertical ? .vertical : .horizontal, ratio: ratio, left: a, right: b) }
                return a ?? b
            }
        }
        return root.flatMap(render)
    }
}
