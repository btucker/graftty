import GrafttyProtocol
import SwiftUI

/// Keeps Ghostty's other pane-cycling shortcuts working without listing Next
/// Pane and Previous Pane again in the menu bar. AppKit offers a shortcut to
/// the window's views before the menus, so these work whatever has focus.
struct UnlistedPaneShortcuts: View {
    let shortcuts: [GhosttyAction: KeyboardShortcut]
    let perform: (GhosttyCommandRegistry.Entry) -> Void

    var body: some View {
        ForEach(GhosttyCommandRegistry.macUnlistedPaneActions, id: \.action) { command in
            if let shortcut = shortcuts[command.action] {
                Button(command.label) { perform(command) }.keyboardShortcut(shortcut)
            }
        }
        .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
    }
}
