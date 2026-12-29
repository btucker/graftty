#if canImport(UIKit)
import SwiftUI
import UIKit

/// Reads touches for the mobile scrollback map from recognizers on the screen that holds it.
/// The map itself takes no touches: a view that claims one cannot give a scroll back to the page.
struct ScrollbackMapTouchInput: UIViewRepresentable {
    let isOpen: Bool
    /// Visible preview cards by message, in this view's coordinates.
    let cards: [String: CGRect]
    let onEvent: (ScrollbackRailInteraction.Event) -> Void
    let onChoose: (String) -> Void
    let onHover: (CGFloat?) -> Void

    func makeUIView(context: Context) -> ScrollbackMapTouchView { ScrollbackMapTouchView() }

    func updateUIView(_ view: ScrollbackMapTouchView, context: Context) {
        view.isOpen = isOpen
        view.cards = cards
        view.isRightToLeft = context.environment.layoutDirection == .rightToLeft
        view.acceptsTouches = context.environment.scrollbackRailAcceptsTouches
        view.onEvent = onEvent
        view.onChoose = onChoose
        view.onHover = onHover
    }

    static func dismantleUIView(_ view: ScrollbackMapTouchView, coordinator: ()) { view.detach() }
}

package extension View {
    /// Keeps this control's touches when it floats over the closed map. Over the open map, a tap on
    /// it closes the map. The map reads touches from the whole screen, so it cannot see what is in front.
    func coversScrollbackRail() -> some View { background { ScrollbackRailCover() } }
}

package extension UIView {
    /// The view of the enclosing screen, so a sheet over it keeps its own touches.
    var enclosingScreen: UIView? {
        let controller = sequence(first: self as UIResponder, next: \.next).first { $0 is UIViewController }
        return (controller as? UIViewController)?.view ?? window
    }
}

package extension UIGestureRecognizer {
    var belongsToScrollbackRail: Bool { delegate is ScrollbackMapTouchView }
}

private struct ScrollbackRailCover: UIViewRepresentable {
    func makeUIView(context: Context) -> ScrollbackRailCoverView { ScrollbackRailCoverView() }
    func updateUIView(_ view: ScrollbackRailCoverView, context: Context) {}
}

final class ScrollbackRailCoverView: UIView {
    private static let all = NSHashTable<ScrollbackRailCoverView>.weakObjects()

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        Self.all.add(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    static func covers(_ point: CGPoint, in view: UIView) -> Bool {
        guard let window = view.window else { return false }
        return all.allObjects.contains { $0.window === window && $0.bounds.contains($0.convert(point, from: view)) }
    }
}

final class ScrollbackMapTouchView: UIView, UIGestureRecognizerDelegate {
    enum Zone { case rail, card, page }
    enum DragIntent: Equatable {
        case scrub, dismiss
        /// The page scrolls, or the agents panel opens.
        case leaveToPage
    }

    /// The idle strip draws eight points; a thumb beside it is usually scrolling the page.
    static let closedTouchWidth: CGFloat = 28
    /// A resting finger wobbles this far without meaning to drag.
    private static let holdSlop: CGFloat = 4
    /// A press this short that never drags is a tap, though the hold has begun by then.
    private static let longestTap: TimeInterval = 0.5

    var isOpen = false
    var cards: [String: CGRect] = [:]
    var isRightToLeft = false
    var acceptsTouches = true
    var onEvent: (ScrollbackRailInteraction.Event) -> Void = { _ in }
    var onChoose: (String) -> Void = { _ in }
    var onHover: (CGFloat?) -> Void = { _ in }

