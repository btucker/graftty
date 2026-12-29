import AppKit
import GrafttyProtocol
import SwiftUI

/// What Close Pane and its shortcut close.
@MainActor
enum CloseCommandTarget {
    case pane, window

    /// The active workspace keeps its focused pane while another window, such as
    /// Settings, has the keyboard. Closing that pane would end work out of sight.
    static func resolve(keyWindow: NSWindow?, active: WorkspaceWindowSelection?, hasPane: Bool) -> Self {
        guard hasPane, let keyWindow, keyWindow === active?.window else { return .window }
        return .pane
    }

    static func closeKeyWindow() { NSApp.keyWindow?.performClose(nil) }

    static func closeAll(_ windows: [NSWindow]) {
        for window in windows where window.styleMask.contains(.closable) && (window.isVisible || window.isMiniaturized) {
            window.performClose(nil)
        }
    }
}

/// Replaces the item that AppKit adds beside the system Close item. Without it,
/// Option-Command-W reaches the terminal, where Ghostty's default closes the pane.
struct CloseAllButton: View {
    let hostShortcuts: [GhosttyAction: KeyboardShortcut]

    var body: some View {
        Button("Close All") { CloseCommandTarget.closeAll(NSApp.windows) }
            .keyboardShortcut(Self.shortcut(besides: hostShortcuts))
    }

    static func shortcut(besides hostShortcuts: [GhosttyAction: KeyboardShortcut]) -> KeyboardShortcut? {
        let shortcut = KeyboardShortcut("w", modifiers: [.command, .option])
        return hostShortcuts.values.contains(shortcut) ? nil : shortcut
    }
}

/// Keeps Command-W closing a window that has no focused pane, even when
/// Ghostty's configuration gives Close Pane another shortcut. AppKit offers a
/// shortcut to the window's views before the menus.
struct CloseWindowShortcut: View {
    var isEnabled = true
    var close: () -> Void = { CloseCommandTarget.closeKeyWindow() }

    var body: some View {
        if isEnabled {
            Button("Close Window", action: close).keyboardShortcut("w")
                .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}
