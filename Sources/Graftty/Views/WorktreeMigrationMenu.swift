import AppKit

/// Builds the "Move Worktree to" submenu on a sidebar worktree's right-click menu.
enum WorktreeMigrationMenu {
    struct Destination {
        let label: String
        let needsProjectSetup: Bool
        let action: () -> Void
    }

    @MainActor
    static func add(to menu: NSMenu, destinations: [Destination]) {
        guard !destinations.isEmpty else { return }
        let submenu = NSMenu()
        let existing = destinations.filter { !$0.needsProjectSetup }
        let setup = destinations.filter(\.needsProjectSetup)
        for target in existing {
            submenu.addItem(ClosureMenuItem(title: target.label, action: target.action))
        }
        if !existing.isEmpty && !setup.isEmpty {
            submenu.addItem(.separator())
        }
        for target in setup {
            submenu.addItem(ClosureMenuItem(title: "\(target.label) (Set Up Project…)", action: target.action))
        }
        let item = NSMenuItem(title: "Move Worktree to", action: nil, keyEquivalent: "")
        item.submenu = submenu
        menu.addItem(item)
    }
}
