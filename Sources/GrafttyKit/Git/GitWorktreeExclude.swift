#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

/// Keeps `<repo>/.worktrees/` out of `git status` through the repository's
/// private `info/exclude`, so the project's own files stay unchanged.
public enum GitWorktreeExclude {
    static let entry = ".worktrees/"
    private static let timeout: Duration = .seconds(5)
    /// Two creations can finish their Git queries before either one appends.
    private static let fileLock = NSLock()

    /// Best effort: a worktree is still usable when the file can't be updated.
    static func ensure(repoPath: String) async {
        // `--no-index` asks about the patterns alone, so a tracked file inside
        // the directory can't make an existing rule look absent.
        guard let ignored = try? await GitRunner.capture(
            args: ["check-ignore", "--quiet", "--no-index", "--", entry], at: repoPath, timeout: timeout),
              ignored.exitCode == 1,
              // Linked checkouts share the common directory's `info/exclude`.
              let common = try? await GitRunner.run(
                args: ["rev-parse", "--path-format=absolute", "--git-common-dir"], at: repoPath, timeout: timeout)
        else { return }
        let directory = common.trimmingCharacters(in: .newlines)
        guard directory.hasPrefix("/") else { return }
        fileLock.withLock { append(toGitDirectory: directory) }
    }

    private static func append(toGitDirectory directory: String) {
        let info = directory + "/info"
        try? FileManager.default.createDirectory(atPath: info, withIntermediateDirectories: false)
        // A Dev Container can write this directory. Refuse a link, which could
        // point at any file of the user's, and don't block on a named pipe.
        let descriptor = open(info + "/exclude", O_RDWR | O_CREAT | O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { return }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
              let data = try? file.readToEnd() ?? Data() else { return }
        let text = String(decoding: data, as: UTF8.self)
        // A project rule can re-include the directory, which outranks this
        // file. Repeating the entry would not change that.
        guard !text.split(whereSeparator: \.isNewline).contains(where: { $0 == entry }) else { return }
        let separator = text.isEmpty || text.hasSuffix("\n") ? "" : "\n"
        try? file.write(contentsOf: Data((separator + entry + "\n").utf8))
    }
}
