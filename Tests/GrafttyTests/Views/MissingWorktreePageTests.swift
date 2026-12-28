import AppKit
import SwiftUI
import Testing
import GrafttyKit
import GrafttyProtocol
@testable import Graftty

@MainActor
@Suite("@spec LAYOUT-2.364: While the selected worktree's folder is missing on Mac, the application shall not show a terminal area or loading indicator for a terminal it no longer has open, shall show that terminal's agent as finished with the folder's deletion as the reason, and shall show the agent's saved output in place of its terminal.")
struct MissingWorktreePageTests {
    @Test(arguments: [false, true])
    func aLostTerminalShowsNoSpinner(withShell: Bool) async throws {
        var (entry, slot) = entry(state: .stale)
        if withShell {
            let shell = PaneSlotID()
            entry.splitTree = entry.splitTree.inserting(shell, at: slot, direction: .vertical)
            entry.workspaceLayout?.addTerminal(shell)
            #expect(entry.workspaceLayout?.drawerVisible == true)
        }
        #expect(try await spinners(entry) == 0)
    }

    @Test func aLostAgentIsShownAsFinished() {
        let (entry, slot) = entry(state: .stale)
        let status = view(entry).tileModel(slot).status
        #expect(status.isFinished)
        #expect(status.caption == "Folder deleted")
    }

    /// A worktree that is still there keeps the indicator while its terminal opens.
    @Test func aTerminalThatIsOpeningKeepsItsSpinner() async throws {
        let (entry, slot) = entry(state: .running)
        #expect(try await spinners(entry) == 1)
        #expect(!view(entry).tileModel(slot).status.isFinished)
    }

    private func entry(state: WorktreeState) -> (WorktreeEntry, PaneSlotID) {
        let slot = PaneSlotID()
        var entry = WorktreeEntry(path: "/repo/.worktrees/gone", branch: "gone", state: state, splitTree: SplitTree(root: .leaf(slot)))
        var agent = ManagedAgent(name: "Agent", provider: .claude, parent: nil, launchOrigin: .userInterface, isPrimary: true)
        agent.paneSlotID = slot
        entry.agents = [agent]
        entry.paneSessions = [slot: PaneSessionID()]
        entry.focusedPaneSlotID = slot
        entry.ensureWorkspaceLayout()
        return (entry, slot)
    }

    private func view(_ entry: WorktreeEntry) -> WorkspaceContentView {
        WorkspaceContentView(terminalManager: TerminalManager(socketPath: "/tmp/graftty-missing-worktree-test.sock"),
                             worktree: .constant(entry), onFocusTerminal: { _ in }, onNewTerminal: {}, onCloseTerminal: { _ in },
                             showsSidebar: false)
    }

    private func spinners(_ entry: WorktreeEntry) async throws -> Int {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 800, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view(entry))
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        func count(_ view: NSView) -> Int { (view is NSProgressIndicator ? 1 : 0) + view.subviews.map(count).reduce(0, +) }
        return try count(#require(window.contentView))
    }
}
