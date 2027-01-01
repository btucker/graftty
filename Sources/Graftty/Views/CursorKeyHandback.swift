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
    static func perform(_ command: WorktreeArrowCommand, in window: NSWindow?, isStepping: Bool = false) -> Bool {
        guard let responder = window?.firstResponder else { return false }
        if let text = responder as? NSTextView, text.isEditable {
            guard command.isKept(byEmptyText: text.string.isEmpty, isStepping: isStepping) else { return false }
            text.doCommand(by: selector(for: command))
            return true
        }
        guard command.isKept(byEmptyText: false, isStepping: isStepping),
              let page = sequence(first: responder as? NSView, next: { $0?.superview })
            .lazy.compactMap({ $0 as? WKWebView }).first else { return false }
        responder.doCommand(by: selector(for: command))
        scrollUnlessEditing(command, page: page)
        return true
    }

    /// Runs the menu item. Picking it with the mouse navigates even while an
    /// editor has focus; only a key press is the editor's to take.
    static func route(
        _ command: WorktreeArrowCommand,
        triggeredBy event: NSEvent?,
        in window: NSWindow?,
        isStepping: Bool,
        otherwise navigate: (_ isRepeat: Bool) -> Void
    ) {
        // Only a key event may be asked whether it is a repeat.
        guard let event, event.type == .keyDown else { return navigate(false) }
        // Nothing a sheet has no use for may reach the worktrees behind it (KBD-6.10).
        let isInSheet = window?.isSheet == true
        if perform(command, in: window, isStepping: isStepping && !isInSheet) || isInSheet { return }
        navigate(event.isARepeat)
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
        let isEditing = "!!document.activeElement?.matches(':read-write')"
        page.evaluateJavaScript(isEditing, in: nil, in: .defaultClient) { [weak page] result in
            guard case .success(let value) = result, value as? Bool == false else { return }
            page?.doCommand(by: scroll)
        }
    }
}
