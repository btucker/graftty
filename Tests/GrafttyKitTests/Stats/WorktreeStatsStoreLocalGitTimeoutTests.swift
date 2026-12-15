import Foundation
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import GrafttyKit
import GrafttyTestSupport

@Suite("WorktreeStatsStore — bounded local Git polling")
struct WorktreeStatsStoreLocalGitTimeoutTests {
    @Test("@spec PERF-1.44: While the HEAD and upstream commit IDs stay fixed, recurring Git polls shall reuse committed counts for up to ten minutes and still read working-tree status.")
    func reusesCommittedStatsOnly() async throws {
        let executor = TimeoutRecordingCLIExecutor()
        let clock = MutableBox(ContinuousClock.now)
        let cache = GitCommitStatsCache(monotonicNow: { clock.value })
        let compute = WorktreeStatsStore.makeDefaultCompute(
            executor: executor,
            cache: cache,
            refBatch: GitStatsRefBatch(branches: ["feature"], created: clock.value)
        )
        let result = await compute("/worktree", "/repo", "feature", "main")
        #expect(result.stats != nil)
        let before = executor.recordedInvocations.count
        clock.withValue { $0 = $0.advanced(by: .seconds(300)) }
        _ = await compute("/worktree", "/repo", "feature", "main")
        let repeated = executor.recordedInvocations.dropFirst(before)
        #expect(repeated.count == 1 && repeated.first?.args.contains("status") == true)
        #expect(!executor.recordedInvocations.contains { $0.args.first == "for-each-ref" })

        let beforeExpiry = executor.recordedInvocations.count
        clock.withValue { $0 = $0.advanced(by: .seconds(301)) }
        _ = await compute("/worktree", "/repo", "feature", "main")
        #expect(executor.recordedInvocations.dropFirst(beforeExpiry).contains { $0.args.first == "rev-list" })
    }

    @Test("@spec DIVERGE-4.13: When polling linked worktrees together, the application shall share shallow state and upstream tips across the batch and read each worktree’s HEAD and dirty state in one status command.")
    func linkedPollsShareRepositoryReads() async {
        let executor = TimeoutRecordingCLIExecutor()
        let compute = WorktreeStatsStore.makeDefaultCompute(executor: executor, refBatch: GitStatsRefBatch(branches: ["feature", "other"]))
        async let first = compute("/one", "/repo", "feature", "main")
        async let second = compute("/two", "/repo", "other", "main")
        let results = await [first, second]
        #expect(results.allSatisfy { $0.stats != nil })
        let commands = executor.recordedInvocations.map { $0.args.first }
        #expect(commands.filter { $0 == "for-each-ref" }.count == 1)
        #expect(commands.filter { $0 == "rev-parse" }.count == 1)
        #expect(executor.recordedInvocations.filter { $0.args.contains("status") }.count == 2)
    }

    @Test func shallowPollRetriesAFailedProbeAndRecountsWithUnchangedTips() async throws {
        let executor = FakeCLIExecutor()
        let batch = GitStatsRefBatch(branches: ["main"])
        let compute = WorktreeStatsStore.makeDefaultCompute(executor: executor, refBatch: batch)
        let args = ["rev-parse", "--is-shallow-repository", "--revs-only", "--end-of-options", "refs/remotes/origin/main"]
        let head = String(repeating: "a", count: 40)
        let base = String(repeating: "b", count: 40)
        func stub(_ args: [String], _ output: String) {
            executor.stub(command: "git", args: args, output: .init(stdout: output, stderr: "", exitCode: 0))
        }
        let failed = await compute("/worktree", "/repo", "main", "main")
        #expect(failed.stats == nil)
        stub(args, "true\n\(base)\n")
        stub(["-c", "core.quotePath=true", "--no-optional-locks", "status", "--porcelain=v2", "--branch", "--no-ahead-behind"], "# branch.oid \(head)\n")
        stub(["diff", "--shortstat", "--no-ext-diff", "--no-textconv", "\(base)...\(head)", "--"], "")
        let countArgs = ["rev-list", "--left-right", "--count", "\(head)...\(base)"]
        stub(countArgs, "0\t1")
        let first = await compute("/worktree", "/repo", "main", "main")
        #expect(first.stats?.behind == 1)
        stub(countArgs, "0\t2")
        let deepened = await compute("/worktree", "/repo", "main", "main")
        #expect(deepened.stats?.behind == 2)
        #expect(executor.invocations.filter { $0.args == args }.count == 2)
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
        invocations.append(Invocation(args: gitCommandArguments(args), timeout: timeout))
    }

    private func output(for arguments: [String]) -> CLIOutput {
        let args = gitCommandArguments(arguments)
        let stdout: String
        switch args.first {
        case "rev-parse":
            stdout = args.count == 2 ? "false\n" : "false\n" + String(repeating: String(repeating: "b", count: 40) + "\n", count: 2)
        case "for-each-ref":
            stdout = ["main", "feature", "other"].map { "refs/remotes/origin/\($0)\t" + String(repeating: "b", count: 40) }.joined(separator: "\n")
        case "-c": stdout = "# branch.oid " + String(repeating: "a", count: 40) + "\n# branch.head feature\n"
        case "rev-list": stdout = "0\n"
        default: stdout = ""
        }
        return CLIOutput(stdout: stdout, stderr: "", exitCode: 0)
    }
}
