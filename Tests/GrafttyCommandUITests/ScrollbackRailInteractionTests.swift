import CoreGraphics
import Testing
@testable import GrafttyCommandUI

@Suite struct ScrollbackRailInteractionTests {
    typealias Rail = ScrollbackRailInteraction

    @Test(arguments: [
        (Rail.closed, Rail.Event.tap(10), Rail.browsing(10)),
        (.closed, .hold(10), .scrubbing(10)),
        (.closed, .drag(10), .scrubbing(10)),
        (.closed, .release, .closed),
        (.closed, .dismiss, .closed),
        (.browsing(5), .tap(10), .browsing(10)),
        (.browsing(5), .hold(10), .scrubbing(10)),
        (.browsing(5), .drag(10), .scrubbing(10)),
        (.browsing(5), .release, .browsing(5)),
        (.browsing(5), .dismiss, .closed),
        (.scrubbing(5), .tap(10), .scrubbing(5)),
        (.scrubbing(5), .hold(10), .scrubbing(5)),
        (.scrubbing(5), .drag(10), .scrubbing(10)),
        (.scrubbing(5), .release, .closed),
        (.scrubbing(5), .dismiss, .closed),
    ]) func transitions(from: Rail, event: Rail.Event, to: Rail) {
        var rail = from
        let scrollY = rail.handle(event)
        #expect(rail == to)
        // Only a drag moves the page.
        #expect(scrollY == (event == .drag(10) ? 10 : nil))
    }

    @Test func onlyAnOpenMapHasAFocus() {
        #expect(Rail.closed.focusY == nil)
        #expect(Rail.browsing(3).focusY == 3)
        #expect(Rail.scrubbing(4).focusY == 4)
    }
}
