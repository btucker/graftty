import Foundation
@testable import GrafttyKit

/// Most executor tests exercise the subcommand. Tests of the Git safety
/// options can stub the full argv to require those options explicitly.
func gitCommandArguments(_ args: [String]) -> [String] {
    for options in [GitRunner.arguments([]), GitRunner.arguments([], allowSSH: true)] {
        if args.starts(with: options) { return args.dropFirst(options.count).filter { !GitIsolation.transferOptions.contains($0) } }
    }
    return args
}

/// Test double for `CLIExecutor`. Returns canned `CLIOutput` for matching
/// `(command, args)` tuples. Asserts on unexpected invocations so tests
/// don't silently drift.
final class FakeCLIExecutor: CLIExecutor, @unchecked Sendable {
    struct Key: Hashable { let command: String; let args: [String] }
    enum Response { case output(CLIOutput); case error(CLIError) }

    private var responses: [Key: Response] = [:]
    private(set) var invocations: [(command: String, args: [String], directory: String, timeout: Duration?)] = []
    private let lock = NSLock()

    func stub(command: String, args: [String], output: CLIOutput) {
        lock.lock(); defer { lock.unlock() }
        responses[Key(command: command, args: args)] = .output(output)
    }

    func stub(command: String, args: [String], error: CLIError) {
        lock.lock(); defer { lock.unlock() }
        responses[Key(command: command, args: args)] = .error(error)
    }

    func run(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        try await run(command: command, args: args, at: directory, timeout: nil)
    }

    func run(command: String, args: [String], at directory: String, timeout: Duration?) async throws -> CLIOutput {
        let out = try lookup(command: command, args: args, directory: directory, timeout: timeout)
        guard out.exitCode == 0 else {
            throw CLIError.nonZeroExit(
                command: command,
                exitCode: out.exitCode,
                stderr: out.stderr
            )
        }
        return out
    }

    func capture(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        try lookup(command: command, args: args, directory: directory, timeout: nil)
    }

    func capture(command: String, args: [String], at directory: String, timeout: Duration?) async throws -> CLIOutput {
        try lookup(command: command, args: args, directory: directory, timeout: timeout)
    }

    private func lookup(command: String, args: [String], directory: String, timeout: Duration?) throws -> CLIOutput {
        let subcommand = command == "git" ? gitCommandArguments(args) : args
        lock.lock()
        invocations.append((command, subcommand, directory, timeout))
        let resp = responses[Key(command: command, args: args)] ?? responses[Key(command: command, args: subcommand)]
        lock.unlock()
        switch resp {
        case .output(let o): return o
        case .error(let e): throw e
        case .none:
            throw CLIError.launchFailed(
                command: command,
                message: "FakeCLIExecutor: no stub for \(command) \(args)"
            )
        }
    }
}
