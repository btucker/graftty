import Testing
import Foundation
import Darwin
@testable import GrafttyKit
import GrafttyTestSupport

@Suite("AgentHookInstaller — wrapper script shapes", .serialized)
struct AgentHookInstallerWrapperTests {
    @Test("Codex wrapper sets CODEX_HOME and runs sync-codex-home before launch.")
    func codexWrapperSetsCodexHome() throws {
        let script = try AgentHookInstaller.codexWrapperScript(
            wrapperDirectory: "/Users/x/agent-hooks/bin",
            grafttyCLIPath: "/usr/local/bin/graftty",
            codexHomeDirectory: "/Users/x/agent-hooks/codex-home"
        )
        #expect(script.contains("internal sync-codex-home"))
        #expect(script.contains("CODEX_HOME="))
        #expect(script.contains("/Users/x/agent-hooks/codex-home"))
        #expect(!script.contains("trap"))
        #expect(script.contains("'/usr/local/bin/graftty' team unregister --runtime codex"))
    }

    @Test(
        """
        @spec TEAM-10.4: When a wrapped Codex runtime command with agent hooks enabled inherits the managed CODEX_HOME and runs without starting a managed app-server, the application shall reuse that home without rebuilding it and shall enable hooks with a launch-scoped override.
        """,
        arguments: [
            ["--version"],
            ["--help"],
            ["fixture prompt", "--help"],
            ["fixture prompt", "--version"],
            ["resume", "--help"],
            ["fork", "--help"],
            ["resume", "--remote", "unix:///tmp/external.sock"],
            ["fork", "--remote=unix:///tmp/external.sock"],
        ]
    )
    func codexWrapperReusesInheritedMirrorForDirectCommands(arguments: [String]) throws {
        let run = try runCodexWrapperCommand(
            arguments: arguments,
            inheritManagedCodexHome: true,
            syncExitStatus: 13
        )

        #expect(run.terminationStatus == 0)
        #expect(!run.didSync)
        #expect(run.appServerConfig == nil)
        #expect(run.forwardedArgs == ["--enable", "hooks"] + arguments)
        #expect(run.forwardedCodexHome == run.managedCodexHome)
    }

    @Test("The Codex server alone receives a quoted launch override for the requested checkout.",
          arguments: [["--", "prompt"], ["--cd", "/test worktree"], ["-C/test worktree"], ["resume", "--cd=/test worktree"]])
    func codexLaunchTrust(arguments: [String]) throws {
        let run = try runCodexWrapperCommand(arguments: arguments, inheritManagedCodexHome: true)
        #expect(run.terminationStatus == 0)
        #expect(run.appServerConfig?.contains("# one launch override") == true)
        #expect(!run.forwardedArgs.contains("-c"))
        #expect(run.forwardedArgs.suffix(arguments.count).elementsEqual(arguments))
    }

    @Test(
        """
        @spec TEAM-10.26: When Graftty starts or resumes a managed interactive Codex session, the application shall refresh the managed Codex home from the durable home before starting the app-server, even if the launch inherits the managed CODEX_HOME.
        """,
        arguments: [[], ["--", "fixture prompt"], ["resume", "00000000-0000-4000-8000-000000000001"]]
    )
    func freshCodexAppServerReadsCurrentConfiguration(arguments: [String]) throws {
        let run = try runCodexWrapperCommand(arguments: arguments, inheritManagedCodexHome: true)

        #expect(run.terminationStatus == 0)
        #expect(run.didSync)
        #expect(run.forwardedArgs.suffix(arguments.count).elementsEqual(arguments))
        #expect(run.forwardedCodexHome == run.managedCodexHome)
        #expect(run.appServerConfig?.contains("[mcp_servers.fixture_server]") == true)
    }

    @Test("""
    @spec TEAM-10.3: When a wrapped Codex feature, plugin, marketplace, or MCP mutation runs, the application shall execute it against the user's durable Codex home so configuration and cache changes survive managed mirror rebuilds.
    """)
    func codexConfigurationMutationsUseDurableHome() throws {
        let run = try runCodexWrapperCommand(
            arguments: ["plugin", "add", "runpod@runpod"],
            inheritManagedCodexHome: true
        )

        #expect(run.terminationStatus == 0)
        #expect(run.forwardedCodexHome == run.durableCodexHome)
        #expect(run.forwardedArgs == ["plugin", "add", "runpod@runpod"])
    }

    @Test(
        """
        @spec TEAM-10.5: When a wrapped Codex feature, plugin, marketplace, or MCP mutation succeeds, the application shall tell the caller that running Codex sessions must be reloaded before the configuration change is available.
        """,
        arguments: [
            ["plugin", "add", "runpod@runpod"],
            ["plugin", "remove", "runpod@runpod"],
            ["plugin", "marketplace", "add", "https://example.com/plugins.git"],
            ["mcp", "add", "runpod", "--url", "https://mcp.getrunpod.io/"],
            ["--config", "model=\"gpt-5\"", "mcp", "remove", "runpod"],
            ["plugin", "--config", "model=\"gpt-5\"", "add", "runpod@runpod"],
            ["plugin", "marketplace", "--enable", "hooks", "upgrade", "runpod"],
            ["mcp", "--disable=unused", "remove", "runpod"],
            ["features", "enable", "hooks"],
            ["features", "--config", "model=\"gpt-5\"", "disable", "unused"],
        ]
    )
    func successfulCodexConfigurationMutationsPrintReloadGuidance(arguments: [String]) throws {
        let run = try runCodexWrapperCommand(
            arguments: arguments,
            inheritManagedCodexHome: true
        )

        #expect(run.terminationStatus == 0)
        #expect(run.standardError.localizedCaseInsensitiveContains("reload"))
        #expect(run.standardError.localizedCaseInsensitiveContains("new session"))
    }

    @Test("Failed Codex configuration mutations do not print reload guidance.")
    func failedCodexConfigurationMutationDoesNotPrintReloadGuidance() throws {
        let run = try runCodexWrapperCommand(
            arguments: ["plugin", "add", "missing@marketplace"],
            inheritManagedCodexHome: true,
            codexExitStatus: 7
        )

        #expect(run.terminationStatus == 7)
        #expect(!run.standardError.localizedCaseInsensitiveContains("reload"))
    }

