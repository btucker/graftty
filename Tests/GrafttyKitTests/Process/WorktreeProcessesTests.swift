#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import GrafttyProtocol
import GrafttyTestSupport
import Testing
@testable import GrafttyKit

@Suite("Processes that would outlive a deleted worktree", .serialized)
struct WorktreeProcessesTests {
    @Test("""
    @spec GIT-4.35: When a worktree is deleted or its stale entry is dismissed, the host shall end every process under its terminals' shells, including those in process groups or sessions of their own, sending SIGKILL to any that outlast SIGTERM.
    """, .timeLimit(.minutes(1)))
    func endsProcessesInOtherSessionsAndThoseThatIgnoreSIGTERM() async throws {
        let dir = try makeTempDir(prefix: "graftty-processes")
        defer { try? FileManager.default.removeItem(at: dir) }
        // `set -m` gives each background job its own process group, as agents do.
        let shell = try start("""
        set -m
        sleep 300 & echo $! > group
        (trap '' TERM; echo ready > stubborn-ready; while :; do sleep 1; done) & echo $! > stubborn
        wait
        """, in: dir)
        defer { shell.terminate() }
        let group = try await pid(in: dir, "group")
        let stubborn = try await pid(in: dir, "stubborn")
        _ = try await contents(dir, "stubborn-ready")
        #expect(getpgid(group) != getpgid(shell.processIdentifier))

        let tree = WorktreeProcesses.tree(of: shell.processIdentifier)
        #expect(tree.map(\.pid).contains(group))
        #expect(tree.map(\.pid).contains(stubborn))
        // The state after `zmx kill`: the shell has gone and its jobs belong to launchd.
        kill(shell.processIdentifier, SIGKILL)
        await WorktreeProcesses.end(tree, grace: .milliseconds(300))

        #expect(await hasEnded(group))
        #expect(await hasEnded(stubborn))
    }

    #if os(macOS)
    /// The leak itself: without the cleanup, `zmx kill` leaves an agent's tool running.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func zmxKillLeavesAToolThatTheCleanupEnds(cleanup: Bool) async throws {
        let zmx = try #require(ZmxSurvivalIntegrationTests.vendoredZmx(), "Run scripts/deps prepare zmx")
        // Socket paths are limited to 104 bytes.
        let dir = URL(fileURLWithPath: "/tmp/zmx-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let launcher = ZmxLauncher(executable: zmx, zmxDir: dir)
        defer {
            launcher.kill(sessionName: "leak")
            try? FileManager.default.removeItem(at: dir)
        }
        let script = dir.appendingPathComponent("agent.sh")
        try "set -m; sleep 300 & echo $! > \(dir.path)/tool; wait\n".write(to: script, atomically: true, encoding: .utf8)
        var environment = launcher.subprocessEnv(from: ProcessInfo.processInfo.environment)
        environment["SHELL"] = "/bin/sh"
        _ = try await ZmxRunner.offload { [environment] in
            try ZmxRunner.captureAll(executable: zmx, args: ["run", "leak", "-d", "/bin/bash", script.path], env: environment, timeout: 10)
        }
        let tool = try await pid(in: dir, "tool")
        defer { kill(tool, SIGKILL) }

        if cleanup {
            await launcher.killEndingProcesses(sessionName: "leak")
            #expect(await hasEnded(tool))
        } else {
            launcher.kill(sessionName: "leak")
            // The daemon sends SIGKILL half a second after SIGHUP.
            try await Task.sleep(for: .seconds(1))
            #expect(try !launcher.listSessions().contains("leak"))
            #expect(kill(tool, 0) == 0)
        }
    }
    #endif

    /// A busy daemon misses the list's probe, which leaves out its shell's PID.
    @Test(.timeLimit(.minutes(1))) func looksAgainForAShellThatZmxCouldNotReport() async throws {
        let dir = try makeTempDir(prefix: "graftty-processes-busy")
        defer { try? FileManager.default.removeItem(at: dir) }
        let shell = try start("exec sleep 300", in: dir)
        defer { shell.terminate() }
        let launcher = try launcher(in: dir, list: """
        if [ -e asked ]; then printf 'name=busy\\tpid=\(shell.processIdentifier)\\n'; exit 0; fi
        touch asked
        printf 'name=busy\\terr=Timeout\\tstatus=unreachable\\n'
        """)

        await launcher.endingProcesses(sessionName: "busy") {}
        #expect(await hasEnded(shell.processIdentifier))
    }

