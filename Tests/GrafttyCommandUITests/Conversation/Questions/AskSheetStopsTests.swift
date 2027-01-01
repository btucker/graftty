import CoreGraphics
import Testing
@testable import GrafttyCommandUI

struct AskSheetStopsTests {
    /// An iPhone with 764 points under its header.
    private func stops(asked: CGFloat = 300, plan: Bool = false, space: CGFloat = 764) -> AskSheetStops {
        .init(space: space, head: 34, title: 40, asked: asked, field: 60, hasPlan: plan)
    }

    @Test("""
    @spec CHAT-6.30: The application shall give the question's sheet four heights: only its title, low at no more than two thirds of the space \
    under the header, full, and typing.
    """)
    func thereAreFourHeights() {
        let long = stops(asked: 1200)
        #expect(long.height(.title) == 74)
        #expect(abs(long.height(.low) - 764 * 2 / 3) < 0.01)
        #expect(long.height(.full) == 764)
        #expect(long.height(.typing) == 134)
    }

    @Test func aShortQuestionIsNoTallerThanItNeeds() {
        let short = stops(asked: 200)
        #expect(short.height(.low) == 294)
        #expect(short.height(.full) == 294)
    }

    @Test func aPlanFillsTheSheetAndLeavesRoomForItsChoices() {
        let plan = stops(asked: 300, plan: true)
        #expect(plan.height(.low) == 394)
        #expect(plan.height(.full) == 764)
        #expect(plan.planHeight > 300)
        #expect(plan.choicesHeight(.full) >= 100)
        #expect(stops(plan: false).planHeight == 0)
    }

    @Test(arguments: [200, 320, 500] as [CGFloat])
    func noHeightIsLargerThanTheSpace(space: CGFloat) {
        for stop in AskSheetStop.allCases {
            let stops = stops(asked: 900, plan: true, space: space)
            #expect(stops.height(stop) <= space)
            #expect(stops.choicesHeight(stop) >= 0)
        }
    }

    @Test func lettingGoSettlesAtTheNearestHeight() {
        let plan = stops(plan: true)
        #expect(plan.settle(at: 90, velocity: 0) == .title)
        #expect(plan.settle(at: 380, velocity: 0) == .low)
        #expect(plan.settle(at: 700, velocity: 0) == .full)
    }

    @Test func aFlickReachesTheNextHeight() {
        let plan = stops(plan: true)
        #expect(plan.settle(at: 394, velocity: 500) == .full)
        #expect(plan.settle(at: 394, velocity: -500) == .title)
        #expect(plan.settle(at: 764, velocity: -400) == .low)
    }

    @Test("""
    @spec CHAT-6.31: When the user reads back more than 60 points while the question's sheet is low, the application shall drop the sheet to its title.
    """)
    func readingBackDropsTheSheet() {
        #expect(AskSheetStop.low.readingBack(60) == .low)
        #expect(AskSheetStop.low.readingBack(61) == .title)
        #expect(AskSheetStop.typing.readingBack(500) == .typing)
        #expect(AskSheetStop.full.readingBack(500) == .full)
    }
}
