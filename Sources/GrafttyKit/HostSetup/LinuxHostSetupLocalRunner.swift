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
        if command == "git" {
            var isolated = try await GitRunner.isolatedRunner(runner, for: args, at: directory, timeout: timeout)
            if offline { isolated.environment.merge(["GIT_NO_LAZY_FETCH": "1", "GIT_ALLOW_PROTOCOL": ""]) { $1 } }
            let arguments = GitRunner.arguments(args, allowSSH: true)
            if args.starts(with: ["bundle", "create"]) {
                var process = LinuxHostSSHRunner(executable: "/usr/bin/env", timeout: 300, directory: directory)
                process.environment = isolated.environment
                output = try await process.capture(arguments: [command] + arguments, inputFile: nil)
            } else {
                output = try await isolated.capture(command: command, args: arguments, at: directory, timeout: timeout)
            }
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