    @Test(
        "Successful nonmutating and prompt-like Codex commands do not print reload guidance.",
        arguments: [
            ["plugin", "list"],
            ["plugin", "marketplace", "list"],
            ["mcp", "list"],
            ["--", "plugin", "add", "is prompt text"],
            ["--help", "plugin", "add", "runpod@runpod"],
            ["plugin", "add", "--help"],
            ["mcp", "add", "--help"],
            ["features", "list"],
            ["features", "enable", "--help"],
        ]
    )
    func successfulNonmutatingCodexCommandsDoNotPrintReloadGuidance(arguments: [String]) throws {
        let run = try runCodexWrapperCommand(
            arguments: arguments,
            inheritManagedCodexHome: true
        )

        #expect(run.terminationStatus == 0)
        #expect(!run.standardError.localizedCaseInsensitiveContains("reload"))
    }

    @Test(
        """
        @spec TEAM-10.8: While a wrapped Codex feature, plugin, marketplace, or MCP read command runs, the application shall execute it against the durable Codex home so it observes the latest administrative state.
        """,
        arguments: [
            ["plugin", "list"],
            ["plugin", "marketplace", "list"],
            ["mcp", "list"],
            ["mcp", "get", "runpod"],
            ["features", "list"],
            ["--image=/tmp/image.png", "plugin", "list"],
        ]
    )
    func codexConfigurationAdministrationUsesDurableHome(arguments: [String]) throws {
        let run = try runCodexWrapperCommand(
            arguments: arguments,
            inheritManagedCodexHome: true,
            syncExitStatus: 13
        )

        #expect(run.terminationStatus == 0)
        #expect(!run.didSync)
        #expect(run.forwardedCodexHome == run.durableCodexHome)
        #expect(run.forwardedArgs == arguments)
    }

    @Test(
        """
        @spec TEAM-10.10: When a wrapped Codex login, login status, or logout command runs, the application shall execute it against the durable Codex home so authentication state survives managed mirror rebuilds.
        """,
        arguments: [
            ["login"],
            ["login", "status"],
            ["logout"],
        ]
    )
    func codexAuthenticationAdministrationUsesDurableHome(arguments: [String]) throws {
        let run = try runCodexWrapperCommand(
            arguments: arguments,
            inheritManagedCodexHome: true
        )

        #expect(run.terminationStatus == 0)
        #expect(run.forwardedCodexHome == run.durableCodexHome)
        #expect(run.forwardedArgs == arguments)
        #expect(!run.standardError.localizedCaseInsensitiveContains("reload"))
    }

    @Test("Durable Codex administration waits for an in-progress managed-home rebuild.")
    func codexAdministrationWaitsForManagedHomeLock() throws {
        let run = try runCodexWrapperCommand(
            arguments: ["plugin", "list"],
            inheritManagedCodexHome: true,
            holdManagedHomeLock: true
        )

        #expect(run.terminationStatus == 0)
        #expect(run.wasBlockedByManagedHomeLock)
        #expect(run.forwardedCodexHome == run.durableCodexHome)
    }

    @Test("@spec TEAM-10.21: When agent hooks are disabled and CODEX_HOME is unset, the application shall run Codex administration in the durable home and coordinate with the managed-home rebuild lock.", arguments: [["login"], ["plugin", "list"], ["mcp", "list"], ["features", "list"]])
    func disabledHooksDefaultToDurableHome(arguments: [String]) throws {
        let run = try runCodexWrapperCommand(
            arguments: arguments,
            inheritManagedCodexHome: false,
            hooksDisabled: true,
            holdManagedHomeLock: true
        )
        #expect(run.terminationStatus == 0)
        #expect(run.forwardedCodexHome == run.durableCodexHome)
        #expect(run.forwardedArgs == arguments)
        #expect(run.wasBlockedByManagedHomeLock)
        #expect(!run.didSync)
    }

    @Test("@spec TEAM-10.23: If lockf is unavailable, then the Codex wrapper shall use an exclusive flock to coordinate durable administration with managed-home rebuilds.")
    func missingLockfFallsBackToFlock() throws {
        let run = try runCodexWrapperCommand(
            arguments: ["plugin", "list"],
            inheritManagedCodexHome: true,
            holdManagedHomeLock: true,
            lockCommandMissing: true
        )
        #expect(run.terminationStatus == 0)
        #expect(run.forwardedCodexHome == run.durableCodexHome)
        #expect(run.wasBlockedByManagedHomeLock)
        #expect(!run.standardError.contains("could not lock"))
        #expect(!run.standardError.contains("not found"))
    }

    @Test("Durable Codex administration still waits for the shared lock after mirror sync fails.")
    func codexAdministrationWaitsForLockAfterSyncFailure() throws {
        let run = try runCodexWrapperCommand(
            arguments: ["plugin", "list"],
            inheritManagedCodexHome: false,
            syncExitStatus: 13,
            holdManagedHomeLock: true
        )

        #expect(run.terminationStatus == 0)
        #expect(run.didSync)
        #expect(run.wasBlockedByManagedHomeLock)
        #expect(run.forwardedCodexHome == run.durableCodexHome)
    }

    @Test("A pre-upgrade managed home without a lock file still runs durable Codex administration.")
    func legacyManagedHomeWithoutLockStillRunsAdministration() throws {
        let run = try runCodexWrapperCommand(
            arguments: ["plugin", "list"],
            inheritManagedCodexHome: true,
            makeManagedHomeUnwritable: true
        )

        #expect(run.terminationStatus == 0)
        #expect(run.forwardedCodexHome == run.durableCodexHome)
        #expect(run.forwardedArgs == ["plugin", "list"])
    }

    @Test("Locked durable Codex administration preserves a signal-derived command status.")
    func codexAdministrationPreservesSignalStatus() throws {
        let run = try runCodexWrapperCommand(
            arguments: ["plugin", "list"],
            inheritManagedCodexHome: true,
            createManagedHomeLock: true,
            codexTerminatesWithSIGTERM: true
        )

        #expect(run.terminationStatus == 128 + SIGTERM)
    }

    @Test("""
    @spec TEAM-10.12: If the filesystem rejects an otherwise-readable managed Codex home lock, then the application shall warn and continue durable administration without coordination rather than suppress the command.
    """)
    func lockAcquisitionFailureWarnsAndContinuesAdministration() throws {
        let run = try runCodexWrapperCommand(
            arguments: ["plugin", "list"],
            inheritManagedCodexHome: true,
            createManagedHomeLock: true,
            lockCommandExitStatus: 71
        )

        #expect(run.terminationStatus == 0)
        #expect(run.forwardedArgs == ["plugin", "list"])
        #expect(run.standardError.contains("without rebuild coordination"))
    }

