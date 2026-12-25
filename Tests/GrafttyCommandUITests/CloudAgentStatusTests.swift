import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

struct CloudAgentStatusTests {
    private func row(_ cloud: CloudAgentInfo?) -> WorktreePanes {
        var row = WorktreePanes(path: "graftty-cloud://host/sesn_a", displayName: "Demo", repoDisplayName: "app", displayBranch: "",
                                state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
                                sidebar: .init(id: "host:sesn_a", projectID: "p"))
        row.cloud = cloud
        return row
    }
    private func info(_ phase: CloudAgentPhase, nextRun: Date? = nil, isPaused: Bool = false, problem: String? = nil) -> CloudAgentInfo {
        .init(provider: "claude", phase: phase, nextRun: nextRun, isPaused: isPaused, problem: problem)
    }
    private func status(_ info: CloudAgentInfo, cached: Bool = false) -> SidebarRowStatus {
        let row = row(info)
        return .resolve(context: SidebarWorktreeContext(worktree: row), worktree: row, isCached: cached)
    }
    private func tile(_ info: CloudAgentInfo, cached: Bool = false) -> PinnedTileState {
        .resolve(context: SidebarWorktreeContext(worktree: row(info)), isCached: cached)
    }

    @Test("@spec CLOUD-1.24: The sidebar shall show whether a cloud agent is working, needs the user, has finished or runs next.")
    func statusLines() {
        #expect(status(info(.working)) == .working("Working"))
        #expect(status(info(.needsApproval)) == .notification("Waiting for your approval", paneID: nil))
        #expect(status(info(.budgetReached)) == .notification("Reached its spending limit", paneID: nil))
        #expect(status(info(.finished)) == .whereWeAre("Finished", isUnread: false))
        #expect(status(info(.ended)) == .whereWeAre("Ended", isUnread: false))
        #expect(status(info(.finished, isPaused: true)) == .whereWeAre("Schedule paused", isUnread: false))
        #expect(status(info(.working, problem: "A run couldn’t start")) == .notification("A run couldn’t start", paneID: nil))
        // Work in progress and approvals outrank a pause: they are happening now.
        #expect(status(info(.needsApproval, isPaused: true)).waitsForUser)
        #expect(status(info(.working, isPaused: true)).isWorking)
    }

    @Test func nextRunNamesTheDayThenTheDate() {
        let soon = Date().addingTimeInterval(2 * 86_400), later = Date().addingTimeInterval(20 * 86_400)
        #expect(status(info(.finished, nextRun: soon))
            == .whereWeAre("Next run " + soon.formatted(.dateTime.weekday(.abbreviated).hour().minute()), isUnread: false))
        #expect(status(info(.finished, nextRun: later))
            == .whereWeAre("Next run " + later.formatted(.dateTime.month(.abbreviated).day().hour().minute()), isUnread: false))
        #expect(status(info(.finished, nextRun: Date().addingTimeInterval(-60))) == .whereWeAre("Finished", isUnread: false))
        #expect(status(info(.working, nextRun: soon)).isWorking)
    }

    @Test func unavailableAgentsNeverClaimToBeActive() {
        #expect(status(info(.working), cached: true) == .none)
        #expect(status(info(.needsApproval), cached: true) == .none)
        #expect(status(info(.finished), cached: true) == .whereWeAre("Finished", isUnread: false))
    }

    @Test func tiles() {
        #expect(tile(info(.working)) == .working)
        #expect(tile(info(.needsApproval)) == .waiting)
        #expect(tile(info(.budgetReached)) == .waiting)
        #expect(tile(info(.finished, problem: "A run couldn’t start")) == .waiting)
        #expect(tile(info(.finished)) == .idle && tile(info(.ended)) == .idle)
        #expect(tile(info(.working), cached: true) == .asleep)
    }

    @Test func rowsWithoutCloudDecodeAndSurviveCopies() throws {
        let plain = try JSONDecoder().decode(WorktreePanes.self, from: JSONEncoder().encode(row(nil)))
        #expect(plain.cloud == nil)
        let cloud = row(info(.finished))
        #expect(try JSONDecoder().decode(WorktreePanes.self, from: JSONEncoder().encode(cloud)) == cloud)
        #expect(cloud.with().cloud == cloud.cloud)
    }
}
