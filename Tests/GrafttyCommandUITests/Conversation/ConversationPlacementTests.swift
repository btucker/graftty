import CoreGraphics
import Testing
@testable import GrafttyCommandUI

struct ConversationPlacementTests {
    private func placement(_ heights: [CGFloat]) -> ConversationPlacement {
        var placement = ConversationPlacement()
        placement.place(heights)
        return placement
    }

    @Test func findsTheRowsThatTouchARange() {
        let placement = placement([10, 20, 30, 40])
        #expect(placement.height == 100)
        #expect(placement.index(at: 0) == 0)
        #expect(placement.index(at: 10) == 1)
        #expect(placement.index(at: 59.9) == 2)
        #expect(placement.index(at: 500) == 3)
        #expect(placement.index(at: -5) == 0)
        #expect(placement.rows(from: 15, to: 35) == 1 ..< 3)
        #expect(placement.frame(of: 2, width: 300) == CGRect(x: 0, y: 30, width: 300, height: 30))
    }

    @Test func nothingPlacedHasNoRows() {
        #expect(placement([]).rows(from: 0, to: 100).isEmpty)
        #expect(placement([]).height == 0)
    }
}
