import Foundation

/// Files that `git worktree remove` deletes without refusing or warning.
public enum GitWorktreeIgnoredFiles {
    /// Paths relative to the worktree, files first so that `.env` precedes
    /// `node_modules/`. Nil when Git fails or takes too long to answer.
    public static func list(worktreePath: String, timeout: Duration = .seconds(2)) async -> [String]? {
        // `matching` names an ignored file instead of its parent directory. Without the
        // optional lock, a commit that an agent makes meanwhile doesn't fail.
        guard let output = try? await GitRunner.run(
            args: ["--no-optional-locks", "status", "--porcelain=v1", "-z", "--untracked-files=normal", "--ignored=matching"],
            at: worktreePath, timeout: timeout) else { return nil }
        let paths = output.split(separator: "\0").filter { $0.hasPrefix("!! ") }.map { String($0.dropFirst(3)) }
        return paths.filter { !$0.hasSuffix("/") } + paths.filter { $0.hasSuffix("/") }
    }
}
