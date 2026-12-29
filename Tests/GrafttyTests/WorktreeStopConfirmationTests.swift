import AppKit
import GrafttyTestSupport
import SwiftUI
import Testing
@testable import Graftty
@testable import GrafttyKit

@MainActor
@Suite("@spec TERM-6.1: When the user triggers Stop on a running worktree, if any of its panes is running a process or an agent, including an idle agent, then the application shall name what is running and stop the worktree only after the user confirms; if every shell is idle, then the application shall stop the worktree without asking.", .serialized)
struct WorktreeStopConfirmationTests {
    private let shell = PaneSlotID(), agentPane = PaneSlotID()

    private func fixture() -> (AppState, WorktreeEntry, TerminalManager) {
        var agent = ManagedAgent(name: "Checkout fixer", provider: .claude, parent: nil)
        agent.paneSlotID = agentPane
        var entry = WorktreeEntry(path: "/repo/wt", branch: "wt", state: .running)
        entry.splitTree = SplitTree(root: .leaf(shell)).inserting(agentPane, at: shell, direction: .vertical)
        entry.agents = [agent]
        let state = AppState(repos: [RepoEntry(path: "/repo", displayName: "repo", worktrees: [entry])])
        return (state, entry, TerminalManager(socketPath: "/tmp/graftty-stop-confirm-test.sock"))
    }

    @Test func anIdleAgentIsNamed() {
        let (state, entry, manager) = fixture()
        manager.paneForegroundProcess = { [agentPane] in $0 == agentPane ? .running(name: "2.1.0") : .idle }
        let work = PaneCommands.runningWork(appState: state, terminalManager: manager, worktree: entry)
        #expect(work == [PaneRunningWork(name: "Checkout fixer")])
        let question = WorktreeStopConfirmation.configuration(name: "wt", work: work)
        #expect(question.messageText == "Stop “wt”?")
        #expect(question.informativeText == "“Checkout fixer” is still running. Stopping the worktree ends it.")
    }

    @Test func idleShellsNeedNoQuestion() {
        let (state, entry, manager) = fixture()
        manager.paneForegroundProcess = { _ in .idle }
        #expect(PaneCommands.runningWork(appState: state, terminalManager: manager, worktree: entry).isEmpty)
    }

    /// Graftty unloads terminals that weren't viewed lately, and may not know their shell yet.
    @Test func anAgentCountsWhenItsTerminalCannotBeRead() {
        var (state, entry, manager) = fixture()
        manager.paneForegroundProcess = { _ in .unknown }
        #expect(PaneCommands.runningWork(appState: state, terminalManager: manager, worktree: entry)
            == [PaneRunningWork(name: "Checkout fixer")])
        entry.agents[0].processObservation = .exited
        state.repos[0].worktrees = [entry]
        #expect(PaneCommands.runningWork(appState: state, terminalManager: manager, worktree: entry).isEmpty)
    }

    @Test(arguments: [
        (["node", "vim"], "“node” and “vim” are still running. Stopping the worktree ends them."),
        (["a", "b", "c", "d", "e", "f"], "“a”, “b”, “c”, “d” and 2 more are still running. Stopping the worktree ends them."),
        ([nil], "A process is still running. Stopping the worktree ends it."),
        ([nil, nil], "2 processes are still running. Stopping the worktree ends them."),
        (["node", nil], "“node” and 1 more are still running. Stopping the worktree ends them."),
    ] as [([String?], String)])
    func severalProcesses(names: [String?], message: String) {
        #expect(WorktreeStopConfirmation.configuration(name: "wt", work: names.map(PaneRunningWork.init(name:))).informativeText == message)
    }

    @Test("@spec TERM-6.3: When the application asks before closing a pane or stopping a worktree, it shall order the buttons as in the Delete Worktree dialog, so Return does not end running work and Escape cancels.",
          arguments: ["Close Pane", "Stop"], [true, false])
    func returnDoesNotEndWork(action: String, confirm: Bool) async throws {
        let window = UnanimatedTestWindow(contentRect: NSRect(x: -10000, y: -10000, width: 480, height: 300),
                                          styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        let answer = Task { @MainActor in
            action == "Stop"
                ? await WorktreeStopConfirmation.ask(name: "wt", work: [PaneRunningWork(name: "node")], on: window)
                : await PaneCloseConfirmation.ask(message: "node", on: window)
        }
        for _ in 0..<250 where window.attachedSheet == nil { try await Task.sleep(for: .milliseconds(20)) }
        let sheet = try #require(window.attachedSheet)
        let buttons = buttons(in: try #require(sheet.contentView))
        #expect(buttons.contains { $0.title == action })
        #expect(sheet.defaultButtonCell == nil)
        #expect(buttons.first { $0.title == "Cancel" }?.keyEquivalent == "\u{1b}")
        window.endSheet(sheet, returnCode: confirm ? .alertSecondButtonReturn : .alertFirstButtonReturn)
        #expect(await answer.value == confirm)
    }

    /// Shows that the check above can fail: AppKit gives Return to a first button that is not Cancel.
    @Test func aFirstButtonOtherThanCancelTakesReturn() throws {
        let window = UnanimatedTestWindow(contentRect: NSRect(x: -10000, y: -10000, width: 480, height: 300),
                                          styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        SheetAlert.present(.init(messageText: "", informativeText: "", style: .warning,
                                 primaryButton: "Stop", secondaryButton: "Cancel"), on: window)
        let sheet = try #require(window.attachedSheet)
        #expect(sheet.defaultButtonCell?.title == "Stop")
        window.endSheet(sheet)
    }

    private func buttons(in view: NSView) -> [NSButton] {
        (view as? NSButton).map { [$0] } ?? view.subviews.flatMap(buttons(in:))
    }
}