    @Test("An interrupted lock acquisition preserves its signal-derived status and suppresses Codex.")
    func lockAcquisitionInterruptionStopsAdministration() throws {
        let run = try runCodexWrapperCommand(
            arguments: ["plugin", "list"],
            inheritManagedCodexHome: true,
            createManagedHomeLock: true,
            lockCommandTerminatesWithSIGTERM: true
        )

        #expect(run.terminationStatus == 128 + SIGTERM)
        #expect(run.forwardedArgs.isEmpty)
    }

    @Test("Disabling agent hooks does not redirect Codex configuration changes into the managed snapshot.")
    func disabledHooksStillUseDurableHomeForConfigurationMutations() throws {
        let run = try runCodexWrapperCommand(
            arguments: ["plugin", "add", "runpod@runpod"],
            inheritManagedCodexHome: true,
            hooksDisabled: true
        )

        #expect(run.terminationStatus == 0)
        #expect(!run.didSync)
        #expect(run.forwardedCodexHome == run.durableCodexHome)
        #expect(!run.forwardedArgs.starts(with: ["--enable", "hooks"]))
    }

    @Test("Disabling hooks preserves an explicit custom CODEX_HOME for Codex administration.")
    func disabledHooksPreserveCustomCodexHomeForAdministration() throws {
        let run = try runCodexWrapperCommand(
            arguments: ["plugin", "list"],
            inheritManagedCodexHome: false,
            hooksDisabled: true,
            inheritCustomCodexHome: true
        )

        #expect(run.terminationStatus == 0)
        #expect(!run.didSync)
        #expect(run.forwardedCodexHome.hasSuffix("/custom-codex-home"))
        #expect(run.forwardedCodexHome != run.durableCodexHome)
    }

    @Test("A failed mirror sync warns but still launches Codex against the durable home.")
    func failedCodexMirrorSyncFallsBackToDurableHome() throws {
        let run = try runCodexWrapperCommand(
            arguments: ["--version"],
            inheritManagedCodexHome: false,
            syncExitStatus: 13
        )

        #expect(run.terminationStatus == 0)
        #expect(run.didSync)
        #expect(run.forwardedCodexHome == run.durableCodexHome)
        #expect(run.standardError.contains("starting with the durable Codex home instead"))
    }

    @Test("""
    @spec TEAM-10.17: When a wrapped Codex TUI exits unsuccessfully, the application shall preserve its app-server log and report its path while preserving the TUI exit status; when it exits successfully, the application shall remove the log.
    """, arguments: [Int32(0), Int32(37)])
    func codexWrapperPreservesFailedSessionLog(exitStatus: Int32) throws {
        let run = try runCodexWrapperCommand(
            arguments: [],
            inheritManagedCodexHome: false,
            codexExitStatus: exitStatus
        )
        #expect(run.terminationStatus == exitStatus)
        if exitStatus == 0 {
            #expect(run.retainedServerLogs.isEmpty)
            #expect(!run.standardError.contains("app-server log"))
        } else {
            let log = try #require(run.retainedServerLogs.first)
            #expect(run.retainedServerLogs.count == 1)
            #expect(run.standardError.contains(log))
            #expect(run.standardError.contains("app-server log"))
        }
    }

