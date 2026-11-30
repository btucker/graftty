import Foundation
import Testing
@testable import GrafttyProtocol

struct WorktreeBriefTests {
    private let start = Date(timeIntervalSince1970: 100)

    @Test("@spec CONTEXT-1: When an agent updates a worktree report, the application shall retain its purpose title until a report explicitly declares a purpose change, while updating its current context, progress, decisions, and next step.")
    func keepsPurposeUntilExplicitlyChanged() {
        var brief = WorktreeBrief(recap: .init(title: "Worktree context", context: "Help the user resume work.", completed: "Explored options.", next: "Choose a layout.", decisions: ["Use a right drawer."]), at: start)
        brief.update(.init(title: "Tests passed", completed: "Built the drawer.", next: "Review it."), at: start.addingTimeInterval(10))
        #expect(brief.title == "Worktree context")
        #expect(brief.context == "Help the user resume work.")
        #expect(brief.completed == "Built the drawer.")
        #expect(brief.decisions == ["Use a right drawer."])
        brief.update(.init(title: "Native notifications", context: "Deliver agent stops through the OS.", completed: "Changed scope.", next: "Wire delivery.", purposeChanged: true, decisions: []), at: start.addingTimeInterval(20))
        #expect(brief.title == "Native notifications")
        #expect(brief.decisions.isEmpty)
        #expect(brief.context == "Deliver agent stops through the OS.")
        brief.update(.init(title: "Native notifications", context: "Now support suspended devices.",
            completed: "Changed the goal without renaming it.", next: "Configure push.", purposeChanged: true), at: start.addingTimeInterval(30))
        #expect(brief.history.count == 2)
        #expect(brief.title == "Native notifications")
    }

    @Test("@spec CONTEXT-2: When an agent reports a legacy checkpoint or purpose change, the application shall retain it without copying accumulated decisions, merge consecutive updates to the same legacy checkpoint, ignore repeated reports and older updates, retain at most 32 entries, and leave routine reports out of history.")
    func retainsMeaningfulEvolution() {
        let initial = AttentionRecap(title: "Worktree context", completed: "Started.", next: "Explore.")
        var brief = WorktreeBrief(recap: initial, at: start)
        brief.update(initial, at: start.addingTimeInterval(1))
        brief.update(.init(title: "Routine update", completed: "Read source.", next: "Explore."), at: start.addingTimeInterval(2))
        #expect(brief.history.isEmpty)
        var checkpoint = AttentionRecap(title: "Worktree context", completed: "Picked the brief.", next: "Build.", checkpoint: "Brief with expandable history")
        brief.update(checkpoint, at: start.addingTimeInterval(3))
        checkpoint.completed = "Built the chosen layout."
        brief.update(checkpoint, at: start.addingTimeInterval(4))
        #expect(brief.history.count == 1)
        #expect(brief.history.last?.completed == "Built the chosen layout.")
        brief.update(initial, at: start)
        #expect(brief.completed == "Built the chosen layout.")
        for index in 0..<40 {
            checkpoint.checkpoint = "Milestone \(index)"
            brief.update(checkpoint, at: start.addingTimeInterval(Double(index + 10)))
        }
        #expect(brief.history.count == 32)
        #expect(brief.history.last?.title == "Milestone 39")
    }

    @Test("@spec CONTEXT-23: When a report includes an explicit history entry, the application shall retain its headline and optional detail independently of the current brief, suppress consecutive identical entries without moving their timestamps, and preserve distinct entries and entries separated by user input.")
    func explicitEntriesAreIndependentOfStatus() throws {
        let data = Data(#"{"title":"Context history","context":"Remember how we got here.","completed":"Read the code.","next":"Implement.","decisions":["Support both platforms"],"checkpoint":"Old cached instruction","historyEntry":{"headline":"Snapshots repeat decisions.","detail":"Each checkpoint copies the complete decision list."}}"#.utf8)
        var recap = try JSONDecoder().decode(AttentionRecap.self, from: data)
        var brief = WorktreeBrief(recap: recap, at: start)
        #expect(brief.history.count == 1)
        #expect(brief.history.first?.title == "Snapshots repeat decisions.")
        #expect(brief.history.first?.completed == "Each checkpoint copies the complete decision list.")
        #expect(brief.history.first?.decisions == [])
        let original = brief.history.first
        recap.completed = "Implementation started."
        recap.next = "Run tests."
        recap.decisions = ["Support both platforms", "Keep source text"]
        brief.update(recap, at: start.addingTimeInterval(10))
        #expect(brief.history.first == original)
        #expect(brief.history.count == 1)
        #expect(brief.completed == "Implementation started.")
        #expect(brief.decisions.count == 2)
        brief.update(recap, at: start.addingTimeInterval(30), preservingCheckpointBefore: start.addingTimeInterval(20))
        #expect(brief.history.count == 2)
        #expect(try JSONDecoder().decode(WorktreeBrief.self, from: JSONEncoder().encode(brief)) == brief)
        let different = try JSONDecoder().decode(AttentionRecap.self, from: Data(String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "Each checkpoint copies the complete decision list.", with: "A new finding with the same headline.").utf8))
        brief.update(different, at: start.addingTimeInterval(40))
        #expect(brief.history.count == 3)
        brief.update(recap, at: start) // Delayed delivery cannot overwrite newer work.
        #expect(brief.history.count == 3)
    }

