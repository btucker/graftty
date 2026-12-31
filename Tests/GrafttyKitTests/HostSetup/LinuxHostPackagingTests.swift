import Foundation
import Testing
@testable import GrafttyKit

private struct PackagingScope: SuiteTrait, TestScoping {
    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        try await LinuxHostPackagingTests.$cache.withValue(.init()) { try await function() }
    }
}

@Suite(PackagingScope())
struct LinuxHostPackagingTests {
    @Test("@spec DIST-4.8: When a Linux zmx build restores compiled artifacts, the release scripts shall execute the unit tests again, retain format validation and ReleaseSafe compilation, and isolate cache entries by architecture and build inputs.")
    func warmCompilationCacheStillRunsTests() async throws {
        let result = try await #require(Self.cache).run("ZmxBuildTests")
        #expect(result.passed(["test_warm_cache_preserves_test_execution"]))
    }

    @Test("@spec DIST-4.7: If Linux zmx builds encounter a transient dependency download failure, then the release scripts shall retry at most three times, preserve exhausted failures, and stop immediately for compiler or test failures.")
    func transientDependencyDownloadsAreRetried() async throws {
        let result = try await #require(Self.cache).run("ZmxBuildTests")
        #expect(result.status == 0)
    }

    @Test("@spec DIST-4.10: When building Linux zmx, the release scripts shall run its complete test suite in the same ReleaseSafe mode as the shipped executable, retaining runtime safety checks for large-history tests.")
    func terminalTestsMatchShippedSafetyMode() async throws {
        let result = try await #require(Self.cache).run("ZmxBuildTests")
        #expect(result.passed(["test_tests_use_the_shipped_safety_mode"]))
    }

    // The class-wide specs include every named case below. Run each class
    // once and retain its individual results, so a missing or renamed method
    // still fails the corresponding spec and a failure keeps its traceback.
    @TaskLocal fileprivate static var cache: Cache?

    fileprivate actor Cache {
        private var results: [String: PackagingResults] = [:]

        func run(_ group: String) throws -> PackagingResults {
            if let result = results[group] { return result }
            let result = try packaging(group == "InstallerTests" ? [group, "LibraryTests"] : [group])
            results[group] = result
            return result
        }
    }

    fileprivate struct PackagingResults {
        let status: Int32
        let group: String
        let successes: Set<String>

        func passed(_ names: [String]) -> Bool {
            names.allSatisfy { successes.contains(group + "." + $0) }
        }
    }

