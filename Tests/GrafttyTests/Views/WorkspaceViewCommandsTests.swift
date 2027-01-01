import AppKit
@testable import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol
import SwiftUI
import Testing
@testable import Graftty

@MainActor
struct WorkspaceViewCommandsTests {
    private let shortcut = KeyboardShortcut("t", modifiers: [.control, .command])

    @Test("@spec TERM-8.20: The View menu shall list Show Agents as Chat and Show Agents as Terminal with a check on the current mode; choosing the other mode shall set it, and choosing the current mode shall keep it and end every terminal visit.")
    func theMenuListsBothModes() {
        let views = scratchAgentViews(.terminal)
        func items() -> [WorkspaceViewCommands.AgentViewItem] {
            WorkspaceViewCommands.agentViewItems(views, focusedAgentHasChat: { true })
        }
        #expect(items().map(\.title) == ["Show Agents as Chat", "Show Agents as Terminal"])
        #expect(items().map(\.isCurrent) == [false, true])

        items()[0].choose()
        #expect(views.state.mode == .chat)
        #expect(items().map(\.isCurrent) == [true, false])

        let tab = AgentTabKey(host: nil, worktreePath: "/repo", session: "one")
        views.visit(tab, reason: .chosen, needsInput: false)
        items()[0].choose()
        #expect(views.state.mode == .chat)
        #expect(views.state.visits.isEmpty)
        items()[1].choose()
        #expect(views.state.mode == .terminal)
    }

    @Test("@spec TERM-8.21: When the user presses Control-Command-T on Mac or chooses Switch Chat and Terminal in the View menu, the application shall change between Chat and Terminal mode, once for each press however quickly the presses follow each other.")
    func everyPressOfTheShortcutFlips() throws {
        for mode in [AgentViewMode.chat, .terminal] {
            let views = scratchAgentViews(mode)
            let menu = try viewMenu(views, shortcut: shortcut)
            #expect(menu.items.prefix(3).map(\.title) == ["Show Agents as Chat", "Show Agents as Terminal", "Switch Chat and Terminal"])
            #expect(menu.items.filter { !$0.keyEquivalent.isEmpty }.map(\.title) == ["Switch Chat and Terminal"])
            var expected = mode
            for press in 1...8 {
                // The menu is never updated between presses, as when it stays closed.
                let item = try #require(menu.items.first { $0.keyEquivalent == "t" && $0.keyEquivalentModifierMask == [.control, .command] })
                let action = try #require(item.action)
                #expect(NSApp.sendAction(action, to: item.target, from: item))
                expected = expected == .chat ? .terminal : .chat
                #expect(views.state.mode == expected, "press \(press)")
            }
        }
    }

    @Test("@spec TERM-8.22: If Ghostty's configuration gives Control-Command-T to an action the application knows, then that action shall keep the chord and Switch Chat and Terminal shall have no shortcut.")
    func aGhosttyBindingKeepsTheChord() throws {
        #expect(WorkspaceViewCommands.agentViewShortcut(besides: .empty) == shortcut)
        // A menu command, and an action that is in no menu.
        for bound in ["new_split:right", "scroll_to_top"] {
            func bridge(_ modifiers: ShortcutModifiers) -> GhosttyKeybindBridge {
                GhosttyKeybindBridge { $0 == bound ? ShortcutChord(key: "t", modifiers: modifiers) : nil }
            }
            #expect(WorkspaceViewCommands.agentViewShortcut(besides: bridge([.control, .command])) == nil)
            #expect(WorkspaceViewCommands.agentViewShortcut(besides: bridge([.command])) == shortcut)
        }

        let views = scratchAgentViews(.terminal)
        let menu = try viewMenu(views, shortcut: nil)
        #expect(menu.items.allSatisfy { $0.keyEquivalent.isEmpty })
        let item = try #require(menu.items.first { $0.title == "Switch Chat and Terminal" })
        let action = try #require(item.action)
        #expect(NSApp.sendAction(action, to: item.target, from: item))
        #expect(views.state.mode == .chat)
    }

    /// The View menu's own items, built by SwiftUI into a menu that is never opened.
    private func viewMenu(_ views: AgentViewStore, shortcut: KeyboardShortcut?) throws -> NSMenu {
        _ = NSApplication.shared
        guard #available(macOS 14.4, *) else { throw CancellationError() }
        let menu = NSHostingMenu(rootView: WorkspaceViewCommands(views: views, agentViewShortcut: shortcut) { true })
        menu.delegate?.menuNeedsUpdate?(menu)
        return menu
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

        // A paired Mac's shell was in front when the window left for a page with nothing selected.
        window.remoteAgentHasChat = false
        window.leaveRemoteWorktree()
        #expect(window.focusedAgentHasChat(in: AppState()))
    }

    @Test("@spec LAYOUT-1.25: While several Mac windows are open, the application shall show the notice about a change of mode only in the active one.")
    func onlyTheActiveWindowShowsTheNotice() async throws {
        _ = NSApplication.shared
        let name = "WorkspaceViewCommandsTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        // Its notices never expire, so a slow run cannot lose one.
        let views = AgentViewStore(defaults: defaults, sleep: { _ in throw CancellationError() }, announcer: { _ in })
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
        func expectShown(_ expected: [Bool]) async throws {
            let text = try #require(views.notice?.text)
            var shown: [Bool] = []
            for _ in 0..<100 where shown != expected {
                try await Task.sleep(for: .milliseconds(20))
                shown = try hosts.map { try accessibilityLabels(in: #require($0.contentView)).contains(text) }
            }
            #expect(shown == expected)
        }
        for active in [0, 1] {
            windows.makeActive(selections[active])
            views.setMode(active == 0 ? .chat : .terminal, focusedAgentHasChat: true)
            try await expectShown([active == 0, active == 1])
        }
        // The same notice follows the user to another window.
        windows.makeActive(selections[0])
        try await expectShown([true, false])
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
