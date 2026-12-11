import Testing
import Foundation
@testable import GrafttyKit

@Suite("CLIRunner Tests")
struct CLIRunnerTests {
    let runner = CLIRunner()

    @Test("@spec CLI-1.5: When a CLI runner explicitly enables cancellation, the application shall terminate its subprocess and propagate cancellation instead of waiting for the command timeout.")
    func optInCancellationStopsAnAlreadyRunningCommand() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cli-cancel-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent("started")
        let runner = CLIRunner(terminatesOnCancellation: true)
        let task = Task {
            try await runner.run(command: "/bin/sh", args: ["-c", "printf ready > \"$1\"; exec sleep 30", "test", marker.path],
                                 at: root.path, timeout: .seconds(5))
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !FileManager.default.fileExists(atPath: marker.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        task.cancel()
        #expect(FileManager.default.fileExists(atPath: marker.path))
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    @Test func echoesStdout() async throws {
        let output = try await runner.run(command: "echo", args: ["hello"], at: NSTemporaryDirectory())
        #expect(output.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "hello")
        #expect(output.exitCode == 0)
    }

    @Test func capturesStderrAndExitCode() async throws {
        // `sh -c 'echo oops 1>&2; exit 3'` — capture, don't throw.
        let output = try await runner.capture(
            command: "sh",
            args: ["-c", "echo oops 1>&2; exit 3"],
            at: NSTemporaryDirectory(),
            timeout: .seconds(10)
        )
        #expect(output.stderr.contains("oops"))
        #expect(output.exitCode == 3)
    }

    @Test func runThrowsOnNonZeroExit() async throws {
        do {
            _ = try await runner.run(
                command: "sh",
                args: ["-c", "exit 5"],
                at: NSTemporaryDirectory()
            )
            Issue.record("should have thrown")
        } catch CLIError.nonZeroExit(_, let code, _) {
            #expect(code == 5)
        }
    }

    @Test func runWithExceededTimeoutTerminatesProcessPromptly() async throws {
        let directory = try SubprocessTestChild()
        defer { directory.finish() }
        let scheduler = ManualSubprocessScheduler()
        defer { scheduler.finish() }
        let runner = CLIRunner(scheduler: scheduler.scheduler)
        let run = Task {
            try await runner.run(command: "/bin/sh", args: directory.arguments(),
                                 at: directory.root.path, timeout: .milliseconds(500))
        }
        try #require(await directory.readyPID() != nil)
        let timeout = try #require(await scheduler.nextAction())
        #expect(timeout.seconds == 0.5)
        timeout.run()
        let result = try await subprocessResult(run)
        do {
            _ = try result.get()
            Issue.record("should have thrown timedOut")
        } catch CLIError.timedOut(let command, _) {
            #expect(command == "/bin/sh")
        }
    }

    @Test("@spec CLI-1.3: If a stopped subprocess, timed out or cancelled, is still running when its kill grace (two seconds by default) elapses after SIGTERM, then the application shall send SIGKILL so the caller is released instead of waiting for a child that ignores SIGTERM.")
    func timeoutEscalatesToKillForChildIgnoringTerminate() async throws {
        let child = try SubprocessTestChild()
        defer { child.finish() }
        let scheduler = ManualSubprocessScheduler()
        defer { scheduler.finish() }
        var launch = SubprocessLaunch(
            executable: "/bin/sh", arguments: child.arguments(ignoreTerminate: true),
            directory: child.root.path, timeout: .seconds(30), timeoutLabel: "sh"
        )
        launch.scheduler = scheduler.scheduler
        let run = Task { try await Subprocess.run(launch) }
        try #require(await child.readyPID() != nil)

        let timeout = try #require(await scheduler.nextAction())
        #expect(timeout.seconds == 30)
        timeout.run() // SIGTERM, which the child ignores
        let escalation = try #require(scheduler.pendingAction(), "no SIGKILL was scheduled after SIGTERM")
        #expect(escalation.seconds == 2)
        escalation.run()

        let result = try await subprocessResult(run)
        do {
            _ = try result.get()
            Issue.record("should have thrown timedOut")
        } catch CLIError.timedOut(let cmd, _) {
            #expect(cmd == "sh")
        }
    }

    @Test func runWithGenerousTimeoutReturnsNormally() async throws {
        // A timeout that the command finishes well within must not
        // interfere with the normal success path.
        let output = try await runner.run(
            command: "echo",
            args: ["hi"],
            at: NSTemporaryDirectory(),
            timeout: .seconds(10)
        )
        #expect(output.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "hi")
        #expect(output.exitCode == 0)
    }

    @Test("""
    @spec CLI-1.2: When a timeout-enabled subprocess exits before its deadline, the application shall allow its Process and pipe descriptors to be released immediately rather than retain them in the delayed timeout work item until the original deadline.
    """)
    func delayedTimeoutWorkItemDoesNotRetainCompletedProcess() {
        weak var weakProcess: SpawnedSubprocess?
        weak var weakTermination: SubprocessTermination?

        do {
            // A 60-second timer stays queued long after this scope ends;
            // neither the process nor its termination state may ride on it.
            let process = SpawnedSubprocess()
            let termination = SubprocessTermination(process: process)
            termination.armTimeout(after: 60)
            weakProcess = process
            weakTermination = termination
        }

        #expect(weakProcess == nil)
        #expect(weakTermination == nil)
    }

    @Test("@spec CLI-1.11: When CLIRunner cannot find the requested command, the application shall report a typed command-not-found error on macOS and Linux.",
          arguments: ["", " with spaces", "'s café"])
    func notFoundForMissingCommand(suffix: String) async throws {
        let command = "graftty-missing-\(UUID().uuidString)" + suffix
        await #expect(throws: CLIError.notFound(command: command)) {
            try await runner.run(command: command, args: [], at: NSTemporaryDirectory())
        }
        await #expect(throws: CLIError.notFound(command: command)) {
            try await runner.capture(command: command, args: [], at: NSTemporaryDirectory())
        }
    }

