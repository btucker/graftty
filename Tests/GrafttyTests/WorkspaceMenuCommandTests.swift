import AppKit
import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol
import SwiftUI
import Testing
@testable import Graftty

@MainActor
struct WorkspaceMenuCommandTests {
    private final class TerminalStandIn: NSView {
        override var acceptsFirstResponder: Bool { true }
    }
    private struct StandIn: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ view: NSView, context: Context) {}
    }

    private func window(_ view: some View, width: CGFloat = 300) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: -10000, y: -10000, width: width, height: 200),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: view)
        window.orderFront(nil)
        return window
    }

    private func command(_ key: String, code: UInt16, shift: Bool = false, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: shift ? [.command, .shift] : .command,
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: key,
            charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
    }

    @Test("@spec TERM-8.17: The Mac menu bar shall list Next Pane and Previous Pane once each, and the application shall still perform the other Ghostty shortcuts for moving between panes and tabs whether a terminal or other content has keyboard focus.",
          arguments: [true, false])
    func unlistedShortcutsStillWork(terminalFocused: Bool) async throws {
        let shortcuts = NavigationCommandShortcutPolicy.hostShortcutWinners(
            commands: GhosttyCommandRegistry.macPaneFocusActions + GhosttyCommandRegistry.macUnlistedPaneActions,
            bridge: GhosttyKeybindBridge(chords: [
                .gotoSplitNext: ShortcutChord(key: "]", modifiers: [.command]),
                .previousTab: ShortcutChord(key: "k", modifiers: [.command, .shift]),
            ]))
        var performed: [GhosttyAction] = []
        let terminal = TerminalStandIn()
        let window = window(StandIn(view: terminal).background {
            UnlistedPaneShortcuts(shortcuts: shortcuts) { performed.append($0.action) }
        })
        defer { window.orderOut(nil); window.contentView = nil }
        try await Task.sleep(for: .milliseconds(150))
        window.makeFirstResponder(terminalFocused ? terminal : nil)
        #expect(window.performKeyEquivalent(with: try command("]", code: 30, in: window)))
        #expect(window.performKeyEquivalent(with: try command("k", code: 40, shift: true, in: window)))
        #expect(performed == [.gotoSplitNext, .previousTab])
        #expect(!GhosttyCommandRegistry.macPaneFocusActions.contains { ["Next Pane", "Previous Pane"].contains($0.label) })
    }

    @Test("@spec TERM-8.18: The View menu shall offer to show or hide the sidebar, the terminal drawer, and the agents column, name each item by what it will do, and disable an item while the window has nothing for it to show.")
    func viewItems() {
        var toggled: [String] = []
        let items = WorkspaceViewCommands.items(
            sidebar: .init(isShown: true) { toggled.append("sidebar") },
            terminal: .init(isShown: false) { toggled.append("terminal") },
            agents: nil)
        #expect(items.map(\.title) == ["Hide Sidebar", "Show Terminal", "Show Agents"])
        items.forEach { $0.perform?() }
        #expect(toggled == ["sidebar", "terminal"])
        #expect(items.last?.perform == nil)
    }

    private struct Strip: View {
        let count: Int
        let selected: Int
        var body: some View {
            WorkspaceTabStrip(selected: selected) {
                HStack(spacing: 0) {
                    ForEach(0..<count, id: \.self) { Text("tab \($0)").frame(width: 100, height: 30).id($0) }
                }
            }
        }
    }

    /// The window can hide the column for lack of room while the user still prefers it shown.
    @Test func agentsItemFollowsWhatTheWindowShows() {
        var column = AgentsColumnVisibility(), preferred = true
        column.detailResized(to: 500, columnWidth: 280)
        #expect(!column.isShown(preferred: preferred))
        func part() -> WorkspacePartToggle {
            .agentsColumn(Binding(get: { column }, set: { column = $0 }), preferred: Binding(get: { preferred }, set: { preferred = $0 }))
        }
        #expect(!part().isShown)
        part().toggle()
        #expect(column.isShown(preferred: preferred))
        #expect(part().isShown)
        part().toggle()
        #expect(!column.isShown(preferred: preferred))
    }

    @Test("@spec LAYOUT-2.362: When a terminal-drawer tab becomes active, the application shall scroll the tab row so that tab is fully visible.")
    func activeTabStaysInView() async throws {
        let window = window(Strip(count: 3, selected: 0))
        defer { window.orderOut(nil); window.contentView = nil }
        let host = try #require(window.contentView as? NSHostingView<Strip>)
        try await Task.sleep(for: .milliseconds(150))
        // A new tab arrives and is selected in the same update.
        host.rootView = Strip(count: 12, selected: 11)
        try await Task.sleep(for: .milliseconds(400))
        let scroll = try #require(firstScrollView(in: host))
        #expect(scroll.documentVisibleRect.maxX >= 1199)
        host.rootView = Strip(count: 12, selected: 0)
        try await Task.sleep(for: .milliseconds(400))
        #expect(scroll.documentVisibleRect.minX <= 1)
    }

    private func firstScrollView(in view: NSView) -> NSScrollView? {
        (view as? NSScrollView) ?? view.subviews.lazy.compactMap { firstScrollView(in: $0) }.first
    }

    @Test("@spec PERSIST-3.9: When the application saves its state, it shall include each pane's current title and directory, so a crash or forced quit does not lose terminal tab names.")
    func savesIncludePaneTitles() throws {
        let slot = PaneSlotID()
        let entry = WorktreeEntry(path: "/repo/wt", branch: "wt", state: .running, splitTree: SplitTree(root: .leaf(slot)))
        let state = AppState(repos: [RepoEntry(path: "/repo", displayName: "Repo", worktrees: [entry])])
        final class Saved: @unchecked Sendable { var states: [AppState] = [] }
        let saved = Saved()
        let persister = AppStatePersister(write: { saved.states.append($0) }, schedule: { _, _ in {} })
        let previous = GrafttyApp.paneTitleSource
        defer { GrafttyApp.paneTitleSource = previous }
        GrafttyApp.paneTitleSource = { [slot: PaneTitleMetadata(title: "pnpm dev", pwd: "/repo/wt/web")] }
        try GrafttyApp.$appStatePersisterOverride.withValue(persister) {
            GrafttyApp.persistAppState(state)
            try persister.flushSynchronously()
        }
        #expect(saved.states.last?.savedPaneTitleMetadata[slot]?.title == "pnpm dev")
    }
}