    private static func packaging(_ classes: [String]) throws -> PackagingResults {
        let process = Process()
        let output = Pipe()
        process.standardOutput = output
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-c", """
            import json, multiprocessing, runpy, sys, unittest
            tests = runpy.run_path(sys.argv[1])
            cases = [case for name in sys.argv[2:]
                     for case in unittest.defaultTestLoader.loadTestsFromTestCase(tests[name])]
            class Results(unittest.TextTestResult):
                def __init__(self, *args, **kwargs):
                    super().__init__(*args, **kwargs)
                    self.successes = []
                def addSuccess(self, test):
                    super().addSuccess(test)
                    self.successes.append(".".join(test.id().split(".")[-2:]))
            def run(shard):
                result = unittest.TextTestRunner(resultclass=Results).run(unittest.TestSuite(cases[shard::4]))
                return result.wasSuccessful(), result.successes
            # Each case has its own temporary directory and mostly waits for
            # child processes, so four processes can share the cases.
            with multiprocessing.get_context("fork").Pool(4) as pool:
                shards = pool.map(run, range(4), chunksize=1)
            print(json.dumps([name for _, names in shards for name in names]))
            sys.exit(not all(passed for passed, _ in shards))
            """, Self.repository.appendingPathComponent("scripts/linux/test-packaging.py").path] + classes
        try process.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return try PackagingResults(status: process.terminationStatus, group: classes[0], successes: JSONDecoder().decode(Set<String>.self, from: bytes))
    }

    private static var repository: URL {
        var path = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { path.deleteLastPathComponent() }
        return path
    }

    @Test("@spec DIST-4.1: When a Linux runner archive is built, the release scripts shall include the runner, a graftty-host compatibility launcher, the CLI, pinned zmx, resources, shared runtime libraries, and a root installer for its architecture.",
          .enabled(if: ProcessInfo.processInfo.environment["GRAFTTY_LINUX_ARCHIVE"] != nil, "Requires a built Linux archive"))
    func archiveContainsPortableRuntime() throws {
        let archive = try #require(ProcessInfo.processInfo.environment["GRAFTTY_LINUX_ARCHIVE"])
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["tar", "-tzf", archive]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        let entries = String(decoding: bytes, as: UTF8.self).split(separator: "\n").map(String.init)
        #expect(entries.contains("./install.sh"))
        for suffix in ["/install.sh", "/bin/graftty", "/bin/graftty-runner", "/bin/graftty-host", "/bin/zmx", "/libexec/graftty-runner", "/libexec/graftty-cli", "/libexec/graftty", "/lib/libswiftCore.so", "/share/terminfo/78/xterm-ghostty"] {
            #expect(entries.contains { $0.hasSuffix(suffix) }, "Archive missing \(suffix)")
        }
    }

    @Test("@spec DIST-4.17: When the runner bootstrap script runs without a version, it shall install the latest published release for the host CPU after verifying its checksum, enable lingering, bind the runner to loopback, and print a one-time invite once the runner is online.")
    func bootstrapInstallsLatestAndPrintsInvite() throws {
        #expect(try runBootstrapTest("test_installs_latest_release_and_prints_invite") == 0)
    }

    @Test("@spec DIST-4.18: If the runner bootstrap script cannot verify a published archive, or the archive cannot issue invites, then it shall stop before changing lingering or installing, and name the cause.")
    func bootstrapRefusesUnverifiedArchives() throws {
        #expect(try runBootstrapTest("test_refuses_tampered_or_missing_archives_before_installing") == 0)
    }

    @Test("@spec DIST-4.19: If the runner bootstrap script cannot enable lingering for the user, then it shall stop before installing and print the administrator command that enables it.")
    func bootstrapNamesLingerCommand() throws {
        #expect(try runBootstrapTest("test_denied_linger_names_the_administrator_command") == 0)
    }

    @Test("@spec DIST-4.20: When the runner bootstrap script runs with --no-invite, it shall install the runner without issuing an invite and print the command that issues one, so unattended setup leaves no unused secret.")
    func bootstrapWithoutInvite() throws {
        #expect(try runBootstrapTest("test_no_invite_installs_without_issuing_one") == 0)
    }

    @Test("@spec DIST-4.21: If the runner bootstrap script runs as root, then it shall stop before downloading and name the command that runs it as the user who will own the runner.")
    func bootstrapRefusesRoot() throws {
        #expect(try runBootstrapTest("test_refuses_root") == 0)
    }

    @Test("@spec DIST-4.22: If the runner bootstrap script runs on a host where systemd is not the running init system, then it shall stop before downloading or changing lingering and name the Docker image alternative.")
    func bootstrapRefusesHostsWithoutSystemd() throws {
        #expect(try runBootstrapTest("test_refuses_hosts_not_running_systemd") == 0)
    }

    @Test("@spec DIST-4.23: If the runner does not come online before the invite timeout, then the runner bootstrap script shall stop within that timeout even when an invite request never returns, and print the last runner error with the command that issues an invite later.")
    func bootstrapBoundsTheInviteWait() throws {
        #expect(try runBootstrapTest("test_reports_the_runner_error_when_it_never_comes_online",
                                     "test_unresponsive_runner_cannot_outlast_the_invite_timeout") == 0)
    }

    @Test("@spec DIST-4.24: When a Linux installer unpacks a release, it shall reject absolute or parent paths, hardlinks, special files, setuid and setgid modes, and symlinks that resolve outside the unpack directory before running archive code.")
    func bootstrapValidatesArchiveEntries() throws {
        let bootstrap = try String(contentsOf: Self.repository.appendingPathComponent("scripts/linux/install-runner.sh"), encoding: .utf8)
        let remoteInstall = LinuxHostScripts.install(staging: "/staging", archiveURL: nil)
        func extractor(in script: String) throws -> Substring {
            let start = try #require(script.range(of: "<<'GRAFTTY_EXTRACT'"))
            let body = try #require(script[start.upperBound...].firstIndex(of: "\n"))
            let end = try #require(script.range(of: "\nGRAFTTY_EXTRACT\n", range: body..<script.endIndex))
            return script[body..<end.lowerBound]
        }
        #expect(try extractor(in: bootstrap) == extractor(in: remoteInstall))
        #expect(try runBootstrapTest("test_refuses_unsupported_entries_before_running_archive_code",
                                     "test_accepts_internal_relative_symlink") == 0)
    }

    private func runBootstrapTest(_ names: String...) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", Self.repository.appendingPathComponent("scripts/linux/test-install-runner.py").path]
            + names.map { "InstallRunnerTests." + $0 }
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    @Test("@spec DIST-4.15: When a Linux archive is installed over a graftty-host.service unit from before the runner rename, the installer shall move its options, drop-ins and autostart setting to graftty-runner.service and remove the legacy unit so only one service runs; if installation fails, the installer shall restore the legacy unit with its autostart and running state.")
    func legacyHostUnitIsMigrated() async throws {
        let result = try await #require(Self.cache).run("InstallerTests")
        #expect(result.passed([
            "test_maintenance_migrates_legacy_unit", "test_maintenance_migration_keeps_disabled_autostart",
            "test_no_start_migration_keeps_autostart", "test_no_start_migration_reports_a_running_legacy_service",
            "test_failed_migration_restores_legacy_unit", "test_maintenance_refuses_inactive_legacy_unit",
            "test_reinstall_over_legacy_unit_migrates_it", "test_migration_moves_legacy_dropins",
            "test_failed_migration_restores_legacy_dropins", "test_install_removes_a_legacy_unit_beside_the_runner",
            "test_failed_install_restores_both_units", "test_failed_install_restores_disabled_runner_autostart",
        ]))
    }

    @Test("@spec DIST-4.2: When a Linux archive is installed, the installer shall use the invoking user's directories and systemd service with explicit ports and KillMode=process so zmx sessions survive host restarts.")
    func installerBehavior() async throws {
        let result = try await #require(Self.cache).run("InstallerTests")
        #expect(result.status == 0)
    }

    @Test("@spec DIST-4.4: If an installed Linux host does not become ready on the requested SSH port, then the installer shall stop the replacement and restore the previously running host before reporting failure.")
    func failedStartupRestoresPriorService() async throws {
        let result = try await #require(Self.cache).run("InstallerTests")
        #expect(result.passed(["test_failed_readiness_stops_replacement_before_restoring_service"]))
    }

    @Test("@spec DIST-4.5: When a local Linux archive uses the shared SwiftPM build directory, the packaging script shall hold its lock until both executables and their resources have been copied into the archive staging directory.")
    func sharedBuildArtifactsRemainLockedUntilCopied() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", Self.repository.appendingPathComponent("scripts/linux/test-packaging.py").path,
                             "PackagingBuildTests"]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    @Test("@spec DIST-4.6: When Linux installers run concurrently for the same user, the installer shall serialize release and service changes through completion or rollback so a failed install cannot remove a successful replacement.")
    func concurrentInstallersDoNotUndoSuccessfulUpgrades() async throws {
        let result = try await #require(Self.cache).run("InstallerTests")
        #expect(result.passed(["test_concurrent_upgrade_cannot_roll_back_another_install"]))
    }

    @Test("@spec DIST-4.3: When CI or a release builds Linux artifacts, the workflows shall build and verify x86_64 and aarch64 archives on Ubuntu 24.04 before release upload.")
    func architectureWorkflowAndReleaseHandoff() throws {
        let workflow = try repositoryText(".github/workflows/linux.yml")
        let release = try repositoryText(".github/workflows/release.yml")
        #expect(workflow.contains("runner: ubuntu-24.04\n"))
        #expect(workflow.contains("runner: ubuntu-24.04-arm\n"))
        #expect(workflow.contains("scripts/linux/smoke-test.sh"))
        #expect(release.contains("needs: [release, linux-build]"))
        #expect(release.contains("linux-artifacts/*.tar.gz.sha256"))
    }

    @Test("@spec DIST-4.9: When the Linux smoke test installs Git inside the fresh container, the script shall run every apt-get command under a kill-backed timeout with apt retries and a per-connection timeout shorter than that bound, and shall print the apt output with the exit status on failure, so a mirror stall fails fast with a diagnostic instead of consuming the job timeout in silence.")
    func smokeTestBoundsAptStep() throws {
        let script = try repositoryText("scripts/linux/smoke-test.sh")
        let lines = script
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("#") }
        let aptCommands = lines.filter { $0.contains("apt-get ") }
        #expect(!aptCommands.isEmpty)
        for command in aptCommands {
            #expect(command.hasPrefix("apt_bounded apt-get "), "unbounded apt command: \(command)")
        }

        // Numeric relationships: a positive outer bound and a per-connection timeout below it.
        let outerText = try #require(try firstMatch(#"^apt_timeout=(\d+)$"#, in: script))
        let outer = try #require(Int(outerText))
        let perConnectionText = try #require(try firstMatch(#"Acquire::http::Timeout=(\d+)"#, in: script))
        let perConnection = try #require(Int(perConnectionText))
        #expect(outer > 0)
        #expect(perConnection > 0 && perConnection < outer)
        #expect(script.contains("Acquire::Retries="))

        // Execute the extracted helper with a recording `timeout` stub: a failing command must
        // stop the script with its own status, dump its log, and a passing one must continue.
        let scriptLines = script.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let helperStart = try #require(scriptLines.firstIndex { $0.hasPrefix("apt_timeout=") })
        let helperEnd = try #require(scriptLines[helperStart...].firstIndex { $0 == "}" })
        let helper = scriptLines[helperStart...helperEnd].joined(separator: "\n") + "\n"
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("smoke-apt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let logPath = scratch.appendingPathComponent("apt.log").path
        let argsPath = scratch.appendingPathComponent("timeout-args").path
        let program = """
        set -euo pipefail
        apt_log='\(logPath)'
        timeout() { printf '%s\\n' "$@" > '\(argsPath)'; shift 3; "$@"; }
        \(helper)
        apt_bounded sh -c 'echo boom; exit 100' || { echo "status=$?"; cp "$apt_log" "$apt_log.failed"; }
        apt_bounded true && echo continued
        """
        let run = try runBash(program)
        #expect(run.stdout.contains("status=100"), "failed apt step must propagate its status: \(run.stdout)")
        #expect(run.stdout.contains("continued"), "passing apt step must let the script continue: \(run.stdout)")
        #expect(run.stderr.contains("exit 100"), "diagnostic must name the exit status: \(run.stderr)")
        #expect(run.stderr.contains("boom"), "diagnostic must dump the apt log: \(run.stderr)")
        let log = try String(contentsOfFile: logPath + ".failed", encoding: .utf8)
        #expect(log.contains("boom"), "apt output must be captured in the log file")
        let timeoutArgs = try String(contentsOfFile: argsPath, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(timeoutArgs.count >= 4)
        #expect(timeoutArgs.first == "-k")
        #expect((Int(timeoutArgs.dropFirst().first ?? "") ?? 0) > 0, "kill grace must be positive")
        #expect(Int(timeoutArgs.dropFirst(2).first ?? "") == outer, "outer bound must be apt_timeout")
    }

    @Test("@spec DIST-4.16: If a Linux smoke test package download times out, then the script shall retry the download once and install from the cache only after a successful download.")
    func smokeTestRetriesOnlyTimedOutDownloads() throws {
        let script = try repositoryText("scripts/linux/smoke-test.sh")
        let steps = try #require(try firstMatch(#"^(apt_bounded apt-get [^\n]* update\n.*?)\nmkdir /tmp/fixture"#, in: script))
        for (firstDownload, secondDownload, install, expectedSteps, expectedStatus) in [
            (0, 0, 0, ["update", "download", "install"], 0),
            (124, 0, 0, ["update", "download", "download", "install"], 0),
            (124, 124, 0, ["update", "download", "download"], 124),
            (100, 0, 0, ["update", "download"], 100),
            (0, 0, 124, ["update", "download", "install"], 124),
        ] {
            let run = try runBash("""
            set -euo pipefail
            download_status=\(firstDownload)
            apt_bounded() {
                case " $* " in
                    *" update "*) echo update ;;
                    *" --download-only "*)
                        echo download
                        local status=$download_status
                        download_status=\(secondDownload)
                        return "$status" ;;
                    *" --no-download "*) echo install; return \(install) ;;
                    *) echo "unexpected apt invocation: $*" >&2; return 99 ;;
                esac
            }
            \(steps)
            """)
            #expect(run.stdout.split(separator: "\n").map(String.init) == expectedSteps)
            #expect(run.status == Int32(expectedStatus))
        }
    }

    private func firstMatch(_ pattern: String, in text: String, group: Int = 1) throws -> String? {
        let regex = try NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines, .dotMatchesLineSeparators])
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              let groupRange = Range(match.range(at: group), in: text) else { return nil }
        return String(text[groupRange])
    }

    private func runBash(_ program: String) throws -> (stdout: String, stderr: String, status: Int32) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", program]
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let stdout = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let stderr = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (stdout, stderr, process.terminationStatus)
    }

    private func repositoryText(_ relativePath: String) throws -> String {
        try String(contentsOf: Self.repository.appendingPathComponent(relativePath), encoding: .utf8)
    }
}
