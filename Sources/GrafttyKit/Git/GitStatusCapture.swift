import Foundation

/// Snapshot helper used by the GIT-4.4 failure dialog to show the user
/// exactly which paths blocked `git worktree remove` (the typical cause is
/// modified or untracked files). Always returns successfully — if git
/// fails to run for any reason (path missing, not a repo, binary launch
/// failure), an empty string is returned so the dialog can still render
/// the stderr without an exception bubble.
public enum GitStatusCapture {

    /// Runs `git status --porcelain=v1 -z --untracked-files=normal` at `path`
    /// and returns formatted short-status lines, immune to user Git config
    /// such as `status.branch=true` or `status.showUntrackedFiles=no`.
    public static func shortStatus(at path: String) async -> String {
        guard let raw = await WorktreeGitStatus.capturePorcelainZ(at: path) else {
            return ""
        }
        return WorktreeGitStatus.formatShortStatusFromPorcelainZ(raw)
    }
}
