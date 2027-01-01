import AppKit
import GrafttyKit
import GrafttyCommandUI
import GrafttyProtocol
import Observation

@MainActor
@Observable
final class WorkspaceWindowSelection {
    /// Names this window in `AgentViewStore.setStage`.
    @ObservationIgnored let id = UUID()
    fileprivate(set) var worktreeID: UUID?
    var remotePaneID: PaneSlotID?
    /// Closes the remote tab in front, or nil while the window shows none.
    /// `remotePaneID` can't tell: it is nil for Chat, and can be a hidden shell.
    var closeRemoteTab: (@MainActor () -> Void)?
    /// The tabs its paired Mac's worktree view has on stage. The view can report
    /// them after the window selects something else.
    var remoteStage: Set<AgentTabKey> = []
    /// Whether the tab in front of its paired Mac's worktree offers Chat.
    var remoteAgentHasChat = true
    /// A connecting screen, creation progress or a deletion notice is shown in
    /// place of the selected worktree's panes.
    var coversPanes = false
    let decisionStore = WorktreeDecisionStore()
    @ObservationIgnored fileprivate(set) weak var window: NSWindow?
    @ObservationIgnored var isReady = false

    /// Whether the window shows a pane that Close Pane can close. `localPane` is
    /// the shown focused pane of its local worktree.
    func showsCloseablePane(localPane: PaneSlotID?) -> Bool {
        guard !coversPanes else { return false }
        return worktreeID == nil ? closeRemoteTab != nil : localPane != nil
    }

    /// The tabs on stage in this window, given what it has selected.
    func stage(local: WorktreeEntry?, remote: (host: String, worktreePath: String)?) -> Set<AgentTabKey> {
        guard !coversPanes else { return [] }
        guard let remote else { return local?.tabsOnStage ?? [] }
        return remoteStage.filter { $0.host == remote.host && $0.worktreePath == remote.worktreePath }
    }

    /// What a notice about the mode says of this window's focused agent. A shell
    /// has no Chat. With nothing in focus there is no agent to speak of.
    func focusedAgentHasChat(in state: AppState) -> Bool {
        guard !coversPanes else { return true }
        guard let worktreeID else { return remoteAgentHasChat }
        guard let worktree = state.repos.lazy.flatMap(\.worktrees).first(where: { $0.id == worktreeID }),
              let pane = worktree.shownPresentationPane else { return true }
        return worktree.offersChat(in: pane)
    }

    /// Forgets the tab in front once no paired Mac's worktree is selected. Its view has gone and reports nothing more.
    func leaveRemoteWorktree() {
        remotePaneID = nil
        closeRemoteTab = nil
        remoteAgentHasChat = true
    }

    func bringForward() {
        window?.deminiaturize(nil)
        window?.makeKeyAndOrderFront(nil)
    }
}

/// A local Ghostty surface has one NSView. Each local worktree can be
/// presented in only one workspace window at a time.
@MainActor
@Observable
final class WorkspaceWindows {
    @ObservationIgnored private var selections: [ObjectIdentifier: WorkspaceWindowSelection] = [:]
    private(set) weak var active: WorkspaceWindowSelection?
    @ObservationIgnored private let agentViews: AgentViewStore

    init(agentViews: AgentViewStore? = nil) { self.agentViews = agentViews ?? .shared }

    /// Only the first open workspace restores the shared saved frame and
    /// selection, including when a workspace is reopened from the Dock.
    @discardableResult
    func attach(_ selection: WorkspaceWindowSelection, to window: NSWindow) -> Bool {
        selections = selections.filter { $0.value.window != nil }
        let first = selections.isEmpty
        selection.window = window
        selections[ObjectIdentifier(window)] = selection
        return first
    }

    func detach(_ selection: WorkspaceWindowSelection, from window: NSWindow) {
        guard selection.window === window else { return }
        selections.removeValue(forKey: ObjectIdentifier(window))
        selection.window = nil
        selection.isReady = false
        selection.worktreeID = nil
        if active === selection { active = nil }
        agentViews.setStage(nil, owner: selection.id)
    }

    func makeActive(_ selection: WorkspaceWindowSelection) {
        if active !== selection { active = selection }
    }

    /// The window that acts on a request made outside every workspace window.
    var front: WorkspaceWindowSelection? { active ?? selections.values.first { $0.window != nil } }

    func windowShowing(_ worktreeID: UUID) -> WorkspaceWindowSelection? {
        selections.values.first { $0.window != nil && $0.worktreeID == worktreeID }
    }

    @discardableResult
    func select(_ worktreeID: UUID?, in selection: WorkspaceWindowSelection) -> Bool {
        if let worktreeID, let other = windowShowing(worktreeID), other !== selection {
            other.bringForward()
            return false
        }
        selection.worktreeID = worktreeID
        return true
    }
}
