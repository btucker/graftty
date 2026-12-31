import Foundation
import GrafttyProtocol

/// Files that `git worktree remove` deletes without refusing or warning.
public enum GitWorktreeIgnoredFiles {
    /// Nil when Git fails or takes too long to answer. `mainCheckoutPath` holds the
    /// copies that make a worktree's own unchanged copies, such as `.env`, no loss.
    public static func list(worktreePath: String, mainCheckoutPath: String, timeout: Duration = .seconds(2)) async -> WorktreeIgnoredFiles? {
        // `matching` names an ignored file instead of its parent directory. Without the
        // optional lock, a commit that an agent makes meanwhile doesn't fail.
        guard let output = try? await GitRunner.run(
            args: ["--no-optional-locks", "status", "--porcelain=v1", "-z", "--untracked-files=normal", "--ignored=matching"],
            at: worktreePath, timeout: timeout) else { return nil }
        let paths = output.split(separator: "\0").filter { $0.hasPrefix("!! ") }.map { String($0.dropFirst(3)) }
        return await Task.detached { sorted(paths, worktreePath: worktreePath, mainCheckoutPath: mainCheckoutPath) }.value
    }

    static func sorted(_ paths: [String], worktreePath: String, mainCheckoutPath: String) -> WorktreeIgnoredFiles {
        var files: [String] = []
        var generated: Set<String> = []
        for path in paths {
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

    /// Deleting a link leaves its target, and an unchanged copy leaves the main checkout's.
    private static func isDisposable(_ path: String, worktreePath: String, mainCheckoutPath: String) -> Bool {
        if (path as NSString).lastPathComponent == ".DS_Store" { return true }
        let file = worktreePath + "/" + path
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file) else { return false }
        switch attributes[.type] as? FileAttributeType {
        case .typeSymbolicLink: return true
        case .typeRegular:
            // Large files are listed rather than read.
            return worktreePath != mainCheckoutPath && (attributes[.size] as? Int ?? .max) <= 1_000_000
                && FileManager.default.contentsEqual(atPath: file, andPath: mainCheckoutPath + "/" + path)
        default: return false
        }
    }
}
