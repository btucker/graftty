import Foundation
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import GrafttyKit

@Suite("WorktreeStatsStore — bounded local Git polling")
struct WorktreeStatsStoreLocalGitTimeoutTests {
    @Test("@spec PERF-1.44: While the HEAD and upstream commit IDs stay fixed, recurring Git polls shall reuse committed counts for up to one minute and still read working-tree status.")
    func reusesCommittedStatsOnly() async throws {
        let executor = TimeoutRecordingCLIExecutor()
        let compute = WorktreeStatsStore.makeDefaultCompute(executor: executor)
        let result = await compute("/worktree", "/repo", "feature", "main")
        #expect(result.stats != nil)
        let before = executor.recordedInvocations.count
        _ = await compute("/worktree", "/repo", "feature", "main")
        let repeated = executor.recordedInvocations.dropFirst(before).map { $0.args.first }
        #expect(repeated == ["rev-parse", "status"])
    }

    @Test func committedCountsRevalidateAfterTheCacheWindow() async {
        let executor = TimeoutRecordingCLIExecutor()
        let cache = GitCommitStatsCache(maxAge: .zero)
        let compute = WorktreeStatsStore.makeDefaultCompute(executor: executor, cache: cache)
        _ = await compute("/worktree", "/repo", "feature", "main")
        let before = executor.recordedInvocations.count
        _ = await compute("/worktree", "/repo", "feature", "main")
        #expect(executor.recordedInvocations.dropFirst(before).contains { $0.args.first == "rev-list" })
    }

    @Test("Every local Git probe receives the shared compute deadline.")
    func recurringComputeBoundsEveryGitSubprocess() async throws {
        let executor = TimeoutRecordingCLIExecutor()
        let compute = WorktreeStatsStore.makeDefaultCompute(executor: executor)

        let result = await compute(
            "/worktree",
            "/repo",
            "feature",
            nil
        )

        #expect(result.stats != nil)
        let invocations = executor.recordedInvocations
        // The eighth probe is the extra diff that milestone line counts need (CONTEXT-102).
        #expect(invocations.count == 8)
        #expect(
            invocations.allSatisfy {
                guard let timeout = $0.timeout else { return false }
                return timeout > .zero && timeout <= .seconds(20)
            },
            "every poll-driven local Git subprocess must receive the remaining shared budget"
        )
    }

    @Test("""
    @spec DIVERGE-4.12: When recurring divergence computation invokes local Git commands, the application shall enforce one end-to-end subprocess budget below the 30-second in-flight abandonment threshold so a filesystem-blocked command is terminated and fallback probes stop before a replacement can be dispatched, preventing child-process and pipe-descriptor accumulation.
    """)
    func recurringComputeStopsFallbacksWhenSharedDeadlineExpires() async {
        let executor = DeadlineConsumingCLIExecutor()
        let compute = WorktreeStatsStore.makeDefaultCompute(
            executor: executor,
            timeout: .milliseconds(100)
        )

        let result = await compute("/worktree", "/repo", "feature", nil)

        #expect(result.defaultBranch == nil)
        #expect(result.stats == nil)
        #expect(
            executor.invocationCount == 1,
            "an expired compute deadline must stop default-branch fallback probes"
        )
    }

    @Test(
        "A Git process blocked reading repository metadata is terminated at its deadline.",
        .timeLimit(.minutes(1))
    )
    func blockedMetadataReadIsTerminated() async throws {
        let repo = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-blocked-git-\(UUID().uuidString)")
        let gitDirectory = repo.appendingPathComponent(".git")
        try FileManager.default.createDirectory(
            at: gitDirectory.appendingPathComponent("objects"),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: gitDirectory.appendingPathComponent("refs"),
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: repo) }

        let headPath = gitDirectory.appendingPathComponent("HEAD").path
        guard mkfifo(headPath, 0o600) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let fifoRelease = BlockedFIFOTestSupport.scheduleRelease(of: headPath)
        defer { fifoRelease.cancel() }

        do {
            _ = try await CLIRunner().capture(
                command: "git",
                args: ["rev-parse", "--git-dir"],
                at: repo.path,
                timeout: .milliseconds(100)
            )
            Issue.record("the blocked Git process should have timed out")
        } catch CLIError.timedOut(let command, _) {
            #expect(command == "git")
        }
    }
}

private final class DeadlineConsumingCLIExecutor: CLIExecutor, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var invocationCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func run(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        try await run(command: command, args: args, at: directory, timeout: nil)
    }

    func run(
        command: String,
        args: [String],
        at directory: String,
        timeout: Duration?
    ) async throws -> CLIOutput {
        try await consume(command: command, timeout: timeout)
    }

    func capture(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        try await capture(command: command, args: args, at: directory, timeout: nil)
    }

    func capture(
        command: String,
        args: [String],
        at directory: String,
        timeout: Duration?
    ) async throws -> CLIOutput {
        try await consume(command: command, timeout: timeout)
    }

    private func consume(command: String, timeout: Duration?) async throws -> CLIOutput {
        recordInvocation()
        guard let timeout else {
            throw CLIError.launchFailed(command: command, message: "missing timeout")
        }
        try await Task.sleep(for: timeout)
        let components = timeout.components
        let seconds = Double(components.seconds) + Double(components.attoseconds) / 1e18
        throw CLIError.timedOut(command: command, seconds: seconds)
    }

    private func recordInvocation() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}

private final class TimeoutRecordingCLIExecutor: CLIExecutor, @unchecked Sendable {
    struct Invocation: Sendable {
        let args: [String]
        let timeout: Duration?
    }

    private let lock = NSLock()
    private var invocations: [Invocation] = []

    var recordedInvocations: [Invocation] {
        lock.lock()
        defer { lock.unlock() }
        return invocations
    }

    func run(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        try await run(command: command, args: args, at: directory, timeout: nil)
    }

    func run(
        command: String,
        args: [String],
        at directory: String,
        timeout: Duration?
    ) async throws -> CLIOutput {
        record(args: args, timeout: timeout)
        return output(for: args)
    }

    func capture(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        record(args: args, timeout: nil)
        return output(for: args)
    }

    func capture(
        command: String,
        args: [String],
        at directory: String,
        timeout: Duration?
    ) async throws -> CLIOutput {
        record(args: args, timeout: timeout)
        return output(for: args)
    }

    private func record(args: [String], timeout: Duration?) {
        lock.lock()
        defer { lock.unlock() }
        invocations.append(Invocation(args: args, timeout: timeout))
    }

    private func output(for args: [String]) -> CLIOutput {
        let stdout: String
        switch args.first {
        case "rev-parse": stdout = "false\n" + String(repeating: String(repeating: "a", count: 40) + "\n", count: 3)
        case "rev-list": stdout = "0\n"
        default: stdout = ""
        }
        return CLIOutput(stdout: stdout, stderr: "", exitCode: 0)
    }
}
