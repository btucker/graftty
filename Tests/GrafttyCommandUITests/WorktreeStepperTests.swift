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
        sections.stepRows(projectID: "p", disclosure: disclosure, expandedPileID: nil,
                          selectedRowID: nil, localDeviceID: nil, dirty: { _ in false })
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

    @Test("@spec KBD-6.4: While the user presses Command+Down or Command+Up less than 0.3 seconds apart, or holds either one down on Mac, the application shall move only the sidebar highlight, and shall open the highlighted worktree 0.3 seconds after the last press without acknowledging, waking, or recording the worktrees passed over.")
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

    private let mac = RemoteDeviceID(value: "mac")

    private func hosted(_ host: String, asked: Double? = nil,
                        availability: HostAvailability = .reachable) -> MergedWorktreeRow {
        let origin = WorktreeOrigin(deviceID: RemoteDeviceID(value: host), deviceLabel: host, relayDepth: 0)
        return row(worktree("P", pinned: true, asked: asked).with(origin: origin), availability: availability)
    }

    /// Expansion is keyed by the pile's ID, as `PinnedPileSelection` stores it.
    private func pileID(in sections: WorktreeActivitySections) -> String? {
        PinnedTilePile.items(from: sections.pinned, localDeviceID: mac).lazy.compactMap {
            if case .pile(let pile) = $0 { pile.id } else { nil }
        }.first
    }

    private func pileStops(_ first: MergedWorktreeRow, _ second: MergedWorktreeRow, single: MergedWorktreeRow,
                           expanded: Bool = false, selected: MergedWorktreeRow? = nil) -> [String] {
        // The server ranks first and the single sits between the hosts, unlike the drawn order.
        let sections = sections(pinned: [second, single, first], temporary: [])
        return sections.stepRows(projectID: "p", disclosure: .init(), expandedPileID: expanded ? pileID(in: sections) : nil,
                                 selectedRowID: selected?.id, localDeviceID: mac, dirty: { _ in false })
            .map(\.row.id)
    }

    @Test func collapsedPileIsOneStop() {
        let local = hosted("mac"), server = hosted("server"), single = row(worktree("S", pinned: true))
        #expect(pileStops(local, server, single: single) == [local.id, single.id])
        #expect(pileStops(local, server, single: single, selected: server) == [server.id, single.id])
        #expect(pileStops(local, server, single: single, selected: single) == [local.id, single.id])
    }

    @Test func expandedPileStopsOnEveryHostLocalFirst() {
        let local = hosted("mac"), server = hosted("server"), single = row(worktree("S", pinned: true))
        #expect(pileStops(local, server, single: single, expanded: true) == [local.id, server.id, single.id])
    }

    @Test func collapsedPileSkipsUnreachableHosts() {
        let asleep = hosted("mac", availability: .wakeable), server = hosted("server")
        let single = row(worktree("S", pinned: true))
        #expect(pileStops(asleep, server, single: single) == [server.id, single.id])
        // Open while its host disconnected, it is where the next press starts.
        #expect(pileStops(asleep, server, single: single, selected: asleep) == [asleep.id, server.id, single.id])
        let offline = hosted("server", availability: .wakeable)
        #expect(pileStops(asleep, offline, single: single) == [single.id])
    }

    @Test func hiddenPileMemberStopsAtItsOwnNeedsYouRow() {
        let local = hosted("mac"), server = hosted("server", asked: 10), single = row(worktree("S", pinned: true))
        #expect(pileStops(local, server, single: single) == [local.id, single.id, server.id])
        // Selecting it leaves the pile's stop where it was, so the order holds still.
        #expect(pileStops(local, server, single: single, selected: server) == [local.id, single.id, server.id])

        let asleep = hosted("mac", availability: .wakeable)
        #expect(pileStops(asleep, server, single: single, selected: server) == [single.id, server.id])
    }

    /// Presses one way until the stepper stays put, rebuilding the rows around
    /// each newly selected one, and returns every row selected on the way.
    private func walk(_ sections: WorktreeActivitySections, expanded: Bool, forward: Bool,
                      from start: String) -> [String] {
        let expandedPileID = expanded ? pileID(in: sections) : nil
        var stepper = WorktreeStepper()
        var visited = [start]
        for press in 1...10 {
            let selected = visited[visited.count - 1]
            let ids = sections.stepRows(projectID: "p", disclosure: .init(), expandedPileID: expandedPileID,
                                        selectedRowID: selected, localDeviceID: mac, dirty: { _ in false })
                .map(\.row.id)
            guard case .open(let next) = stepper.press(forward: forward, ids: ids, selectedID: selected,
                                                       at: at(press * 1000)) else { break }
            visited.append(next)
        }
        return visited
    }

    /// Which of the pile's two hosts wait in Needs you; the later ask lists first.
    enum Waiting: CaseIterable { case none, first, second, both }

    @Test(arguments: Waiting.allCases, [false, true])
    func walkingPastAPileReachesEveryStopOnce(waiting: Waiting, expanded: Bool) {
        let local = hosted("mac", asked: waiting == .first || waiting == .both ? 20 : nil)
        let server = hosted("server", asked: waiting == .second || waiting == .both ? 10 : nil)
        let single = row(worktree("C", pinned: true)), recent = row(worktree("W"))
        let sections = sections(pinned: [local, server, single], temporary: [recent])
        // Collapsed, a waiting host is a stop only at its Needs you row.
        let pinnedAndAsking = switch waiting {
        case .none: [local, single]
        case .first: [server, single, local]
        case .second: [local, single, server]
        case .both: [single, local, server]
        }
        let expected = (expanded ? [local, server, single] : pinnedAndAsking) + [recent]

        #expect(walk(sections, expanded: expanded, forward: true, from: expected[0].id) == expected.map(\.id))
        #expect(walk(sections, expanded: expanded, forward: false, from: recent.id) == expected.reversed().map(\.id))
    }

    @Test func disclosureSurvivesSelectingAMemberOfTheShownProject() {
        func project(_ host: String, _ origin: String) -> SidebarProject {
            SidebarProject(id: host + ":" + origin, repositoryID: origin, name: origin,
                           owner: WorktreeOrigin(deviceID: RemoteDeviceID(value: host), deviceLabel: host, relayDepth: 0),
                           originKey: origin)
        }
        let projects = [project("mac", "app"), project("server", "app"), project("mac", "other")]
        let merged = SidebarMergedRows.make(projects: projects, localRows: [], remoteRows: [],
                                            localDeviceID: mac, availability: { _ in .reachable })
        let shown = merged.mergedID(forMember: projects[0].id)
        #expect(shown != projects[0].id)
        var open = WorktreeQueueDisclosure()
        open.archiveClosed = false
        let disclosure = [shown: open]

        for selected in [shown, projects[0].id, projects[1].id] {
            #expect(disclosure.keeping(selected: selected, in: merged) == disclosure)
        }
        // The rail lists nothing for a selection that matches no project.
        for selected in [projects[2].id, "gone", nil] {
            #expect(disclosure.keeping(selected: selected, in: merged).isEmpty)
        }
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

    /// A worktree can be open while it is being created or deleted, or after its host disconnects.
    enum Stuck: CaseIterable { case creating, deleting, disconnected }

    @Test(arguments: Stuck.allCases)
    func steppingStartsAtAnOpenRowThatNothingCanStepOnto(_ stuck: Stuck) {
        let open = switch stuck {
        case .creating: row(worktree("open", state: .creating))
        case .deleting: row(worktree("open", state: .deleting))
        case .disconnected: row(worktree("open"), availability: .wakeable)
        }
        let first = row(worktree("first", busy: true)), before = row(worktree("before", busy: true))
        let after = row(worktree("after")), last = row(worktree("last"))
        let sections = sections(temporary: [first, before, open, after, last])
        func press(forward: Bool, from selected: MergedWorktreeRow) -> WorktreeStepper.Outcome {
            let ids = sections.stepRows(projectID: "p", disclosure: .init(), expandedPileID: nil, selectedRowID: selected.id,
                                        localDeviceID: nil, dirty: { _ in false }).map(\.row.id)
            var stepper = WorktreeStepper()
            return stepper.press(forward: forward, ids: ids, selectedID: selected.id, at: at(0))
        }
        #expect(press(forward: true, from: open) == .open(after.id))
        #expect(press(forward: false, from: open) == .open(before.id))
        // Coming from a neighbor still passes over it.
        #expect(press(forward: true, from: before) == .open(after.id))
        #expect(press(forward: false, from: after) == .open(before.id))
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
