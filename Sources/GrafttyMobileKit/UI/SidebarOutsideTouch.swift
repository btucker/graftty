#if canImport(UIKit)
import SwiftUI
import UIKit

/// Reports a finger beside the iPad sidebar without taking part in gesture
/// recognition. Menus, popovers, and sheets lie outside the root view, so a
/// touch in one the sidebar opened doesn't count.
final class SidebarOutsideTouchRecognizer: UIGestureRecognizer, UIGestureRecognizerDelegate {
    weak var sidebar: UIView?
    var onTouchOutside: () -> Void = {}

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches {
            if let view = touch.view { noteTouch(at: touch.location(in: view), in: view) }
        }
        state = .failed
    }

    func noteTouch(at point: CGPoint, in view: UIView) {
        guard let sidebar, let root = sidebar.window?.rootViewController?.view, view.isDescendant(of: root) else { return }
        // The sidebar's navigation bar sits above this view, in the same column.
        let x = sidebar.convert(point, from: view).x
        if x < sidebar.bounds.minX || x >= sidebar.bounds.maxX { onTouchOutside() }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

/// Goes behind the iPad sidebar to report a touch anywhere beside it.
struct SidebarOutsideTouch: UIViewRepresentable {
    let isObserving: Bool
    let onTouch: () -> Void

    final class Marker: UIView {
        let recognizer = SidebarOutsideTouchRecognizer()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            recognizer.view?.removeGestureRecognizer(recognizer)
            recognizer.sidebar = self
            window?.addGestureRecognizer(recognizer)
        }
    }

    func makeUIView(context: Context) -> Marker {
        let marker = Marker()
        marker.isUserInteractionEnabled = false
        return marker
    }

    func updateUIView(_ marker: Marker, context: Context) {
        marker.recognizer.onTouchOutside = onTouch
        marker.recognizer.isEnabled = isObserving
    }

    static func dismantleUIView(_ marker: Marker, coordinator: ()) {
        marker.recognizer.view?.removeGestureRecognizer(marker.recognizer)
    }
}
#endif
