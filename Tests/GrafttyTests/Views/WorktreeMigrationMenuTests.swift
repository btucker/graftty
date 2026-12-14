import AppKit
import Foundation
import Testing
@testable import Graftty

@MainActor
struct WorktreeMigrationMenuTests {
    @Test("@spec LAYOUT-2.319: When the user right-clicks a sidebar worktree with other available hosts, the menu shall include a Move Worktree to submenu listing existing destination checkouts and hosts that need project setup, and omit it when no destination exists.")
    func addsMoveSubmenuWithExistingAndSetupDestinations() throws {
        let emptyMenu = NSMenu()
        WorktreeMigrationMenu.add(to: emptyMenu, destinations: [])
        #expect(emptyMenu.items.isEmpty)

        var chosen: [String] = []
        let menu = NSMenu()
        WorktreeMigrationMenu.add(to: menu, destinations: [
            .init(label: "Linux Runner", needsProjectSetup: false) { chosen.append("runner") },
            .init(label: "Build Box", needsProjectSetup: true) { chosen.append("build") },
        ])
        #expect(menu.items.count == 1)
        let moveItem = try #require(menu.items.first)
        #expect(moveItem.title == "Move Worktree to")
        let submenu = try #require(moveItem.submenu)
        #expect(submenu.items.count == 3)
        #expect(submenu.items[0].title == "Linux Runner")
        #expect(submenu.items[1].isSeparatorItem)
        #expect(submenu.items[2].title == "Build Box (Set Up Project…)")

        _ = (submenu.items[0].target as? NSObject)?.perform(submenu.items[0].action, with: submenu.items[0])
        _ = (submenu.items[2].target as? NSObject)?.perform(submenu.items[2].action, with: submenu.items[2])
        #expect(chosen == ["runner", "build"])
    }
}
