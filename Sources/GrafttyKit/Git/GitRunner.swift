import Foundation

/// Shared async wrapper around `git` invocations. Delegates to `CLIRunner`
/// so all the PATH enrichment and launch-failure handling lives in one place.
/// Retained as a distinct type so call sites read as "git-specific" and so
/// we have an obvious seam for future git-only helpers.
public enum GitRunner {

    public typealias Error = CLIError

    // A Dev Container can write the repository's shared Git config. Command
    // config also applies to Git subprocesses started by these operations.
    static func arguments(_ args: [String], allowSSH: Bool = false) -> [String] {
        [
            "-c", "core.fsmonitor=false",
            "-c", "core.hooksPath=/dev/null",
            "-c", allowSSH ? "core.sshCommand=ssh" : "core.sshCommand=/usr/bin/false",
            "-c", "diff.external=",
            "-c", "protocol.ext.allow=never",
        ] + GitIsolation.arguments(args)
    }

    /// Adds the protections that `arguments` cannot express and returns the time left to run the command.
    /// Test executors stay as they are.
    private static func isolated(
        _ executor: CLIExecutor?, for args: [String], at directory: String, timeout: Duration?, usesPersonalPrograms: Bool = true
    ) async throws -> (executor: CLIExecutor, args: [String], timeout: Duration?) {
        if let executor, !(executor is CLIRunner) { return (executor, args, timeout) }
        let deadline = timeout.map(GitCommandDeadline.init(timeout:))
        let runner = try await isolatedRunner(executor as? CLIRunner ?? CLIRunner(), for: args, at: directory, timeout: timeout,
                                               usesPersonalPrograms: usesPersonalPrograms)
        return (runner, GitIsolation.refusingRemoteGroups(args), try deadline?.remaining())
    }

    static func isolatedRunner(
        _ runner: CLIRunner = CLIRunner(), for args: [String], at directory: String, timeout: Duration? = nil, usesPersonalPrograms: Bool = true
    ) async throws -> CLIRunner {
        var runner = runner
        runner.standardInput = URL(fileURLWithPath: "/dev/null")
        runner.environment.merge(try await GitIsolation.environment(for: args, at: directory, using: runner, timeout: timeout,
                                                                           usesPersonalPrograms: usesPersonalPrograms)) { $1 }
        return runner
    }

    /// Runs `git <args>` and returns stdout. Throws `CLIError.nonZeroExit`
    /// on non-zero exit. Use when non-zero means "the call failed."
    ///
    /// `timeout` bounds the subprocess: pass a value for recurring work so
    /// a wedged socket or filesystem read is terminated and surfaced as
    /// `CLIError.timedOut` rather than hanging. `nil` (the default) is
    /// unbounded, preserving interactive call sites.
    /// Set `allowSSH` for commands that intentionally contact a remote.
    /// Clear `usesPersonalPrograms` for urgent commands that never sign in or check signatures, because
    /// finding the user's programs takes another Git process.
    public static func run(
        args: [String],
        at directory: String,
        timeout: Duration? = nil,
        allowSSH: Bool = false,
        usesPersonalPrograms: Bool = true,
        using executor: CLIExecutor? = nil
    ) async throws -> String {
        let isolated = try await isolated(executor, for: args, at: directory, timeout: timeout, usesPersonalPrograms: usesPersonalPrograms)
        let out = try await isolated.executor.run(
            command: "git",
            args: arguments(isolated.args, allowSSH: allowSSH),
            at: directory,
            timeout: isolated.timeout
        )
        return out.stdout
    }

    /// Runs `git <args>` and returns `(stdout, exitCode)` without throwing on
    /// non-zero exit. Use when exit code is diagnostic.
    public static func capture(
        args: [String],
        at directory: String,
        timeout: Duration? = nil,
        using executor: CLIExecutor? = nil
    ) async throws -> (stdout: String, exitCode: Int32) {
        let isolated = try await isolated(executor, for: args, at: directory, timeout: timeout)
        let out = try await isolated.executor.capture(
            command: "git",
            args: arguments(isolated.args),
            at: directory,
            timeout: isolated.timeout
        )
        return (stdout: out.stdout, exitCode: out.exitCode)
    }

    /// Runs `git <args>` and returns the full `CLIOutput` (stdout/stderr/exit).
    /// Use for mutation commands where stderr carries the user-visible error.
    public static func captureAll(
        args: [String],
        at directory: String,
        timeout: Duration? = nil,
        allowSSH: Bool = false,
        using executor: CLIExecutor? = nil
    ) async throws -> CLIOutput {
        let isolated = try await isolated(executor, for: args, at: directory, timeout: timeout)
        return try await isolated.executor.capture(
            command: "git",
            args: arguments(isolated.args, allowSSH: allowSSH),
            at: directory,
            timeout: isolated.timeout
        )
    }
}

/// One absolute budget shared by a sequence of Git subprocesses.
/// Each command receives only the time remaining, so a fallback pipeline
/// cannot outlive the poller's task-level replacement threshold merely by
/// starting another individually bounded child.
struct GitCommandDeadline: Sendable {
    private let instant: ContinuousClock.Instant
    private let timeoutSeconds: Double

    init(timeout: Duration) {
        instant = ContinuousClock().now.advanced(by: timeout)
        let components = timeout.components
        timeoutSeconds = Double(components.seconds)
            + Double(components.attoseconds) / 1e18
    }

    func remaining() throws -> Duration {
        let duration = ContinuousClock().now.duration(to: instant)
        guard duration > .zero else {
            throw CLIError.timedOut(command: "git", seconds: timeoutSeconds)
        }
        return duration
    }
}
