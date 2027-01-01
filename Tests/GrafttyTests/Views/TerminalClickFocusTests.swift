import AppKit
import GhosttyKit
@testable import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol
import SwiftUI
import Testing
@testable import Graftty

@MainActor
@Suite("Clicking a terminal", .serialized)
struct TerminalClickFocusTests {
    private final class KeyWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var isKeyWindow: Bool { true }
        override var isMainWindow: Bool { true }
    }

    private final class Model: ObservableObject {
        @Published var entry: WorktreeEntry
        init(_ entry: WorktreeEntry) { self.entry = entry }
    }

    /// The Mac page and its focus wiring, as MainWindow has them.
    private struct Page: View {
        @ObservedObject var model: Model
        let manager: TerminalManager
        let wash: WorktreeHeaderWash?
        let steps: SidebarStepController
        var body: some View {
            MainWindowDetailLayout(headerWash: wash) {
                Color.clear.frame(height: 40).background { Color.black.worktreeHeaderWash() }
            } content: {
                WorkspaceContentView(terminalManager: manager, worktree: $model.entry,
                    onFocusTerminal: { model.entry.focusedPaneSlotID = $0; manager.setFocus($0) },
                    onNewTerminal: {}, onCloseTerminal: { _ in })
            }
            .environment(steps)
        }
    }

    @Test("@spec TERM-7.1: When the user clicks a terminal pane, the application shall set keyboard focus to that pane, whether another pane or a text field held it.",
          arguments: [1, 3], [false, true])
    func clickMovesTheKeyboard(shells: Int, artwork: Bool) async throws {
        _ = NSApplication.shared
        let slots = (0..<shells).map { _ in PaneSlotID() }
        let manager = TerminalManager(socketPath: "/tmp/graftty-click-focus-test.sock")
        var harnesses: [SurfaceHandleTestHarness] = []
        var tree = SplitTree(root: .leaf(slots[0])), layout = WorkspaceLayout<PaneSlotID>()
        layout.addTerminal(slots[0])
        for (index, slot) in slots.enumerated() {
            let harness = SurfaceHandleTestHarness(surface: ghostty_surface_t(bitPattern: 0x2000 + index * 0x100))
            harnesses.append(harness)
            let handle = try #require(SurfaceHandle(terminalID: slot, app: fakeApp(), worktreePath: "/repo",
                socketPath: "/tmp/graftty-click-focus-test.sock", zmxSpawnConfiguration: testSurfaceHandleSpawnConfiguration(),
                surfaceFactory: harness.factory, zmxBackendFactory: { _, _, _, _ in FakeSurfaceHandleZmxBackend() }))
            let view = try #require(handle.view as? SurfaceNSView)
            view.surfaceOperations = .init(setSize: { _, _, _ in }, size: { _ in .zero }, refresh: { _ in }, setFocus: { _, _ in })
            view.surfaceOperations.mousePosition = { _, _, _, _ in }
            view.surfaceOperations.mouseButton = { _, _, _, _ in }
            manager.insertSurfaceForTesting(handle, for: slot)
            if index > 0 {
                tree = tree.inserting(slot, at: slots[index - 1], direction: .horizontal)
                layout.splitTerminal(slots[index - 1], adding: slot, edge: index == 1 ? .right : .bottom)
            }
        }
        var entry = WorktreeEntry(path: "/repo", branch: "main", state: .running, splitTree: tree)
        for slot in slots { entry.ensurePaneSession(for: slot) }
        entry.workspaceLayout = layout
        entry.focusedPaneSlotID = slots[0]
        let model = Model(entry)
        let project = SidebarProject(id: "repo", repositoryID: "/repo", name: "Harbor API", accentHex: "dd33ee")
        let wash = artwork ? try #require(WorktreeHeaderWash(identity: .project, project: project, iconData: nil,
                                                             background: .black, isDark: true)) : nil
        let window = KeyWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1000, height: 600), styleMask: [.borderless],
                               backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 1000, height: 600))
        let steps = try pausedSteps()
        let host = NSHostingView(rootView: Page(model: model, manager: manager, wash: wash, steps: steps))
        host.frame = NSRect(x: 0, y: 0, width: 1000, height: 560)
        let field = NSTextField(frame: NSRect(x: 0, y: 570, width: 200, height: 22))
        content.addSubview(host); content.addSubview(field)
        window.contentView = content
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        manager.setFocus(slots[0])
        func settle() async throws {
            for _ in 0..<4 { try await Task.sleep(for: .milliseconds(40)); host.layoutSubtreeIfNeeded() }
        }
        try await settle()

        func click(_ index: Int) async throws {
            let view = try #require(manager.view(for: slots[index]))
            try #require(view.window === window && view.bounds.width > 50 && view.bounds.height > 50, "Shell \(index) is not on screen")
            let point = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
            let hit = try #require(content.hitTest(content.convert(point, from: nil)))
            #expect(hit === view, "The click at \(point) reaches \(hit) instead of shell \(index)")
            // Straight to the view AppKit would pick: `sendEvent` drops a first click while the test app is inactive.
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1))
                if type == .leftMouseDown { hit.mouseDown(with: event) } else { hit.mouseUp(with: event) }
            }
            try await settle()
        }
        func holder() -> String {
            slots.firstIndex { manager.view(for: $0) === window.firstResponder }.map { "shell \($0)" }
                ?? String(describing: window.firstResponder)
        }
        #expect(holder() == "shell 0")
        // Opening a worktree focuses its terminal without a click, and the pause goes on.
        #expect(steps.highlightedID != nil)
        #expect(steps.hold != nil)
        for index in (shells == 1 ? [0] : [2, 0, 1, 2]) {
            try await click(index)
            // The first click for a single shell is in the pane that already has focus.
            #expect(steps.highlightedID == nil, "A click in a terminal gives up the pending row")
            #expect(holder() == "shell \(index)")
            #expect(model.entry.focusedPaneSlotID == slots[index])
        }
        for index in slots.indices {
            try #require(window.makeFirstResponder(field))
            try await settle()
            #expect(field.currentEditor() != nil, "The field keeps the keyboard until a click")
            try await click(index)
            #expect(holder() == "shell \(index)")
        }
    }

    /// Two presses in: one row opened, the next highlighted, and a pause that outlasts the test.
    private func pausedSteps() throws -> SidebarStepController {
        let steps = SidebarStepController(sleep: { _ in try await Task.sleep(for: .seconds(60)) })
        let rows = MergedWorktreeList.build(rows: ["a", "b", "c"].map {
            WorktreePanes(path: "/" + $0, displayName: $0, repoDisplayName: "app", displayBranch: $0, state: .running,
                          isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil)
        }, availability: { _ in .reachable }, projectIsOnSeveralHosts: false).temporary
            .map { WorktreeStepRow(projectID: "p", row: $0) }
        steps.source = .init(rows: { rows }, selectedID: { rows[0].row.id }, currentHold: { WorktreeActivitySections().hold },
                             highlight: { _ in }, returnTo: { _ in }, open: { _ in })
        steps.step(forward: true)
        steps.step(forward: true)
        try #require(steps.highlightedID != nil)
        return steps
    }
}
