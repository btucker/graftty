import AppKit

/// SwiftUI rewrites a menu's items only when AppKit asks the menu's delegate
/// to update it, which normally happens when the user opens that menu.
/// Until then a shortcut that arrived after launch neither shows nor works.
@MainActor
enum MenuShortcutRefresh {
    static func apply(to menuBar: NSMenu?) {
        for case let menu? in menuBar?.items.map(\.submenu) ?? [] {
            menu.delegate?.menuNeedsUpdate?(menu)
        }
    }
}
