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
    /// Whether something on the page takes typing. A sheet over the page is a
    /// page of its own.
    var pageHasKeyboard: Bool {
        func takesTyping(_ view: UIView) -> Bool {
            (view.isFirstResponder && view is UIKeyInput) || view.subviews.contains(where: takesTyping)
        }
        let page = sequence(first: view as UIResponder?, next: { $0?.next }).lazy.compactMap { $0 as? UIViewController }.first
        return page.map { takesTyping($0.view) } ?? false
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
