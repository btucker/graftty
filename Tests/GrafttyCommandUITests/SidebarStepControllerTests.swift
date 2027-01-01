import Foundation
import Testing
import GrafttyProtocol
import GrafttyTestSupport
@testable import GrafttyCommandUI

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct SidebarStepControllerTests: WorktreeRowBuilders {
    @MainActor
    private final class Sidebar {
        let clock = ManualStepClock()
        let controller: SidebarStepController
        var rows: [WorktreeStepRow]
        var selected: String?
        var opened: [String] = []
        var highlighted: [String] = []
        var returnedTo: [String] = []
        var opensSelect = true

        init(_ rows: [WorktreeStepRow]) {
            self.rows = rows
            selected = rows[0].row.id
            controller = SidebarStepController(now: { [clock] in clock.pressTime() },
                                               sleep: { [clock] in try await clock.sleep(for: $0) })
            controller.source = .init(
                rows: { [unowned self] in self.rows },
                selectedID: { [unowned self] in selected },
                currentHold: { WorktreeActivitySections().hold },
                highlight: { [unowned self] in highlighted.append($0.row.row.displayName) },
                returnTo: { [unowned self] id in returnedTo += self.rows.filter { $0.row.id == id }.map(\.row.row.displayName) },
                open: { [unowned self] in
                    opened.append($0.row.row.displayName)
                    if opensSelect { selected = $0.row.id }
                    // The window cancels whenever a worktree opens, however it was asked to.
                    controller.cancel()
                })
        }
    }

    private func sidebar() -> Sidebar {
        Sidebar(["a", "b", "c", "d"].map { WorktreeStepRow(projectID: "p", row: row(worktree($0))) })
    }

    @Test func firstPressOpensAtOnce() {
        let sidebar = sidebar()
        sidebar.controller.step(forward: true)
        #expect(sidebar.opened == ["b"])
        #expect(sidebar.highlighted.isEmpty)
        #expect(sidebar.controller.highlightedID == nil)
    }

    @Test func quickPressesOpenOnlyTheLastRow() async throws {
        let sidebar = sidebar()
        for _ in 0..<3 { sidebar.controller.step(forward: true) }
        #expect(sidebar.opened == ["b"])
        #expect(sidebar.highlighted == ["c", "d"])
        #expect(sidebar.controller.highlightedID == sidebar.rows[3].row.id)

        try await sidebar.clock.advance(299)
        #expect(sidebar.opened == ["b"])
        try await sidebar.clock.advance(1)
        #expect(sidebar.opened == ["b", "d"])
        #expect(sidebar.controller.highlightedID == nil)
    }

    /// macOS waits longer before repeating a held key than a quick press takes.
    @Test func heldKeyOpensOnlyTheRowItStopsOn() async throws {
        let sidebar = sidebar()
        sidebar.controller.step(forward: true)
        try await sidebar.clock.advance(417)
        for _ in 0..<2 { sidebar.controller.step(forward: true, isRepeat: true) }
        #expect(sidebar.opened == ["b"])
        #expect(sidebar.highlighted == ["c", "d"])
        try await sidebar.clock.advance(300)
        #expect(sidebar.opened == ["b", "d"])
    }

    @Test func cancelPreventsPendingOpen() async throws {
        let sidebar = sidebar()
        for _ in 0..<2 { sidebar.controller.step(forward: true) }
        sidebar.controller.cancel()
        #expect(sidebar.controller.highlightedID == nil)
        #expect(sidebar.controller.hold == nil)
        try await sidebar.clock.advance(300)
        #expect(sidebar.opened == ["b"])
    }

    @Test func removedPendingRowDoesNotOpen() async throws {
        let sidebar = sidebar()
        for _ in 0..<2 { sidebar.controller.step(forward: true) }
        sidebar.rows.remove(at: 2)
        try await sidebar.clock.advance(300)
        #expect(sidebar.opened == ["b"])
        #expect(sidebar.controller.highlightedID == nil)
        #expect(sidebar.returnedTo == ["b"])
    }

    @Test func pendingRowWhoseHostDisconnectsDoesNotOpen() async throws {
        let sidebar = sidebar()
        for _ in 0..<2 { sidebar.controller.step(forward: true) }
        sidebar.rows[2] = WorktreeStepRow(projectID: "p", row: row(worktree("c"), availability: .wakeable))
        try await sidebar.clock.advance(300)
        #expect(sidebar.opened == ["b"])
        #expect(sidebar.returnedTo == ["b"])
    }

    @Test func givingUpAHighlightReturnsToTheOpenRow() async throws {
        let sidebar = sidebar()
        for _ in 0..<2 { sidebar.controller.step(forward: true) }
        sidebar.controller.cancelHighlight()
        #expect(sidebar.returnedTo == ["b"])
        // With nothing highlighted, the sidebar never left the open row.
        sidebar.controller.cancelHighlight()
        sidebar.controller.cancel(openingNothing: true)
        #expect(sidebar.returnedTo == ["b"])
    }

    @Test func openingARowDoesNotReturn() async throws {
        let sidebar = sidebar()
        for _ in 0..<2 { sidebar.controller.step(forward: true) }
        try await sidebar.clock.advance(300)
        #expect(sidebar.opened == ["b", "c"])
        for _ in 0..<2 { sidebar.controller.step(forward: false) }
        // Something else is opening, and shows its own project.
        sidebar.controller.cancel()
        #expect(sidebar.returnedTo.isEmpty)
    }

    /// Returning to the row being replaced would fight the selection on its way.
    @Test func givingUpAHighlightReturnsToARowThatIsStillOpening() async throws {
        let sidebar = sidebar()
        sidebar.opensSelect = false
        for _ in 0..<2 { sidebar.controller.step(forward: true) }
        sidebar.controller.cancelHighlight()
        #expect(sidebar.returnedTo == ["b"])
    }

    /// Also shows that the controller's own opens, which reach `cancel()`, keep the hold.
    @Test("@spec KBD-6.9: While the user steps with Command+Up or Command+Down, the application shall keep sidebar rows in place until 2 seconds after the last press.")
    func holdLastsUntilTwoSecondsAfterLastPress() async throws {
        let sidebar = sidebar()
        #expect(sidebar.controller.hold == nil)
        sidebar.controller.step(forward: true)
        #expect(sidebar.controller.hold != nil)
        try await sidebar.clock.advance(1500)
        sidebar.controller.step(forward: true)
        #expect(sidebar.opened == ["b", "c"])
        try await sidebar.clock.advance(1999)
        #expect(sidebar.controller.hold != nil)
        try await sidebar.clock.advance(1)
        #expect(sidebar.controller.hold == nil)
    }

    /// A paired Mac's worktree is selected only once its host answers.
    @Test func nextPressContinuesFromARowThatIsStillOpening() async throws {
        let sidebar = sidebar()
        sidebar.opensSelect = false
        sidebar.controller.step(forward: true)
        try await sidebar.clock.advance(400)
        sidebar.controller.step(forward: true)
        #expect(sidebar.opened == ["b", "c"])
        // Opening something else means the next press starts there.
        sidebar.selected = sidebar.rows[3].row.id
        try await sidebar.clock.advance(400)
        sidebar.controller.step(forward: false)
        #expect(sidebar.opened == ["b", "c", "c"])
    }

    /// A link or notification can select a row without telling the controller.
    @Test func nextPressStartsAtTheSelectedRowAfterAnExternalReturn() async throws {
        let sidebar = sidebar()
        sidebar.opensSelect = false
        sidebar.controller.step(forward: true)
        // Each render replaces the source, first while the row is still opening.
        sidebar.controller.source = sidebar.controller.source
        #expect(sidebar.controller.currentID == sidebar.rows[1].row.id)
        for index in [1, 0] {
            sidebar.selected = sidebar.rows[index].row.id
            sidebar.controller.source = sidebar.controller.source
        }
        #expect(sidebar.controller.currentID == sidebar.rows[0].row.id)
        try await sidebar.clock.advance(400)
        sidebar.controller.step(forward: true)
        #expect(sidebar.opened == ["b", "b"])
    }

    /// A collapsed pile's stop is the host being stepped to, so its rows depend on `currentID`.
    @Test func pendingRowIsStillCurrentWhenItsRowsAreReadToOpenIt() async throws {
        let sidebar = sidebar()
        let all = sidebar.rows
        for _ in 0..<2 { sidebar.controller.step(forward: true) }
        sidebar.controller.source?.rows = { [unowned sidebar] in
            all.filter { $0.row.id == sidebar.controller.currentID }
        }
        try await sidebar.clock.advance(300)
        #expect(sidebar.opened == ["b", "c"])
    }
}
