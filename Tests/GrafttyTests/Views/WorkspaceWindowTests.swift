import AppKit
import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol
import Testing
@testable import Graftty

@MainActor
struct WorkspaceWindowTests {
    @Test("@spec LAYOUT-1.15: When the user opens another main window on macOS, the application shall open a separate window even when macOS prefers tabbing.")
    func mainWindowsDisallowTabbing() {
        let tracker = WindowFrameTracker.Coordinator(
            initialFrame: nil, onFrameChange: { _ in }, debounceInterval: 0
        )
        let window = NSWindow()
        window.tabbingMode = .preferred

        tracker.attach(to: window)

        #expect(window.tabbingMode == .disallowed)
    }

    @Test("@spec LAYOUT-1.16: While several main windows are open on macOS, the application shall keep each window's worktree selection independent and restore the saved selection only when opening the first main window.")
    func selectionsAreWindowLocal() {
        let windows = WorkspaceWindows()
        let first = WorkspaceWindowSelection()
        let second = WorkspaceWindowSelection()
        let firstWindow = NSWindow()
        let secondWindow = NSWindow()
        let original = UUID()
        let other = UUID()

        #expect(windows.attach(first, to: firstWindow))
        #expect(windows.select(original, in: first))
        #expect(!windows.attach(second, to: secondWindow))
        #expect(second.worktreeID == nil)
        #expect(windows.select(other, in: second))
        windows.makeActive(second)

        #expect(first.worktreeID == original)
        #expect(second.worktreeID == other)
        #expect(windows.active === second)
    }

    @Test("@spec LAYOUT-1.17: When the user selects a local worktree already displayed in another main window, the application shall bring that window forward and preserve the current worktree in each window.")
    func existingWindowKeepsOwnershipUntilItCloses() {
        let windows = WorkspaceWindows()
        let first = WorkspaceWindowSelection()
        let second = WorkspaceWindowSelection()
        let firstWindow = WindowSpy()
        let secondWindow = NSWindow()
        let original = UUID()
        let other = UUID()
        firstWindow.isReleasedWhenClosed = false
        let tracker = WindowFrameTracker.Coordinator(
            initialFrame: nil, onFrameChange: { _ in }, debounceInterval: 0,
            onAttach: { windows.attach(first, to: $0) },
            onDetach: { windows.detach(first, from: $0) }
        )
        tracker.attach(to: firstWindow)
        windows.attach(second, to: secondWindow)
        windows.select(original, in: first)
        windows.select(other, in: second)

        #expect(!windows.select(original, in: second))
        #expect(firstWindow.wasBroughtForward)
        #expect(first.worktreeID == original)
        #expect(second.worktreeID == other)

        firstWindow.close()
        #expect(windows.select(original, in: second))
        #expect(windows.windowShowing(original) === second)
    }

    @Test("@spec AGENT-6.484: While a workspace window is open on Mac, the application shall count as on stage only the tabs in the visible stage panes of that window's selected worktree, and shall count none while other content covers them or after the window closes.")
    func eachWindowReportsItsStage() {
        let slots = [PaneSlotID(), PaneSlotID(), PaneSlotID()]
        var layout = WorkspaceLayout<PaneSlotID>()
        for slot in slots { layout.addAgent(slot) }
        if let group = layout.groups.first?.id { layout.split(slots[1], beside: group, edge: .right) }
        layout.select(slots[0])
        var worktree = WorktreeEntry(path: "/repo/stage", branch: "stage", state: .running,
            splitTree: SplitTree(root: .leaf(slots[0])).inserting(slots[1], at: slots[0], direction: .horizontal)
                .inserting(slots[2], at: slots[0], direction: .horizontal))
        worktree.workspaceLayout = layout
        let staged = Set(layout.groups.map(\.selected)), offStage = slots.first { !staged.contains($0) }
        let views = scratchAgentViews(.chat)
        let windows = WorkspaceWindows(agentViews: views)
        let selection = WorkspaceWindowSelection()
        let window = NSWindow()
        window.isReleasedWhenClosed = false
        windows.attach(selection, to: window)

        #expect(selection.stage(local: worktree, remote: nil) == Set(staged.map(worktree.agentTab)))
        #expect(offStage.map { !selection.stage(local: worktree, remote: nil).contains(worktree.agentTab($0)) } == true)
        worktree.splitTree = worktree.splitTree.withZoom(slots[0])
        worktree.focusedPaneSlotID = slots[0]
        #expect(selection.stage(local: worktree, remote: nil) == [worktree.agentTab(slots[0])])

        // A paired Mac's view can still report its last worktree while the window moves to another.
        let shown = AgentTabKey(host: "studio", worktreePath: "/repo/remote", session: "a")
        let previous = AgentTabKey(host: "studio", worktreePath: "/repo/other", session: "b")
        selection.remoteStage = [shown, previous]
        #expect(selection.stage(local: nil, remote: (host: "studio", worktreePath: "/repo/remote")) == [shown])
        selection.coversPanes = true
        #expect(selection.stage(local: worktree, remote: nil).isEmpty)
        selection.coversPanes = false

        views.setStage(selection.stage(local: worktree, remote: nil), owner: selection.id)
        views.visit(worktree.agentTab(slots[0]), reason: .chosen, needsInput: false)
        #expect(views.state.visits.count == 1)
        windows.detach(selection, from: window)
        #expect(views.state.visits.isEmpty)
    }

    /// Requests from outside a workspace window, such as Go to worktree, still need one to act.
    @Test func anotherWindowTakesOverWhenTheActiveOneCloses() {
        let windows = WorkspaceWindows()
        let first = WorkspaceWindowSelection(), second = WorkspaceWindowSelection()
        let firstWindow = NSWindow(), secondWindow = NSWindow()
        #expect(windows.front == nil)
        windows.attach(first, to: firstWindow)
        windows.attach(second, to: secondWindow)
        windows.makeActive(second)
        #expect(windows.front === second)
        windows.detach(second, from: secondWindow)
        #expect(windows.active == nil)
        #expect(windows.front === first)
        windows.detach(first, from: firstWindow)
        #expect(windows.front == nil)
    }

    @Test func closingFlushesPendingWindowFrame() {
        let window = NSWindow()
        window.isReleasedWhenClosed = false
        var reported: CGRect?
        let tracker = WindowFrameTracker.Coordinator(
            initialFrame: nil, onFrameChange: { reported = $0 }, debounceInterval: 1
        )
        tracker.attach(to: window)
        window.setFrameOrigin(NSPoint(x: 50, y: 50))
        NotificationCenter.default.post(name: NSWindow.didMoveNotification, object: window)
        let frame = window.frame

        window.close()

        #expect(reported == frame)
    }
}

private final class WindowSpy: NSWindow {
    var wasBroughtForward = false

    override func makeKeyAndOrderFront(_ sender: Any?) {
        wasBroughtForward = true
    }
}