    /// The worktree is already gone, so nothing would try again.
    @Test(.timeLimit(.minutes(1))) func endsProcessesEvenIfZmxFailsToKillTheSession() async throws {
        let dir = try makeTempDir(prefix: "graftty-processes-failed-kill")
        defer { try? FileManager.default.removeItem(at: dir) }
        let shell = try start("exec sleep 300", in: dir)
        defer { shell.terminate() }
        let launcher = try launcher(in: dir, list: "printf 'name=stuck\\tpid=\(shell.processIdentifier)\\n'")

        await #expect(throws: CocoaError.self) {
            try await launcher.endingProcesses(sessionName: "stuck") { throw CocoaError(.featureUnsupported) }
        }
        #expect(await hasEnded(shell.processIdentifier))
    }

    @Test func neverEndsGrafttyOrWhatItRunsUnder() async {
        let own = WorktreeProcesses.Identity(pid: getpid())!
        await WorktreeProcesses.end([own], grace: .zero)
        #expect(own.isRunning)
    }

    @Test func leavesAProcessThatReusedThePID() async throws {
        let dir = try makeTempDir(prefix: "graftty-processes-reuse")
        defer { try? FileManager.default.removeItem(at: dir) }
        let process = try start("exec sleep 300", in: dir)
        defer { process.terminate() }
        let current = try #require(WorktreeProcesses.Identity(pid: process.processIdentifier))
        await WorktreeProcesses.end([.init(pid: current.pid, startTime: current.startTime - 1)], grace: .zero)
        #expect(process.isRunning)
    }

    @Test("""
    @spec GIT-4.36: When a worktree is deleted, the host shall leave running the processes that detached from its terminals, except those the user chose to end, and shall end a chosen process only if it is still a detached process of that worktree.
    """, .timeLimit(.minutes(1)))
    func endsOnlyChosenDetachedProcessesOfTheWorktree() async throws {
        let dir = try makeTempDir(prefix: "graftty-processes-detached")
        let elsewhere = try makeTempDir(prefix: "graftty-processes-elsewhere")
        defer { for url in [dir, elsewhere] { try? FileManager.default.removeItem(at: url) } }
        let chosen = try await detach(in: dir, "chosen")
        let kept = try await detach(in: dir, "kept")
        let foreign = try await detach(in: elsewhere, "foreign")
        defer { for pid in [chosen, kept, foreign] { kill(pid, SIGKILL) } }

        let found = await WorktreeProcesses.detached(worktreePath: dir.path, sessionNames: [])
        #expect(Set(found.map(\.pid)) == [chosen, kept])
        let foreignProcess = DetachedProcess(pid: foreign, startTime: try #require(ProcessIdentityReader.startTimeMicroseconds(ofPID: foreign)), name: "sleep")

        let cleanup = await WorktreeProcesses.DetachedCleanup(
            worktreePath: dir.path, sessionNames: [], ending: found.filter { $0.pid == chosen } + [foreignProcess])
        try FileManager.default.removeItem(at: dir)
        let left = await cleanup.finish()

        #expect(left.map(\.pid) == [kept])
        #expect(await hasEnded(chosen))
        #expect(kill(kept, 0) == 0)
        #expect(kill(foreign, 0) == 0)
    }

    @Test func matchesASessionNameOrAPathInsideTheWorktree() {
        func matches(_ cwd: String?, _ environment: [String: String] = [:]) -> Bool {
            WorktreeProcesses.isFrom(["/r/.worktrees/a"], ["graftty-1"], cwd: cwd, environment: environment)
        }
        #expect(matches("/r/.worktrees/a"))
        #expect(matches("/r/.worktrees/a/web"))
        #expect(!matches("/r/.worktrees/ab"))
        #expect(!matches("/r"))
        #expect(matches("/tmp", ["ZMX_SESSION": "graftty-1"]))
        #expect(!matches(nil, ["ZMX_SESSION": "graftty-2"]))
    }

    @Test func namesTheScriptButNoOtherArgument() {
        func name(_ executable: String, _ arguments: String...) -> String {
            WorktreeProcesses.displayName(executable: executable, arguments: arguments)
        }
        #expect(name("/opt/node", "node", "--watch", "src/server.ts", "--token", "secret") == "node server.ts")
        #expect(name("/usr/bin/python3.13", "python3", "-m", "http.server") == "python3.13 http.server")
        #expect(name("/bin/zsh", "zsh", "-c", "PASSWORD=secret run") == "zsh")
        #expect(name("/opt/idb_companion", "idb_companion", "secret") == "idb_companion")
        // Combined options take code too, and `-s` reads the script from standard input.
        #expect(name("/bin/bash", "bash", "-euxc", "PASSWORD=secret run") == "bash")
        #expect(name("/bin/bash", "bash", "-s", "--", "--token", "secret") == "bash")
        #expect(name("/usr/bin/python3", "python3", "-Ic", "secret") == "python3")
        #expect(name("/opt/node", "node", "-pe", "secret") == "node")
        #expect(name("/opt/node", "node", "--eval=run()", "secret") == "node")
        #expect(name("/usr/bin/perl", "perl", "-E", "secret") == "perl")
        #expect(name("/usr/bin/python3", "python3", "-", "secret") == "python3")
        #expect(name("/usr/bin/java", "java", "-ea", "-jar", "lib/server.jar") == "java server.jar")
        // Linux marks the path of a program that an update replaced.
        #expect(name("/opt/node (deleted)", "node", "server.ts") == "node server.ts")
    }

    @Test func readsArgumentsAndEnvironment() throws {
        var bytes = withUnsafeBytes(of: Int32(2)) { Array($0) }
        bytes += Array("/bin/x\0\0\0x\0one\0A=1\0B=2=3\0\0junk=1\0".utf8)
        let parsed = try #require(ProcessArguments.parse(procArgs: bytes[...]))
        #expect(parsed == ProcessArguments(arguments: ["x", "one"], environment: ["A": "1", "B": "2=3"]))
        #expect(ProcessArguments.parse(procArgs: []) == nil)
        #expect(ProcessArguments.read(pid: getpid())?.arguments.isEmpty == false)
    }

    // MARK: - Helpers

    /// A stand-in for zmx that runs `list` in `dir`.
    private func launcher(in dir: URL, list: String) throws -> ZmxLauncher {
        let executable = dir.appendingPathComponent("zmx")
        try "#!/bin/sh\ncd '\(dir.path)'\n\(list)\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return ZmxLauncher(executable: executable, zmxDir: dir)
    }

    private func start(_ script: String, in dir: URL) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", script]
        process.currentDirectoryURL = dir
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    /// Starts a process whose parent exits at once.
    private func detach(in dir: URL, _ name: String) async throws -> pid_t {
        let parent = try start("set -m; sleep 300 & echo $! > \(name)", in: dir)
        let child = try await pid(in: dir, name)
        // Not `parent.isRunning`: on Linux it stays true until the child exits too.
        for _ in 0..<250 where ProcessAncestryReader.entry(forPID: child)?.parentPID == parent.processIdentifier {
            try await Task.sleep(for: .milliseconds(20))
        }
        return child
    }

    private func pid(in dir: URL, _ name: String) async throws -> pid_t {
        try #require(pid_t(try await contents(dir, name)))
    }

    private func contents(_ dir: URL, _ name: String) async throws -> String {
        for _ in 0..<250 {
            if let text = try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8), text.hasSuffix("\n") {
                return text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw CocoaError(.fileReadNoSuchFile)
    }

    private func hasEnded(_ pid: pid_t) async -> Bool {
        for _ in 0..<250 {
            if WorktreeProcesses.Identity(pid: pid) == nil { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }
}
