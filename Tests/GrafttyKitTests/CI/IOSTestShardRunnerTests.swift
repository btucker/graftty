import Foundation
import Testing

@Suite("@spec TECH-6.1: If an iOS CI test shard loses access to its selected simulator or `xcodebuild` produces no output before its five-minute startup deadline, then the workflow shall create and boot a replacement simulator and retry `xcodebuild` exactly once. The workflow shall not retry ordinary build or test failures.")
struct IOSTestShardRunnerTests {
    @Test("@spec TECH-6.4: When an iOS CI runner executes multiple test batches, the workflow shall preserve separate test processes and result bundles, reuse its simulator, execute later batches after a test failure, and retain the failure status.")
    func preservesProcessBoundariesAndFailuresAcrossBatches() throws {
        // Unit tests and the three integration groups share one simulator.
        for firstExit in [Int32(0), 65] {
            let result = try runFixture(firstExitCode: firstExit, removeSimulator: false,
                testArguments: "-skip-testing:IntegrationTests\n-only-testing:FirstTests\n-only-testing:SecondTests\n-only-testing:ThirdTests")
            #expect(result.exitCode == firstExit)
            #expect(result.xcodebuildAttempts == 4)
            #expect(result.simulatorsCreated == 1)
            #expect(result.simulatorsRemaining == 0)
            #expect(result.resultBundles == (1...4).map { "batch-\($0)-attempt-1.xcresult" })
        }
    }

    @Test("@spec TECH-6.8: When an iOS CI shard runs in a results directory containing earlier bundles, the workflow shall use distinct result paths for the new invocation, execute every selected batch, and preserve the earlier evidence.")
    func preservesEarlierResultsWithoutBlockingNewBatches() throws {
        let result = try runFixture(
            firstExitCode: 0,
            removeSimulator: false,
            existingResults: true,
            testArguments: "-skip-testing:IntegrationTests\n-only-testing:FirstTests\n-only-testing:SecondTests\n-only-testing:ThirdTests"
        )

        #expect(result.exitCode == 0)
        #expect(result.xcodebuildAttempts == 4)
        #expect(result.resultBundles == (1...4).map { "batch-\($0)-attempt-1.xcresult" })
        #expect(result.earlierEvidence == "earlier test results")
    }

    @Test("@spec TECH-6.2: While an iOS CI shard discovers its simulator destination, the workflow shall allow 60 seconds for discovery on both the first attempt and its bounded recovery attempt.")
    func allowsColdDestinationDiscovery() throws {
        for retry in [false, true] {
            let result = try runFixture(firstExitCode: retry ? 70 : 0, removeSimulator: retry,
                                        minimumDestinationTimeout: 60)
            #expect(result.exitCode == 0)
            #expect(result.xcodebuildAttempts == (retry ? 2 : 1))
            #expect(result.simulatorsRemaining == 0)
        }
    }

    @Test("@spec TECH-6.9: When CI creates an iOS test simulator, the workflow shall choose the newest available runtime supporting its device type within the selected SDK's major and minor version ceiling.")
    func retriesMissingSimulatorOnce() throws {
        let result = try runFixture(firstExitCode: 70, removeSimulator: true)

        #expect(result.exitCode == 0)
        #expect(result.xcodebuildAttempts == 2)
        #expect(result.simulatorsCreated == 2)
        #expect(result.simulatorsRemaining == 0)
    }

    @Test("recreates a simulator that remains listed but becomes unavailable")
    func retriesUnavailableSimulatorOnce() throws {
        let result = try runFixture(
            firstExitCode: 70,
            removeSimulator: false,
            markSimulatorUnavailable: true
        )

        #expect(result.exitCode == 0)
        #expect(result.xcodebuildAttempts == 2)
        #expect(result.simulatorsCreated == 2)
        #expect(result.simulatorsRemaining == 0)
    }

    @Test("recreates a simulator xcodebuild cannot resolve even while simctl lists it as available")
    func retriesUnresolvableSimulatorOnce() throws {
        let result = try runFixture(
            firstExitCode: 70,
            removeSimulator: false,
            reportDestinationResolutionFailure: true
        )

        #expect(result.exitCode == 0)
        #expect(result.xcodebuildAttempts == 2)
        #expect(result.simulatorsCreated == 2)
        #expect(result.simulatorsRemaining == 0)
    }

