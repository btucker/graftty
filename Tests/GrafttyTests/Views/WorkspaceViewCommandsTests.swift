import AppKit
import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol
import SwiftUI
import Testing
@testable import Graftty

@MainActor
struct WorkspaceViewCommandsTests {
    private let shortcut = KeyboardShortcut("t", modifiers: [.control, .command])

    @Test("@spec TERM-8.20: The View menu shall list Show Agents as Chat and Show Agents as Terminal with a check on the current mode; choosing the other mode shall set it, and choosing the current mode shall change nothing.")
    func theMenuListsBothModes() {
        let views = scratchAgentViews(.terminal)
        func items() -> [WorkspaceViewCommands.AgentViewItem] {
            WorkspaceViewCommands.agentViewItems(views, shortcut: nil, focusedAgentHasChat: { true })
        }
        #expect(items().map(\.title) == ["Show Agents as Chat", "Show Agents as Terminal"])
        #expect(items().map(\.isCurrent) == [false, true])

        items()[0].choose()
        #expect(views.state.mode == .chat)
        #expect(items().map(\.isCurrent) == [true, false])

        let tab = AgentTabKey(host: nil, worktreePath: "/repo", session: "one")
        views.visit(tab, reason: .chosen)
        items()[0].choose()
        #expect(views.state.mode == .chat)
        #expect(views.state.visits[tab] != nil)
        items()[1].choose()
        #expect(views.state.mode == .terminal)
    }

    @Test("@spec TERM-8.21: When the user presses Control-Command-T on Mac, the application shall change between Chat and Terminal mode, unless Ghostty's configuration gives that chord to an action the application knows, which then keeps it.")
    func theShortcutBelongsToTheOtherMode() {
        #expect(WorkspaceViewCommands.agentViewShortcut(besides: .empty) == shortcut)
        // A menu command, and an action that is in no menu.
        for bound in ["new_split:right", "scroll_to_top"] {
            func bridge(_ modifiers: ShortcutModifiers) -> GhosttyKeybindBridge {
                GhosttyKeybindBridge { $0 == bound ? ShortcutChord(key: "t", modifiers: modifiers) : nil }
            }
            #expect(WorkspaceViewCommands.agentViewShortcut(besides: bridge([.control, .command])) == nil)
            #expect(WorkspaceViewCommands.agentViewShortcut(besides: bridge([.command])) == shortcut)
        }

        // The chord sits on the item it would choose, so pressing it always flips.
        for mode in [AgentViewMode.chat, .terminal] {
            let views = scratchAgentViews(mode)
            let items = WorkspaceViewCommands.agentViewItems(views, shortcut: shortcut, focusedAgentHasChat: { true })
            #expect(items.map(\.shortcut) == (mode == .chat ? [nil, shortcut] : [shortcut, nil]))
            items.first { $0.shortcut != nil }?.choose()
            #expect(views.state.mode != mode)
        }
    }

    /// SwiftUI rewrites the menu only when asked, so without a refresh the chord
    /// would stay on the item just chosen and the next press would do nothing.
    @Test func theMenuIsRefreshedAfterEachChangeOfMode() async throws {
        let views = scratchAgentViews(.terminal)
        var refreshes = 0
        MenuShortcutRefresh.follow(views) { refreshes += 1 }
        for expected in 1...3 {
            views.flip(focusedAgentHasChat: true)
            for _ in 0..<50 where refreshes < expected { try await Task.sleep(for: .milliseconds(10)) }
            #expect(refreshes == expected)
        }
        views.visit(AgentTabKey(host: nil, worktreePath: "/repo", session: "one"), reason: .chosen)
        try await Task.sleep(for: .milliseconds(50))
        #expect(refreshes == 3)
    }

    @Test("@spec LAYOUT-1.24: When the user changes the mode on Mac, the application shall take whether the focused agent has Chat from the front window's focused pane, counting a shell as having none, and treat a page with no agent or terminal in focus as if it had.")
    func theFrontWindowSaysWhetherItsAgentHasChat() {
        let agentSlot = PaneSlotID(), shell = PaneSlotID()
        var entry = WorktreeEntry(path: "/repo/wt", branch: "wt", state: .running, splitTree: SplitTree(root: .leaf(agentSlot)))
        var agent = ManagedAgent(name: "Agent", provider: .codex, parent: nil)
        agent.paneSlotID = agentSlot
        agent.providerSessionID = "thread-1"
        entry.agents = [agent]
        entry.focusedPaneSlotID = agentSlot
        entry.ensureWorkspaceLayout()
        entry.splitTree = entry.splitTree.inserting(shell, at: agentSlot, direction: .vertical)
        entry.workspaceLayout?.addTerminal(shell)
        let window = WorkspaceWindowSelection(), windows = WorkspaceWindows(agentViews: scratchAgentViews(.terminal))
        windows.select(entry.id, in: window)
        func hasChat(focusing slot: PaneSlotID) -> Bool {
            entry.workspaceLayout?.select(slot)
            return window.focusedAgentHasChat(in: AppState(repos: [RepoEntry(path: "/repo", displayName: "Repo", worktrees: [entry])]))
        }
        #expect(hasChat(focusing: agentSlot))
        #expect(!hasChat(focusing: shell))
        // A page such as a cloud agent's stands in front of the worktree.
        window.coversPanes = true
        #expect(hasChat(focusing: shell))
        window.coversPanes = false

        windows.select(nil, in: window)
        window.remoteAgentHasChat = false
        #expect(!window.focusedAgentHasChat(in: AppState()))
        window.remoteAgentHasChat = true
        #expect(window.focusedAgentHasChat(in: AppState()))
    }

    @Test("@spec LAYOUT-1.25: While several Mac windows are open, the application shall show the notice about a change of mode only in the active one.")
    func onlyTheActiveWindowShowsTheNotice() async throws {
        _ = NSApplication.shared
        let views = scratchAgentViews(.terminal)
        let windows = WorkspaceWindows(agentViews: views)
        let selections = [WorkspaceWindowSelection(), WorkspaceWindowSelection()]
        let hosts = selections.map { selection in
            let window = NSWindow(contentRect: .init(x: -10000, y: -10000, width: 400, height: 80),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: WorkspaceAgentViewNotice(windows: windows, window: selection, views: views, theme: .fallback)
                .environment(\.accessibilityEnabled, true).frame(width: 400, height: 80))
            window.orderFront(nil)
            return window
        }
        defer { hosts.forEach { $0.contentView = nil; $0.close() } }
        for active in [0, 1] {
            windows.makeActive(selections[active])
            views.setMode(active == 0 ? .chat : .terminal, focusedAgentHasChat: true)
            let text = try #require(views.notice?.text)
            try await Task.sleep(for: .milliseconds(200))
            #expect(try hosts.map { try accessibilityLabels(in: #require($0.contentView)).contains(text) } == [active == 0, active == 1])
        }
    }

    private func accessibilityLabels(in element: NSObject) -> [String] {
        func value<T>(_ name: String) -> T? {
            let selector = NSSelectorFromString(name)
            guard element.responds(to: selector) else { return nil }
            return element.perform(selector)?.takeUnretainedValue() as? T
        }
        let children: [NSObject] = value("accessibilityChildren") ?? []
        return ["accessibilityLabel", "accessibilityValue"].compactMap { value($0) as String? } + children.flatMap(accessibilityLabels)
    }
}
