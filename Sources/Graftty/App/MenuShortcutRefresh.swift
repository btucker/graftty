import AppKit
import GrafttyCommandUI
import Observation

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

    /// Calls `refresh` after each change of mode, which moves its shortcut to
    /// the other menu item. Without it, a second press would do nothing.
    static func follow(_ views: AgentViewStore, refresh: @escaping @MainActor () -> Void) {
        let mode = views.state.mode
        withObservationTracking { _ = views.state } onChange: { [weak views] in
            Task { @MainActor in
                guard let views else { return }
                if views.state.mode != mode { refresh() }
                follow(views, refresh: refresh)
            }
        }
    }
}