    @Test("does not retry an ordinary exit 70 while the selected simulator remains available")
    func preservesOrdinaryExit70() throws {
        let result = try runFixture(
            firstExitCode: 70,
            removeSimulator: false,
            availableTrailingLines: 20_000
        )

        #expect(result.exitCode == 70)
        #expect(result.xcodebuildAttempts == 1)
        #expect(result.simulatorsCreated == 1)
        #expect(result.simulatorsRemaining == 0)
    }

    @Test("does not retry an ordinary xcodebuild failure")
    func preservesOrdinaryFailure() throws {
        let result = try runFixture(firstExitCode: 65, removeSimulator: false)

        #expect(result.exitCode == 65)
        #expect(result.xcodebuildAttempts == 1)
        #expect(result.simulatorsCreated == 1)
        #expect(result.simulatorsRemaining == 0)
    }

    @Test("limits missing-simulator recovery to one retry")
    func retriesOnlyOnce() throws {
        let result = try runFixture(
            firstExitCode: 70,
            removeSimulator: true,
            secondExitCode: 70
        )

        #expect(result.exitCode == 70)
        #expect(result.xcodebuildAttempts == 2)
        #expect(result.simulatorsCreated == 2)
        #expect(result.simulatorsRemaining == 0)
    }

    @Test("recovers once from a silent xcodebuild startup", arguments: [false, true])
    func retriesSilentStartup(retryAlsoStalls: Bool) throws {
        let result = try runFixture(firstExitCode: 0, removeSimulator: false,
            silentAttempts: retryAlsoStalls ? 2 : 1)

        #expect(result.exitCode == (retryAlsoStalls ? 124 : 0))
        #expect(result.xcodebuildAttempts == 2)
        #expect(result.simulatorsCreated == 2)
        #expect(result.simulatorsRemaining == 0)
        #expect(result.resultBundles == ["batch-1-attempt-1.xcresult", "batch-1-attempt-2.xcresult"])
    }

    @Test("@spec TECH-6.14: If xcodebuild prints its launch banner but no tests start within ten more minutes, the iOS runner shall retry once on a fresh simulator and shall never apply that deadline to running tests.")
    func retriesStalledLaunchAfterBanner() throws {
        let result = try runFixture(firstExitCode: 0, removeSimulator: false,
            launchOutput: "Command line invocation:\nWriting result bundle at path:\n")
        #expect(result.exitCode == 0)
        #expect(result.xcodebuildAttempts == 2)
        #expect(result.simulatorsCreated == 2)
        #expect(result.simulatorsRemaining == 0)
    }

    @Test("Preserves a slow failure after tests start or Xcode reports an error",
          arguments: ["Test Suite 'Selected tests' started at", "◇ Test run started.", "xcodebuild: error: invalid bundle"])
    func preservesSlowFailures(marker: String) throws {
        let result = try runFixture(firstExitCode: 65, removeSimulator: false,
            launchOutput: "Writing result bundle at path:\n\(marker)\n")
        #expect(result.exitCode == 65)
        #expect(result.xcodebuildAttempts == 1)
    }

    @Test("@spec TECH-6.12: If simulator shutdown or deletion stalls during iOS CI cleanup, the runner shall bound each operation, attempt deletion even after a shutdown timeout, and preserve the test result.",
          arguments: ["shutdown", "delete"])
    func limitsStalledSimulatorCleanup(operation: String) throws {
        let status: Int32 = operation == "shutdown" ? 0 : 65
        let result = try runFixture(firstExitCode: status, removeSimulator: false, startDelay: 1.5, stalledCleanup: operation)
        #expect(result.exitCode == status)
        #expect(result.xcodebuildAttempts == 1)
        #expect(result.cleanupTimedOut)
        #expect(result.simulatorsRemaining == (operation == "shutdown" ? 0 : 1))
    }

    @Test("@spec TECH-6.13: When an iOS test batch runs or retries, the runner shall stream its console output to a separate log beside each result bundle so that interrupted runs retain diagnostics.")
    func retainsOutputForEachAttempt() throws {
        let result = try runFixture(firstExitCode: 70, removeSimulator: true)
        #expect(result.attemptLogs == ["attempt 1\n", "attempt 2\n"])
    }

    @Test("does not take a slow start of xcodebuild for a stall", arguments: [0, 1])
    func allowsSlowStarts(silentAttempts: Int) throws {
        let result = try runFixture(firstExitCode: 70, removeSimulator: true, silentAttempts: silentAttempts, startDelay: 1.5)
        #expect(result.exitCode == 0)
        #expect(result.resultBundles == ["batch-1-attempt-1.xcresult", "batch-1-attempt-2.xcresult"])
        #expect(result.attemptLogs.last == "attempt 2\n")
    }

