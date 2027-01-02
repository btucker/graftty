import Foundation
import GrafttyProtocol

/// Creates a new git worktree for a repository.
///
/// Switches argv based on `BranchSelection`:
/// - `.createNew` → `git worktree add -b <branch> <path> [<start>]`.
/// - `.useExisting(.local)` → `git worktree add <path> <branch>` —
///   git checks out the existing local branch (not detached).
/// - `.useExisting(.remoteOnly)` → `git worktree add --track -b <branch> -- <path> origin/<branch>` —
///   `--track -b` is required: bare `git worktree add <path> origin/<branch>` treats the
///   remote-tracking ref as a commit-ish and produces a detached HEAD.
public enum GitWorktreeAdd {
    // Tests supply an isolated subprocess to exercise streaming and failure.
    @TaskLocal static var gitExecutable = "git"

    public enum Error: Swift.Error, Equatable {
        /// Non-zero exit from git, with stderr included for display.
        case gitFailed(exitCode: Int32, stderr: String)
        /// Git failed to launch or was not found on PATH. Wraps the
        /// underlying `CLIError` so callers can distinguish "git ran
        /// and rejected the request" (where stderr is meaningful) from
        /// "git never ran" (where a generic failure message is right).
        case cliFailure(CLIError)
    }

    public static func add(
        repoPath: String,
        worktreePath: String,
        branch: BranchSelection,
        startPoint: String?,
        startPointResolutionPath: String? = nil,
        relativePaths: Bool = false,
        onOutput: (@MainActor @Sendable (WorktreeCreationOutput) -> Void)? = nil
    ) async throws {
        if case .useExisting(let name, .local) = branch {
            let ref = "refs/heads/\(name)"
            let check: CLIOutput
            do {
                check = try await GitRunner.captureAll(
                    args: ["show-ref", "--verify", "--quiet", ref],
                    at: repoPath
                )
            } catch let err as CLIError {
                throw Error.cliFailure(err)
            }
            guard check.exitCode == 0 else {
                throw Error.gitFailed(
                    exitCode: check.exitCode,
                    stderr: "local branch does not exist: \(name)"
                )
            }
        }

        let resolvedStartPoint: String?
        if let startPointResolutionPath,
           let startPoint,
           !startPoint.isEmpty {
            resolvedStartPoint = try await resolveStartPoint(startPoint, at: startPointResolutionPath)
        } else {
            resolvedStartPoint = startPoint
        }

        // Before Git creates the directory, so status never lists it (GIT-5.56).
        if worktreePath.hasPrefix(repoPath + "/" + GitWorktreeExclude.entry) {
            await GitWorktreeExclude.ensure(repoPath: repoPath)
        }

        var args = argvFor(
            branch: branch,
            worktreePath: worktreePath,
            startPoint: resolvedStartPoint
        )
        if relativePaths { args.insert("--relative-paths", at: 2) }
        let stream = AsyncStream<WorktreeCreationOutput>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let buffer = WorktreeCreationOutputBuffer(continuation: stream.continuation)
        let consumer = Task { @MainActor in
            for await output in stream.stream { onOutput?(output) }
        }
        let result: CLIOutput
        // Git changes this copy, so other commands cannot share it.
        var copy: CleanGitDirectory?
        defer { copy?.remove() }
        do {
            var runner = try await GitRunner.isolatedRunner(for: args, at: repoPath)
            if let checkout = GitIsolation.containerCheckout(for: args, at: repoPath) {
                let clean = try await CleanGitDirectory.make(for: checkout, using: CLIRunner(), timeout: nil)
                copy = clean
                runner.environment["GIT_COMMON_DIR"] = clean.url.path
            }
            // An explicit checkout can fetch missing objects in a partial clone.
            result = try await runner.captureStreaming(command: gitExecutable,
                args: GitRunner.arguments(args, allowSSH: true), at: repoPath,
                limit: WorktreeCreationProgress.maximumOutputBytes, onOutput: { buffer.append($0) })
            buffer.finish()
            await consumer.value
        } catch {
            buffer.finish()
            await consumer.value
            if let err = error as? CLIError { throw Error.cliFailure(err) }
            throw error
        }
        guard result.exitCode == 0 else {
            throw Error.gitFailed(
                exitCode: result.exitCode,
                stderr: result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        try await copy?.saveNewSettings(to: repoPath, worktree: worktreePath)
    }

    /// Where a new worktree's branch starts, on the Mac and the headless
    /// host alike. An existing branch is its own start point (nil). A new
    /// branch starts at an explicit `base`, otherwise at the branch origin
    /// names as its default, falling back to Git's HEAD when there is none.
    public static func startPoint(for branch: BranchSelection, base: String?, repoPath: String) async -> String? {
        guard case .createNew = branch else { return nil }
        if let base { return base }
        return await GitOriginDefaultBranch.resolve(repoPath: repoPath)
    }

    /// Freeze a caller-local revision before asynchronous creation is accepted.
    public static func resolveStartPoint(_ startPoint: String, at path: String) async throws -> String {
        let result: CLIOutput
        do {
            result = try await GitRunner.captureAll(
                args: [
                    "rev-parse",
                    "--verify",
                    "--end-of-options",
                    "\(startPoint)^{commit}",
                ],
                at: path
            )
        } catch let err as CLIError {
            throw Error.cliFailure(err)
        }
        guard result.exitCode == 0 else {
            let stderr = result.stderr
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw Error.gitFailed(
                exitCode: result.exitCode,
                stderr: stderr.isEmpty
                    ? "base revision does not resolve to a commit: \(startPoint)"
                    : stderr
            )
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated static func argvFor(
        branch: BranchSelection,
        worktreePath: String,
        startPoint: String?
    ) -> [String] {
        switch branch {
        case .createNew(let name):
            // End option parsing before the caller-controlled path and base
            // revision. This keeps an option-shaped revision an operand that
            // Git can either resolve or reject, never an accidental flag.
            var args = ["worktree", "add", "-b", name, "--", worktreePath]
            if let startPoint, !startPoint.isEmpty {
                args.append(startPoint)
            }
            return args
        case .useExisting(let name, let source):
            precondition(
                startPoint == nil,
                "GitWorktreeAdd: startPoint must be nil when branch is .useExisting (caller should pass nil)"
            )
            switch source {
            case .local:
                // End option parsing before the path/branch operands. Git
                // otherwise accepts an option-shaped branch after <path>.
                return ["worktree", "add", "--", worktreePath, name]
            case .remoteOnly:
                return ["worktree", "add", "--track", "-b", name, "--", worktreePath, "origin/" + name]
            }
        }
    }
}
