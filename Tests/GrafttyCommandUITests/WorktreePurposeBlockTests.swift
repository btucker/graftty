import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

@Suite("@spec LAYOUT-2.272: While a worktree has a purpose, the sidebar shall show its title above the agent cards with why it matters and the current status under it, list each purpose title with its date oldest first once the purpose has changed, and fold all but the newest three behind a count.")
struct WorktreePurposeBlockTests {
    private let start = Date(timeIntervalSinceReferenceDate: 1_000)
    private func brief(titles: [String]) -> WorktreeBrief {
        func recap(_ title: String) -> AttentionRecap {
            .init(update: .init(purpose: .init(title: title, context: "Why."), now: .init(summary: "Polishing after testing.")))
        }
        var brief = WorktreeBrief(recap: recap(titles[0]), at: start)
        for (index, title) in titles.dropFirst().enumerated() { brief.update(recap(title), at: start.addingTimeInterval(Double(index + 1) * 86_400)) }
        return brief
    }

    @Test func aPurposeThatNeverChangedShowsNoEvolution() {
        let brief = brief(titles: ["Design sprint"])
        #expect(WorktreePurposeBlock.changes(in: brief).isEmpty)
        #expect(WorktreePurposeBlock.now(in: brief) == "Polishing after testing.")
        #expect(WorktreePurposeBlock.why(in: brief) == "Why.")
    }

    @Test func aPurposeWithoutAReasonShowsNone() {
        let brief = WorktreeBrief(recap: .init(update: .init(purpose: .init(title: "Design sprint", context: "  "),
                                                             now: .init(summary: "Started."))), at: start)
        #expect(WorktreePurposeBlock.why(in: brief) == nil)
    }

    @Test func changesMadeAtTheSameMomentStayDistinctRows() throws {
        let json = #"[{"title":"One","timestamp":1000},{"title":"Two","timestamp":1000}]"#
        let changes = try JSONDecoder().decode([WorktreeBrief.PurposeChange].self, from: Data(json.utf8))
        #expect(Set(changes.map(\.id)).count == 1)
        #expect(WorktreePurposeBlock.rows(changes).map(\.id) == [0, 1])
    }

    @Test func changesListOldestFirstAndFoldBeyondThree() {
        let changes = WorktreePurposeBlock.changes(in: brief(titles: ["One", "Two", "Three", "Four", "Five"]))
        #expect(changes.map(\.title) == ["One", "Two", "Three", "Four", "Five"])
        let folded = WorktreePurposeBlock.shown(changes, showsAll: false)
        #expect(folded.hidden == 2 && folded.changes.map(\.title) == ["Three", "Four", "Five"])
        let all = WorktreePurposeBlock.shown(changes, showsAll: true)
        #expect(all.hidden == 0 && all.changes.count == 5)
    }
}
