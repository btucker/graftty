import AppKit
import GrafttyProtocol
import WebKit

/// A menu shortcut takes its key before the focused view sees it, so a Command
/// arrow press is handed back to a text editor or web page as a cursor command.
@MainActor
enum CursorKeyHandback {
    static func selector(for command: WorktreeArrowCommand) -> Selector {
        switch command {
        case .back: return #selector(NSResponder.moveToLeftEndOfLine(_:))
        case .forward: return #selector(NSResponder.moveToRightEndOfLine(_:))
        case .previous: return #selector(NSResponder.moveToBeginningOfDocument(_:))
        case .next: return #selector(NSResponder.moveToEndOfDocument(_:))
        }
    }

    /// True when a text editor or web page took the key.
    static func perform(_ command: WorktreeArrowCommand, in window: NSWindow?) -> Bool {
        guard let responder = window?.firstResponder else { return false }
        if let text = responder as? NSTextView, text.isEditable {
            // Opening a chat focuses its composer. Empty, it has no cursor to move.
            guard !text.string.isEmpty else { return false }
            text.doCommand(by: selector(for: command))
            return true
        }
        guard let page = sequence(first: responder as? NSView, next: { $0?.superview })
            .lazy.compactMap({ $0 as? WKWebView }).first else { return false }
        responder.doCommand(by: selector(for: command))
        scrollUnlessEditing(command, page: page)
        return true
    }

    /// Runs the menu item. Picking it with the mouse navigates even while an
    /// editor has focus; only a key press is the editor's to take. While stepping
    /// through worktrees, a view that takes focus as it opens must not stop a held key.
    static func route(
        _ command: WorktreeArrowCommand,
        triggeredBy event: NSEvent?,
        in window: NSWindow?,
        isStepping: Bool,
        otherwise navigate: () -> Void
    ) {
        let continuesStep = isStepping && (command == .previous || command == .next)
        if event?.type == .keyDown, !continuesStep, perform(command, in: window) { return }
        navigate()
    }

    /// The document cursor commands do nothing on a page that is only being read,
    /// where Command+Up and Command+Down scroll to either end. Whether a field has
    /// focus is known only to the page, so it is asked.
    private static func scrollUnlessEditing(_ command: WorktreeArrowCommand, page: WKWebView) {
        let scroll: Selector
        switch command {
        case .previous: scroll = #selector(NSResponder.scrollToBeginningOfDocument(_:))
        case .next: scroll = #selector(NSResponder.scrollToEndOfDocument(_:))
        case .back, .forward: return
        }
        let isEditing = "!!document.activeElement?.matches('input, textarea, :read-write')"
        page.evaluateJavaScript(isEditing, in: nil, in: .defaultClient) { [weak page] result in
            guard case .success(let value) = result, value as? Bool == false else { return }
            page?.doCommand(by: scroll)
        }
    }
}
