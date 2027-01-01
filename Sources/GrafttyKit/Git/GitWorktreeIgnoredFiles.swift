import Foundation
import GrafttyProtocol

/// Files that `git worktree remove` deletes without refusing or warning.
public enum GitWorktreeIgnoredFiles {
    /// Short of the confirmation's own wait, so that a slow list doesn't also cost it the processes.
    public static let defaultTimeout: Duration = WorktreeDeletionPreview.answerTimeout * 3 / 4

    /// Nil when Git fails or takes too long to answer. `mainCheckoutPath` holds the
    /// copies that make a worktree's own unchanged copies, such as `.env`, no loss.
    public static func list(worktreePath: String, mainCheckoutPath: String, timeout: Duration = defaultTimeout,
                            using executor: CLIExecutor? = nil) async -> WorktreeIgnoredFiles? {
        let deadline = ContinuousClock.now + timeout
        // `matching` names an ignored file instead of its parent directory. Without the
        // optional lock, a commit that an agent makes meanwhile doesn't fail.
        guard let output = try? await GitRunner.run(
            args: ["--no-optional-locks", "status", "--porcelain=v1", "-z", "--untracked-files=normal", "--ignored=matching", "--no-renames"],
            at: worktreePath, timeout: timeout, usesPersonalPrograms: false, using: executor) else { return nil }
        let paths = output.split(separator: "\0").filter { $0.hasPrefix("!! ") }.map { String($0.dropFirst(3)) }
        return await Task.detached { sorted(paths, worktreePath: worktreePath, mainCheckoutPath: mainCheckoutPath, deadline: deadline) }.value
    }

    /// Nil if `deadline` passes first, because a pattern can match thousands of files.
    static func sorted(_ paths: [String], worktreePath: String, mainCheckoutPath: String,
                       deadline: ContinuousClock.Instant? = nil) -> WorktreeIgnoredFiles? {
        var files: [String] = []
        var generated: Set<String> = []
        for path in paths {
            if let deadline, ContinuousClock.now >= deadline { return nil }
            // Deleting a link leaves its target, even one that build output is shared through.
            if isSymbolicLink(worktreePath + "/" + path) { continue }
            if let name = generatedName(path, worktreePath: worktreePath) { generated.insert(name) }
            else if !isDisposable(path, worktreePath: worktreePath, mainCheckoutPath: mainCheckoutPath) { files.append(path) }
        }
        // Files first, so that `.env` precedes a directory of notes.
        return .init(files: files.filter { !$0.hasSuffix("/") } + files.filter { $0.hasSuffix("/") },
                     generated: generated.sorted())
    }

    private static let generatedDirectories: Set<String> = [
        // JavaScript
        "node_modules", ".next", ".nuxt", ".output", ".svelte-kit", ".astro", ".turbo", ".parcel-cache", ".vite", ".wrangler",
        ".content-collections", "storybook-static", ".pnpm-store", ".eslintcache",
        // Python
        "__pycache__", ".venv", "venv", ".pytest_cache", ".ruff_cache", ".mypy_cache", ".hypothesis", ".tox", ".nox", ".ipynb_checkpoints",
        // Apple and other compiled languages
        ".build", "DerivedData", "xcuserdata", ".swiftpm", "Pods", ".gradle", ".zig-cache", "zig-cache", "zig-out", ".terraform",
        // Common names for build output
        "build", "dist", "out", "target", "obj", ".cache", "coverage", "htmlcov", ".nyc_output",
    ]
    private static let generatedExtensions: Set<String> = ["pyc", "tsbuildinfo", "egg-info", "class", "o"]

    /// The outermost part of `path` that a tool can make again, or nil.
    private static func generatedName(_ path: String, worktreePath: String) -> String? {
        var directory = worktreePath
        for part in path.split(separator: "/").map(String.init) {
            if generatedDirectories.contains(part) || generatedExtensions.contains((part as NSString).pathExtension) { return part }
            directory += "/" + part
            // Cache directories carry this tag so that backup tools skip them.
            if FileManager.default.fileExists(atPath: directory + "/CACHEDIR.TAG") { return part }
        }
        return nil
    }

    private static func isSymbolicLink(_ path: String) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType == .typeSymbolicLink
    }

    /// An unchanged copy leaves the main checkout's.
    private static func isDisposable(_ path: String, worktreePath: String, mainCheckoutPath: String) -> Bool {
        if (path as NSString).lastPathComponent == ".DS_Store" { return true }
        let file = worktreePath + "/" + path
        guard worktreePath != mainCheckoutPath,
              let attributes = try? FileManager.default.attributesOfItem(atPath: file),
              attributes[.type] as? FileAttributeType == .typeRegular,
              // Large files are listed rather than read. Linux stores the size as a UInt, which `as? Int` rejects.
              let size = attributes[.size] as? NSNumber, size.intValue <= 1_000_000 else { return false }
        return FileManager.default.contentsEqual(atPath: file, andPath: mainCheckoutPath + "/" + path)
    }
}
