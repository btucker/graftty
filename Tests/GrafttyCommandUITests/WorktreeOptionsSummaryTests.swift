import Foundation
import Testing
@testable import GrafttyCommandUI

@Suite("@spec GIT-5.52: When the user opens Add Worktree on Mac or mobile, the application shall place the Agent prompt composer above a collapsed Worktree options row summarizing the host, worktree name, and branch, auto-focus the prompt when launching an agent, and auto-expand the options row whenever Shell only is selected, a host or project needs attention, a repository load fails, or the default branch is behind.")
struct WorktreeOptionsSummaryTests {
    @Test func defaultSummaryOmitsRedundantFieldsAndShowsAutoName() {
        let summary = WorktreeOptionsSummary.text(
            project: nil,
            host: "MacBook Pro",
            worktreeName: "",
            branchMode: .newBranch,
            branchName: ""
        )
        #expect(summary == "MacBook Pro · Auto name · New branch")
    }

    @Test func summaryIncludesProjectOnlyWhenProvidedAndAvoidsRepeatingMirroredBranch() {
        let withProject = WorktreeOptionsSummary.text(
            project: "graftty",
            host: "Studio Mac",
            worktreeName: "fix-login",
            branchMode: .newBranch,
            branchName: "fix-login"
        )
        #expect(withProject == "graftty · Studio Mac · fix-login · New branch")

        let customBranch = WorktreeOptionsSummary.text(
            project: nil,
            host: "Studio Mac",
            worktreeName: "fix-login",
            branchMode: .newBranch,
            branchName: "auth/fix-login"
        )
        #expect(customBranch == "Studio Mac · fix-login · auth/fix-login")

        let existing = WorktreeOptionsSummary.text(
            project: nil,
            host: "Studio Mac",
            worktreeName: "",
            branchMode: .existing,
            branchName: "receipt-format"
        )
        #expect(existing == "Studio Mac · Auto name · receipt-format")

        let existingUnpicked = WorktreeOptionsSummary.text(
            project: nil,
            host: nil,
            worktreeName: "   ",
            branchMode: .existing,
            branchName: "  "
        )
        #expect(existingUnpicked == "Auto name · Existing branch")
    }

    @Test func autoExpandTriggersOnlyWhenSecondaryOptionsNeedAttention() {
        #expect(!WorktreeOptionsSummary.shouldAutoExpand(
            launchAgent: true,
            needsProjectOrHostSelection: false,
            hasHostError: false,
            hasBranchWarning: false,
            hasConfigurationIssue: false,
            hasInitialWorktreeName: false
        ))
        #expect(WorktreeOptionsSummary.shouldAutoExpand(launchAgent: false))
        #expect(WorktreeOptionsSummary.shouldAutoExpand(needsProjectOrHostSelection: true))
        #expect(WorktreeOptionsSummary.shouldAutoExpand(hasHostError: true))
        #expect(WorktreeOptionsSummary.shouldAutoExpand(hasBranchWarning: true))
        #expect(WorktreeOptionsSummary.shouldAutoExpand(hasConfigurationIssue: true))
        #expect(WorktreeOptionsSummary.shouldAutoExpand(hasInitialWorktreeName: true))
    }
}
