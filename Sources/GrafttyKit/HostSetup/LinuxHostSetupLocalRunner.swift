import Foundation

/// Keep CLIRunner for bounded local probes. Bundle creation can take minutes
/// for a large project, so it uses the cancellable file-backed process runner.
struct LinuxHostSetupLocalRunner: CLIExecutor {
    private let runner = CLIRunner()
    var localObjectsOnly = false

    func capture(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        try await capture(command: command, args: args, at: directory, timeout: .seconds(15))
    }

    func capture(command: String, args: [String], at directory: String, timeout: Duration?) async throws -> CLIOutput {
        try Task.checkCancellation()
        let output: CLIOutput
        // A partial clone may fetch missing objects even for a local Git command.
        let offline = localObjectsOnly && command == "git"
        let environment = offline ? ["GIT_NO_LAZY_FETCH=1", "GIT_ALLOW_PROTOCOL="] : []
        if command == "git", args.starts(with: ["bundle", "create"]) {
            let process = LinuxHostSSHRunner(executable: "/usr/bin/env", timeout: 300, directory: directory)
            output = try await process.capture(arguments: environment + [command] + args, inputFile: nil)
        } else if offline {
            output = try await runner.capture(command: "/usr/bin/env", args: environment + [command] + args, at: directory, timeout: timeout)
        } else {
            output = try await runner.capture(command: command, args: args, at: directory, timeout: timeout)
        }
        try Task.checkCancellation()
        if offline, output.exitCode != 0, output.stderr.contains("promisor remote") || output.stderr.contains("not allowed") {
            throw LinuxHostSetupError.invalidPlan("This checkout has missing Git objects. Fetch its full history on the source or choose Clone from origin.")
        }
        return output
    }

    func run(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        try await run(command: command, args: args, at: directory, timeout: .seconds(15))
    }

    func run(command: String, args: [String], at directory: String, timeout: Duration?) async throws -> CLIOutput {
        let output = try await capture(command: command, args: args, at: directory, timeout: timeout)
        guard output.exitCode == 0 else {
            throw CLIError.nonZeroExit(command: command, exitCode: output.exitCode, stderr: output.stderr)
        }
        return output
    }
}
