import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyCommandUI

@MainActor
struct CloudAgentListTests {
    private let mac = WorktreeOrigin(deviceID: .init(value: "mac"), deviceLabel: "Mac", relayDepth: 0)

    private func project(_ id: String, _ owner: WorktreeOrigin) -> SidebarProject {
        SidebarProject(id: id, repositoryID: id, name: "app", owner: owner, originKey: "github.com/example/app")
    }

    private func row(_ id: String, name: String? = nil, host: String = "cloud", _ phase: CloudAgentPhase? = .finished,
                     pinned: Bool = false, at time: Double = 0) -> WorktreePanes {
        var row = WorktreePanes(
            path: "/\(id)", displayName: name ?? id, repoDisplayName: "app", displayBranch: "", state: .running, isMainCheckout: false,
            prBadge: nil, stats: nil, attentionText: nil, layout: nil,
            origin: .init(deviceID: .init(value: host), deviceLabel: host, relayDepth: 0),
            sidebar: .init(id: id, projectID: host, isPinned: pinned, activityTime: time))
        row.cloud = phase.map { .init(provider: "claude", phase: $0, nextRun: nil, isPaused: false, problem: nil) }
        return row
    }

    private func list(local: [WorktreePanes] = [], _ cloud: [WorktreePanes]) -> SidebarListProjection {
        let hosts = Set(cloud.compactMap { $0.origin })
        let merged = SidebarMergedRows.make(projects: [project("mac", mac)] + hosts.map { project($0.deviceID.value, $0) },
                                            localRows: local, remoteRows: cloud, localDeviceID: mac.deviceID, availability: { _ in .reachable })
        return SidebarListProjection(merged: merged, live: local + cloud, context: { SidebarWorktreeContext(worktree: $0) })
    }

    @Test("@spec CLOUD-1.25: The sidebar shall list cloud agents with local and paired worktrees, ordered by activity and pin.")
    func listsBesideWorktrees() throws {
        let list = list(local: [row("local-old", host: "mac", nil, at: 1), row("local-new", host: "mac", nil, at: 3)],
                        [row("session", at: 2), row("schedule", pinned: true)])
        #expect(list.merged.projects.count == 1)
        let rows = list.orderedRows(for: try #require(list.merged.projects.first).id)
        #expect(rows.pinned.map(\.row.displayName) == ["schedule"])
        #expect(rows.temporary.map(\.row.displayName) == ["local-new", "session", "local-old"])
    }

    @Test("@spec CLOUD-1.26: When a cloud agent needs approval, the sidebar shall list it in Needs you.")
    func needsYou() throws {
        let list = list([row("schedule", .needsApproval, pinned: true), row("session", .budgetReached), row("done"), row("busy", .working)])
        let project = try #require(list.merged.projects.first).id
        let sections = list.sections(projectID: project)
        #expect(Set(sections.needsYou.map(\.row.displayName)) == ["schedule", "session"])
        #expect(sections.pinned.map(\.row.displayName) == ["schedule"])
        #expect(sections.working.map(\.row.displayName) == ["busy"])
        #expect(sections.recent.map(\.row.displayName) == ["done"])
        #expect(list.waiting == [project: 2] && list.working == [project: 1])
    }

    @Test("@spec CLOUD-1.38: When a pinned cloud agent shares its name with another pinned agent, the sidebar shall keep their tiles separate.")
    func neverStacks() {
        let list = list(local: [row("a", name: "Nightly", host: "mac", nil, pinned: true)],
                        [row("b", name: "Nightly", pinned: true), row("c", name: "Nightly", host: "other", pinned: true)])
        let pinned = list.merged.projects.flatMap { list.orderedRows(for: $0.id).pinned }
        #expect(pinned.count == 3)
        #expect(PinnedTilePile.items(from: pinned, localDeviceID: mac.deviceID).count == 3)
    }
}