    @Test func legacyPurposeChangesKeepTheirAuthoredCheckpointAndIgnoreReplays() {
        var brief = WorktreeBrief(recap: .init(title: "Context", context: "Remember the work", completed: "Started", next: "Explore"), at: start)
        let recap = AttentionRecap(title: "Notifications", context: "Deliver agent stops", completed: "Chose push delivery", next: "Implement",
                                   purposeChanged: true, checkpoint: "Push chosen")
        brief.update(recap, at: start.addingTimeInterval(10))
        #expect(brief.history.count == 1)
        #expect(brief.history.first?.title == "Push chosen")
        #expect(brief.history.first?.completed == "Chose push delivery")
        let history = brief.history
        brief.update(recap, at: start.addingTimeInterval(20))
        #expect(brief.history == history)
    }

    @Test func updatingSavedLegacyCheckpointPreservesItsDecisions() throws {
        let recap = AttentionRecap(title: "Context", completed: "Picked a layout", next: "Build", checkpoint: "Layout chosen")
        let brief = WorktreeBrief(recap: recap, at: start)
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(brief)) as? [String: Any])
        var snapshots = try #require(object["history"] as? [[String: Any]])
        snapshots[0]["decisions"] = ["Keep source text"]
        object["history"] = snapshots
        var restored = try JSONDecoder().decode(WorktreeBrief.self, from: JSONSerialization.data(withJSONObject: object))
        restored.update(.init(title: "Context", completed: "Built the chosen layout", next: "Verify", checkpoint: "Layout chosen"),
                        at: start.addingTimeInterval(10))
        #expect(restored.history.count == 1)
        #expect(restored.history.first?.completed == "Built the chosen layout")
        #expect(restored.history.first?.decisions == ["Keep source text"])
    }

    @Test func routineUpdatesDoNotRewriteHistoryAndExplicitEntriesStayBounded() {
        var brief = WorktreeBrief(recap: .init(title: "Context", completed: "Started", next: "Explore"), at: start)
        for index in 0..<40 {
            brief.update(.init(title: "Context", completed: "Status", next: "Review",
                historyEntry: .init(headline: "Finding \(index)")), at: start.addingTimeInterval(Double(index + 1)))
        }
        #expect(brief.history.count == 32)
        #expect(brief.history.first?.title == "Finding 8")
        let history = brief.history
        brief.update(.init(title: "Context", completed: "More routine progress", next: "Review", decisions: ["Keep originals"]),
                     at: start.addingTimeInterval(50))
        #expect(brief.history == history)
        #expect(brief.decisions == ["Keep originals"])
    }

    @Test func historyEntryValidation() throws {
        for (entry, valid) in [
            (["headline": "Changed direction."], true),
            (["headline": String(repeating: "h", count: 160), "detail": String(repeating: "d", count: 300)], true),
            (["headline": " "], false),
            (["headline": String(repeating: "h", count: 161)], false),
            (["headline": "Changed", "detail": ""], false),
            (["headline": "Changed", "detail": "Invalid\ntext"], false),
            (["headline": "Changed", "detail": String(repeating: "d", count: 301)], false)
        ] {
            let data = try JSONSerialization.data(withJSONObject: ["title": "Context", "completed": "Done", "next": "Review", "historyEntry": entry])
            let recap = try JSONDecoder().decode(AttentionRecap.self, from: data)
            #expect(recap.isValid == valid)
            #expect(try JSONDecoder().decode(AttentionRecap.self, from: JSONEncoder().encode(recap)) == recap)
        }
    }

    @Test("@spec CONTEXT-3: When a report includes purpose-change, checkpoint, history-entry, or decision fields, the application shall validate their text bounds and preserve legacy reports that omit those fields.")
    func validatesAndDecodesNewReportFields() throws {
        var recap = AttentionRecap(title: "Context", completed: "Built.", next: "Review.", checkpoint: "Initial layout", decisions: ["Right drawer"])
        #expect(recap.isValid)
        #expect(try JSONDecoder().decode(AttentionRecap.self, from: JSONEncoder().encode(recap)) == recap)
        recap.checkpoint = String(repeating: "x", count: 101)
        #expect(!recap.isValid)
        recap.checkpoint = "Layout"
        recap.decisions = ["\nInvalid"]
        #expect(!recap.isValid)
        recap.decisions = Array(repeating: "Decision", count: 9)
        #expect(!recap.isValid)
        let legacy = try JSONDecoder().decode(AttentionRecap.self, from: Data(#"{"title":"Context","completed":"Built.","next":"Review."}"#.utf8))
        #expect(legacy.isValid)
        #expect(legacy.purposeChanged == nil)
        #expect(legacy.decisions == nil)
    }
}

@Suite("@spec CONTEXT-90: When a context update changes a worktree's purpose title, the application shall retain each title with the time it took effect, oldest first, keep at most 32, and add nothing when an update repeats the current title.")
struct WorktreeBriefPurposeChangeTests {
    private let start = Date(timeIntervalSinceReferenceDate: 1_000)
    private func purpose(_ title: String) -> AttentionRecap {
        .init(update: .init(purpose: .init(title: title, context: "Why it matters."), now: .init(summary: "Working.")))
    }

    @Test func retainsEachTitleOnce() throws {
        var brief = WorktreeBrief(recap: purpose("Design sprint"), at: start)
        brief.update(purpose("Design sprint"), at: start.addingTimeInterval(10))
        brief.update(purpose("Build the gallery"), at: start.addingTimeInterval(20))
        brief.update(.init(update: .init(now: .init(summary: "Still building."))), at: start.addingTimeInterval(30))
        brief = try JSONDecoder().decode(WorktreeBrief.self, from: JSONEncoder().encode(brief))
        #expect(brief.purposeChanges?.map(\.title) == ["Design sprint", "Build the gallery"])
        #expect(brief.purposeChanges?.map(\.timestamp) == [1_000, 1_020])
    }

    @Test func aBriefSavedBeforeThisChangeSeedsItsCurrentTitle() throws {
        let saved = WorktreeBrief(recap: purpose("Old goal"), at: start)
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        object["purposeChanges"] = nil
        var brief = try JSONDecoder().decode(WorktreeBrief.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(brief.purposeChanges == nil)
        brief.update(purpose("New goal"), at: start.addingTimeInterval(50))
        #expect(brief.purposeChanges?.map(\.title) == ["Old goal", "New goal"])
    }

    @Test func keepsTheNewestThirtyTwo() {
        var brief = WorktreeBrief(recap: purpose("Goal 0"), at: start)
        for index in 1...40 { brief.update(purpose("Goal \(index)"), at: start.addingTimeInterval(Double(index))) }
        #expect(brief.purposeChanges?.count == 32)
        #expect(brief.purposeChanges?.last?.title == "Goal 40")
    }
}

@Suite("@spec CONTEXT-102: When a context update records a history entry or current summary, the application shall attribute the milestone to the reporting agent, stamp the incremental line diff since the previous recorded snapshot when code stats are available, keep each agent's own current summary and milestones independently of worktree context ownership, and decode older snapshots without those fields.")
struct WorktreeBriefMilestoneAttributionTests {
    private let start = Date(timeIntervalSinceReferenceDate: 1_000)

    @Test func stampsAgentIDAndIncrementalCodeChurnAcrossCheckpoints() throws {
        let initial = AttentionRecap(update: .init(
            purpose: .init(title: "Milestone stepper", context: "Make cards glanceable."),
            now: .init(summary: "Started."),
            historyEntry: .init(headline: "Initial scaffolding", detail: "Created model types.")
        ))
        var brief = WorktreeBrief(recap: initial, at: start, agentID: "claude-lead",
                                  codeChurn: .init(insertions: 120, deletions: 20))
        #expect(brief.history.count == 1)
        #expect(brief.history[0].agentID == "claude-lead")
        #expect(brief.history[0].insertions == 120)
        #expect(brief.history[0].deletions == 20)

        let research = AttentionRecap(update: .init(
            now: .init(summary: "Investigated iOS flake."),
            historyEntry: .init(headline: "Traced WebKit stall", detail: "No code changes.")
        ))
        brief.update(research, at: start.addingTimeInterval(60), agentID: "claude-lead",
                     codeChurn: .init(insertions: 120, deletions: 20))
        #expect(brief.history.count == 2)
        #expect(brief.history[1].insertions == 0)
        #expect(brief.history[1].deletions == 0)

        let followUp = AttentionRecap(update: .init(
            now: .init(summary: "Fixed header tests."),
            historyEntry: .init(headline: "Fixed phone-header tests", detail: "Two stale assertions.")
        ))
        brief.update(followUp, at: start.addingTimeInterval(120), agentID: "claude-lead",
                     codeChurn: .init(insertions: 162, deletions: 32))
        #expect(brief.history.count == 3)
        #expect(brief.history[2].insertions == 42)
        #expect(brief.history[2].deletions == 12)

        let roundTripped = try JSONDecoder().decode(WorktreeBrief.self, from: JSONEncoder().encode(brief))
        #expect(roundTripped == brief)

        // Shrinking cumulative additions counts removed lines as deletions, not a full-branch insertion.
        let shrink = WorktreeBrief.CodeChurn(insertions: 150, deletions: 32).delta(from: .init(insertions: 162, deletions: 32))
        #expect(shrink.insertions == 0 && shrink.deletions == 12)
        let reset = WorktreeBrief.CodeChurn(insertions: 0, deletions: 0).delta(from: .init(insertions: 162, deletions: 32))
        #expect(reset.insertions == 0 && reset.deletions == 0)
    }

    @Test func aBriefSavedBeforeDiffsDoesNotCreditItsNextMilestoneWithTheWholeBranch() {
        var brief = WorktreeBrief(recap: AttentionRecap(update: .init(
            purpose: .init(title: "Old work", context: "Started before diffs were recorded."),
            now: .init(summary: "Started."),
            historyEntry: .init(headline: "Earlier milestone", detail: "No diff recorded."))), at: start)
        brief.update(AttentionRecap(update: .init(historyEntry: .init(headline: "First after upgrade", detail: "Small fix."))),
                     at: start.addingTimeInterval(60), codeChurn: .init(insertions: 1_420, deletions: 380))
        #expect(brief.history.last?.insertions == nil)
        brief.update(AttentionRecap(update: .init(historyEntry: .init(headline: "Second after upgrade", detail: "More."))),
                     at: start.addingTimeInterval(120), codeChurn: .init(insertions: 1_430, deletions: 381))
        #expect(brief.history.last?.insertions == 10)
        #expect(brief.history.last?.deletions == 1)
    }

    @Test func aBranchWithNoDiffStillSetsTheBaselineLaterMilestonesAreMeasuredFrom() {
        func stats(_ insertions: Int, _ deletions: Int) -> WorktreeWireStats {
            WorktreeWireStats(ahead: 0, behind: 0, hasUncommittedChanges: false, baseRef: "origin/main",
                              insertions: insertions, deletions: deletions)
        }
        func entry(_ headline: String) -> AttentionRecap { .init(update: .init(historyEntry: .init(headline: headline, detail: "Detail."))) }
        var brief = WorktreeBrief(recap: AttentionRecap(update: .init(
            purpose: .init(title: "New work", context: "Started on a clean branch."), now: .init(summary: "Reading."),
            historyEntry: .init(headline: "Traced the stall", detail: "No edits yet."))), at: start,
            codeChurn: stats(0, 0).measuredCodeChurn)
        #expect(brief.history.last?.insertions == 0)
        brief.update(entry("Fixed the stall"), at: start.addingTimeInterval(60), codeChurn: stats(500, 20).measuredCodeChurn)
        #expect(brief.history.last?.insertions == 500)
        #expect(brief.history.last?.deletions == 20)
        // A branch back at its base, as after a merge, must not charge the next milestone with the lines that left.
        brief.update(entry("Merged"), at: start.addingTimeInterval(120), codeChurn: stats(0, 0).measuredCodeChurn)
        brief.update(entry("Follow-up"), at: start.addingTimeInterval(180), codeChurn: stats(30, 5).measuredCodeChurn)
        #expect(brief.history.last?.insertions == 30)
        #expect(brief.history.last?.deletions == 5)
        // Stats that never measured lines set no baseline.
        #expect(WorktreeWireStats(ahead: 0, behind: 0, hasUncommittedChanges: false, baseRef: nil).measuredCodeChurn == nil)
    }

    @Test func decodesLegacyCheckpointWithoutAttributionOrDiffFields() throws {
        let legacyJSON = #"{"id":"00000000-0000-0000-0000-000000000001","timestamp":1000,"title":"Legacy","completed":"Detail","decisions":[]}"#
        let checkpoint = try JSONDecoder().decode(WorktreeBrief.Checkpoint.self, from: Data(legacyJSON.utf8))
        #expect(checkpoint.agentID == nil)
        #expect(checkpoint.insertions == nil)
        #expect(checkpoint.deletions == nil)
        #expect(checkpoint.filesChanged == nil)
    }
}