    @Test("@spec CLI-1.12: When a command runs and exits 127, the application shall preserve its exit status and stderr.",
          arguments: ["", "env: another-command: No such file or directory\n",
                      "/usr/bin/env: 'another-command': No such file or directory\n",
                      "/usr/bin/env: '/bin/sh': No such file or directory\n"])
    func runningCommandCanExit127(stderr: String) async throws {
        let command = "/bin/sh"
        let args = ["-c", "printf '%s' \"$1\" >&2; exit 127", "test", stderr]

        let output = try await runner.capture(command: command, args: args, at: NSTemporaryDirectory())
        #expect(output.exitCode == 127)
        #expect(output.stderr == stderr)
        await #expect(throws: CLIError.nonZeroExit(command: command, exitCode: 127, stderr: stderr)) {
            try await runner.run(command: command, args: args, at: NSTemporaryDirectory())
        }
    }

    /// @spec CLI-1.1: When a subprocess pipe's read fd is closed out from
    /// under the in-flight readability handler during process/pipe teardown,
    /// the application shall treat the read as EOF rather than crash.
    /// `FileHandle` reads raise an *uncatchable*
    /// `NSFileHandleOperationException` ("Bad file descriptor") on a closed fd,
    /// SIGABRT-ing the whole process; the drain's raw `read` reports EBADF,
    /// which it returns as `nil`.
    @Test func drainChunkReturnsNilOnClosedFDInsteadOfCrashing() throws {
        // A descriptor torn down under the handler reads as EOF. -1 stands in
        // for it: a just-closed number could be reused by a parallel test.
        #expect(Subprocess.drainChunk(fd: -1) == nil)
    }

    @Test func drainChunkReturnsBytesThenNilAtEOF() throws {
        let pipe = Pipe()
        pipe.fileHandleForWriting.write(Data("hello".utf8))
        try pipe.fileHandleForWriting.close() // signal EOF after the payload
        let reader = pipe.fileHandleForReading

        let first = Subprocess.drainChunk(fd: reader.fileDescriptor)
        #expect(first.map { String(decoding: $0, as: UTF8.self) } == "hello")
        // Write end closed + payload consumed → next drain is EOF (nil).
        #expect(Subprocess.drainChunk(fd: reader.fileDescriptor) == nil)
    }

    @Test func pathEnrichmentIncludesHomebrewLocalAndBun() {
        let env = CLIRunner.enrichedEnvironment(base: ["PATH": "/usr/bin"])
        let path = env["PATH"] ?? ""
        let parts = path.split(separator: ":").map(String.init)
        #expect(parts.contains("/opt/homebrew/bin"))
        #expect(parts.contains("/usr/local/bin"))
        #expect(parts.contains("\(NSHomeDirectory())/.local/bin"))
        #expect(parts.contains("\(NSHomeDirectory())/.bun/bin"))
        #expect(parts.contains("/usr/bin"))
        // Homebrew should come before /usr/bin so brewed git beats Xcode's.
        let homebrewIdx = parts.firstIndex(of: "/opt/homebrew/bin") ?? Int.max
        let usrBinIdx = parts.firstIndex(of: "/usr/bin") ?? -1
        #expect(homebrewIdx < usrBinIdx)
    }

    @Test func explicitChildEnvironmentDoesNotChangeCachedDefaults() async throws {
        var launch = SubprocessLaunch(executable: "/usr/bin/printenv", arguments: ["LC_ALL"], timeoutLabel: "printenv")
        launch.environment = ["LC_ALL": "POSIX"]
        let custom = try await Subprocess.run(launch)
        #expect(String(decoding: custom.stdout, as: UTF8.self) == "POSIX\n")
        launch.environment = nil
        let standard = try await Subprocess.run(launch)
        #expect(String(decoding: standard.stdout, as: UTF8.self) == "C\n")
    }

    @Test func pathEnrichmentDoesNotDuplicate() {
        let env = CLIRunner.enrichedEnvironment(base: [
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin"
        ])
        let path = env["PATH"] ?? ""
        let parts = path.split(separator: ":").map(String.init)
        #expect(parts.filter { $0 == "/opt/homebrew/bin" }.count == 1)
        #expect(parts.filter { $0 == "/usr/local/bin" }.count == 1)
    }

    // All external tool output that we parse (git diff --shortstat,
    // gh pr checks, zmx list, etc.) has English word markers baked in
    // at call sites ("insertion", "deletion", "pass"). On a user with
    // `LANG=de_DE.UTF-8` (or any non-English locale) those tools may
    // emit localized messages that our parsers won't match. Force
    // LC_ALL=C on every invocation so output stays English regardless
    // of the user's shell settings.

    @Test func enrichedEnvironmentForcesCLocaleEvenWhenBaseIsLocalized() {
        let env = CLIRunner.enrichedEnvironment(base: [
            "PATH": "/usr/bin",
            "LANG": "de_DE.UTF-8",
            "LC_MESSAGES": "fr_FR.UTF-8",
            "LC_ALL": "ja_JP.UTF-8",
        ])
        #expect(env["LC_ALL"] == "C")
    }

    @Test func enrichedEnvironmentAddsCLocaleWhenUnset() {
        let env = CLIRunner.enrichedEnvironment(base: ["PATH": "/usr/bin"])
        #expect(env["LC_ALL"] == "C")
    }

    /// Regression guard for the pipe buffer deadlock: if we read stdout only
    /// after the process exits, a child that writes more than the pipe
    /// capacity (~16–64 KB on macOS) blocks on write and never terminates.
    /// Emits exactly 262144 bytes ("1\n" × 131072) and asserts the full
    /// payload comes through. Without `readabilityHandler` draining, this
    /// test hangs forever.
    @Test func largeStdoutDoesNotDeadlock() async throws {
        let lineCount = 131072 // 131072 × 2 bytes = 262144 bytes (256 KiB)
        let output = try await runner.run(
            command: "sh",
            args: ["-c", "yes 1 | head -n \(lineCount)"],
            at: NSTemporaryDirectory()
        )
        #expect(output.exitCode == 0)
        #expect(output.stdout.utf8.count == lineCount * 2)
        // Spot-check content integrity: all lines should be "1".
        let lines = output.stdout.split(separator: "\n", omittingEmptySubsequences: false)
        // split produces lineCount + 1 elements because of the trailing newline.
        #expect(lines.count == lineCount + 1)
        #expect(lines.first == "1")
        #expect(lines[lineCount - 1] == "1")
    }

    @Test("Caches resolved executable path and invalidates on ENOENT")
    func cachesResolvedExecutablePathAndInvalidatesOnENOENT() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cli-cache-\(UUID().uuidString)")
        let dir1 = root.appendingPathComponent("dir1")
        let dir2 = root.appendingPathComponent("dir2")
        try FileManager.default.createDirectory(at: dir1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir2, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let tool1 = dir1.appendingPathComponent("mytool")
        let tool2 = dir2.appendingPathComponent("mytool")
        try Self.writeExecutable(at: tool1, body: "#!/bin/sh\nprintf 'from-dir1'\n")
        try Self.writeExecutable(at: tool2, body: "#!/bin/sh\nprintf 'from-dir2'\n")

        let resolver = ExecutablePathResolver(path: "\(dir1.path):\(dir2.path)")
        let runner = CLIRunner(resolver: resolver)

        let first = try await runner.run(command: "mytool", args: [], at: root.path)
        #expect(first.stdout == "from-dir1")
        #expect(resolver.cachedPath(for: "mytool") == tool1.path)

        // Remove the cached binary; runner must invalidate cache, re-resolve to dir2, and succeed.
        try FileManager.default.removeItem(at: tool1)
        let second = try await runner.run(command: "mytool", args: [], at: root.path)
        #expect(second.stdout == "from-dir2")
        #expect(resolver.cachedPath(for: "mytool") == tool2.path)

        // Remove the fallback binary too; runner must invalidate cache and throw .notFound.
        try FileManager.default.removeItem(at: tool2)
        await #expect(throws: CLIError.notFound(command: "mytool")) {
            _ = try await runner.run(command: "mytool", args: [], at: root.path)
        }
        #expect(resolver.cachedPath(for: "mytool") == nil)
    }

    @Test("Does not negatively cache missing commands")
    func doesNotNegativelyCacheMissingCommands() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cli-negcache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let resolver = ExecutablePathResolver(path: root.path)
        let runner = CLIRunner(resolver: resolver)

        await #expect(throws: CLIError.notFound(command: "late-tool")) {
            _ = try await runner.run(command: "late-tool", args: [], at: root.path)
        }

        try Self.writeExecutable(at: root.appendingPathComponent("late-tool"), body: "#!/bin/sh\nprintf 'appeared'\n")
        let output = try await runner.run(command: "late-tool", args: [], at: root.path)
        #expect(output.stdout == "appeared")
    }

    @Test("Skips directories and non-executable files when resolving PATH")
    func skipsDirectoriesAndNonExecutableFilesOnPath() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cli-pathskip-\(UUID().uuidString)")
        let dir1 = root.appendingPathComponent("dir1")
        let dir2 = root.appendingPathComponent("dir2")
        let dir3 = root.appendingPathComponent("dir3")
        try FileManager.default.createDirectory(at: dir1.appendingPathComponent("tool"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir2, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir3, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let nonExec = dir2.appendingPathComponent("tool")
        try Data("#!/bin/sh\nprintf 'bad'\n".utf8).write(to: nonExec)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: nonExec.path)

        let good = dir3.appendingPathComponent("tool")
        try Self.writeExecutable(at: good, body: "#!/bin/sh\nprintf 'good'\n")

        let resolver = ExecutablePathResolver(path: "\(dir1.path):\(dir2.path):\(dir3.path)")
        let runner = CLIRunner(resolver: resolver)

        let output = try await runner.run(command: "tool", args: [], at: root.path)
        #expect(output.stdout == "good")
        #expect(resolver.cachedPath(for: "tool") == good.path)
    }

    @Test("Missing working directory throws launchFailed without evicting valid executable cache")
    func missingWorkingDirectoryThrowsLaunchFailedWithoutEvictingCache() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cli-badcwd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let tool = root.appendingPathComponent("oktool")
        try Self.writeExecutable(at: tool, body: "#!/bin/sh\nprintf 'ok'\n")

        let resolver = ExecutablePathResolver(path: root.path)
        let runner = CLIRunner(resolver: resolver)
        _ = try await runner.run(command: "oktool", args: [], at: root.path)
        #expect(resolver.cachedPath(for: "oktool") == tool.path)

        do {
            _ = try await runner.run(command: "oktool", args: [], at: root.appendingPathComponent("missing-dir").path)
            Issue.record("expected launchFailed")
        } catch CLIError.launchFailed(let command, _) {
            #expect(command == "oktool")
        }
        #expect(resolver.cachedPath(for: "oktool") == tool.path)
    }

    @Test("Handles empty, missing absolute, and relative command paths")
    func handlesEmptyAbsoluteAndRelativeCommandPaths() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cli-paths-\(UUID().uuidString)")
        let sub = root.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Self.writeExecutable(at: sub.appendingPathComponent("reltool"), body: "#!/bin/sh\nprintf 'rel-ok'\n")

        await #expect(throws: CLIError.notFound(command: "")) {
            _ = try await runner.run(command: "", args: [], at: root.path)
        }
        let missingAbs = "/nonexistent-graftty-\(UUID().uuidString)"
        await #expect(throws: CLIError.notFound(command: missingAbs)) {
            _ = try await runner.run(command: missingAbs, args: [], at: root.path)
        }
        let relative = try await runner.run(command: "./sub/reltool", args: [], at: root.path)
        #expect(relative.stdout == "rel-ok")
    }

    @Test("Invalidates cached executable when chmod -x causes EACCES")
    func invalidatesCachedExecutableOnEACCES() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cli-eacces-\(UUID().uuidString)")
        let dir1 = root.appendingPathComponent("dir1")
        let dir2 = root.appendingPathComponent("dir2")
        try FileManager.default.createDirectory(at: dir1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir2, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let tool1 = dir1.appendingPathComponent("mytool")
        let tool2 = dir2.appendingPathComponent("mytool")
        try Self.writeExecutable(at: tool1, body: "#!/bin/sh\nprintf 'v1'\n")
        try Self.writeExecutable(at: tool2, body: "#!/bin/sh\nprintf 'v2'\n")

        let resolver = ExecutablePathResolver(path: "\(dir1.path):\(dir2.path)")
        let runner = CLIRunner(resolver: resolver)
        #expect(try await runner.run(command: "mytool", args: [], at: root.path).stdout == "v1")

        // Remove +x from cached tool1; runner must evict and fall back to tool2.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: tool1.path)
        #expect(try await runner.run(command: "mytool", args: [], at: root.path).stdout == "v2")
        #expect(resolver.cachedPath(for: "mytool") == tool2.path)
    }

    @Test("Executes shebang-less scripts via /bin/sh fallback matching execvp")
    func executesShebanglessScriptsViaShFallback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cli-enoexec-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let script = root.appendingPathComponent("noshebang")
        try Self.writeExecutable(at: script, body: "printf 'hi-%s' \"$1\"\n")

        let resolver = ExecutablePathResolver(path: root.path)
        let runner = CLIRunner(resolver: resolver)
        let output = try await runner.run(command: "noshebang", args: ["world"], at: root.path)
        #expect(output.stdout == "hi-world")
    }

    @Test("Resolves relative PATH entries per working directory without poisoning global cache")
    func resolvesRelativePathEntriesPerWorkingDirectory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cli-relpath-\(UUID().uuidString)")
        let dirA = root.appendingPathComponent("a")
        let dirB = root.appendingPathComponent("b")
        try FileManager.default.createDirectory(at: dirA.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB.appendingPathComponent("bin"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Self.writeExecutable(at: dirA.appendingPathComponent("bin/localtool"), body: "#!/bin/sh\nprintf 'from-a'\n")
        try Self.writeExecutable(at: dirB.appendingPathComponent("bin/localtool"), body: "#!/bin/sh\nprintf 'from-b'\n")

        let resolver = ExecutablePathResolver(path: "bin:/usr/bin")
        let runner = CLIRunner(resolver: resolver)
        #expect(try await runner.run(command: "localtool", args: [], at: dirA.path).stdout == "from-a")
        #expect(try await runner.run(command: "localtool", args: [], at: dirB.path).stdout == "from-b")
        #expect(resolver.cachedPath(for: "localtool") == nil)
    }

    @Test("Preserves symlink traversal for relative commands containing parent segments")
    func preservesSymlinkTraversalForRelativeParentCommands() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cli-symlink-\(UUID().uuidString)")
        let realParent = root.appendingPathComponent("real")
        let realChild = realParent.appendingPathComponent("child")
        let link = root.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: realChild, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: realChild)
        defer { try? FileManager.default.removeItem(at: root) }

        try Self.writeExecutable(at: realParent.appendingPathComponent("sibling"), body: "#!/bin/sh\nprintf 'via-symlink'\n")
        let output = try await runner.run(command: "../sibling", args: [], at: link.path)
        #expect(output.stdout == "via-symlink")
    }

    private static func writeExecutable(at url: URL, body: String) throws {
        try Data(body.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
}
