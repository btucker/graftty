import AppKit
import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol
import SwiftUI
import Testing
@testable import Graftty

@MainActor
struct CloseCommandTests {
    private func shortcuts(_ chords: [GhosttyAction: ShortcutChord]) -> [GhosttyAction: KeyboardShortcut] {
        NavigationCommandShortcutPolicy.hostShortcutWinners(commands: GrafttyApp.macHostShortcutCommands,
                                                            bridge: GhosttyKeybindBridge(chords: chords))
    }

    @Test("@spec KEY-1.3: Application-level menu keyboard shortcuts (Cmd+D split, Cmd+W close pane, Shift+Cmd+W close window, Shift+Cmd+O add project, and pane navigation shortcuts) shall be matched by AppKit's menu `keyEquivalent` interception before the keyDown event reaches the terminal, so menu shortcuts override any conflicting libghostty keybinding. Close Pane and Close Window shall use the chords that Ghostty's configuration gives to `close_surface` and `close_window`.")
    func closeShortcutsFollowGhostty() {
        let defaults = shortcuts([.closeSurface: ShortcutChord(key: "w", modifiers: .command),
                                  .closeWindow: ShortcutChord(key: "w", modifiers: [.command, .shift])])
        #expect(defaults[.closeSurface] == KeyboardShortcut("w"))
        #expect(defaults[.closeWindow] == KeyboardShortcut("w", modifiers: [.command, .shift]))
        let custom = shortcuts([.closeSurface: ShortcutChord(key: "x", modifiers: [.command, .shift]),
                                .closeWindow: ShortcutChord(key: "w", modifiers: .command)])
        #expect(custom[.closeSurface] == KeyboardShortcut("x", modifiers: [.command, .shift]))
        #expect(custom[.closeWindow] == KeyboardShortcut("w"))
    }

