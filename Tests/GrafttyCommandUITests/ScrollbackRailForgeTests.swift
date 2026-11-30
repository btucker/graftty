import CoreGraphics
import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

@Suite("@spec CONTEXT-95: While the rail on an open terminal is shown, the application shall draw each pull request landmark recorded after the agent's first timed message as a line across the strip at its place in time, and mark a failed check result on it.")
struct ScrollbackRailForgeTests {
    @Test func aLandmarkSitsBetweenItsNeighboursInTime() {
        func event(at time: Double) -> ForgeEvent {
            ForgeEvent(id: UUID(), kind: .pushed, timestamp: time, number: 905, title: "Stage", commit: "abcdef123", checks: nil)
        }
        let marks = [(row: 100, timestamp: 1_000.0), (row: 300, timestamp: 2_000.0)]
        #expect(ConversationMapLayout.forgeRow(for: event(at: 1_250), marks: marks) == 150)
        #expect(ConversationMapLayout.forgeRow(for: event(at: 5_000), marks: marks) == 300)
        #expect(ConversationMapLayout.forgeRow(for: event(at: 500), marks: marks) == nil)
    }

    @Test func landmarksCrossTheStripAtTheirPlaceInTime() {
        let map = ScrollbackMap(totalRows: 1000, marks: [.init(row: 200, kind: .input, eventID: "a"), .init(row: 600, kind: .input, eventID: "b")])
        let entries = ["a": ScrollbackMapEntry(kind: .input, text: "one", timestamp: 1_000, sender: nil),
                       "b": ScrollbackMapEntry(kind: .input, text: "two", timestamp: 2_000, sender: nil)]
        func event(_ time: Double, checks: String?) -> ForgeEvent {
            ForgeEvent(id: UUID(), kind: .pushed, timestamp: time, number: 1, title: "PR", commit: "abc", checks: checks)
        }
        let layout = ScrollbackMapLayout(height: 500, totalRows: 1000)
        let lines = ScrollbackMapOverlay.forgeLines([event(500, checks: nil), event(1_500, checks: "failure"), event(9_000, checks: "success")],
                                                    map: map, entries: entries, layout: layout)
        #expect(lines.map(\.y) == [200, 300])
        #expect(lines.map(\.failed) == [true, false])
    }
}