    private(set) lazy var tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
    private(set) lazy var hold = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
    private(set) lazy var drag = UIPanGestureRecognizer(target: self, action: #selector(dragged(_:)))
    private(set) lazy var hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:)))
    private lazy var haptic = UIImpactFeedbackGenerator(style: .light)
    private var dragStart = CGPoint.zero
    private var dragIntent = DragIntent.leaveToPage
    /// The height a hold began at, until the finger leaves it.
    private var restingY: CGFloat?
    /// The touch a hold is timing. Its own timestamps stay right while the main thread is busy.
    private weak var heldTouch: UITouch?
    private var pressBegan: TimeInterval = 0

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        hold.minimumPressDuration = 0.2
        // The default 10 points would take a slow scroll for a hold.
        hold.allowableMovement = Self.holdSlop
        drag.maximumNumberOfTouches = 1
        drag.allowedScrollTypesMask = .all
        for recognizer in recognizers { recognizer.delegate = self }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var recognizers: [UIGestureRecognizer] { [tap, hold, drag, hover] }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        detach()
        guard window != nil else { return }
        let screen = enclosingScreen
        for recognizer in recognizers { screen?.addGestureRecognizer(recognizer) }
    }

    func detach() {
        for recognizer in recognizers { recognizer.view?.removeGestureRecognizer(recognizer) }
    }

    private func card(at point: CGPoint) -> String? {
        isOpen ? cards.first { $0.value.contains(point) }?.key : nil
    }

    func zone(at point: CGPoint) -> Zone {
        if card(at: point) != nil { return .card }
        let width = isOpen ? bounds.width : min(bounds.width, Self.closedTouchWidth)
        let strip = CGRect(x: isRightToLeft ? 0 : bounds.width - width, y: 0, width: width, height: bounds.height)
        guard strip.contains(point) else { return .page }
        return !isOpen && ScrollbackRailCoverView.covers(point, in: self) ? .page : .rail
    }

    func intent(from start: CGPoint, to end: CGPoint) -> DragIntent {
        let outward = (end.x - start.x) * (isRightToLeft ? -1 : 1)
        let isVertical = abs(end.y - start.y) >= abs(outward)
        if !isVertical, outward > 0 { return .dismiss }
        return isVertical && zone(at: start) == .rail ? .scrub : .leaveToPage
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard acceptsTouches else { return false }
        // The terminal acts on a click as it goes down, so hold clicks back until the map passes on them.
        // Fingers go through at once: one coming down stops a scroll that is still coasting.
        recognizer.delaysTouchesBegan = touch.type == .indirectPointer
        let point = touch.location(in: self)
        switch recognizer {
        case tap: return isOpen || zone(at: point) == .rail
        case hold:
            guard !isOpen, zone(at: point) == .rail else { return false }
            heldTouch = touch
            pressBegan = touch.timestamp
            return true
        case drag:
            dragStart = point
            return isOpen
        default: return true
        }
    }

    /// A trackpad or wheel scroll is never a touch. It always scrolls the page.
    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive event: UIEvent) -> Bool {
        guard event.type == .scroll else { return true }
        if recognizer === drag, isOpen { onEvent(.dismiss) }
        return false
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
        recognizer === hover || other.belongsToScrollbackRail
    }

    /// The page's own gestures wait for the map's, so a tap here never also moves the keyboard
    /// and a swipe never also goes Back. Scrolling waits only while the map is open.
    func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        // The window's own recognizers are the system's edge gestures.
        guard !other.belongsToScrollbackRail, !(other.view is UIWindow) else { return false }
        switch recognizer {
        case tap: return !(other is UIPanGestureRecognizer || other is UISwipeGestureRecognizer)
        case drag: return true
        default: return false
        }
    }

    @objc private func tapped(_ recognizer: UITapGestureRecognizer) { tapped(at: recognizer.location(in: self)) }

    func tapped(at point: CGPoint) {
        if ScrollbackRailCoverView.covers(point, in: self) {
            // The user sees a control here, not the message behind it.
            onEvent(.dismiss)
        } else if let id = card(at: point) {
            onChoose(id)
        } else {
            onEvent(zone(at: point) == .rail ? .tap(point.y) : .dismiss)
        }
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
        case .ended, .cancelled, .failed:
            onEvent(.release)
            guard recognizer.state == .ended, let restingY, let heldTouch,
                  heldTouch.timestamp - pressBegan <= Self.longestTap else { return }
            onEvent(.tap(restingY))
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
