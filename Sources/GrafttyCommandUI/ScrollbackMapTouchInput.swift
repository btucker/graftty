#if canImport(UIKit)
import SwiftUI
import UIKit

/// Reads touches for the mobile scrollback map from recognizers on the screen that holds it.
/// The map itself takes no touches: a view that claims one cannot give a scroll back to the page.
struct ScrollbackMapTouchInput: UIViewRepresentable {
    let isOpen: Bool
    /// Visible preview cards, in this view's coordinates.
    let cards: [CGRect]
    let onEvent: (ScrollbackRailInteraction.Event) -> Void
    let onHover: (CGFloat?) -> Void

    func makeUIView(context: Context) -> ScrollbackMapTouchView { ScrollbackMapTouchView() }

    func updateUIView(_ view: ScrollbackMapTouchView, context: Context) {
        view.isOpen = isOpen
        view.cards = cards
        view.isRightToLeft = context.environment.layoutDirection == .rightToLeft
        view.acceptsTouches = context.environment.scrollbackRailAcceptsTouches
        view.onEvent = onEvent
        view.onHover = onHover
    }

    static func dismantleUIView(_ view: ScrollbackMapTouchView, coordinator: ()) { view.detach() }
}

final class ScrollbackMapTouchView: UIView, UIGestureRecognizerDelegate {
    enum Zone { case rail, card, page }
    enum DragIntent: Equatable {
        case scrub, dismiss
        /// A drag along a card does nothing, and keeps the card from being chosen.
        case ignore
        /// The page scrolls, or the agents panel opens.
        case leaveToPage
    }

    /// The idle strip draws eight points; a thumb beside it is usually scrolling the page.
    static let closedTouchWidth: CGFloat = 28
    /// A resting finger wobbles this far without meaning to drag.
    private static let holdSlop: CGFloat = 4

    var isOpen = false
    var cards: [CGRect] = []
    var isRightToLeft = false
    var acceptsTouches = true
    var onEvent: (ScrollbackRailInteraction.Event) -> Void = { _ in }
    var onHover: (CGFloat?) -> Void = { _ in }

    private(set) lazy var tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
    private(set) lazy var hold = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
    private(set) lazy var drag = UIPanGestureRecognizer(target: self, action: #selector(dragged(_:)))
    private(set) lazy var hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:)))
    private lazy var haptic = UIImpactFeedbackGenerator(style: .light)
    private var dragStart = CGPoint.zero
    private var dragIntent = DragIntent.ignore
    /// The height a hold began at, until the finger leaves it.
    private var restingY: CGFloat?

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        hold.minimumPressDuration = 0.2
        drag.maximumNumberOfTouches = 1
        for recognizer in recognizers { recognizer.delegate = self }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var recognizers: [UIGestureRecognizer] { [tap, hold, drag, hover] }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        detach()
        guard window != nil else { return }
        // The enclosing screen, so a sheet over it keeps its own touches.
        let controller = sequence(first: self as UIResponder, next: \.next).first { $0 is UIViewController }
        let screen = (controller as? UIViewController)?.view ?? window
        for recognizer in recognizers { screen?.addGestureRecognizer(recognizer) }
    }

    func detach() {
        for recognizer in recognizers { recognizer.view?.removeGestureRecognizer(recognizer) }
    }

    func zone(at point: CGPoint) -> Zone {
        if isOpen, cards.contains(where: { $0.contains(point) }) { return .card }
        let width = isOpen ? bounds.width : min(bounds.width, Self.closedTouchWidth)
        let strip = CGRect(x: isRightToLeft ? 0 : bounds.width - width, y: 0, width: width, height: bounds.height)
        return strip.contains(point) ? .rail : .page
    }

    func intent(from start: CGPoint, to end: CGPoint) -> DragIntent {
        let outward = (end.x - start.x) * (isRightToLeft ? -1 : 1)
        let isVertical = abs(end.y - start.y) >= abs(outward)
        if !isVertical, outward > 0 { return .dismiss }
        switch zone(at: start) {
        case .card: return .ignore
        case .rail: return isVertical ? .scrub : .leaveToPage
        case .page: return .leaveToPage
        }
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard acceptsTouches else { return false }
        let point = touch.location(in: self)
        switch recognizer {
        case tap: return isOpen ? zone(at: point) != .card : zone(at: point) == .rail
        case hold: return !isOpen && zone(at: point) == .rail
        case drag:
            dragStart = point
            return isOpen
        default: return true
        }
    }

    override func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard recognizer === drag else { return true }
        dragIntent = intent(from: dragStart, to: drag.location(in: self))
        guard dragIntent == .leaveToPage else { return true }
        // Failing here hands the same touch to the page.
        onEvent(.dismiss)
        return false
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        recognizer === hover || other.delegate is ScrollbackMapTouchView
    }

    /// The page's own gestures wait for the map's, so a tap here never also moves the keyboard
    /// and a swipe never also goes Back. Scrolling waits only while the map is open.
    func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        // The window's own recognizers are the system's edge gestures.
        guard !(other.delegate is ScrollbackMapTouchView), !(other.view is UIWindow) else { return false }
        switch recognizer {
        case tap: return !(other is UIPanGestureRecognizer || other is UISwipeGestureRecognizer)
        case drag: return true
        default: return false
        }
    }

    @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
        let point = recognizer.location(in: self)
        onEvent(zone(at: point) == .rail ? .tap(point.y) : .dismiss)
    }

    @objc private func held(_ recognizer: UILongPressGestureRecognizer) {
        let y = recognizer.location(in: self).y
        switch recognizer.state {
        case .began:
            haptic.impactOccurred()
            restingY = y
            onEvent(.hold(y))
        case .changed:
            if let restingY, abs(y - restingY) < Self.holdSlop { return }
            restingY = nil
            onEvent(.drag(y))
        case .ended, .cancelled, .failed: onEvent(.release)
        default: break
        }
    }

    @objc private func dragged(_ recognizer: UIPanGestureRecognizer) {
        switch (dragIntent, recognizer.state) {
        case (.dismiss, .began): onEvent(.dismiss)
        case (.scrub, .began), (.scrub, .changed): onEvent(.drag(recognizer.location(in: self).y))
        case (.scrub, .ended), (.scrub, .cancelled), (.scrub, .failed): onEvent(.release)
        default: break
        }
    }

    @objc private func hovered(_ recognizer: UIHoverGestureRecognizer) {
        let point = recognizer.location(in: self)
        let isOver = acceptsTouches && [.began, .changed].contains(recognizer.state) && zone(at: point) == .rail
        onHover(isOver ? point.y : nil)
    }
}
#endif
