import CoreGraphics
import Testing
@testable import GrafttyMobileKit

struct MobileContextDrawerTests {
    typealias Gesture = MobileContextDrawerGesture
    typealias State = MobileContextDrawerState

    @Test("@spec CONTEXT-5: When the user drags inward from the right edge on mobile, the application shall slide the sidebar of the worktree and its agents in under the finger, only for a deliberate horizontal drag, and shall preserve ordinary vertical scrolling.")
    func opensOnlyForInwardHorizontalDrag() {
        #expect(Gesture.canStart(isOpen: false, distanceFromEdge: 10))
        #expect(!Gesture.canStart(isOpen: false, distanceFromEdge: 200))
        #expect(Gesture.shouldBegin(isOpen: false, inward: 12, vertical: 3))
        #expect(!Gesture.shouldBegin(isOpen: false, inward: -12, vertical: 0))
        #expect(!Gesture.shouldBegin(isOpen: false, inward: 10, vertical: 9))

        var state = State.closed
        state.beginDrag(width: 300)
        for inward in [40.0, 120, 90] {
            state.drag(inward: inward, width: 300)
            #expect(state == .dragging(shown: inward, wasOpen: false))
        }
        state.drag(inward: 900, width: 300)
        #expect(state == .dragging(shown: 300, wasOpen: false))
    }

    @Test func closesForAnOutwardDragFromAnywhere() {
        #expect(Gesture.canStart(isOpen: true, distanceFromEdge: 380))
        #expect(Gesture.shouldBegin(isOpen: true, inward: -12, vertical: 8))
        #expect(!Gesture.shouldBegin(isOpen: true, inward: 12, vertical: 0))
        #expect(!Gesture.shouldBegin(isOpen: true, inward: -8, vertical: 12))

        var state = State.open
        state.beginDrag(width: 300)
        state.drag(inward: -100, width: 300)
        #expect(state == .dragging(shown: 200, wasOpen: true))
    }

    @Test(arguments: [
        (100.0, 0.0, State.closed), (200, 0, .open), (100, 299, .closed),
        (40, 700, .open), (280, -700, .closed),
    ]) func settlesByDistanceOrAFastSwipe(shown: Double, inwardSpeed: Double, settled: State) {
        for wasOpen in [false, true] {
            var state = State.dragging(shown: shown, wasOpen: wasOpen)
            state.endDrag(inwardSpeed: inwardSpeed, width: 300)
            #expect(state == settled)
        }
    }

    @Test func anInterruptedDragReturnsToWhereItBegan() {
        for start in [State.closed, .open] {
            var state = start
            state.beginDrag(width: 300)
            state.drag(inward: start == .open ? -200 : 200, width: 300)
            state.cancelDrag()
            #expect(state == start)
        }
        // The app closed the panel under the finger: the rest of that drag does nothing.
        var state = State.closed
        state.drag(inward: 200, width: 300)
        state.endDrag(inwardSpeed: 900, width: 300)
        #expect(state == .closed)
    }

    @Test func aDragIsAVisitOnlyIfItBeganInThePanel() {
        #expect(!State.closed.isVisit && State.open.isVisit)
        #expect(!State.dragging(shown: 290, wasOpen: false).isVisit)
        #expect(State.dragging(shown: 10, wasOpen: true).isVisit)
    }

    @Test(arguments: [(320, 256), (390, 326), (440, 376), (700, 420), (0, 0)] as [(CGFloat, CGFloat)])
    func leavesRoomToTapBesideThePanel(screen: CGFloat, panel: CGFloat) {
        #expect(Gesture.panelWidth(in: screen) == panel)
    }
}

#if canImport(UIKit)
import UIKit

@MainActor
struct MobileContextDrawerPanTests {
    @Test func onlyScrollingAndBackWaitForThePanelsDrag() {
        let view = MobileContextDrawerPanView()
        let screen = UIView(), window = UIWindow()
        func waits(_ other: UIGestureRecognizer, on host: UIView) -> Bool {
            host.addGestureRecognizer(other)
            return view.gestureRecognizer(view.pan, shouldBeRequiredToFailBy: other)
        }
        #expect(waits(UIScrollView().panGestureRecognizer, on: screen))
        #expect(waits(UIScreenEdgePanGestureRecognizer(), on: screen))
        #expect(waits(UISwipeGestureRecognizer(), on: screen))
        #expect(!waits(UILongPressGestureRecognizer(), on: screen), "A card's menu opens under a still finger")
        #expect(!waits(UITapGestureRecognizer(), on: screen))
        #expect(!waits(UIPanGestureRecognizer(), on: window), "System edge gestures never wait")
    }

    @Test func keyboardFocusReturnsOnceToAViewStillOnScreen() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let field = UITextField(frame: CGRect(x: 0, y: 0, width: 100, height: 40))
        window.rootViewController?.view.addSubview(field)
        var memory = KeyboardFocusMemory()
        memory.remember(field)
        memory.restore()
        #expect(field.isFirstResponder)

        field.resignFirstResponder()
        memory.restore()
        #expect(!field.isFirstResponder, "Focus returns once")

        memory.remember(field)
        memory.forget()
        memory.restore()
        #expect(!field.isFirstResponder, "Another screen has taken over")

        memory.remember(field)
        field.removeFromSuperview()
        memory.restore()
        #expect(!field.isFirstResponder)
    }
}
#endif
