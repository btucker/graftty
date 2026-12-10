import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Resolves the value of a `gitdir: …` line from a linked worktree's
/// `.git` file into an absolute path. Git ≥ 2.52 with
/// `worktree.useRelativePaths=true` writes relative paths measured
/// from the worktree directory; older git and the default config
/// write absolute paths.
///
/// Used by both `GitRepoDetector.detect` (`GIT-1.4`) and
/// `WorktreeMonitor.resolveHeadLogPath` (`GIT-3.14`). Routes through
/// `CanonicalPath.canonicalize` so the result matches the path shape
/// `state.json` stores — same rationale as `GitRepoDetector`'s pwd
/// normalization.
public enum GitdirResolver {
    private static let maxPointerFileBytes: Int64 = 4096

    public static func resolve(rawGitdir: String, worktreePath: String) -> String {
        let absolute: String
        if rawGitdir.hasPrefix("/") {
            absolute = rawGitdir
        } else {
            absolute = URL(fileURLWithPath: worktreePath)
                .appendingPathComponent(rawGitdir)
                .standardized
                .path
        }
        return CanonicalPath.canonicalize(absolute)
    }

    /// Resolves the common `.git` directory for a repository root or linked
    /// worktree without spawning `git` or triggering iCloud dataless file
    /// materialization (`GIT-3.20`). Returns `nil` when `.git` is absent,
    /// dataless, or `commondir` exists but cannot be safely read.
    static func resolveCommonGitDirectory(repoPath: String) -> String? {
        let dotGit = repoPath + "/.git"
        var st = stat()
        guard stat(dotGit, &st) == 0 else { return nil }
        let gitDir: String
        if MaterializedFilesystemEntry.isDirectory(st) {
            gitDir = dotGit
        } else if MaterializedFilesystemEntry.isRegularFile(st),
                  Int64(st.st_size) <= maxPointerFileBytes,
                  let contents = try? String(contentsOfFile: dotGit, encoding: .utf8),
                  contents.hasPrefix("gitdir: ") {
            let raw = String(contents.dropFirst("gitdir: ".count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { return nil }
            gitDir = resolve(rawGitdir: raw, worktreePath: repoPath)
        } else {
            return nil
        }

        let commonDirFile = gitDir + "/commondir"
        var commonStat = stat()
        if stat(commonDirFile, &commonStat) != 0 {
            return errno == ENOENT ? gitDir : nil
        }
        guard MaterializedFilesystemEntry.isRegularFile(commonStat),
              Int64(commonStat.st_size) <= maxPointerFileBytes,
              let relative = try? String(contentsOfFile: commonDirFile, encoding: .utf8) else {
            return nil
        }
        let trimmed = relative.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return resolve(rawGitdir: trimmed, worktreePath: gitDir)
    }
}
