import Foundation
import Testing
@testable import GrafttyKit
import GrafttyTestSupport

@Suite("Codex wrapper shell template")
struct CodexWrapperTemplateTests {
    @Test("@spec TEAM-10.27: When starting the Codex app-server, the wrapper shall proceed immediately on socket readiness through the final poll after 300 waits of 100 ms, distinguish early exit from timeout, and preserve the server log on either failure.",
          arguments: [0, 65, 300, 301, -1])
    func serverStartup(readyAt: Int) throws {
        let wrapper = try AgentHookInstaller.codexWrapperScript(
            wrapperDirectory: "/wrapper", grafttyCLIPath: "/cli",
            codexHomeDirectory: "/managed", codexSourceDirectory: "/source"
        )
        // Exercise the rendered startup block with a virtual clock and no real child or socket.
        let start = try #require(wrapper.range(of: "_graftty_codex_app_server_pid=$!"))
        let end = try #require(wrapper.range(of: " team codex-app-server register --socket"))
        let block = wrapper[start.upperBound..<end.lowerBound].split(separator: "\n").dropLast()
            .joined(separator: "\n")
            .replacingOccurrences(of: #"[ -S "$_graftty_codex_socket" ]"#, with: #"[ "$tick" -eq "$ready" ]"#)
        let script = """
            tick=0
            ready=\(readyAt)
            _graftty_codex_app_server_log=server.log
            sleep() { [ "$1" = 0.1 ] || exit 42; tick=$((tick+1)); [ "$tick" -le 301 ] || exit 43; }
            kill() { [ "$ready" -ne -1 ] || [ "$tick" -lt 3 ]; }
            cleanup_after_runtime() { echo "preserve=$_graftty_preserve_codex_app_server_log"; }
            trap 'echo "ticks=$tick"' EXIT
            \(block)
            """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "wrapper", "private-task"]
        process.environment = [:]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let result = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        let success = (0...300).contains(readyAt)
        #expect(process.terminationStatus == (success ? 0 : 1))
        let ticks = readyAt < 0 ? 3 : min(readyAt, 300)
        #expect(result.hasSuffix("ticks=\(ticks)\n"))
        #expect(!result.contains("private-task"))
        if success {
            #expect(result == "ticks=\(ticks)\n")
        } else {
            #expect(result.contains(readyAt < 0 ? "exited" : "timed out"))
            #expect(result.contains("server.log"))
            #expect(result.contains("preserve=1"))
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