    /// If any other window group keeps its default commands, SwiftUI restores its own Close item, which holds
    /// Command-W, and silently drops Close Window. The scene list is part of the app's type, so this reads the real one.
    @Test func onlyTheMainWindowGroupAddsFileMenuCommands() {
        let scenes = String(reflecting: GrafttyApp.Body.self)
        func count(_ type: String) -> Int { scenes.components(separatedBy: type).count - 1 }
        #expect(count("SwiftUI.WindowGroup<") >= 2)
        #expect(count("CommandsRemovedModifier") == count("SwiftUI.WindowGroup<") + count("SwiftUI.Window<")
            + count("SwiftUI.DocumentGroup<") - 1)
    }

    @Test("@spec TERM-8.19: The application shall reserve Cmd+Comma for its own Settings, and shall list Open Ghostty Settings with a shortcut only when Ghostty's configuration gives `open_config` another chord.")
    func commandCommaBelongsToSettings() {
        #expect(shortcuts([.openConfig: ShortcutChord(key: "comma", modifiers: .command)])[.openConfig] == nil)
        #expect(shortcuts([.openConfig: ShortcutChord(key: "comma", modifiers: [.command, .option])])[.openConfig]
            == KeyboardShortcut(",", modifiers: [.command, .option]))
    }

    @Test("@spec LAYOUT-5.9: When the user invokes Close Pane while the key window shows no focused pane, such as Settings, an empty main window, a connecting screen in place of a worktree, or a page whose only shell is in the hidden terminal drawer, the application shall close that window and leave the panes that it does not show open.")
    func closePaneClosesAWindowWithoutPanes() {
        let selection = WorkspaceWindowSelection(), windows = WorkspaceWindows()
        let main = NSWindow(), settings = NSWindow()
        windows.attach(selection, to: main)
        windows.makeActive(selection)
        func target(_ key: NSWindow?, hasPane: Bool) -> CloseCommandTarget {
            .resolve(keyWindow: key, active: windows.active, hasPane: hasPane)
        }
        #expect(target(main, hasPane: true) == .pane)
        #expect(target(main, hasPane: false) == .window)
        // The main window stays the active workspace while Settings has the keyboard.
        #expect(target(settings, hasPane: true) == .window)
        #expect(target(nil, hasPane: true) == .window)
    }

    @Test func aCoveredPaneCannotBeClosed() {
        let selection = WorkspaceWindowSelection(), windows = WorkspaceWindows()
        #expect(!selection.showsCloseablePane(localPane: nil))
        // A remote tab counts without a terminal, so Chat doesn't close the whole window.
        selection.closeRemoteTab = {}
        #expect(selection.showsCloseablePane(localPane: nil))
        // The worktree stays selected behind a connecting screen.
        selection.coversPanes = true
        #expect(!selection.showsCloseablePane(localPane: nil))
        windows.select(UUID(), in: selection)
        #expect(!selection.showsCloseablePane(localPane: PaneSlotID()))
        selection.coversPanes = false
        #expect(selection.showsCloseablePane(localPane: PaneSlotID()))
        #expect(!selection.showsCloseablePane(localPane: nil))
    }

    /// The page then says "No active agents". Command-W there ended the hidden shell.
    @Test func aShellInTheHiddenDrawerIsNotShown() {
        let shell = PaneSlotID()
        var worktree = WorktreeEntry(path: "/repo/wt", branch: "wt", state: .running, splitTree: SplitTree(root: .leaf(shell)))
        #expect(worktree.shownPresentationPane == shell)
        var layout = WorkspaceLayout<PaneSlotID>()
        layout.addTerminal(shell)
        layout.select(shell)
        worktree.workspaceLayout = layout
        worktree.focusedPaneSlotID = shell
        #expect(worktree.shownPresentationPane == shell)
        layout.hideDrawer()
        worktree.workspaceLayout = layout
        #expect(worktree.presentationPane == shell)
        #expect(worktree.shownPresentationPane == nil)
    }

    private final class CountingWindow: NSWindow {
        var closes = 0
        override func performClose(_ sender: Any?) { closes += 1 }
    }

    @Test("@spec LAYOUT-5.10: When the user invokes Close All (Option+Cmd+W, unless Ghostty's configuration gives that chord to a menu command), the application shall close every open window that has a close button and shall leave the panes open.")
    func closeAllClosesEveryWindow() {
        func window(_ style: NSWindow.StyleMask, shown: Bool = true) -> CountingWindow {
            let window = CountingWindow(contentRect: .init(x: -10000, y: -10000, width: 300, height: 200),
                                        styleMask: style, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            if shown { window.orderFront(nil) }
            return window
        }
        let windows = [window([.titled, .closable]), window([.titled, .closable]),
                       window(.borderless), window([.titled, .closable], shown: false)]
        defer { windows.forEach { $0.orderOut(nil) } }
        CloseCommandTarget.closeAll(windows)
        #expect(windows.map(\.closes) == [1, 1, 0, 0])

        let optionCommandW = KeyboardShortcut("w", modifiers: [.command, .option])
        #expect(CloseAllButton.shortcut(besides: [.closeSurface: KeyboardShortcut("w")]) == optionCommandW)
        #expect(CloseAllButton.shortcut(besides: [.closeSurface: optionCommandW]) == nil)
    }

    @Test("Command-W closes a window without panes when Ghostty gives Close Pane another shortcut", arguments: [true, false])
    func commandWWorksWithoutAMenuItem(isEnabled: Bool) async throws {
        _ = NSApplication.shared
        var closed = 0
        let window = NSWindow(contentRect: .init(x: -10000, y: -10000, width: 300, height: 200),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Text("Settings").background {
            CloseWindowShortcut(isEnabled: isEnabled) { closed += 1 }
        })
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try await Task.sleep(for: .milliseconds(150))
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "w", charactersIgnoringModifiers: "w",
            isARepeat: false, keyCode: 13))
        // SwiftUI installs the shortcut on a later main-actor turn, which other
        // tests can delay. A key it does not handle yet has no effect.
        var handled = window.performKeyEquivalent(with: event)
        for _ in 0..<500 where isEnabled && !handled {
            try await Task.sleep(for: .milliseconds(20))
            handled = window.performKeyEquivalent(with: event)
        }
        #expect(handled == isEnabled)
        #expect(closed == (isEnabled ? 1 : 0))
    }
}
