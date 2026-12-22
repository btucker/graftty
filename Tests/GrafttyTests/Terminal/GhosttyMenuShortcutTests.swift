import AppKit
import Testing
@testable import Graftty

@MainActor
@Suite("@spec TERM-8.16: When Ghostty keybinds load or change after the menu bar was built, the application shall refresh the menus so each command shows its shortcut and the shortcut works without first opening the menu.")
struct GhosttyMenuShortcutTests {
    private final class LateShortcut: NSObject, NSMenuDelegate {
        var shortcut = ""
        func menuNeedsUpdate(_ menu: NSMenu) { menu.items.first?.keyEquivalent = shortcut }
    }

    @Test func refreshAppliesALateShortcut() {
        // SwiftUI rewrites its menu items only from the menu delegate.
        let delegate = LateShortcut()
        let file = NSMenu(title: "File")
        file.addItem(withTitle: "Split Right", action: nil, keyEquivalent: "")
        file.delegate = delegate
        let bar = NSMenu()
        bar.addItem(withTitle: "File", action: nil, keyEquivalent: "").submenu = file
        delegate.shortcut = "d"
        MenuShortcutRefresh.apply(to: bar)
        #expect(file.items.first?.keyEquivalent == "d")
    }
}
