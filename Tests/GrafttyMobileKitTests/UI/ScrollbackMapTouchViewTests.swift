#if canImport(UIKit)
import Testing
import UIKit
@testable import GrafttyCommandUI

@MainActor
@Suite struct ScrollbackMapTouchViewTests {
    typealias Zone = ScrollbackMapTouchView.Zone
    typealias Intent = ScrollbackMapTouchView.DragIntent

    /// A 44-point-wide rail whose one card sits to its left.
    private func rail(isOpen: Bool, rightToLeft: Bool = false) -> ScrollbackMapTouchView {
        let view = ScrollbackMapTouchView()
        view.frame = CGRect(x: 0, y: 0, width: 44, height: 400)
        view.isOpen = isOpen
        view.isRightToLeft = rightToLeft
        view.cards = ["message": CGRect(x: rightToLeft ? 48 : -158, y: 100, width: 154, height: 60)]
        return view
    }

    @Test(arguments: [
        (false, 40.0, Zone.rail), (false, 17, .rail), (false, 15, .page), (false, -100, .page),
        (true, 40, .rail), (true, 2, .rail), (true, -2, .page), (true, -100, .card),
    ]) func theIdleStripIsNarrowerThanTheOpenOne(isOpen: Bool, x: Double, zone: Zone) {
        #expect(rail(isOpen: isOpen).zone(at: CGPoint(x: x, y: 130)) == zone)
        // Mirrored for right-to-left layouts, where the strip is on the left edge.
        #expect(rail(isOpen: isOpen, rightToLeft: true).zone(at: CGPoint(x: 44 - x, y: 130)) == zone)
    }

    @Test(arguments: [
        (30.0, 0.0, 40.0, Intent.scrub),
        (30, 12, 3, .dismiss),
        (30, -12, 3, .leaveToPage),
        (-100, 0, 12, .leaveToPage),
        (-100, -12, 0, .leaveToPage),
        (-100, 12, 0, .dismiss),
        (-200, 0, 12, .leaveToPage),
        (-200, 12, 3, .dismiss),
    ]) func aDragMeansWhatItsStartAndDirectionSay(x: Double, dx: Double, dy: Double, intent: Intent) {
        let start = CGPoint(x: x, y: 130)
        #expect(rail(isOpen: true).intent(from: start, to: CGPoint(x: x + dx, y: 130 + dy)) == intent)
        let mirrored = CGPoint(x: 44 - x, y: 130)
        #expect(rail(isOpen: true, rightToLeft: true)
            .intent(from: mirrored, to: CGPoint(x: mirrored.x - dx, y: 130 + dy)) == intent)
    }

    @Test func aControlOverTheStripKeepsItsTouchesWhileTheMapIsClosed() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
        let view = rail(isOpen: false)
        window.addSubview(view)
        let cover = ScrollbackRailCoverView()
        cover.frame = CGRect(x: 0, y: 340, width: 32, height: 44)
        window.addSubview(cover)
        #expect(view.zone(at: CGPoint(x: 24, y: 360)) == .page)
        #expect(view.zone(at: CGPoint(x: 40, y: 360)) == .rail)
        #expect(view.zone(at: CGPoint(x: 24, y: 330)) == .rail)
        view.isOpen = true
        #expect(view.zone(at: CGPoint(x: 24, y: 360)) == .rail)
        view.isOpen = false
        cover.removeFromSuperview()
        #expect(view.zone(at: CGPoint(x: 24, y: 360)) == .rail)
    }

    @Test func aTapOnAControlOverTheOpenMapGoesToNoMessage() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
        let view = rail(isOpen: true)
        view.frame.origin.x = 346
        window.addSubview(view)
        let cover = ScrollbackRailCoverView()
        cover.frame = CGRect(x: 250, y: 120, width: 140, height: 44)
        window.addSubview(cover)
        var events: [ScrollbackRailInteraction.Event] = []
        var chosen: [String] = []
        view.onEvent = { events.append($0) }
        view.onChoose = { chosen.append($0) }
        view.tapped(at: CGPoint(x: -50, y: 130))
        view.tapped(at: CGPoint(x: 20, y: 130))
        #expect(events == [.dismiss, .dismiss])
        #expect(chosen.isEmpty)
        cover.removeFromSuperview()
        view.tapped(at: CGPoint(x: -50, y: 130))
        #expect(chosen == ["message"])
    }

    @Test func recognizersFollowTheViewOnAndOffTheScreen() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
        let controller = UIViewController()
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        let view = rail(isOpen: false)
        controller.view.addSubview(view)
        #expect([view.tap, view.hold, view.drag, view.hover].allSatisfy { $0.view === controller.view })
        view.removeFromSuperview()
        #expect([view.tap, view.hold, view.drag, view.hover].allSatisfy { $0.view == nil })
    }
}
#endif
