import Foundation
import GrafttyCommandUI
import GrafttyProtocol
import Observation

/// Device-local workspace state shared by the detail and keyboard command router.
@Observable
@MainActor
final class MobileWorkspaceStore {
    private var layouts: [String: WorkspaceLayout<String>] = [:]
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private func key(hostID: UUID, path: String) -> String { "workspace.ipad.\(hostID).\(path)" }

    func layout(hostID: UUID, worktree: WorktreePanes) -> WorkspaceLayout<String> {
        let key = key(hostID: hostID, path: worktree.path)
        return layouts[key] ?? defaults.data(forKey: key).flatMap {
            try? JSONDecoder().decode(WorkspaceLayout<String>.self, from: $0)
        } ?? .initial(for: worktree)
    }

    /// Sidebar reads must not erase the prior sessions needed by detail cleanup.
    func sidebarLayout(hostID: UUID, worktree: WorktreePanes) -> WorkspaceLayout<String> {
        var layout = layout(hostID: hostID, worktree: worktree)
        layout.reconcile(with: worktree, preservingSelection: true)
        return layout
    }

    func synchronize(hostID: UUID, worktree: WorktreePanes, focused: String?, revealFocused: Bool = true) {
        let key = key(hostID: hostID, path: worktree.path)
        var next = layouts[key] ?? defaults.data(forKey: key).flatMap {
            try? JSONDecoder().decode(WorkspaceLayout<String>.self, from: $0)
        } ?? .initial(for: worktree)
        next.reconcile(with: worktree, preservingSelection: !revealFocused && layouts[key] != nil)
        let restoringCompleted = layouts[key] == nil && next.focusedSession.map { selected in
            worktree.agents?.contains(where: { $0.presentationSessionName == selected && $0.isCompleted }) == true
        } == true
        if !restoringCompleted, let focused, revealFocused || layouts[key] == nil { next.select(focused) }
        save(next, key: key)
    }

    func update(hostID: UUID, worktree: WorktreePanes, _ action: (inout WorkspaceLayout<String>) -> Void) {
        var next = layout(hostID: hostID, worktree: worktree)
        action(&next)
        save(next, key: key(hostID: hostID, path: worktree.path))
    }

    /// IPAD-2.30: a user's pick of an agent puts it in the focused stage pane. A shell
    /// has no card, so one the change hides goes back to the drawer (LAYOUT-2.255).
    func stage(_ session: String, hostID: UUID, worktree: WorktreePanes) {
        let agents = Set(worktree.agents?.compactMap(\.presentationSessionName) ?? [])
        update(hostID: hostID, worktree: worktree) { layout in
            if !layout.sessions.contains(session), agents.contains(session) { layout.addAgent(session, isAgent: agents.contains) }
            layout.stage(session)
            layout.returnHiddenShellsToDrawer(isAgent: agents.contains)
        }
    }

    /// Returns whether the selected pane needs terminal input, or nil when its
    /// session is absent from both the live inventory and the workspace.
    func select(_ session: String, hostID: UUID, worktree: WorktreePanes, views: AgentViewStore) -> Bool? {
        var next = sidebarLayout(hostID: hostID, worktree: worktree)
        guard next.sessions.contains(session) else { return nil }
        next.select(session)
        save(next, key: key(hostID: hostID, path: worktree.path))
        let isCompleted = worktree.agents?.contains { $0.presentationSessionName == session && $0.isCompleted } == true
        return !isCompleted && !worktree.showsChat(session, hostID: hostID, views: views.state, in: next)
    }

    func nextPane(hostID: UUID, worktree: WorktreePanes, from session: String, forward: Bool,
                  excluding removed: Set<String> = []) -> String? {
        guard let visible = navigationLayout(hostID: hostID, worktree: worktree) else { return nil }
        return PaneLayoutNavigation.nextInOrder(in: visible, from: session, forward: forward, excluding: removed)
    }