    private func runFixture(
        firstExitCode: Int32,
        removeSimulator: Bool,
        markSimulatorUnavailable: Bool = false,
        reportDestinationResolutionFailure: Bool = false,
        availableTrailingLines: Int = 0,
        minimumDestinationTimeout: Int = 0,
        secondExitCode: Int32 = 0,
        silentAttempts: Int = 0,
        startDelay: Double = 0,
        launchOutput: String = "",
        stalledCleanup: String = "",
        existingResults: Bool = false,
        testArguments: String = "-only-testing:FixtureTests"
    ) throws -> FixtureResult {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("graftty-ios-shard-runner-\(UUID().uuidString)")
        let fakeBin = root.appendingPathComponent("bin")
        let state = root.appendingPathComponent("state")
        let products = root.appendingPathComponent(".derivedData/Build/Products")
        try fileManager.createDirectory(at: fakeBin, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: state, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: products, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: root) }

        let earlierBundle = root.appendingPathComponent(".ci-results/ios/batch-3-attempt-1.xcresult")
        let earlierEvidence = earlierBundle.appendingPathComponent("evidence.txt")
        if existingResults {
            try fileManager.createDirectory(at: earlierBundle, withIntermediateDirectories: true)
            try "earlier test results".write(to: earlierEvidence, atomically: true, encoding: .utf8)
        }

        try Data().write(to: products.appendingPathComponent("Fixture.xctestrun"))
        try "sim-1\n".write(
            to: state.appendingPathComponent("current"),
            atomically: true,
            encoding: .utf8
        )
        try "1\n".write(
            to: state.appendingPathComponent("create-count"),
            atomically: true,
            encoding: .utf8
        )
        try Data().write(to: state.appendingPathComponent("device-sim-1"))

        try writeExecutable(
            to: fakeBin.appendingPathComponent("xcrun"),
            contents: Self.fakeXcrun
        )
        try writeExecutable(
            to: fakeBin.appendingPathComponent("xcodebuild"),
            contents: Self.fakeXcodebuild
        )
        try writeExecutable(
            to: fakeBin.appendingPathComponent("python3"),
            contents: Self.fakePython
        )

        let process = Process()
        process.executableURL = Self.scriptURL
        process.currentDirectoryURL = root
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "\(fakeBin.path):\(environment["PATH"] ?? "")"
        environment["FAKE_STATE"] = state.path
        environment["FAKE_FIRST_EXIT"] = String(firstExitCode)
        environment["FAKE_SECOND_EXIT"] = String(secondExitCode)
        environment["FAKE_REMOVE_SIMULATOR"] = removeSimulator ? "1" : "0"
        environment["FAKE_MARK_SIMULATOR_UNAVAILABLE"] = markSimulatorUnavailable ? "1" : "0"
        environment["FAKE_REPORT_DESTINATION_RESOLUTION_FAILURE"] =
            reportDestinationResolutionFailure ? "1" : "0"
        environment["FAKE_AVAILABLE_TRAILING_LINES"] = String(availableTrailingLines)
        environment["FAKE_MINIMUM_DESTINATION_TIMEOUT"] = String(minimumDestinationTimeout)
        environment["FAKE_SILENT_ATTEMPTS"] = String(silentAttempts)
        environment["FAKE_START_DELAY"] = String(startDelay)
        environment["FAKE_LAUNCH_OUTPUT"] = launchOutput
        environment["FAKE_STALLED_CLEANUP"] = stalledCleanup
        if !stalledCleanup.isEmpty {
            // The deadline also covers the operation that does not stall, which can start slowly.
            environment["IOS_SIMCTL_CLEANUP_TIMEOUT_SECONDS"] = "10"
        }
        environment["GITHUB_ENV"] = root.appendingPathComponent("github-env").path
        environment["SHARD_NAME"] = "fixture"
        environment["SIMULATOR_UDID"] = "sim-1"
        environment["TEST_ARGUMENTS"] = testArguments
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output

        try process.run()
        let log = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()