    @Test("@spec AGENT-6.246: When a managed Codex session starts, the wrapper shall create a private app-server directory beneath a verified user runtime directory and remove it at normal exit.")
    func codexWrapperStartsAppServerAndRegistersMetadata() throws {
        let script = try AgentHookInstaller.codexWrapperScript(
            wrapperDirectory: "/Users/x/agent-hooks/bin",
            grafttyCLIPath: "/usr/local/bin/graftty",
            codexHomeDirectory: "/Users/x/agent-hooks/codex-home"
        )

        #expect(script.contains(#"mktemp -d "$_graftty_runtime/c.XXXXXXXX""#))
        #expect(script.contains(#"_graftty_codex_socket="$_graftty_codex_socket_dir/s""#))
        #expect(script.contains(#"_graftty_codex_app_server_log="$_graftty_codex_socket_dir/server.log""#))
        #expect(script.contains(#"_graftty_codex_should_use_app_server() {"#))
        #expect(script.contains(#"while [ "$#" -gt 0 ]; do"#))
        #expect(script.contains(#"--help|-h|--version|-V|--remote|--remote=*)"#))
        #expect(script.contains(#"-i|--image)"#))
        #expect(script.contains(#"-c|--config|--enable|--disable|--model|-m|--profile|-p|--sandbox|-s|--ask-for-approval|-a|--approval-policy|--cwd|--cd|-C|--color|--output-schema|--origin|--settings|--remote-auth-token-env|--local-provider|--add-dir)"#))
        #expect(script.contains(#"app-server|remote-control|exec|e|review|login|logout|mcp|plugin|mcp-server|app|completion|update|doctor|sandbox|debug|apply|a|archive|delete|unarchive|cloud|exec-server|features|help)"#))
        #expect(script.contains(#"if ! _graftty_codex_should_use_app_server "$@"; then"#))
        #expect(script.contains(#"env CODEX_HOME="$_graftty_codex_runtime_home" "$real_binary" --enable hooks "$@""#))
        #expect(script.contains(#"env CODEX_HOME="$_graftty_codex_runtime_home" "$_graftty_codex_native_binary" --enable hooks app-server --listen "unix://$_graftty_codex_socket" ${_graftty_codex_trust:+-c "$_graftty_codex_trust"} </dev/null >>"$_graftty_codex_app_server_log" 2>&1 &"#))
        #expect(script.contains(#"_graftty_codex_app_server_pid=$!"#))
        #expect(script.contains(#"_graftty_wait_for_codex_socket() {"#))
        #expect(script.contains(#"[ -S "$_graftty_codex_socket" ]"#))
        #expect(script.contains(#"kill -0 "$_graftty_codex_app_server_pid""#))
        #expect(script.contains(#"team codex-app-server register --socket "$_graftty_codex_socket" --real-binary "$_graftty_codex_native_binary" --app-server-pid "$_graftty_codex_app_server_pid" --owner-pid "$$""#))
        #expect(script.contains(#"env CODEX_HOME="$_graftty_codex_runtime_home" "$real_binary" --enable hooks --remote "unix://$_graftty_codex_socket" "$@""#))
        #expect(script.contains(#"team codex-app-server unregister --socket "$_graftty_codex_socket" --app-server-pid "$_graftty_codex_app_server_pid""#))
        #expect(script.contains(#"kill "$_graftty_codex_app_server_pid""#))
        #expect(script.contains("_graftty_codex_shutdown_wait_count=0"))
        #expect(script.contains(#"kill -KILL "$_graftty_codex_app_server_pid""#))
        #expect(script.contains(#"wait "$_graftty_codex_app_server_pid""#))
        #expect(script.contains(#"rm -f "$_graftty_codex_socket""#))

        let failureBranchStart = try #require(script.range(of: #"if ! _graftty_wait_for_codex_socket; then"#))
        let failureBranchEnd = try #require(script.range(
            of: #"team codex-app-server register"#,
            range: failureBranchStart.upperBound..<script.endIndex
        ))
        let failureBranch = script[failureBranchStart.lowerBound..<failureBranchEnd.lowerBound]
        let preserveIdx = try #require(failureBranch.range(of: "_graftty_preserve_codex_app_server_log=1")?.lowerBound)
        let cleanupIdx = try #require(failureBranch.range(of: "cleanup_after_runtime")?.lowerBound)
        let exitIdx = try #require(failureBranch.range(of: "exit 1")?.lowerBound)
        #expect(preserveIdx < cleanupIdx)
        #expect(cleanupIdx < exitIdx)
        #expect(script.contains("'/usr/local/bin/graftty' team unregister --runtime codex"))
        #expect(script.contains(#"if [ -z "${_graftty_preserve_codex_app_server_log:-}" ] && [ -n "${_graftty_codex_app_server_log:-}" ]; then"#))
    }

    @Test("""
    @spec TEAM-10.14: When the installed Codex command is a Node shim, the application shall launch its app-server from the native executable so the tracked PID belongs to the server itself.
    """)
    func codexWrapperResolvesNativeBinaryForAppServer() throws {
        let script = try AgentHookInstaller.codexWrapperScript(
            wrapperDirectory: "/Users/x/agent-hooks/bin",
            grafttyCLIPath: "/usr/local/bin/graftty",
            codexHomeDirectory: "/Users/x/agent-hooks/codex-home"
        )

        #expect(script.contains(#"team codex-app-server resolve-binary --real-binary "$real_binary""#))
        #expect(script.contains(#"if [ ! -x "$_graftty_codex_native_binary" ]; then"#))
        #expect(script.contains(#""$_graftty_codex_native_binary" --enable hooks app-server"#))
        #expect(script.contains(#""$real_binary" --enable hooks --remote"#))
    }

    @Test("@spec TEAM-PRESENCE-1.3: When the graftty wrapper launches an agent runtime, the wrapper shall register a PID whose lifetime covers the foreground runtime process, not the short-lived registration helper PID.")
    func wrapperRegistersRuntimeLifetimePIDBeforeLaunch() throws {
        let script = try AgentHookInstaller.codexWrapperScript(
            wrapperDirectory: "/Users/x/agent-hooks/bin",
            grafttyCLIPath: "/usr/local/bin/graftty",
            codexHomeDirectory: "/Users/x/agent-hooks/codex-home"
        )

        #expect(script.contains(
            #"'/usr/local/bin/graftty' team register --runtime codex --pid "$$" >/dev/null 2>&1 || true"#
        ))
        #expect(script.contains("cleanup_after_runtime"))

        let registerIdx = script.range(of: "team register --runtime")!.lowerBound
        let runtimeIdx = script.range(
            of: #""$real_binary""#,
            range: registerIdx..<script.endIndex
        )!.lowerBound
        #expect(registerIdx < runtimeIdx)
    }

    @Test("Wrapper launches the runtime in the foreground.")
    func wrapperLaunchesRuntimeInForeground() throws {
        let script = try AgentHookInstaller.codexWrapperScript(
            wrapperDirectory: "/Users/x/agent-hooks/bin",
            grafttyCLIPath: "/usr/local/bin/graftty",
            codexHomeDirectory: "/Users/x/agent-hooks/codex-home"
        )

        #expect(!script.contains("agent_pid=$!"))
        #expect(!script.contains(#"wait "$agent_pid""#))
        #expect(!script.contains("forward_signal()"))
        #expect(!script.contains(" ) &"))
        #expect(!script.contains(#"exec env CODEX_HOME="#))
        #expect(script.contains(#"env CODEX_HOME="#))
        #expect(script.contains(#""$real_binary" "$@""#))
    }

    @Test("Generated wrapper registers its own PID while the runtime is running.")
    func wrapperRegistersOwnPIDWhileRuntimeIsRunning() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let wrapperDirectory = root.appendingPathComponent("wrapper-bin", isDirectory: true)
        let realDirectory = root.appendingPathComponent("real-bin", isDirectory: true)
        try FileManager.default.createDirectory(at: wrapperDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: realDirectory, withIntermediateDirectories: true)

        let childPIDFile = root.appendingPathComponent("child.pid")
        let remoteStartedFile = root.appendingPathComponent("remote-started")
        let remoteStopFile = root.appendingPathComponent("remote-stop")
        let fakeGraftty = root.appendingPathComponent("graftty")
        try writeExecutable(
            """
            #!/bin/sh
            if [ "$1" = "team" ] && [ "$2" = "register" ]; then
              while [ "$#" -gt 0 ]; do
                if [ "$1" = "--pid" ]; then
                  shift
                  printf '%s\\n' "$1" > "$GRAFTTY_TEST_PID_FILE"
                  exit 0
                fi
                shift
              done
            fi
            exit 0
            """,
            to: fakeGraftty
        )

        try writeExecutable(
            fakeCodexScript(remoteBody: """
            printf 'started\\n' > "$GRAFTTY_TEST_REMOTE_STARTED_FILE"
            while [ ! -f "$GRAFTTY_TEST_REMOTE_STOP_FILE" ]; do
              sleep 0.05
            done
            exit 0
            """),
            to: realDirectory.appendingPathComponent("codex")
        )

        let wrapper = wrapperDirectory.appendingPathComponent("codex")
        try writeExecutable(
            AgentHookInstaller.codexWrapperScript(
                wrapperDirectory: wrapperDirectory.path,
                grafttyCLIPath: fakeGraftty.path,
                codexHomeDirectory: root.appendingPathComponent("codex-home", isDirectory: true).path
            ),
            to: wrapper
        )

        let process = Process()
        process.executableURL = wrapper
        process.arguments = ["30"]
        process.environment = [
            "PATH": "\(wrapperDirectory.path):\(realDirectory.path):/bin:/usr/bin",
            "GRAFTTY_TEST_PID_FILE": childPIDFile.path,
            "GRAFTTY_TEST_REMOTE_STARTED_FILE": remoteStartedFile.path,
            "GRAFTTY_TEST_REMOTE_STOP_FILE": remoteStopFile.path,
        ]
        try process.run()
        defer {
            if process.isRunning {
                try? Data("stop\n".utf8).write(to: remoteStopFile, options: .atomic)
                _ = waitUntil(timeout: 2.0) {
                    !process.isRunning
                }
            }
            if process.isRunning {
                Darwin.kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
        }

        let registeredPIDString = try #require(waitForFileContents(childPIDFile, timeout: 2.0))
        let registeredPID = (registeredPIDString.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).intValue
        _ = try #require(waitForFileContents(remoteStartedFile, timeout: 2.0))
        #expect(registeredPID == process.processIdentifier)
        #expect(process.isRunning)
    }

    @Test("Generated Codex wrapper preserves terminal stdin for the runtime child.")
    func codexWrapperRuntimeChildKeepsTerminalStdin() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let wrapperDirectory = root.appendingPathComponent("wrapper-bin", isDirectory: true)
        let realDirectory = root.appendingPathComponent("real-bin", isDirectory: true)
        try FileManager.default.createDirectory(at: wrapperDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: realDirectory, withIntermediateDirectories: true)

        let fakeGraftty = root.appendingPathComponent("graftty")
        try writeExecutable(
            """
            #!/bin/sh
            exit 0
            """,
            to: fakeGraftty
        )

        let realCodex = realDirectory.appendingPathComponent("codex")
        try writeExecutable(
            fakeCodexScript(remoteBody: """
            if [ -t 0 ]; then
              printf 'GRAFTTY_STDIN_TTY:yes\\n'
            else
              printf 'GRAFTTY_STDIN_TTY:no\\n'
            fi
            """),
            to: realCodex
        )

        let wrapper = wrapperDirectory.appendingPathComponent("codex")
        try writeExecutable(
            AgentHookInstaller.codexWrapperScript(
                wrapperDirectory: wrapperDirectory.path,
                grafttyCLIPath: fakeGraftty.path,
                codexHomeDirectory: root.appendingPathComponent("codex-home", isDirectory: true).path
            ),
            to: wrapper
        )

        let spawned = try PtyProcess.spawn(
            argv: [wrapper.path],
            env: [
                "PATH": "\(wrapperDirectory.path):\(realDirectory.path):/bin:/usr/bin",
                "TERM": "xterm-256color",
            ],
            initialSize: (cols: 80, rows: 24)
        )
        defer {
            Darwin.kill(spawned.pid, SIGKILL)
            Darwin.close(spawned.masterFD)
        }

        let output = readFromPTY(spawned.masterFD, until: "GRAFTTY_STDIN_TTY:", timeout: 2.0)
        #expect(output.contains("GRAFTTY_STDIN_TTY:yes"), "runtime child lost terminal stdin; output: \(output)")
    }

    @Test(
        """
        @spec TEAM-10.2: If a codex invocation names a non-interactive subcommand, requests help or version output, or supplies its own `--remote` endpoint, then the generated wrapper shall run codex directly without starting an app-server.
        """,
        arguments: [
            ["-c", "model=gpt-5", "exec", "prompt"],
            ["-C", "/repo", "exec", "prompt"],
            ["-a", "never", "exec", "prompt"],
            ["--enable", "some-feature", "review"],
            ["--disable=some-feature", "mcp", "list"],
            ["--remote-auth-token-env", "TOKEN", "doctor"],
            ["--add-dir", "/tmp/extra", "apply"],
            ["--image=/tmp/image.png", "review"],
            ["--image", "/tmp/image.png", "--help"],
            ["--help"],
            ["--version"],
            ["--remote", "unix:///tmp/external.sock"],
            ["--remote=unix:///tmp/external.sock"],
            ["review"],
            ["e", "prompt"],
            ["mcp", "list"],
            ["plugin", "list"],
            ["mcp-server"],
            ["app"],
            ["update"],
            ["doctor"],
            ["sandbox"],
            ["debug"],
            ["apply"],
            ["a"],
            ["archive", "thread-1"],
            ["delete", "thread-1"],
            ["unarchive", "thread-1"],
            ["cloud"],
            ["exec-server"],
            ["features"],
            ["help"],
        ]
    )
    func codexWrapperBypassesAppServerForNonInteractiveSubcommands(arguments: [String]) throws {
        let run = try runCodexWrapperClassifier(arguments)
        #expect(run.terminationStatus == 0)
        #expect(run.mode == "direct")
        #expect(run.forwardedArgs == arguments)
    }

    @Test(
        """
        @spec TEAM-10.1: When codex is invoked interactively — any option flags (known or unknown to the wrapper), a prompt, or arguments after `--` — the generated wrapper shall start a codex app-server and connect the TUI to it via `--remote`, so team-message delivery has a live app-server for the session.
        """,
        arguments: [
            ["--model", "gpt-5"],
            ["--yolo"],
            ["--full-auto"],
            ["--unknown-option"],
            ["--yolo", "--unknown-option", "a prompt"],
            ["--image", "/tmp/image.png", "review"],
            ["-i", "/tmp/image.png", "plugin", "list"],
            ["--image", "/tmp/image.png", "mcp", "list"],
            ["--image", "/tmp/image.png", "features", "list"],
            ["--", "review"],
            ["--", "--help"],
        ]
    )
    func codexWrapperUsesAppServerForFlagLedInteractiveInvocations(arguments: [String]) throws {
        let run = try runCodexWrapperClassifier(arguments)
        #expect(run.terminationStatus == 0)
        #expect(run.mode == "remote")
        #expect(run.forwardedArgs == ["--config=disable_paste_burst=true", "--no-alt-screen"] + arguments)
    }

    @Test("@spec AGENT-6.319: When launching the managed Codex TUI, the application shall disable timing-based paste detection by default so Return submits even when keyboard input arrives in a burst.")
    func codexKeyboardReturn() throws {
        let arguments = ["-c", "disable_paste_burst=false", "--", "prompt"]
        let run = try runCodexWrapperClassifier(arguments)
        #expect(run.terminationStatus == 0)
        #expect(run.mode == "remote")
        #expect(run.forwardedArgs == ["--config=disable_paste_burst=true", "--no-alt-screen"] + arguments)
    }

    @Test(
        "@spec AGENT-6.59: When the managed Codex wrapper launches the interactive Codex TUI, the application shall pass --no-alt-screen so the TUI runs inline and its transcript reaches terminal scrollback, and if the user already passed --no-alt-screen before any -- separator, then the application shall not pass it a second time.",
        arguments: [
            (["a prompt"], ["--no-alt-screen", "a prompt"]),
            (["resume"], ["--no-alt-screen", "resume"]),
            (["--", "--no-alt-screen"], ["--no-alt-screen", "--", "--no-alt-screen"]),
            (["--no-alt-screen", "a prompt"], ["--no-alt-screen", "a prompt"]),
            (["--model", "gpt-5", "--no-alt-screen"], ["--model", "gpt-5", "--no-alt-screen"]),
        ]
    )
    func codexWrapperRunsTUIInline(arguments: [String], expected: [String]) throws {
        let run = try runCodexWrapperClassifier(arguments)
        #expect(run.terminationStatus == 0)
        #expect(run.mode == "remote")
        #expect(run.forwardedArgs == ["--config=disable_paste_burst=true"] + expected)
    }

    @Test(
        "Generated Codex wrapper uses app-server for interactive resume and fork invocations.",
        arguments: [
            ["resume"],
            ["fork", "--last"],
        ]
    )
    func codexWrapperUsesAppServerForInteractiveSubcommands(arguments: [String]) throws {
        let run = try runCodexWrapperClassifier(arguments)
        #expect(run.terminationStatus == 0)
        #expect(run.mode == "remote")
        #expect(run.forwardedArgs == ["--config=disable_paste_burst=true", "--no-alt-screen"] + arguments)
    }

    @Test("Generated wrapper preserves runtime exit status after cleanup.")
    func wrapperPreservesRuntimeExitStatusAfterCleanup() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let wrapperDirectory = root.appendingPathComponent("wrapper-bin", isDirectory: true)
        let realDirectory = root.appendingPathComponent("real-bin", isDirectory: true)
        try FileManager.default.createDirectory(at: wrapperDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: realDirectory, withIntermediateDirectories: true)

        let fakeGraftty = root.appendingPathComponent("graftty")
        try writeExecutable(
            """
            #!/bin/sh
            exit 0
            """,
            to: fakeGraftty
        )

        let realCodex = realDirectory.appendingPathComponent("codex")
        try writeExecutable(
            fakeCodexScript(remoteBody: "exit 37"),
            to: realCodex
        )

        let wrapper = wrapperDirectory.appendingPathComponent("codex")
        try writeExecutable(
            AgentHookInstaller.codexWrapperScript(
                wrapperDirectory: wrapperDirectory.path,
                grafttyCLIPath: fakeGraftty.path,
                codexHomeDirectory: root.appendingPathComponent("codex-home", isDirectory: true).path
            ),
            to: wrapper
        )

        let process = Process()
        process.executableURL = wrapper
        process.environment = [
            "PATH": "\(wrapperDirectory.path):\(realDirectory.path):/bin:/usr/bin",
            "TERM": "xterm-256color",
        ]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 37)
    }

    private func writeExecutable(_ contents: String, to url: URL) throws {
        try Data(contents.utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o755))], ofItemAtPath: url.path)
    }

    /// Shared harness for the classifier tests: installs a generated codex
    /// wrapper alongside a fake codex, runs the wrapper with `arguments`,
    /// and returns the mode the fake recorded ("remote" when the wrapper
    /// injected its own app-server `--remote`, "direct" otherwise) plus the
    /// argv the fake received. Args are recorded one per line so a
    /// word-splitting regression is visible even for arguments containing
    /// spaces.
    private func runCodexWrapperClassifier(
        _ arguments: [String]
    ) throws -> (terminationStatus: Int32, mode: String, forwardedArgs: [String]) {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let wrapperDirectory = root.appendingPathComponent("wrapper-bin", isDirectory: true)
        let realDirectory = root.appendingPathComponent("real-bin", isDirectory: true)
        try FileManager.default.createDirectory(at: wrapperDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: realDirectory, withIntermediateDirectories: true)

        let fakeGraftty = root.appendingPathComponent("graftty")
        try writeExecutable("#!/bin/sh\nexit 0\n", to: fakeGraftty)

        let modeFile = root.appendingPathComponent("mode")
        let argsFile = root.appendingPathComponent("args")
        try writeExecutable(
            fakeCodexScript(remoteBody: """
            printf '%s\\n' "$GRAFTTY_FAKE_CODEX_MODE" > "$GRAFTTY_TEST_MODE_FILE"
            printf '%s\\n' "$@" > "$GRAFTTY_TEST_ARGS_FILE"
            exit 0
            """),
            to: realDirectory.appendingPathComponent("codex")
        )

        let wrapper = wrapperDirectory.appendingPathComponent("codex")
        try writeExecutable(
            AgentHookInstaller.codexWrapperScript(
                wrapperDirectory: wrapperDirectory.path,
                grafttyCLIPath: fakeGraftty.path,
                codexHomeDirectory: root.appendingPathComponent("codex-home", isDirectory: true).path
            ),
            to: wrapper
        )

        let process = Process()
        process.executableURL = wrapper
        process.arguments = arguments
        process.environment = [
            "PATH": "\(wrapperDirectory.path):\(realDirectory.path):/bin:/usr/bin",
            "GRAFTTY_TEST_MODE_FILE": modeFile.path,
            "GRAFTTY_TEST_ARGS_FILE": argsFile.path,
        ]
        try process.run()
        process.waitUntilExit()

        let mode = try String(contentsOf: modeFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var forwardedArgs = try String(contentsOf: argsFile, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        if forwardedArgs.last == "" {
            forwardedArgs.removeLast()
        }
        return (process.terminationStatus, mode, forwardedArgs)
    }

    private func runCodexWrapperCommand(
        arguments: [String],
        inheritManagedCodexHome: Bool,
        codexExitStatus: Int32 = 0,
        syncExitStatus: Int32 = 0,
        hooksDisabled: Bool = false,
        inheritCustomCodexHome: Bool = false,
        holdManagedHomeLock: Bool = false,
        createManagedHomeLock: Bool = false,
        makeManagedHomeUnwritable: Bool = false,
        codexTerminatesWithSIGTERM: Bool = false,
        lockCommandExitStatus: Int32? = nil,
        lockCommandTerminatesWithSIGTERM: Bool = false,
        lockCommandMissing: Bool = false
    ) throws -> (
        terminationStatus: Int32,
        forwardedArgs: [String],
        forwardedCodexHome: String,
        managedCodexHome: String,
        durableCodexHome: String,
        standardError: String,
        didSync: Bool,
        appServerConfig: String?,
        wasBlockedByManagedHomeLock: Bool,
        retainedServerLogs: [String]
    ) {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        // Keep Unix socket paths below sockaddr_un's length limit.
        let socketRoot = URL(fileURLWithPath: "/private/tmp/gw-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: socketRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: socketRoot) }
        let wrapperDirectory = root.appendingPathComponent("wrapper-bin", isDirectory: true)
        let realDirectory = root.appendingPathComponent("real-bin", isDirectory: true)
        let codexHome = root.appendingPathComponent("codex-home", isDirectory: true)
        let codexSource = root.appendingPathComponent("durable-codex-home", isDirectory: true)
        try FileManager.default.createDirectory(at: wrapperDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: realDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: codexSource, withIntermediateDirectories: true)
        let initialConfig = "model = \"fixture-model\"\n"
        try initialConfig.write(to: codexHome.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
        try (initialConfig + """
        [mcp_servers.fixture_server]
        url = "https://mcp.example.invalid/"
        """).write(to: codexSource.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)

        let syncMarker = root.appendingPathComponent("did-sync")
        let fakeGraftty = root.appendingPathComponent("graftty")
        try writeExecutable(
            """
            #!/bin/sh
            if [ "$1" = "internal" ] && [ "$2" = "sync-codex-home" ]; then
              printf 'sync\\n' > "$GRAFTTY_TEST_SYNC_MARKER"
              if [ "$GRAFTTY_TEST_SYNC_EXIT_STATUS" -ne 0 ]; then
                exit "$GRAFTTY_TEST_SYNC_EXIT_STATUS"
              fi
              if [ "$3" = "--trust-directory=/test worktree" ] || [ "$3" = "--trust-directory=." ]; then
                echo 'projects={ "/test worktree" = { trust_level = "trusted" } }'
              fi
              exec cp "$GRAFTTY_TEST_DURABLE_HOME/config.toml" "$GRAFTTY_TEST_MANAGED_HOME/config.toml"
            fi
            exit 0
            """,
            to: fakeGraftty
        )

        let argsFile = root.appendingPathComponent("args")
        let codexHomeFile = root.appendingPathComponent("forwarded-codex-home")
        let appServerConfigFile = root.appendingPathComponent("app-server-config")
        try writeExecutable(
            """
            #!/bin/sh
            printf '%s\\n' "${CODEX_HOME:-}" > "$GRAFTTY_TEST_CODEX_HOME_FILE"
            if [ "$1" = "--enable" ] && [ "$2" = "hooks" ] && [ "$3" = "app-server" ]; then
              cp "$CODEX_HOME/config.toml" "$GRAFTTY_TEST_APP_SERVER_CONFIG" || exit $?
              if [ "$6" = "-c" ] && [ "$7" = 'projects={ "/test worktree" = { trust_level = "trusted" } }' ] && [ "$#" = 7 ]; then
                echo '# one launch override' >> "$GRAFTTY_TEST_APP_SERVER_CONFIG"
              fi
              shift 3
              while [ "$#" -gt 0 ]; do
                if [ "$1" = "--listen" ]; then
                  shift
                  socket="${1#unix://}"
                  break
                fi
                shift
              done
              nc -lU "$socket" >/dev/null 2>&1 &
              nc_pid=$!
              trap 'kill "$nc_pid" 2>/dev/null || true; rm -f "$socket"; exit 0' TERM INT
              wait "$nc_pid"
              exit $?
            fi
            printf '%s\\n' "$@" > "$GRAFTTY_TEST_ARGS_FILE"
            if [ "$GRAFTTY_TEST_CODEX_SIGTERM" = "1" ]; then
              kill -TERM "$$"
            fi
            exit "$GRAFTTY_TEST_CODEX_EXIT_STATUS"
            """,
            to: realDirectory.appendingPathComponent("codex")
        )

        let wrapper = wrapperDirectory.appendingPathComponent("codex")
        let lockCommand: String
        let contended = root.appendingPathComponent("contended")
        // Probe the wrapper's actual descriptor. EX_TEMPFAIL from a
        // nonblocking attempt proves contention even on a slow runner.
        let waitForLock = """
            /usr/bin/lockf -s -t 0 9
            [ "$?" = 75 ] || exit 64
            : > "$GRAFTTY_TEST_CONTENDED"
            exec /usr/bin/lockf -s 9
            """
        if lockCommandMissing {
            lockCommand = root.appendingPathComponent("missing-lockf").path
            // flock -s is shared, but lockf -s means silent and exclusive.
            // Require the Linux exclusive mode, then translate for the Mac.
            try writeExecutable("""
                #!/bin/sh
                [ "$1" = "-x" ] && [ "$2" = "9" ] && [ "$#" = "2" ] || exit 64
                \(waitForLock)
                """, to: realDirectory.appendingPathComponent("flock"))
        } else if holdManagedHomeLock {
            let probe = root.appendingPathComponent("lockf")
            try writeExecutable("""
                #!/bin/sh
                [ "$1" = "-s" ] && [ "$2" = "9" ] && [ "$#" = "2" ] || exit 64
                \(waitForLock)
                """, to: probe)
            lockCommand = probe.path
        } else if let lockCommandExitStatus {
            let fakeLockCommand = root.appendingPathComponent("lockf")
            try writeExecutable(
                "#!/bin/sh\nexit \(lockCommandExitStatus)\n",
                to: fakeLockCommand
            )
            lockCommand = fakeLockCommand.path
        } else if lockCommandTerminatesWithSIGTERM {
            let fakeLockCommand = root.appendingPathComponent("lockf")
            try writeExecutable(
                "#!/bin/sh\nkill -TERM \"$$\"\n",
                to: fakeLockCommand
            )
            lockCommand = fakeLockCommand.path
        } else {
            lockCommand = "/usr/bin/lockf"
        }
        try writeExecutable(
            AgentHookInstaller.codexWrapperScript(
                wrapperDirectory: wrapperDirectory.path,
                grafttyCLIPath: fakeGraftty.path,
                codexHomeDirectory: codexHome.path,
                codexSourceDirectory: codexSource.path,
                codexLockCommandPath: lockCommand
            ),
            to: wrapper
        )

        let process = Process()
        process.executableURL = wrapper
        process.arguments = arguments
        var environment = [
            "PATH": "\(wrapperDirectory.path):\(realDirectory.path):/bin:/usr/bin",
            "HOME": root.path,
            "TMPDIR": socketRoot.path,
            "GRAFTTY_TEST_ARGS_FILE": argsFile.path,
            "GRAFTTY_TEST_CODEX_HOME_FILE": codexHomeFile.path,
            "GRAFTTY_TEST_SYNC_MARKER": syncMarker.path,
            "GRAFTTY_TEST_CONTENDED": contended.path,
            "GRAFTTY_TEST_SYNC_EXIT_STATUS": String(syncExitStatus),
            "GRAFTTY_TEST_DURABLE_HOME": codexSource.path,
            "GRAFTTY_TEST_MANAGED_HOME": codexHome.path,
            "GRAFTTY_TEST_APP_SERVER_CONFIG": appServerConfigFile.path,
            "GRAFTTY_TEST_CODEX_EXIT_STATUS": String(codexExitStatus),
            "GRAFTTY_TEST_CODEX_SIGTERM": codexTerminatesWithSIGTERM ? "1" : "0",
        ]
        if inheritManagedCodexHome {
            environment["CODEX_HOME"] = codexHome.path
        } else if inheritCustomCodexHome {
            environment["CODEX_HOME"] = root.appendingPathComponent("custom-codex-home").path
        }
        if hooksDisabled {
            environment["GRAFTTY_DISABLE_AGENT_HOOKS"] = "1"
        }
        process.environment = environment
        let stderr = Pipe()
        process.standardError = stderr

        var lockFD: Int32 = -1
        if holdManagedHomeLock || createManagedHomeLock {
            lockFD = Darwin.open(
                codexHome.appendingPathComponent(".graftty-mirror.lock").path,
                O_RDWR | O_CREAT,
                S_IRUSR | S_IWUSR
            )
            try #require(lockFD >= 0)
            if holdManagedHomeLock {
                try #require(flock(lockFD, LOCK_EX) == 0)
            } else {
                _ = Darwin.close(lockFD)
                lockFD = -1
            }
        }
        if makeManagedHomeUnwritable {
            try FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: Int16(0o555))],
                ofItemAtPath: codexHome.path
            )
        }
        defer {
            if makeManagedHomeUnwritable {
                try? FileManager.default.setAttributes(
                    [.posixPermissions: NSNumber(value: Int16(0o700))],
                    ofItemAtPath: codexHome.path
                )
            }
            if lockFD >= 0 {
                _ = flock(lockFD, LOCK_UN)
                _ = Darwin.close(lockFD)
            }
        }

        try process.run()
        let wasBlockedByManagedHomeLock: Bool
        if holdManagedHomeLock {
            wasBlockedByManagedHomeLock = waitUntil(timeout: 5) {
                FileManager.default.fileExists(atPath: contended.path)
            } && !waitUntil(timeout: 0.1) {
                FileManager.default.fileExists(atPath: argsFile.path)
            }
            _ = flock(lockFD, LOCK_UN)
            _ = Darwin.close(lockFD)
            lockFD = -1
        } else {
            wasBlockedByManagedHomeLock = false
        }
        process.waitUntilExit()

        var forwardedArgs = (try? String(contentsOf: argsFile, encoding: .utf8))?
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init) ?? []
        if forwardedArgs.last == "" {
            forwardedArgs.removeLast()
        }
        let standardError = String(
            data: stderr.fileHandleForReading.readDataToEndOfFile(),
            encoding: .utf8
        ) ?? ""
        return (
            process.terminationStatus,
            forwardedArgs,
            (try? String(contentsOf: codexHomeFile, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            codexHome.path,
            codexSource.path,
            standardError,
            FileManager.default.fileExists(atPath: syncMarker.path),
            try? String(contentsOf: appServerConfigFile, encoding: .utf8),
            wasBlockedByManagedHomeLock,
            ((try? FileManager.default.contentsOfDirectory(
                at: socketRoot.appendingPathComponent("graftty"),
                includingPropertiesForKeys: nil
            )) ?? []).map { $0.appendingPathComponent("server.log") }
                .filter { FileManager.default.fileExists(atPath: $0.path) }.map(\.path)
        )
    }

    private func fakeCodexScript(remoteBody: String) -> String {
        """
        #!/bin/sh
        if [ "$1" = "--enable" ] && [ "$2" = "hooks" ]; then
          shift 2
        fi
        if [ "$1" = "app-server" ]; then
          shift
          while [ "$#" -gt 0 ]; do
            if [ "$1" = "--listen" ]; then
              shift
              socket="${1#unix://}"
              break
            fi
            shift
          done
          nc -lU "$socket" >/dev/null 2>&1 &
          nc_pid=$!
          trap 'kill "$nc_pid" 2>/dev/null || true; rm -f "$socket"; exit 0' TERM INT
          wait "$nc_pid"
          exit $?
        fi
        GRAFTTY_FAKE_CODEX_MODE=direct
        if [ "$1" = "--remote" ]; then
          case "$2" in
            unix://*/graftty/c.*/s)
              shift 2
              GRAFTTY_FAKE_CODEX_MODE=remote
              ;;
          esac
        fi
        export GRAFTTY_FAKE_CODEX_MODE
        \(remoteBody)
        """
    }

    private func waitForFileContents(_ url: URL, timeout: TimeInterval) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let value = try? String(contentsOf: url, encoding: .utf8), !value.isEmpty {
                return value
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return nil
    }

    private func waitUntil(timeout: TimeInterval, predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return predicate()
    }

    private func readFromPTY(_ fd: Int32, until marker: String, timeout: TimeInterval) -> String {
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var output = ""
        var buffer = [UInt8](repeating: 0, count: 1024)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let count = buffer.withUnsafeMutableBufferPointer {
                Darwin.read(fd, $0.baseAddress, $0.count)
            }
            if count > 0 {
                output += String(bytes: buffer.prefix(count), encoding: .utf8) ?? ""
                if output.contains(marker) { return output }
            } else {
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
        return output
    }
}
