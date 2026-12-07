import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

@Suite("@spec LAYOUT-2.272: While a worktree has a purpose, the sidebar shall show its title and next step in full in a panel of their own above the agent cards, with the branch diff and pull request status when present and the current status in full when no active agent card carries it, and shall keep why it matters, the settled decisions and each purpose title with its date oldest first, folding all but the newest three behind a count, behind one row that names what it holds.")
struct WorktreePurposeBlockTests {
    private let start = Date(timeIntervalSinceReferenceDate: 1_000)
    private func brief(titles: [String], next: String? = "Merge PR #905.", decisions: [String] = ["Use C1 stepper"]) -> WorktreeBrief {
        func recap(_ title: String) -> AttentionRecap {
            .init(update: .init(purpose: .init(title: title, context: "Why."),
                                now: .init(summary: "Polishing after testing.", next: next),
                                decisions: decisions))
        }
        var brief = WorktreeBrief(recap: recap(titles[0]), at: start)
        for (index, title) in titles.dropFirst().enumerated() { brief.update(recap(title), at: start.addingTimeInterval(Double(index + 1) * 86_400)) }
        return brief
    }

    @Test func theStatusShowsOnlyWhileNoLeadCardCarriesIt() {
        #expect(WorktreePurposeBlock.showsStatus(leadIsShown: false))
        #expect(!WorktreePurposeBlock.showsStatus(leadIsShown: true))
    }

    @Test func theMoreRowNamesWhatItHolds() {
        #expect(WorktreePurposeBlock.moreLabel(in: brief(titles: ["Design sprint"])) == "Why · 1 decision")
        #expect(WorktreePurposeBlock.moreLabel(in: brief(titles: ["Design sprint", "Stepper cards"], decisions: ["A", "B"])) == "Why · 2 decisions · 2 purposes")
    }

    @Test func aPurposeThatNeverChangedShowsNoEvolution() {
        let brief = brief(titles: ["Design sprint"])
        #expect(WorktreePurposeBlock.changes(in: brief).isEmpty)
        #expect(WorktreePurposeBlock.now(in: brief) == "Polishing after testing.")
        #expect(WorktreePurposeBlock.now(in: brief, showsNowSummary: false) == nil)
        #expect(WorktreePurposeBlock.why(in: brief) == "Why.")
        #expect(WorktreePurposeBlock.next(in: brief) == "Merge PR #905.")
        #expect(WorktreePurposeBlock.decisions(in: brief) == ["Use C1 stepper"])
    }

    @Test func aPurposeWithoutAReasonNextOrDecisionsShowsNone() {
        let brief = WorktreeBrief(recap: .init(update: .init(purpose: .init(title: "Design sprint", context: "  "),
                                                             now: .init(summary: "Started.", next: "   "),
                                                             decisions: ["  "])), at: start)
        #expect(WorktreePurposeBlock.why(in: brief) == nil)
        #expect(WorktreePurposeBlock.next(in: brief) == nil)
        #expect(WorktreePurposeBlock.decisions(in: brief).isEmpty)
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

struct WorktreePurposeBlockLineageTests {
    private static let since = Date(timeIntervalSinceReferenceDate: 800_000_000)

    @Test func lineageNamesThePrimaryAgentsLauncherAndChain() {
        var lead = AgentSessionInfo(id: "lead", name: "lead", provider: "claude", status: "running", sessionName: "lead")
        lead.isPrimary = true
        lead.launchSource = AgentLaunchSource(launcherName: "planner", launcherWorktreePath: "/repo/main", launcherWorktreeName: "main",
            launchedAt: Self.since, viaChain: [.init(name: "triage", worktreeName: "inbox"), .init(name: "scout", worktreeName: "main")])
        var helper = AgentSessionInfo(id: "helper", name: "helper", provider: "claude", status: "running", sessionName: "helper")
        helper.launchSource = AgentLaunchSource(launcherName: "lead", launcherWorktreePath: "/repo/feature", launcherWorktreeName: "feature",
            launchedAt: Self.since)
        #expect(WorktreePurposeBlock.lineage(agents: [helper, lead]) == "Started by planner from main via triage → scout")

        lead.launchSource = AgentLaunchSource(launcherName: "planner", launcherWorktreePath: "/repo/main", launcherWorktreeName: "main",
            launchedAt: Self.since, viaChain: [])
        #expect(WorktreePurposeBlock.lineage(agents: [lead]) == "Started by planner from main")
        #expect(WorktreePurposeBlock.lineage(agents: [helper]) == nil)
    }
}
