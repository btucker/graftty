import SwiftUI
import Testing
@testable import Graftty
@testable import GrafttyKit

@MainActor
@Suite("@spec TERM-5.21: When the user closes a pane that is running a process or an agent, the application shall name what is running and close the pane only after the user confirms; if the shell is idle or exits by itself, then the application shall close the pane without asking.")
struct PaneCloseConfirmationTests {
    @MainActor private final class Box {
        var state: AppState
        init(_ state: AppState) { self.state = state }
        var binding: Binding<AppState> { Binding(get: { self.state }, set: { self.state = $0 }) }
    }

    private let shell = PaneSlotID(), other = PaneSlotID()

    private func fixture() -> (Box, TerminalManager) {
        var entry = WorktreeEntry(path: "/repo/wt", branch: "wt", state: .running)
        entry.splitTree = SplitTree(root: .leaf(shell)).inserting(other, at: shell, direction: .vertical)
        entry.focusedPaneSlotID = shell
        let box = Box(AppState(repos: [RepoEntry(path: "/repo", displayName: "repo", worktrees: [entry])],
                               selectedWorktreePath: entry.path))
        let manager = TerminalManager(socketPath: "/tmp/graftty-close-confirm-test.sock")
        TerminalPaneActions.install(on: manager, appState: box.binding,
            remoteBranchStore: RemoteBranchStore(list: { _ in RemoteBranchSnapshot() }), sessionRegistry: ClaudeSessionRegistry())
        return (box, manager)
    }

    private func panes(_ box: Box) -> [PaneSlotID] { box.state.repos[0].worktrees[0].splitTree.allLeaves }

    private func settle() async { for _ in 0..<20 { await Task.yield() } }

    @Test("A running process is named, and Cancel keeps the pane", arguments: [true, false])
    func asksBeforeEndingWork(confirmed: Bool) async {
        let (box, manager) = fixture()
        var asked: [PaneRunningWork] = []
        manager.paneForegroundProcess = { _ in .running(name: "node") }
        manager.confirmPaneClose = { asked.append($0); return confirmed }
        manager.dispatchPaneCommand(.close, for: shell)
        await settle()
        #expect(asked == [PaneRunningWork(name: "node")])
        #expect(panes(box) == (confirmed ? [other] : [shell, other]))
    }

    @Test func idleShellClosesAtOnce() {
        let (box, manager) = fixture()
        manager.paneForegroundProcess = { _ in .idle }
        manager.confirmPaneClose = { _ in Issue.record("An idle shell must not ask"); return false }
        manager.dispatchPaneCommand(.close, for: shell)
        #expect(panes(box) == [other])
    }

    @Test func shellExitNeverAsks() async {
        let (_, manager) = fixture()
        manager.paneForegroundProcess = { _ in .running(name: "node") }
        manager.confirmPaneClose = { _ in Issue.record("A shell exit must not ask"); return false }
        manager.dispatchPaneCommand(.surfaceClosed, for: shell)
        await settle()
    }

    @Test func anAgentIsNamedInsteadOfItsProcess() async {
        let (box, manager) = fixture()
        var agent = ManagedAgent(name: "Checkout fixer", provider: .claude, parent: nil)
        agent.paneSlotID = shell
        box.state.repos[0].worktrees[0].agents = [agent]
        var asked: [PaneRunningWork] = []
        manager.paneForegroundProcess = { _ in .running(name: "2.1.0") }
        manager.confirmPaneClose = { asked.append($0); return false }
        manager.dispatchPaneCommand(.close, for: shell)
        await settle()
        #expect(asked == [PaneRunningWork(name: "Checkout fixer")])
    }
}
