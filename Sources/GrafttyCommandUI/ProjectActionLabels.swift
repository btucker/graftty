/// The names of the add actions on Mac and mobile.
public enum ProjectActionLabels {
    public static let addProject = "Add Project"
    public static let addWorktree = "Add worktree"
    public static func addWorktree(to project: String) -> String { "Add worktree to \(project)" }
    public static let automaticWorktreeName =
        "Graftty names the worktree from your task, unless you enter a name under Worktree options."
}
