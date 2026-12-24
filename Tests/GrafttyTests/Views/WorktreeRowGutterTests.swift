import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol
import Testing
@testable import Graftty

@MainActor
struct WorktreeRowGutterTests {
    private func tooltip(_ stats: WorktreeStats) -> String {
        WorktreeRowGutter(stats: stats, baseRef: "origin/main", theme: .fallback).tooltip(stats)
    }

    @Test func tooltipExplainsAnUnfinishedMerge() {
        let note = SidebarDivergenceGutter.mergeExplanation
        #expect(tooltip(.init(ahead: 0, behind: 0, insertions: 0, deletions: 0, mergeInProgress: true)) == note)
        #expect(tooltip(.init(ahead: 1, behind: 0, insertions: 4, deletions: 2, hasUncommittedChanges: true, mergeInProgress: true))
            == "\(note)\n+4 -2 lines, uncommitted changes vs. origin/main")
        #expect(tooltip(.init(ahead: 1, behind: 0, insertions: 4, deletions: 0)) == "+4 lines vs. origin/main")
    }

    @Test(arguments: [true, nil] as [Bool?])
    func remoteRowsKeepTheHostsMergeState(sent: Bool?) {
        let row = WorktreePanes(path: "/w", displayName: "w", repoDisplayName: "r", displayBranch: "w", state: .running,
            isMainCheckout: false, prBadge: nil,
            stats: .init(ahead: 0, behind: 0, hasUncommittedChanges: false, baseRef: nil, mergeInProgress: sent),
            attentionText: nil, layout: nil)
        #expect(RemoteMacsSection.sidebarStats(for: row)?.mergeInProgress == (sent == true))
    }
}