        let recordedBundles = state.appendingPathComponent("result-bundles")
        try #require(fileManager.fileExists(atPath: recordedBundles.path), "The runner never started xcodebuild:\n\(log)")
        let bundles = try String(contentsOf: recordedBundles, encoding: .utf8)
            .split(separator: "\n").map { root.appendingPathComponent(String($0)) }
        return FixtureResult(
            exitCode: process.terminationStatus,
            cleanupTimedOut: log.contains("simctl \(stalledCleanup) timed out"),
            xcodebuildAttempts: try integer(
                at: state.appendingPathComponent("xcodebuild-count")
            ),
            simulatorsCreated: try integer(
                at: state.appendingPathComponent("create-count")
            ),
            simulatorsRemaining: try fileManager.contentsOfDirectory(
                atPath: state.path
            ).count { $0.hasPrefix("device-") },
            resultBundles: bundles.map(\.lastPathComponent),
            attemptLogs: bundles.compactMap {
                try? String(contentsOf: $0.deletingPathExtension().appendingPathExtension("log"), encoding: .utf8)
            },
            earlierEvidence: try? String(contentsOf: earlierEvidence, encoding: .utf8)
        )
    }

    /// Install from a child process so parallel tests cannot inherit a writable
    /// descriptor for the executable and cause ETXTBSY on Linux.
    private func writeExecutable(to url: URL, contents: String) throws {
        let source = url.appendingPathExtension("source")
        try contents.write(to: source, atomically: true, encoding: .utf8)
        let install = try Process.run(URL(fileURLWithPath: "/usr/bin/install"), arguments: ["-m", "755", source.path, url.path])
        install.waitUntilExit()
        try #require(install.terminationStatus == 0)
    }

    private func integer(at url: URL) throws -> Int {
        let text = try String(contentsOf: url, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return try #require(Int(text))
    }

    private static let scriptURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("scripts/run-ios-test-shard.sh")

    private static let fakeXcrun = #"""
    #!/bin/bash
    set -euo pipefail
    if [[ "$1" == simctl && "$2" == "$FAKE_STALLED_CLEANUP" ]]; then
      sleep 60
    fi
    case "${1:-} ${2:-}" in
      "--sdk iphonesimulator")
        [[ "${3:-}" == "--show-sdk-version" ]] || exit 2
        echo "27.1"
        ;;
      "simctl list")
        if [[ "${3:-}" == "runtimes" ]]; then
          cat <<'RUNTIMES'
    {"runtimes":[
      {"platform":"iOS","version":"27.2","identifier":"too-new","isAvailable":true,"supportedDeviceTypes":[{"name":"iPhone 17"}]},
      {"platform":"iOS","version":"27.1.1","identifier":"compatible","isAvailable":true,"supportedDeviceTypes":[{"name":"iPhone 17"}]},
      {"platform":"iOS","version":"27.1.2","identifier":"unavailable","isAvailable":false,"supportedDeviceTypes":[{"name":"iPhone 17"}]},
      {"platform":"iOS","version":"27.1.3","identifier":"wrong-device","isAvailable":true,"supportedDeviceTypes":[{"name":"iPhone 16"}]},
      {"platform":"iOS","version":"26.5","identifier":"older","isAvailable":true,"supportedDeviceTypes":[{"name":"iPhone 17"}]}
    ]}
    RUNTIMES
          exit 0
        fi
        current="$(cat "$FAKE_STATE/current")"
        if [[ -e "$FAKE_STATE/device-$current" ]]; then
          if [[ -e "$FAKE_STATE/unavailable-$current" ]]; then
            if [[ "${4:-}" != "available" ]]; then
              echo "    Graftty CI ($current) ($current) (Shutdown) (unavailable, runtime profile not found)"
            fi
          else
            echo "    Graftty CI ($current) ($current) (Booted)"
            for ((line = 0; line < FAKE_AVAILABLE_TRAILING_LINES; line++)); do
              echo "    trailing available device $line"
            done
          fi
        fi
        ;;
      "simctl create")
        [[ "${5:-}" == "compatible" ]] || exit 2
        count="$(( $(cat "$FAKE_STATE/create-count") + 1 ))"
        echo "$count" > "$FAKE_STATE/create-count"
        current="sim-$count"
        echo "$current" > "$FAKE_STATE/current"
        touch "$FAKE_STATE/device-$current"
        echo "$current"
        ;;
      "simctl boot"|"simctl bootstatus")
        ;;
      "simctl shutdown")
        sleep "$FAKE_START_DELAY"
        ;;
      "simctl delete")
        sleep "$FAKE_START_DELAY"
        current="${3:-}"
        rm -f "$FAKE_STATE/device-$current"
        rm -f "$FAKE_STATE/unavailable-$current"
        ;;
      *)
        echo "unexpected xcrun arguments: $*" >&2
        exit 2
        ;;
    esac
    """#

    /// Records each attempt before its deadline starts, and gives only an attempt that
    /// stalls on purpose a short deadline. A busy machine can take seconds to start the others.
    private static let fakePython = #"""
    #!/bin/bash
    set -euo pipefail
    # A version manager's python3 looks itself up in PATH and would find this script again.
    python="$(PATH="${PATH#*:}" python3 -c 'import sys; print(sys.executable)')"
    if [[ "$*" == *"/run-ios-xcodebuild.py xcodebuild "* ]]; then
      count=1
      if [[ -e "$FAKE_STATE/xcodebuild-count" ]]; then
        count="$(( $(cat "$FAKE_STATE/xcodebuild-count") + 1 ))"
      fi
      echo "$count" > "$FAKE_STATE/xcodebuild-count"
      previous=''
      for argument in "$@"; do
        [[ "$previous" != "-resultBundlePath" ]] || printf '%s\n' "$argument" >> "$FAKE_STATE/result-bundles"
        previous="$argument"
      done
      if [[ "$count" -le "$FAKE_SILENT_ATTEMPTS" ]]; then
        export IOS_XCODEBUILD_STARTUP_TIMEOUT_SECONDS=1
      elif [[ "$count" -eq 1 && -n "$FAKE_LAUNCH_OUTPUT" ]]; then
        export IOS_XCODEBUILD_TEST_START_TIMEOUT_SECONDS=1
      fi
    fi
    exec "$python" "$@"
    """#

    private static let fakeXcodebuild = #"""
    #!/bin/bash
    set -euo pipefail
    sleep "$FAKE_START_DELAY"
    count="$(cat "$FAKE_STATE/xcodebuild-count")"
    destination_timeout=0
    result_bundle=''
    while [[ "$#" -gt 0 ]]; do
      if [[ "$1" == "-destination-timeout" ]]; then
        destination_timeout="$2"
        shift 2
      elif [[ "$1" == "-resultBundlePath" ]]; then
        result_bundle="$2"
        shift 2
      else
        shift
      fi
    done
    # Xcode refuses to overwrite a result bundle, including after a failed
    # destination attempt. Verify both attempts retain distinct evidence.
    [[ "$result_bundle" == .ci-results/ios/* && "${result_bundle##*/}" == batch-*-attempt-*.xcresult ]] || exit 71
    mkdir "$result_bundle" || exit 72
    if [[ "$destination_timeout" -lt "$FAKE_MINIMUM_DESTINATION_TIMEOUT" ]]; then
      echo "xcodebuild: error: Unable to find a device matching the provided destination specifier:" >&2
      exit 70
    fi
    if [[ "$count" -le "$FAKE_SILENT_ATTEMPTS" ]]; then
      sleep 60
      exit 0
    fi
    if [[ "$count" -eq 1 && -n "$FAKE_LAUNCH_OUTPUT" ]]; then
      printf '%s' "$FAKE_LAUNCH_OUTPUT"
      sleep 3
    fi
    echo "attempt $count"
    if [[ "$count" -eq 1 ]]; then
      if [[ "$FAKE_REMOVE_SIMULATOR" == "1" ]]; then
        current="$(cat "$FAKE_STATE/current")"
        rm -f "$FAKE_STATE/device-$current"
      fi
      if [[ "$FAKE_MARK_SIMULATOR_UNAVAILABLE" == "1" ]]; then
        current="$(cat "$FAKE_STATE/current")"
        touch "$FAKE_STATE/unavailable-$current"
      fi
      if [[ "$FAKE_REPORT_DESTINATION_RESOLUTION_FAILURE" == "1" ]]; then
        echo "xcodebuild: error: Unable to find a device matching the provided destination specifier:" >&2
      fi
      exit "$FAKE_FIRST_EXIT"
    fi
    exit "$FAKE_SECOND_EXIT"
    """#
}

private struct FixtureResult {
    let exitCode: Int32
    let cleanupTimedOut: Bool
    let xcodebuildAttempts: Int
    let simulatorsCreated: Int
    let simulatorsRemaining: Int
    let resultBundles: [String]
    let attemptLogs: [String]
    let earlierEvidence: String?
}
