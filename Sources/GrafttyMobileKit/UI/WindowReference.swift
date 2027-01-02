#if canImport(UIKit)
import SwiftUI
import UIKit

/// The window a page is in, for the choices only the active window may make.
@MainActor
final class WindowReference {
    weak var view: UIView?
    /// Side by side, both windows are on screen and each has a key window of
    /// its own. Only the one in use has the active appearance.
    var isActive: Bool { view?.traitCollection.activeAppearance != .inactive }
    private weak var coverThatTookKeyboard: UIViewController?
    private var page: UIViewController? {
        sequence(first: view as UIResponder?, next: { $0?.next }).lazy.compactMap { $0 as? UIViewController }.first
    }
    /// Whether something on the page takes typing. A sheet over the page is a
    /// page of its own.
    var pageHasKeyboard: Bool { page?.view.focusedResponder is UIKeyInput }
    /// Whether a text field on the page had the keyboard until the sheet now over the page opened.
    var coverTookKeyboard: Bool { coverThatTookKeyboard.map { $0 === page?.presentedViewController } ?? false }

    func editingEnded(in field: Any?) {
        guard let field = field as? UIView, let page, field.isDescendant(of: page.view) else { return }
        coverThatTookKeyboard = page.presentedViewController
    }
}

struct WindowReader: UIViewRepresentable {
    let window: WindowReference
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        window.view = view
        return view
    }
    func updateUIView(_ view: UIView, context: Context) {}
}
#endif
