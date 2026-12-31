import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

@MainActor
struct WorktreeStepperTests: WorktreeRowBuilders {
    private let start = ContinuousClock.now

    private func at(_ milliseconds: Int) -> ContinuousClock.Instant {
        start.advanced(by: .milliseconds(milliseconds))
    }

    private func sections(pinned: [MergedWorktreeRow] = [], temporary: [MergedWorktreeRow],
                          holding hold: WorktreeActivitySections.Hold? = nil) -> WorktreeActivitySections {
        WorktreeActivitySections.make(pinned: pinned, temporary: temporary,
                                      context: { SidebarWorktreeContext(worktree: $0) }, holding: hold)
    }

    private func stepRows(_ sections: WorktreeActivitySections,
                          _ disclosure: WorktreeQueueDisclosure = .init()) -> [WorktreeStepRow] {
        sections.stepRows(projectID: "p", disclosure: disclosure, dirty: { _ in false })
    }

    private func names(_ rows: [WorktreeStepRow]) -> [String] { rows.map(\.row.row.displayName) }

    private func queued(_ name: String, _ queue: WorktreeQueue) throws -> MergedWorktreeRow {
        let base = worktree(name)
        var metadata = try #require(base.sidebar)
        metadata.queue = queue
        return row(base.with(sidebar: metadata))
    }

    @Test("@spec KBD-6.3: When the user presses Command+Down or Command+Up, the application shall select the next or previous row in the order the sidebar shows, skipping collapsed sections and projects, worktrees being created or deleted, and worktrees on hosts that are not connected, and shall stop at the first and last row.")
    func stepsInDisplayedOrder() throws {
        let sections = sections(
            pinned: [row(worktree("P", pinned: true, asked: 30))],
            temporary: [
                row(worktree("N", asked: 20)), row(worktree("W", busy: true)), row(worktree("R")),
                try queued("B", .blocked(.init(reason: "Waiting for CI", interval: 300, now: .now))),
                try queued("A", .archived),
                row(worktree("new", state: .creating)), row(worktree("asleep"), availability: .wakeable),
            ])

        #expect(names(stepRows(sections)) == ["P", "N", "W", "R", "B"])
        #expect(stepRows(sections).allSatisfy { $0.projectID == "p" })
        var disclosure = WorktreeQueueDisclosure()
        disclosure.blockedClosed = true
        #expect(names(stepRows(sections, disclosure)) == ["P", "N", "W", "R"])
        disclosure = WorktreeQueueDisclosure()
        disclosure.archiveClosed = false
        #expect(names(stepRows(sections, disclosure)) == ["P", "N", "W", "R", "B", "A"])
        disclosure.filter = .merged
        #expect(names(stepRows(sections, disclosure)) == ["P", "N", "W", "R", "B"])

        let ids = stepRows(sections).map(\.row.id)
        var stepper = WorktreeStepper()
        #expect(stepper.press(forward: true, ids: ids, selectedID: ids.last, at: at(0)) == .stay)
        #expect(stepper.press(forward: false, ids: ids, selectedID: ids.first, at: at(1000)) == .stay)
        #expect(stepper.press(forward: false, ids: ids, selectedID: ids[2], at: at(2000)) == .open(ids[1]))
    }

    @Test("@spec KBD-6.4: While the user presses Command+Down or Command+Up less than 0.3 seconds apart, the application shall move only the sidebar highlight, and shall open the highlighted worktree 0.3 seconds after the last press without acknowledging, waking, or recording the worktrees passed over.")
    func quickPressesOnlyHighlight() {
        let ids = ["a", "b", "c", "d"]
        var stepper = WorktreeStepper()
        #expect(stepper.press(forward: true, ids: ids, selectedID: "a", at: at(0)) == .open("b"))
        #expect(stepper.press(forward: true, ids: ids, selectedID: "b", at: at(100)) == .highlight("c"))
        #expect(stepper.press(forward: true, ids: ids, selectedID: "b", at: at(200)) == .highlight("d"))
        #expect(stepper.press(forward: true, ids: ids, selectedID: "b", at: at(250)) == .stay)
        #expect(stepper.pendingID == "d")
        #expect(stepper.settle() == "d")
        #expect(stepper.settle() == nil)

        var slow = WorktreeStepper()
        #expect(slow.press(forward: true, ids: ids, selectedID: "a", at: at(0)) == .open("b"))
        #expect(slow.press(forward: true, ids: ids, selectedID: "b", at: at(300)) == .open("c"))
        #expect(slow.pendingID == nil)
    }

    @Test func cancelDropsPendingRow() {
        let ids = ["a", "b", "c", "d"]
        var stepper = WorktreeStepper()
        _ = stepper.press(forward: true, ids: ids, selectedID: "a", at: at(0))
        #expect(stepper.press(forward: true, ids: ids, selectedID: "b", at: at(100)) == .highlight("c"))
        stepper.cancel()
        #expect(stepper.settle() == nil)
        #expect(stepper.press(forward: true, ids: ids, selectedID: "b", at: at(150)) == .open("c"))
    }

    @Test(arguments: [nil, "gone"] as [String?])
    func missingSelectionStartsAtAnEdge(selectedID: String?) {
        let ids = ["a", "b", "c"]
        var forward = WorktreeStepper()
        #expect(forward.press(forward: true, ids: ids, selectedID: selectedID, at: at(0)) == .open("a"))
        var backward = WorktreeStepper()
        #expect(backward.press(forward: false, ids: ids, selectedID: selectedID, at: at(0)) == .open("c"))
        var empty = WorktreeStepper()
        #expect(empty.press(forward: true, ids: [], selectedID: selectedID, at: at(0)) == .stay)
    }

    @Test func heldOrderSurvivesClearedAttention() {
        let second = row(worktree("n2", asked: 10))
        let recent = row(worktree("r1"))
        let before = sections(temporary: [row(worktree("n1", asked: 20)), second, recent])
        let held = sections(temporary: [row(worktree("n1")), second, recent], holding: before.hold)

        #expect(names(stepRows(held)) == ["n1", "n2", "r1"])
        let ids = stepRows(held).map(\.row.id)
        var stepper = WorktreeStepper()
        #expect(stepper.press(forward: true, ids: ids, selectedID: ids[0], at: at(0)) == .open(ids[1]))
    }
}
