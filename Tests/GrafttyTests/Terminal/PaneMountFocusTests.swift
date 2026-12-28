import AppKit
import GhosttyKit
import GrafttyKit
import Testing
@testable import Graftty

@MainActor
@Suite("Terminal focus when panes mount", .serialized)
struct PaneMountFocusTests {
    /// Panes whose terminals exist before their views enter a window, as after a relaunch.
    @MainActor private final class Fixture {
        let manager = TerminalManager(socketPath: "/tmp/graftty-pane-mount-focus-test.sock")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let panes = [PaneSlotID(), PaneSlotID(), PaneSlotID()]
        private var harnesses: [SurfaceHandleTestHarness] = []

        init() throws {
            _ = NSApplication.shared
            window.isReleasedWhenClosed = false
            window.contentView = content
            for (index, pane) in panes.enumerated() {
                let harness = SurfaceHandleTestHarness(surface: ghostty_surface_t(bitPattern: 0x2000 + index * 0x100))
                harnesses.append(harness)
                let handle = try #require(SurfaceHandle(terminalID: pane, app: fakeApp(), worktreePath: "/repo",
                    socketPath: "/tmp/graftty-pane-mount-focus-test.sock", zmxSpawnConfiguration: testSurfaceHandleSpawnConfiguration(),
                    surfaceFactory: harness.factory, zmxBackendFactory: { _, _, _, _ in FakeSurfaceHandleZmxBackend() }))
                let view = try #require(handle.view as? SurfaceNSView)
                view.surfaceOperations = .init(setSize: { _, _, _ in }, size: { _ in .zero }, refresh: { _ in })
                view.surfaceOperations.setFocus = { _, _ in }
                manager.insertSurfaceForTesting(handle, for: pane)
            }
        }

        func mount(_ index: Int) { if let view = manager.view(for: panes[index]) { content.addSubview(view) } }
        func unmount(_ index: Int) { manager.view(for: panes[index])?.removeFromSuperview() }
        var typingPane: Int? { panes.firstIndex { manager.view(for: $0) === window.firstResponder } }

        /// SwiftUI can take several main-queue turns to mount a pane.
        func laterTurns() async {
            for _ in 0..<5 { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } }
        }
    }

    @Test("@spec TERM-7.4: When the application launches with a selected running worktree, the application shall send typing to that worktree's focused pane, whatever order its panes appear in and however long they take.",
          arguments: [[0, 1, 2], [2, 1, 0], [1, 2, 0]])
    func relaunchTypesIntoTheFocusedPane(order: [Int]) async throws {
        let fixture = try Fixture()
        defer { fixture.window.close() }
        fixture.manager.setFocus(fixture.panes[2])
        await fixture.laterTurns()
        for index in order { fixture.mount(index) }
        await fixture.laterTurns()
        #expect(fixture.typingPane == 2)
    }

    @Test("@spec TERM-7.7: When the application focuses a pane that is not on screen yet, as after a split or a tab switch, the application shall send typing to that pane once it appears, even if another pane holds the keyboard, and a pane that reappears without being the focused one shall not take the keyboard from another pane.")
    func laterMountTakesTheKeyboardOnlyForTheFocusedPane() async throws {
        let fixture = try Fixture()
        defer { fixture.window.close() }
        fixture.mount(0)
        fixture.manager.setFocus(fixture.panes[0])
        #expect(fixture.typingPane == 0)
        fixture.manager.setFocus(fixture.panes[1])
        await fixture.laterTurns()
        fixture.mount(1)
        #expect(fixture.typingPane == 1)
        fixture.unmount(0)
        fixture.mount(0)
        #expect(fixture.typingPane == 1)
        // A layout change can remount every pane; the focused one still wins.
        for index in 0..<2 { fixture.unmount(index) }
        for index in 0..<2 { fixture.mount(index) }
        #expect(fixture.typingPane == 1)
        // A pane that lost focus before it appeared makes no claim.
        fixture.manager.setFocus(fixture.panes[2])
        fixture.manager.setFocus(fixture.panes[1])
        fixture.mount(2)
        await fixture.laterTurns()
        #expect(fixture.typingPane == 1)
    }
}
