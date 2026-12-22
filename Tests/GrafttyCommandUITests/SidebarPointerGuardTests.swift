import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyCommandUI

@MainActor
struct SidebarPointerGuardTests {
    private let start = ContinuousClock.now

    private func sections(_ names: [String] = ["a", "b", "c"], asking: Set<String>) -> WorktreeActivitySections {
        let rows = names.enumerated().map { index, name in
            WorktreePanes(path: "/" + name, displayName: name, repoDisplayName: "app", displayBranch: name, state: .running,
                          isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
                          sidebar: .init(id: name, projectID: "p", unseenAgentStop: asking.contains(name)
                                            ? .init(agentName: "Codex", stoppedAt: Date(timeIntervalSinceReferenceDate: 10),
                                                    recap: .init(title: "Ask", completed: "Done", next: "Next", need: "Which?")) : nil,
                                         isPinned: false, activityTime: Double(10 - index)))
        }
        return WorktreeActivitySections.make(
            pinned: [], temporary: MergedWorktreeList.build(rows: rows, availability: { _ in .reachable }, projectIsOnSeveralHosts: false).temporary,
            context: { SidebarWorktreeContext(worktree: $0) }, holding: nil)
    }

    private func settles(from old: [String: Int] = [:], to new: [String: Int], listed projectID: String? = nil) -> Bool {
        let pointer = SidebarPointerGuard()
        pointer.waitingChanged(from: old, to: new, listed: projectID, at: start)
        return !pointer.acceptsClick(at: start)
    }

    @Test("@spec LAYOUT-2.340: While the pointer is moving over the Mac worktree list and for two seconds after it stops, the application shall keep each listed row in its section and position and shall not turn a row outside Needs you into a card, then shall apply the changes when the pointer rests that long or leaves the list.")
    func movingPointerHoldsRowsUntilItRestsOrLeaves() {
        let pointer = SidebarPointerGuard()
        #expect(pointer.moved(at: start))
        #expect(!pointer.moved(at: start + .seconds(1)), "One hold lasts for the whole movement")
        #expect(pointer.remainingHold(at: start + .seconds(2)) == .seconds(1))
        #expect(pointer.remainingHold(at: start + .seconds(3)) == nil)
        // A parked pointer doesn't block alerts, and the next movement holds again.
        #expect(pointer.remainingHold(at: start + .seconds(4)) == nil)
        #expect(pointer.moved(at: start + .seconds(5)))
        pointer.exited()
        #expect(pointer.remainingHold(at: start + .seconds(5)) == nil)
        #expect(pointer.moved(at: start + .seconds(6)))
    }

    @Test func releaseReportsOnlyCardsThatTheHoldKeptOut() {
        let hold = sections(asking: ["a"]).hold
        #expect(!hold.isMissingCard(in: sections(asking: ["a"])))
        #expect(!hold.isMissingCard(in: sections(asking: [])))
        #expect(hold.isMissingCard(in: sections(asking: ["a", "b"])))
    }

    @Test func onlyARequestInAListedProjectSettles() {
        #expect(settles(to: ["p": 1], listed: "p"))
        #expect(!settles(to: ["other": 1], listed: "p"), "The list doesn't show that project")
        #expect(settles(to: ["other": 1]), "This list shows every project")
        #expect(!settles(from: ["p": 2], to: ["p": 1], listed: "p"))
    }

    @Test func holdKeepsListedRowsFromBecomingCards() throws {
        let before = sections(["a", "b"], asking: ["a"])
        let rows = sections(asking: []).recent.map(\.row)
        try #require(rows.count == 3)
        #expect(!before.hold.keepsOutOfNeedsYou(rows[0]), "Already a card")
        #expect(before.hold.keepsOutOfNeedsYou(rows[1]))
        #expect(!before.hold.keepsOutOfNeedsYou(rows[2]), "Not listed when the hold began")
    }

    @Test func clicksAreIgnoredOnlyWhileANewCardSettles() {
        let pointer = SidebarPointerGuard()
        #expect(pointer.acceptsClick(at: start))
        pointer.cardArrived(at: start)
        #expect(!pointer.acceptsClick(at: start + .milliseconds(599)))
        #expect(pointer.acceptsClick(at: start + .milliseconds(600)))
    }
}
