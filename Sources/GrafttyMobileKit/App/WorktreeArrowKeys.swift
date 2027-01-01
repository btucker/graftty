#if canImport(UIKit)
import GrafttyProtocol
import UIKit
import WebKit

/// UIKit gives Command and an arrow to a focused text field before any menu
/// command, even when the field is empty. The split view publishes these to
/// take the key back when the field has no use for it (KBD-6.5).
@MainActor
struct WorktreeArrowKeys {
    /// Finds the focused view in one layout's window. Other windows can be active beside it.
    @MainActor
    final class Window {
        weak var splitView: UIViewController?

        var focusedResponder: UIResponder? { splitView?.viewIfLoaded?.window?.focusedResponder }

        /// Whether a sheet or alert covers the layout. A popover and an active search do not.
        var isBehindSheet: Bool {
            guard let presented = splitView?.presentedViewController, !presented.isBeingDismissed else { return false }
            return presented.modalPresentationStyle != .popover && !(presented is UISearchController)
        }
    }

    let window: Window
    /// True from a step until two seconds after the last one.
    let isStepping: () -> Bool
    let perform: (WorktreeArrowCommand) -> Void

    /// The commands that outrank `responder`. Terminals publish their own, and
    /// a web page's text fields keep theirs.
    static func commands(over responder: UIResponder?, isStepping: Bool) -> [WorktreeArrowCommand] {
        let text: String
        switch responder {
        case let field as UITextField: text = field.text ?? ""
        case let view as UITextView: text = view.isEditable ? view.text : ""
        default: return []
        }
        return WorktreeArrowCommand.allCases.filter { !$0.isKept(byEmptyText: text.isEmpty, isStepping: isStepping) }
    }

    func keyCommands(over responder: UIResponder?, action: Selector) -> [UIKeyCommand] {
        // Text in a sheet keeps its keys even just after a step (KBD-6.10).
        Self.commands(over: responder, isStepping: isStepping() && !window.isBehindSheet).compactMap { command in
            guard let input = UIKeyCommandInputFromChord.input(from: command.chord) else { return nil }
            let key = UIKeyCommand(title: command.label, action: action, input: input,
                                   modifierFlags: UIKeyModifierFlags(command.chord.modifiers), propertyList: command.rawValue)
            key.wantsPriorityOverSystemBehavior = true
            return key
        }
    }

    /// A page that is only being read loses its keys to the menu, so its scrolling
    /// is done here. True when a web page has focus.
    static func scrollPage(_ command: WorktreeArrowCommand, focused responder: UIResponder?) -> Bool {
        let view = responder as? UIView ?? (responder as? UIViewController)?.view
        guard let page = sequence(first: view, next: { $0?.superview }).lazy.compactMap({ $0 as? WKWebView }).first else { return false }
        let scroll = page.scrollView
        let top = -scroll.adjustedContentInset.top
        let bottom = scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height
        switch command {
        case .previous: scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: top), animated: true)
        case .next: scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: max(top, bottom)), animated: true)
        case .back, .forward: break
        }
        return true
    }
}

extension UIView {
    /// The first responder at or below this view, including a view's own controller.
    var focusedResponder: UIResponder? {
        if isFirstResponder { return self }
        if let controller = next as? UIViewController, controller.isFirstResponder { return controller }
        // A lazy search would run the match twice at every level.
        for view in subviews {
            if let responder = view.focusedResponder { return responder }
        }
        return nil
    }
}
#endif
