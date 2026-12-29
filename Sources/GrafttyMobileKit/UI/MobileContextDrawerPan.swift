#if canImport(UIKit)
import GhosttyTerminal
import GrafttyCommandUI
import SwiftUI
import UIKit

/// Reads the agents panel's drags from a recognizer on the screen that holds it. It sees touches
/// that begin on the page, the panel or a card, and can still decline one so that it scrolls.
struct MobileContextDrawerPan: UIViewRepresentable {
    enum Event: Equatable {
        case began, moved(inward: CGFloat), ended(inwardSpeed: CGFloat), cancelled
    }

    let isEnabled: Bool
    let isOpen: Bool
    let onEvent: (Event) -> Void

    func makeUIView(context: Context) -> MobileContextDrawerPanView { MobileContextDrawerPanView() }

    func updateUIView(_ view: MobileContextDrawerPanView, context: Context) {
        view.isEnabled = isEnabled
        view.isOpen = isOpen
        view.isRightToLeft = context.environment.layoutDirection == .rightToLeft
        view.onEvent = onEvent
    }

    static func dismantleUIView(_ view: MobileContextDrawerPanView, coordinator: ()) { view.detach() }
}

final class MobileContextDrawerPanView: UIView, UIGestureRecognizerDelegate {
    var isEnabled = false
    var isOpen = false
    var isRightToLeft = false
    var onEvent: (MobileContextDrawerPan.Event) -> Void = { _ in }
    private(set) lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        pan.maximumNumberOfTouches = 1
        // A pointer drag selects text, and has the header's button and the page beside the panel to click.
        pan.allowedTouchTypes = [UITouch.TouchType.direct, .pencil].map { NSNumber(value: $0.rawValue) }
        pan.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        detach()
        if window != nil { enclosingScreen?.addGestureRecognizer(pan) }
    }

    func detach() { pan.view?.removeGestureRecognizer(pan) }

    private func inward(_ x: CGFloat) -> CGFloat { isRightToLeft ? x : -x }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // Selected text can end at the edge, and its handle is dragged along the line.
        guard isEnabled, !UITerminalView.isTouchSelectionHandle(touch.view), let screen = recognizer.view else { return false }
        let x = touch.location(in: screen).x
        return MobileContextDrawerGesture.canStart(isOpen: isOpen, distanceFromEdge: isRightToLeft ? x : screen.bounds.width - x)
    }

    override func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard recognizer === pan else { return true }
        let moved = pan.translation(in: pan.view)
        return MobileContextDrawerGesture.shouldBegin(isOpen: isOpen, inward: inward(moved.x), vertical: moved.y)
    }

    /// Scrolling and Back wait until this drag has declined the touch. Taps and long presses do not:
    /// a card's menu opens under a finger that never moves.
    func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        // The window's own recognizers are the system's edge gestures. The rail's already wait for no one.
        guard !(other.view is UIWindow), !other.belongsToScrollbackRail else { return false }
        return other is UIPanGestureRecognizer || other is UISwipeGestureRecognizer
    }

    @objc private func panned(_ recognizer: UIPanGestureRecognizer) {
        let moved = inward(recognizer.translation(in: recognizer.view).x)
        switch recognizer.state {
        case .began:
            onEvent(.began)
            onEvent(.moved(inward: moved))
        case .changed: onEvent(.moved(inward: moved))
        case .ended: onEvent(.ended(inwardSpeed: inward(recognizer.velocity(in: recognizer.view).x)))
        case .cancelled, .failed: onEvent(.cancelled)
        default: break
        }
    }
}

/// Remembers which view had the keyboard while something covers it.
@MainActor
struct KeyboardFocusMemory {
    private weak var view: UIView?

    /// Puts the keyboard away, remembering who had it.
    mutating func resign() {
        let finder = FirstResponderFinder()
        UIApplication.shared.sendAction(#selector(UIResponder.reportFirstResponder(_:)), to: nil, from: finder, for: nil)
        remember(finder.view)
        view?.resignFirstResponder()
    }

    mutating func remember(_ view: UIView?) { self.view = view }

    /// Gives the keyboard back, once, to a view still on screen.
    mutating func restore() {
        if let view, view.window != nil { view.becomeFirstResponder() }
        view = nil
    }

    mutating func forget() { view = nil }
}

private final class FirstResponderFinder: NSObject { weak var view: UIView? }

private extension UIResponder {
    @objc func reportFirstResponder(_ sender: Any?) {
        guard isFirstResponder else { return }
        (sender as? FirstResponderFinder)?.view = self as? UIView
    }
}
#endif
