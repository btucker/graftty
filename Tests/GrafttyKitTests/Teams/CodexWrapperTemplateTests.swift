import Foundation
import Testing
@testable import GrafttyKit
import GrafttyTestSupport

@Suite("Codex wrapper shell template")
struct CodexWrapperTemplateTests {
    struct StartupCase: Sendable {
        let readyAt: Int
        var exitAt: Int = 999
        var failure: String? = nil
    }

    @Test("@spec TEAM-10.27: When starting the Codex app-server, the wrapper shall proceed immediately on socket readiness through the final poll after 300 waits of 100 ms, distinguish early exit from timeout, and preserve the server log on either failure.",
          arguments: [
            StartupCase(readyAt: 0), StartupCase(readyAt: 65), StartupCase(readyAt: 300),
            StartupCase(readyAt: 301, failure: "timed out"),
            StartupCase(readyAt: 65, exitAt: 3, failure: "exited"),
            StartupCase(readyAt: 3, exitAt: 3, failure: "exited"),
            StartupCase(readyAt: 301, exitAt: 300, failure: "exited"),
          ])
    func serverStartup(_ scenario: StartupCase) throws {
        let wrapper = try AgentHookInstaller.codexWrapperScript(
            wrapperDirectory: "/wrapper", grafttyCLIPath: "/usr/bin/true",
            codexHomeDirectory: "/managed", codexSourceDirectory: "/source"
        )
        let cleanup = try #require(wrapper.range(of: "cleanup_after_runtime() {"))
        let cleanupEnd = try #require(wrapper.range(of: "\n}", range: cleanup.upperBound..<wrapper.endIndex))
        let start = try #require(wrapper.range(of: "_graftty_codex_app_server_pid=$!"))
        let end = try #require(wrapper.range(of: " team codex-app-server register --socket"))
        let block = wrapper[start.upperBound..<wrapper.lineRange(for: end).lowerBound]
            .replacingOccurrences(of: #"[ -S "$_graftty_codex_socket" ]"#, with: #"[ "$tick" -eq "$ready" ]"#)

        // Run real cleanup on temporary files. The simulated child ignores TERM
        // so a timeout must escalate before wait can reap it.
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let script = """
            \(wrapper[cleanup.lowerBound..<cleanupEnd.upperBound])
            tick=0
            ready=\(scenario.readyAt)
            _graftty_codex_app_server_pid=12345
            _graftty_codex_app_server_log=server.log
            _graftty_codex_socket=socket
            echo retained >server.log
            : >socket
            sleep() { [ "$1" = 0.1 ] || exit 42; tick=$((tick+1)); [ "$tick" -le 320 ] || exit 43; }
            kill() {
                case "$#:$1:${2-}" in
                    2:-0:12345) [ "$tick" -lt \(scenario.exitAt) ] ;;
                    1:12345:) echo "TERM $tick" ;;
                    2:-KILL:12345) echo "KILL $tick" ;;
                    *) exit 44 ;;
                esac
            }
            wait() { [ "$#" = 1 ] && [ "$1" = 12345 ] || exit 45; echo "wait $tick"; }
            trap 'echo "ticks=$tick"' EXIT
            \(block)
            """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "wrapper", "private-task"]
        process.currentDirectoryURL = root
        process.standardInput = FileHandle.nullDevice
        process.environment = ["PATH": "/usr/bin:/bin"]
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        let result = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let diagnostic = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        if let failure = scenario.failure {
            #expect(process.terminationStatus == 1)
            #expect(diagnostic.contains(failure))
            #expect(diagnostic.contains("server.log"))
            #expect(!diagnostic.contains("private-task"))
            let ticks = failure == "timed out" ? 320 : scenario.exitAt
            let signals = failure == "timed out" ? "TERM 300\nKILL 320\n" : "TERM \(ticks)\n"
            #expect(result == "\(signals)wait \(ticks)\nticks=\(ticks)\n")
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("socket").path))
            #expect(try String(contentsOf: root.appendingPathComponent("server.log"), encoding: .utf8) == "retained\n")
        } else {
            #expect(process.terminationStatus == 0)
            #expect(result == "ticks=\(scenario.readyAt)\n")
            #expect(diagnostic.isEmpty)
        }
    }

    @Test("Native flock keeps administration exclusively locked", .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/flock")),
          arguments: [["plugin", "list"], ["app-server", "--listen", "stdio://"]])
    func nativeFlockHoldsExclusiveAdministrationLock(command: [String]) throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let managed = root.appendingPathComponent("managed")
        let durable = root.appendingPathComponent("durable")
        let bin = root.appendingPathComponent("bin")
        for directory in [managed, durable, bin] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let lock = managed.appendingPathComponent(".graftty-mirror.lock")
        try Data().write(to: lock)
        let codex = bin.appendingPathComponent("codex")
        try """
            #!/bin/sh
            # A shared probe must fail while administration owns an exclusive lock.
            if /usr/bin/flock -n -s "$GRAFTTY_TEST_LOCK" /bin/true; then exit 41; fi
            [ "$CODEX_HOME" = "$GRAFTTY_TEST_DURABLE" ] || exit 42
            """.write(to: codex, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: codex.path)
        let script = try AgentHookInstaller.codexWrapperScript(
            wrapperDirectory: root.appendingPathComponent("wrapper-bin").path,
            grafttyCLIPath: "/bin/true",
            codexHomeDirectory: managed.path,
            codexSourceDirectory: durable.path
        )
        let wrapper = root.appendingPathComponent("wrapper.sh")
        try script.write(to: wrapper, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [wrapper.path] + command
        process.environment = [
            "PATH": "\(bin.path):/usr/bin:/bin", "CODEX_HOME": managed.path,
            "GRAFTTY_DISABLE_AGENT_HOOKS": "1", "GRAFTTY_CODEX_CONFIG_ADMIN": "1", "GRAFTTY_TEST_LOCK": lock.path,
            "GRAFTTY_TEST_DURABLE": durable.path,
        ]
        let stderr = Pipe()
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        #expect(stderr.fileHandleForReading.readDataToEndOfFile().isEmpty)
    }

    @Test("@spec TEAM-10.22: When Codex wrapper paths contain newlines or shell metacharacters, the application shall treat them as literal data in comments and missing-binary diagnostics without executing them.", arguments: [true, false])
    func pathsCannotExecuteShellText(inComment: Bool) throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let injected = root.appendingPathComponent("injected")
        let wrapperDirectory = inComment ? "/missing/wrapper" :
            "/missing/$(printf injected > \"$GRAFTTY_TEST_INJECTION\")/`printf injected > \"$GRAFTTY_TEST_INJECTION\"`/$GRAFTTY_TEST_INJECTION/'quoted'"
        let cli = inComment ? "/missing/graftty\nprintf injected > \"$GRAFTTY_TEST_INJECTION\"\n#" : "/missing/graftty"
        let script = try AgentHookInstaller.codexWrapperScript(
            wrapperDirectory: wrapperDirectory,
            grafttyCLIPath: cli,
            codexHomeDirectory: root.appendingPathComponent("home").path,
            codexSourceDirectory: root.appendingPathComponent("source").path
        )
        let wrapper = root.appendingPathComponent("wrapper.sh")
        try script.write(to: wrapper, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [wrapper.path]
        process.environment = ["PATH": "/missing/binaries", "GRAFTTY_TEST_INJECTION": injected.path]
        let stderr = Pipe()
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        let diagnostic = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(process.terminationStatus == 127)
        #expect(!FileManager.default.fileExists(atPath: injected.path))
        #expect(diagnostic == "graftty: unable to find real codex outside \(wrapperDirectory)\n")
    }

    struct Inputs: CustomTestStringConvertible {
        var wrapperDirectory: String
        var grafttyCLIPath: String
        var codexHomeDirectory: String
        var codexSourceDirectory: String
        var codexLockCommandPath = "/usr/bin/lockf"

        var testDescription: String { wrapperDirectory }
    }

    static let inputs: [Inputs] = [
        Inputs(
            wrapperDirectory: "/app/hooks/bin",
            grafttyCLIPath: "/app/graftty",
            codexHomeDirectory: "/app/hooks/codex-home",
            codexSourceDirectory: "/Users/me/.codex"
        ),
        Inputs(
            wrapperDirectory: "/tmp/has $dollar/it's/bin",
            grafttyCLIPath: "/Applications/Graftty Beta.app/Contents/Helpers/graftty",
            codexHomeDirectory: "/tmp/has $dollar/it's/codex-home",
            codexSourceDirectory: "/tmp/back\\slash \"quoted\" `tick`/.codex",
            codexLockCommandPath: "/opt/lock tools/lockf"
        ),
        Inputs(
            wrapperDirectory: "/tmp/{{CODEX_HOME}}/bin",
            grafttyCLIPath: "/tmp/{{GRAFTTY_CLI}}\n{{VERSION}}/graftty",
            codexHomeDirectory: "/tmp/{{TUI_COMMAND}}/codex-home",
            codexSourceDirectory: "/tmp/{{CODEX_SOURCE}}/.codex",
            codexLockCommandPath: "{{LOCK_COMMAND}}"
        ),
    ]

    @Test("The template matches the frozen renderer with the reviewed #533 corrections.", arguments: inputs)
    func templateMatchesLegacyWrapper(_ input: Inputs) throws {
        let rendered = try AgentHookInstaller.codexWrapperScript(
            wrapperDirectory: input.wrapperDirectory,
            grafttyCLIPath: input.grafttyCLIPath,
            codexHomeDirectory: input.codexHomeDirectory,
            codexSourceDirectory: input.codexSourceDirectory,
            codexLockCommandPath: input.codexLockCommandPath
        )
        let legacy = LegacyCodexWrapperScript.render(
            wrapperDirectory: input.wrapperDirectory,
            grafttyCLIPath: input.grafttyCLIPath,
            codexHomeDirectory: input.codexHomeDirectory,
            codexSourceDirectory: input.codexSourceDirectory,
            codexLockCommandPath: input.codexLockCommandPath
        )
        #expect(Data(rendered.utf8) == Data(legacy.utf8))
    }

    @Test("@spec AGENT-6.58: When Graftty renders the Codex launch wrapper from its bundled shell template, the application shall substitute every placeholder in one pass, never expand placeholder text inside a substituted value, and fail when the template and the supplied values disagree.")
    func placeholdersAreSubstitutedInOnePass() throws {
        #expect(
            try AgentHookInstaller.renderShellTemplate(
                "a={{A}} b={{B}}",
                values: ["A": "{{B}}", "B": "{{A}}"]
            ) == "a={{B}} b={{A}}"
        )
        #expect(throws: AgentHookInstaller.ShellTemplateError.unknownPlaceholder("C")) {
            try AgentHookInstaller.renderShellTemplate("{{A}} {{C}}", values: ["A": "x"])
        }
        #expect(throws: AgentHookInstaller.ShellTemplateError.unusedValues(["B"])) {
            try AgentHookInstaller.renderShellTemplate("{{A}}", values: ["A": "x", "B": "y"])
        }
        #expect(throws: AgentHookInstaller.ShellTemplateError.unterminatedPlaceholder("A")) {
            try AgentHookInstaller.renderShellTemplate("x {{A\ny", values: [:])
        }
    }
}
