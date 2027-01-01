#if canImport(UIKit)
import Testing
import GrafttyProtocol
@testable import GrafttyMobileKit

@Suite("WorktreePickerSwipeAction state mapping")
struct WorktreePickerSwipeActionTests {

    private static func wt(
        _ state: WorktreeWireState,
        isMainCheckout: Bool = false
    ) -> WorktreePanes {
        WorktreePanes(
            path: "/p/wt",
            displayName: "wt",
            repoDisplayName: "repo",
            displayBranch: "wt",
            state: state,
            isMainCheckout: isMainCheckout,
            prBadge: nil,
            stats: nil,
            attentionText: nil,
            layout: nil
        )
    }

    @Test("""
    @spec IOS-9.6: When the user swipes a worktree row in `WorktreePickerView`, the application shall offer worktree removal as "Delete" for non-stale rows and "Dismiss" for stale rows, except for main checkouts and in-flight worktrees where removal is unavailable.
    """)
    func swipeActionFollowsStateRule() {
        #expect(WorktreePickerGrouping.swipeAction(for: Self.wt(.running, isMainCheckout: true)) == nil)
        #expect(WorktreePickerGrouping.swipeAction(for: Self.wt(.creating)) == nil)
        #expect(WorktreePickerGrouping.swipeAction(for: Self.wt(.deleting)) == nil)
        #expect(WorktreePickerGrouping.swipeAction(for: Self.wt(.stale)) == .dismiss)
        #expect(WorktreePickerGrouping.swipeAction(for: Self.wt(.running)) == .delete)
        #expect(WorktreePickerGrouping.swipeAction(for: Self.wt(.closed)) == .delete)
    }

    @Test func mainCheckoutOverridesStaleState() {
        // Defensive: main checkout with stale state (rare but defined)
        // — removal still disabled so we don't offer a dismiss that
        // implies dropping the whole repo by accident.
        #expect(WorktreePickerGrouping.swipeAction(for: Self.wt(.stale, isMainCheckout: true)) == nil)
    }

    @Test("""
    @spec IOS-9.7: When the user taps the trailing destructive action revealed by `IOS-9.6`, the application shall present a SwiftUI confirmation dialog before issuing any delete request. For a non-stale row, the dialog shall name the worktree in its title and use the text the Mac shows for a worktree on another host (GIT-4.2), which states "This will delete the worktree but not the branch." and warns about running processes and files ignored by Git. For a `.stale` row, the title shall be "Dismiss Worktree?" and the body "This will remove this stale entry from Graftty.". On cancel, no request shall be issued.
    """)
    func dialogCopyMatchesMacAlert() {
        let row = Self.wt(.running)
        #expect(WorktreePickerSwipeAction.delete.dialogTitle(for: row) == "Delete “\(row.displayName)”?")
        let body = WorktreePickerSwipeAction.delete.dialogBody(for: row)
        #expect(body.hasPrefix("This will delete the worktree but not the branch."))
        #expect(body.contains("such as .env"))
        let known = WorktreePickerSwipeAction.delete.dialogBody(for: row, preview: .init(
            ignoredFiles: .init(files: ["notes.md"], generated: ["dist"]),
            detachedProcesses: [.init(pid: 9, startTime: 1, name: "node server.ts", ports: [8742])]))
        #expect(known.contains("notes.md"))
        #expect(known.hasSuffix("node server.ts (port 8742)"))
        #expect(WorktreePickerSwipeAction.dismiss.dialogTitle(for: row) == "Dismiss Worktree?")
        #expect(WorktreePickerSwipeAction.dismiss.dialogBody(for: row) == "This will remove this stale entry from Graftty.")
    }

    @Test("""
    @spec IOS-9.8: If a worktree delete management request returns an error with `forceAllowed: true`, then the application shall present a Force Delete confirmation surfacing the `shortStatus` field as the dialog body, and shall retry the request with `force: true` only on user confirmation. An error with `forceAllowed: false`, or any other non-deleted response, shall present a non-retryable error toast and shall not loop.
    """)
    func forceableErrorIsDistinctFromFinalError() {
        #expect(WorktreeListContent.deleteFailure(for: .error(
            code: "git_failed", message: "err", forceAllowed: true, shortStatus: "M foo"
        )) == .confirmForce(stderr: "err", shortStatus: "M foo"))
        #expect(WorktreeListContent.deleteFailure(for: .error(
            code: "git_failed", message: "main checkout", forceAllowed: false, shortStatus: nil
        )) == .toast("main checkout"))
        #expect(WorktreeListContent.deleteFailure(for: .ok)
            == .toast("The remote host returned an unexpected response."))
    }
}
#endif
