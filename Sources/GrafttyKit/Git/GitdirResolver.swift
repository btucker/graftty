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

    /// Match Git's default filesystem boundary and stop even at a broken
    /// marker so a nested checkout cannot inherit the outer checkout's trust.
    static func enclosingCheckout(for directory: String) -> String? {
        var origin = stat()
        guard directory.hasPrefix("/"), lstat(directory, &origin) == 0,
              MaterializedFilesystemEntry.isDirectory(origin) else { return nil }
        var current = directory
        var st = stat()
        while current != "/" {
            if lstat(current + "/.git", &st) == 0 { return current }
            guard errno == ENOENT, !current.hasSuffix("/.git"),
                  !isMaterializedBareGitDirectory(current) else { return nil }
            current = (current as NSString).deletingLastPathComponent
            guard lstat(current, &st) == 0, st.st_dev == origin.st_dev,
                  MaterializedFilesystemEntry.isDirectory(st) else { return nil }
        }
        return nil
    }

    /// Trust requires the main repository to point back to this checkout.
    /// A one-way .git file can name any repository, including a submodule's parent.
    static func verifiedMainCheckout(for worktree: String) -> String? {
        guard let gitDir = resolveGitDirectory(repoPath: worktree),
              let common = resolveCommonGitDirectory(gitDir: gitDir),
              common.hasSuffix("/.git"),
              (gitDir as NSString).deletingLastPathComponent.utf8.elementsEqual((common + "/worktrees").utf8)
        else { return nil }

        let pointer = gitDir + "/gitdir"
        var st = stat()
        guard lstat(pointer, &st) == 0, MaterializedFilesystemEntry.isRegularFile(st),
              Int64(st.st_size) <= maxPointerFileBytes,
              let contents = try? String(contentsOfFile: pointer, encoding: .utf8) else { return nil }
        let target = contents.trimmingCharacters(in: .newlines)
        let backlink = target.hasPrefix("/") ? target : gitDir + "/" + target
        guard let resolved = CanonicalPath.canonicalizeExisting(backlink),
              resolved.utf8.elementsEqual((worktree + "/.git").utf8) else { return nil }
        return String(common.dropLast("/.git".count))
    }

    /// The index and its lock live in this checkout's own Git directory.
    static func resolveGitDirectory(repoPath: String) -> String? {
        let dotGit = repoPath + "/.git"
        var st = stat()
        let gitDir: String
        if stat(dotGit, &st) == 0 {
            if MaterializedFilesystemEntry.isDirectory(st) {
                gitDir = CanonicalPath.canonicalize(dotGit)
            } else if MaterializedFilesystemEntry.isRegularFile(st),
                      Int64(st.st_size) <= maxPointerFileBytes,
                      let contents = try? String(contentsOfFile: dotGit, encoding: .utf8),
                      contents.hasPrefix("gitdir: ") {
                let raw = String(contents.dropFirst("gitdir: ".count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !raw.isEmpty else { return nil }
                let canonicalWorktree = CanonicalPath.canonicalize(repoPath)
                let resolvedGitDir = resolve(rawGitdir: raw, worktreePath: canonicalWorktree)
                guard isMaterializedDirectory(resolvedGitDir) else { return nil }
                gitDir = resolvedGitDir
            } else {
                return nil
            }
        } else if errno == ENOENT, isMaterializedBareGitDirectory(repoPath) {
            gitDir = CanonicalPath.canonicalize(repoPath)
        } else {
            return nil
        }
        return gitDir
    }

    /// Resolves the common `.git` directory for a repository root, bare
    /// repository, or linked worktree without spawning `git` or triggering
    /// iCloud dataless file materialization (`GIT-3.20`). Returns `nil` when
    /// Git metadata is absent, broken, dataless, or `commondir` exists but
    /// cannot be safely read.
    static func resolveCommonGitDirectory(repoPath: String) -> String? {
        guard let gitDir = resolveGitDirectory(repoPath: repoPath) else { return nil }
        return resolveCommonGitDirectory(gitDir: gitDir)
    }

    private static func resolveCommonGitDirectory(gitDir: String) -> String? {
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
        let resolvedCommonDir = resolve(rawGitdir: trimmed, worktreePath: gitDir)
        guard isMaterializedDirectory(resolvedCommonDir) else { return nil }
        return resolvedCommonDir
    }

    private static func isMaterializedDirectory(_ path: String) -> Bool {
        var st = stat()
        return stat(path, &st) == 0 && MaterializedFilesystemEntry.isDirectory(st)
    }

    private static func isMaterializedBareGitDirectory(_ path: String) -> Bool {
        guard isMaterializedDirectory(path) else {
            return false
        }
        var headStat = stat()
        guard stat(path + "/HEAD", &headStat) == 0, MaterializedFilesystemEntry.isRegularFile(headStat) else {
            return false
        }
        guard isMaterializedDirectory(path + "/objects") else {
            return false
        }
        if isMaterializedDirectory(path + "/refs") {
            return true
        }
        guard isMaterializedDirectory(path + "/reftable") else {
            return false
        }
        var reftableStat = stat()
        return stat(path + "/reftable/tables.list", &reftableStat) == 0
            && MaterializedFilesystemEntry.isRegularFile(reftableStat)
    }
}