    private func save(_ layout: WorkspaceLayout<String>, key: String) {
        guard layouts[key] != layout else { return }
        layouts[key] = layout
        if let data = try? JSONEncoder().encode(layout) { defaults.set(data, forKey: key) }
    }

    func navigationLayout(hostID: UUID, worktree: WorktreePanes) -> PaneLayoutNode? {
        let workspace = layout(hostID: hostID, worktree: worktree)
        let canvas = workspace.visiblePaneLayout(in: worktree.layout, retainedAgents: worktree.agents ?? [])
        guard workspace.drawerVisible, let selected = workspace.selectedTerminal,
              let terminal = worktree.layout?.leaves.first(where: { $0.sessionName == selected }) else { return canvas }
        let drawer = PaneLayoutNode.leaf(sessionName: selected, title: terminal.title,
            attentionText: terminal.attentionText, isBusy: terminal.isBusy,
            attentionSource: terminal.attentionSource, attentionTimestamp: terminal.attentionTimestamp)
        return canvas.map { .split(direction: .vertical, ratio: 0.7, left: $0, right: drawer) } ?? drawer
    }

    func resize(hostID: UUID, worktree: WorktreePanes, path: IPadPaneTreePath, ratio: Double) {
        guard ratio.isFinite else { return }
        func resized(_ node: WorkspaceLayout<String>.Node, at path: ArraySlice<IPadPaneTreePath.Branch>) -> WorkspaceLayout<String>.Node {
            guard case .split(let vertical, let current, let first, let second) = node else { return node }
            guard let branch = path.first else {
                return .split(vertical: vertical, ratio: min(0.9, max(0.1, ratio)), first: first, second: second)
            }
            return .split(vertical: vertical, ratio: current,
                first: branch == .first ? resized(first, at: path.dropFirst()) : first,
                second: branch == .second ? resized(second, at: path.dropFirst()) : second)
        }
        update(hostID: hostID, worktree: worktree) { layout in
            layout.root = layout.root.map { resized($0, at: path.branches[...]) }
        }
    }

    static func previousAgent(_ previous: String?, in worktree: WorktreePanes) -> String? {
        let live = Set(worktree.layout?.leaves.map(\.sessionName) ?? [])
        let agents = worktree.agents?.filter { $0.recordedStatus != .closed }.compactMap(\.sessionName).filter(live.contains) ?? []
        return previous.flatMap { agents.contains($0) ? $0 : nil } ?? agents.first
    }

    static func drawerHeight(_ height: Double, available: Double) -> Double {
        WorkspaceLayout<String>.clampedDrawerHeight(height, available: available)
    }
}

struct IPadPaneTreePath: Hashable {
    enum Branch: Hashable { case first, second }
    static let root = IPadPaneTreePath(branches: [])
    let branches: [Branch]

    func appending(_ branch: Branch) -> IPadPaneTreePath {
        IPadPaneTreePath(branches: branches + [branch])
    }
}

extension AgentTabKey {
    init(hostID: UUID, worktreePath: String, session: String) {
        self.init(host: hostID.uuidString, worktreePath: worktreePath, session: session)
    }
}

extension WorktreePanes {
    /// Whether the detail column shows this worktree's stage at all.
    var showsStage: Bool { !showsCreationProgress && (!isDeletedOnDisk || keepsContentAfterDeletion) }

    /// The drawer shows only terminals, so an agent started in one of its shells stays there.
    func offersChat(_ session: String, in layout: WorkspaceLayout<String>) -> Bool {
        chatAgent(session: session) != nil && !layout.terminals.contains(session)
    }

    func showsChat(_ session: String, hostID: UUID, views: AgentViewState, in layout: WorkspaceLayout<String>) -> Bool {
        views.showsChat(.init(hostID: hostID, worktreePath: path, session: session), chatAvailable: offersChat(session, in: layout))
    }
}
