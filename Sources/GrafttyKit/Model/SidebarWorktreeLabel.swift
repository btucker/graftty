/// Shared label rule for sidebar-adjacent worktree surfaces (row
/// label + right-click "Move to <name>" menu items).
///
/// Main checkout: label is the repo's resolved default branch
/// (passed in by callers, who chain
/// `snapshot.defaultBranch ?? repo.defaultBranchHint`). Falls back
/// to `"main"` so the UI never goes blank. Stable across local
/// `git checkout`.
///
/// Graftty-managed linked worktrees: label is the full name relative to
/// `<repo>/.worktrees`, preserving namespace components such as
/// `research/lead`. The sidebar hierarchy may shorten that to `lead` once it
/// has collected multiple `research/*` worktrees beneath a folder row.
///
/// Other linked worktrees: label is the directory basename, possibly
/// disambiguated against same-named siblings via
/// `WorktreeEntry.displayName(amongSiblingPaths:)`.
public enum SidebarWorktreeLabel {
    public static func texts(
        for worktrees: [WorktreeEntry],
        inRepoAtPath repoPath: String,
        defaultBranch: String?
    ) -> [WorktreeEntry.ID: String] {
        let siblingPaths = worktrees.map(\.path)
        return Dictionary(
            uniqueKeysWithValues: worktrees.map { worktree in
                (
                    worktree.id,
                    text(
                        for: worktree,
                        inRepoAtPath: repoPath,
                        siblingPaths: siblingPaths,
                        defaultBranch: defaultBranch
                    )
                )
            }
        )
    }

    public static func text(
        for worktree: WorktreeEntry,
        inRepoAtPath repoPath: String,
        siblingPaths: [String],
        defaultBranch: String?
    ) -> String {
        if let customName = worktree.customName { return customName }
        if worktree.path == repoPath {
            return defaultBranch ?? "main"
        }
        if let relativeName = managedRelativeName(
            forPath: worktree.path,
            inRepoAtPath: repoPath
        ) {
            return relativeName
        }
        return worktree.displayName(amongSiblingPaths: siblingPaths)
    }

    /// The sidebar name of a worktree when it differs from `name`, the name the
    /// CLI prints. Unless it was renamed, the main checkout's label is only a branch.
    static func alternateName(for worktree: WorktreeEntry, in repo: RepoEntry, besides name: String) -> String? {
        guard worktree.path != repo.path || worktree.customName != nil else { return nil }
        let label = text(for: worktree, inRepoAtPath: repo.path,
                         siblingPaths: repo.worktrees.map(\.path), defaultBranch: nil)
        return label == name ? nil : label
    }

    /// Recovers the original slash-containing name for a worktree created
    /// beneath Graftty's known `<repo>/.worktrees` root. Component-wise
    /// comparison avoids treating paths such as `.worktrees-archive` as if
    /// they were descendants of `.worktrees`.
    public static func managedRelativeName(
        forPath worktreePath: String,
        inRepoAtPath repoPath: String
    ) -> String? {
        guard !worktreePath.isEmpty, !repoPath.isEmpty,
              (worktreePath.unicodeScalars.first == "/") == (repoPath.unicodeScalars.first == "/") else { return nil }
        let repo = normalizedComponents(repoPath)
        let path = normalizedComponents(worktreePath)
        guard path.count > repo.count + 1, path.starts(with: repo),
              path[repo.count] == ".worktrees" else { return nil }
        return path.dropFirst(repo.count + 1).joined(separator: "/")
    }

    private static func normalizedComponents(_ path: String) -> [Substring] {
        var result: [Substring] = []
        let absolute = path.unicodeScalars.first == "/"
        for scalars in path.unicodeScalars.split(separator: "/") {
            let component = Substring(scalars)
            switch component {
            case ".": continue
            case ".." where result.last != nil && result.last != "..": result.removeLast()
            case ".." where absolute: continue
            default: result.append(component)
            }
        }
        return result
    }
}
