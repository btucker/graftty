import Foundation

/// Pulls the repository's main checkout before creating a worktree from
/// the origin default branch.
public enum GitDefaultBranchPull {

    public enum Error: Swift.Error, Equatable {
        /// Non-zero exit from git, with stderr included for display.
        case gitFailed(exitCode: Int32, stderr: String)
        /// Git failed to launch or was not found on PATH.
        case cliFailure(CLIError)
    }

    public static func pull(
        repoPath: String,
        branchName: String,
        using executor: CLIExecutor? = nil
    ) async throws {
        guard branchName.utf8.first != 0x2D, !branchName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Error.gitFailed(exitCode: 1, stderr: "default branch is unknown")
        }
        var operation = "git branch --show-current"
        do {
            let currentBranch = try await GitRunner.run(
                args: ["branch", "--show-current"],
                at: repoPath,
                timeout: .seconds(5),
                using: executor
            )
            guard currentBranch.trimmingCharacters(in: .whitespacesAndNewlines) == branchName else {
                throw Error.gitFailed(
                    exitCode: 1,
                    stderr: "default checkout is no longer on \(branchName)"
                )
            }
            operation = "git pull --ff-only origin \(branchName)"
            _ = try await GitRunner.run(
                args: ["pull", "--ff-only", "--", "origin", "refs/heads/\(branchName)"],
                at: repoPath,
                timeout: .seconds(20),
                allowSSH: true,
                using: executor
            )
        } catch let err as GitDefaultBranchPull.Error {
            throw err
        } catch CLIError.nonZeroExit(_, let exitCode, let stderr) {
            let message = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw Error.gitFailed(exitCode: exitCode, stderr: message.isEmpty ? "\(operation) failed" : message)
        } catch CLIError.timedOut(_, let seconds) {
            throw Error.gitFailed(
                exitCode: 124,
                stderr: "\(operation) timed out after \(Int(seconds)) seconds"
            )
        } catch let err as CLIError {
            throw Error.cliFailure(err)
        }
    }
}
