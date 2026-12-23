import Foundation

/// Whether a deleted worktree's branch can be checked out again.
public enum GitWorktreeRecreation {
    public static func isAvailable(branch: String, repoPath: String) async -> Bool {
        guard let output = try? await GitRunner.captureAll(
            args: ["show-ref", "--verify", "--quiet", "refs/heads/" + branch], at: repoPath, timeout: .seconds(5)),
              output.exitCode == 0,
              let worktrees = try? await GitWorktreeDiscovery.discover(repoPath: repoPath) else { return false }
        // Discovery leaves out checkouts whose folder is gone.
        return !worktrees.contains { $0.branch == branch }
    }

    /// Unregisters one deleted checkout, so its branch and path can be used again.
    /// Returns a message when that fails. `git worktree prune` would also drop every
    /// other missing checkout, such as one on a drive that isn't mounted.
    public static func forget(worktreePath: String, repoPath: String) async -> String? {
        // Git would delete a folder that came back.
        guard !FileManager.default.fileExists(atPath: worktreePath) else { return "The folder exists again." }
        do {
            try await GitWorktreeRemove.remove(repoPath: repoPath, worktreePath: worktreePath)
        } catch GitWorktreeRemove.Error.gitFailed(_, let stderr) {
            // Git may have dropped the registration on its own.
            return stderr.contains("is not a working tree") ? nil : "Git could not forget the deleted folder: \(stderr)"
        } catch { return "Git could not forget the deleted folder: \(error)" }
        return nil
    }
}
