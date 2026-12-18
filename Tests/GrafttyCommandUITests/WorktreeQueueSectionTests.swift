import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

struct WorktreeQueueSectionTests {
    @MainActor
    @Test("@spec GIT-4.22: When a worktree is blocked or archived, the application shall keep it in its own section outside the active queue until it returns.")
    func sections() {
        let rows = [WorktreeQueue.archived, .blocked(.init(reason: nil, interval: nil, now: Date()))].enumerated().map { i, queue in
            var metadata = SidebarWorktreeMetadata(id: String(i), projectID: "p")
            metadata.queue = queue
            return WorktreePanes(path: "/w/\(i)", displayName: "w", repoDisplayName: "r", displayBranch: "b",
                                 state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: "Ask",
                                 layout: .leaf(sessionName: "pane", title: "shell", attentionText: nil,
                                               isBusy: true, attentionSource: nil), sidebar: metadata)
        }
        let parts = MergedWorktreeList.build(rows: rows, availability: { _ in .reachable }, projectIsOnSeveralHosts: false)
        let result = WorktreeActivitySections.make(pinned: [], temporary: parts.temporary,
            context: { SidebarWorktreeContext(worktree: $0) }, holding: nil)
        #expect(result.needsYou.isEmpty && result.recent.isEmpty && result.working.isEmpty)
        #expect(result.archived.map(\.row.path) == ["/w/0"])
        #expect(result.blocked.map(\.row.path) == ["/w/1"])
        #expect(SidebarProjection.activity(rows, activeOnly: true).isEmpty)
        #expect(SidebarProjection.activity(rows).filter { !$0.isBusy }.map(\.title) == ["Ask", "Ask"])
        #expect(SidebarWaitingCounts.byProject(rows, context: { SidebarWorktreeContext(worktree: $0) }).isEmpty)
        let merged = SidebarMergedRows.make(projects: [], localRows: rows, remoteRows: [],
                                            localDeviceID: nil, availability: { _ in .reachable })
        let list = SidebarListProjection(merged: merged, live: rows) { SidebarWorktreeContext(worktree: $0) }
        #expect(list.waiting.isEmpty)
        #expect(list.working.isEmpty)
    }

    @Test("@spec GIT-4.30: When a blocker has a check result, the application shall show it only if it adds information to the condition and replace it with any later check failure without changing the verified time.")
    func blockerCheckMessage() {
        var blocker = WorktreeBlocker(reason: "CI is running", interval: 180, now: .now)
        #expect(blocker.checkMessage == nil)
        blocker.result = "  CI IS RUNNING "
        #expect(blocker.checkMessage == nil)
        blocker.result = "4 jobs passed"
        #expect(blocker.checkMessage == "4 jobs passed")
        blocker.failure = "Offline"
        #expect(blocker.checkMessage == "Check failed · Offline")
    }

    @Test("@spec GIT-4.25: When the user expands Archive below Blocked, the application shall offer overlapping filters for merged requests, open requests, local edits and deleted worktrees.")
    func overlappingFilters() {
        let filters = ArchiveFilter.allCases.filter { $0.includes(pr: .merged, dirty: true, deleted: false) }
        #expect(Set(filters) == [.all, .merged, .edits])
        #expect(ArchiveFilter.deleted.includes(pr: nil, dirty: false, deleted: true))
        #expect(ArchiveFilter.open.includes(pr: .open, dirty: false, deleted: false))
    }
}
