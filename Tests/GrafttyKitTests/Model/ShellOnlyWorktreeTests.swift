import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

@Suite("@spec LAYOUT-2.361: When a worktree with nothing on stage gets its first shell, the application shall open the terminal drawer to show it, give the drawer the whole page, and shall keep the drawer hidden if the user hides it afterward.")
struct ShellOnlyWorktreeTests {
    private func emptyEntry() -> WorktreeEntry {
        var entry = WorktreeEntry(path: "/repo/shell", branch: "shell", state: .running)
        entry.workspaceLayout = WorkspaceLayout()
        return entry
    }

    @Test func firstShellIsShown() {
        var entry = emptyEntry()
        let shell = PaneSlotID()
        entry.splitTree = SplitTree(root: .leaf(shell))
        entry.ensureWorkspaceLayout()
        #expect(entry.workspaceLayout?.terminals == [shell])
        #expect(entry.workspaceLayout?.drawerVisible == true)
        #expect(entry.visiblePaneSlots == [shell])
        #expect(entry.workspaceLayout?.drawerFillsStage == true)
    }

    @Test func hidingTheDrawerSticks() {
        var entry = emptyEntry()
        let shell = PaneSlotID()
        entry.splitTree = SplitTree(root: .leaf(shell))
        entry.ensureWorkspaceLayout()
        _ = entry.workspaceLayout?.hideDrawer()
        entry.ensureWorkspaceLayout()
        #expect(entry.workspaceLayout?.drawerVisible == false)
    }

    @Test func aShellBesideAnAgentStaysHidden() {
        var entry = emptyEntry()
        let agent = PaneSlotID(), shell = PaneSlotID()
        entry.workspaceLayout?.addAgent(agent)
        _ = entry.workspaceLayout?.hideDrawer()
        entry.splitTree = SplitTree(root: .leaf(agent)).inserting(shell, at: agent, direction: .vertical)
        entry.ensureWorkspaceLayout()
        #expect(entry.workspaceLayout?.drawerVisible == false)
    }

    @Test("A launched agent's pane does not leave an empty drawer open once the agent is known")
    func launchedAgentLeavesNoEmptyDrawer() {
        var entry = emptyEntry()
        let pane = PaneSlotID()
        entry.splitTree = SplitTree(root: .leaf(pane))
        entry.ensureWorkspaceLayout()
        var agent = ManagedAgent(name: "Agent", provider: .codex, parent: nil)
        agent.paneSlotID = pane
        agent.launchOperationID = "launch"
        entry.agents = [agent]
        entry.ensureWorkspaceLayout()
        #expect(entry.workspaceLayout?.terminals.isEmpty == true)
        #expect(entry.workspaceLayout?.drawerVisible == false)
    }

    @Test("A viewer shows a host's first shell")
    func viewerShowsFirstShell() {
        var layout = WorkspaceLayout<String>()
        let row = WorktreePanes(path: "/repo/shell", displayName: "shell", repoDisplayName: "repo",
            displayBranch: "shell", state: .running, isMainCheckout: false, prBadge: nil, stats: nil,
            attentionText: nil, layout: .leaf(sessionName: "s", title: "", attentionText: nil, isBusy: false, attentionSource: nil))
        layout.reconcile(with: row, preservingSelection: true)
        #expect(layout.terminals == ["s"])
        #expect(layout.drawerVisible)
    }
}
