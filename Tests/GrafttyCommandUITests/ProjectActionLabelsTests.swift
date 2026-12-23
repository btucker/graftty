import Testing
import GrafttyCommandUI

@Suite("@spec LAYOUT-2.353: Where the application offers to add a project or a worktree on Mac or mobile, it shall call the actions Add Project and Add Worktree.")
struct ProjectActionLabelsTests {
    @Test func oneNamePerAction() {
        #expect(ProjectActionLabels.addProject == "Add Project")
        #expect(ProjectActionLabels.addWorktree == "Add worktree")
        #expect(ProjectActionLabels.addWorktree(to: "harbor-api") == "Add worktree to harbor-api")
    }

    @Test("@spec GIT-5.65: While Add Worktree on Mac or mobile is set to launch an agent, the application shall say that it names the worktree from the task and that a name can be entered under Worktree options.")
    func hintSaysWhereTheNameFieldIs() {
        #expect(ProjectActionLabels.automaticWorktreeName
            == "Graftty names the worktree from your task, unless you enter a name under Worktree options.")
    }
}
