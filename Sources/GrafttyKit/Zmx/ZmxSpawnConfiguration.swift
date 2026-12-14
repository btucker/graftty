import Foundation

/// Structured parameters for spawning the short-lived native `zmx attach`
/// client that backs a host-managed terminal surface.
public struct ZmxSpawnConfiguration: Sendable, Equatable {
    public let sessionName: String
    public let argv: [String]
    public let env: [String: String]
    public let workingDirectory: URL
    /// True when this spawn installs shell integration that emits the
    /// first-PWD readiness signal consumed by `TerminalManager`.
    public let shellReadySignalAvailable: Bool
    public var initialWindowSize: PtyProcess.WindowSize? = nil
    /// False when the shell runs where this host's paths do not reach, such
    /// as inside a dev container, so a file the host writes is one the
    /// shell cannot open (IOS-11.33).
    public var sharesHostFileSystem = true

    /// The shell init shim owns startup instead of renderer-driven typing.
    public var runsInitialCommand: Bool { env["GRAFTTY_INITIAL_COMMAND"] != nil }
    public var startupReceipt: URL? {
        env["GRAFTTY_STARTUP_RECEIPT"].map { URL(fileURLWithPath: $0) }
    }

    /// Only check absolute paths on the execution host, and only before a
    /// new spawn. A running daemon does not need its login shell on disk.
    public var shellLaunchFailure: String? {
        guard sharesHostFileSystem else { return nil }
        let wrapper = argv.count == 4 && argv[1] == "attach" ? argv.last : nil
        for path in [env["SHELL"], wrapper].compactMap({ $0 }) where path.hasPrefix("/") {
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &directory),
                  !directory.boolValue, FileManager.default.isExecutableFile(atPath: path) else {
                return "Cannot start shell. Check that \(path) exists and is executable."
            }
        }
        return nil
    }

    public static func make(
        launcher: ZmxLauncher,
        paneSessionID: PaneSessionID,
        worktreePath: String,
        socketPath: String,
        processEnv: [String: String],
        bundleURL: URL,
        ghosttyResourcesDir: String?,
        agentHooksDisabled: Bool,
        agentHooksRoot: URL,
        initialCommand: String? = nil,
        startupReceipt: URL? = nil
    ) -> ZmxSpawnConfiguration {
        let sessionName = launcher.sessionName(for: paneSessionID)
        let rawUserShell = processEnv["SHELL"] ?? "/bin/sh"
        let hooksEnabled = !agentHooksDisabled
        let shellBasename = (rawUserShell as NSString).lastPathComponent

        var env = launcher.subprocessEnv(from: processEnv)
        env.removeValue(forKey: "GRAFTTY_AGENT_HOOKS_BIN")
        env.removeValue(forKey: "ZDOTDIR")
        env.removeValue(forKey: "GHOSTTY_ZSH_ZDOTDIR")
        env.removeValue(forKey: "GRAFTTY_INITIAL_COMMAND")
        env.removeValue(forKey: "GRAFTTY_STARTUP_RECEIPT")
        env.removeValue(forKey: "GRAFTTY_SLEEP_STATE_FILE")
        if hooksEnabled, shellBasename == "zsh" {
            env["GRAFTTY_SLEEP_STATE_FILE"] = ShellSleepActivity.file(directory: launcher.zmxDir, session: sessionName).path
        }
        let shellRunsCommand = initialCommand != nil && ["zsh", "bash"].contains(shellBasename)
        if shellRunsCommand {
            env["GRAFTTY_INITIAL_COMMAND"] = initialCommand
            env["GRAFTTY_STARTUP_RECEIPT"] = startupReceipt?.path
        }
        env["GRAFTTY_SOCK"] = socketPath
        let helper = bundleURL.pathExtension == "app"
            ? bundleURL.appendingPathComponent("Contents/Helpers/graftty")
            : bundleURL.appendingPathComponent("graftty")
        if FileManager.default.isExecutableFile(atPath: helper.path) { env["GRAFTTY_AGENT_CLI"] = helper.path }
        // ZMX-6.6: zmx's no-command default-login-spawn reads $SHELL from
        // its env to decide what binary to exec. Set it explicitly so the
        // resolved user shell is used regardless of what the parent
        // process inherited.
        env["SHELL"] = rawUserShell
        applyTerminalCapabilities(
            env: &env,
            ghosttyResourcesDir: ghosttyResourcesDir
        )

        let sanitizedPath = BundlePathSanitizer.sanitized(
            currentPath: processEnv["PATH"] ?? "",
            bundleURL: bundleURL
        )
        if hooksEnabled {
            let hookBin = AgentHookInstaller.binDirectory(rootDirectory: agentHooksRoot).path
            env["GRAFTTY_AGENT_HOOKS_BIN"] = hookBin
            env["PATH"] = "\(hookBin):\(sanitizedPath)"
        } else {
            env["PATH"] = sanitizedPath
        }

        applyZshShellIntegration(
            env: &env,
            userShellPath: rawUserShell,
            ghosttyResourcesDir: ghosttyResourcesDir
        )
        if hooksEnabled || shellRunsCommand, shellBasename == "zsh" {
            let zshInitDir = AgentHookInstaller
                .zshInitDirectory(rootDirectory: agentHooksRoot)
                .path
            if env["ZDOTDIR"] != nil {
                // Ghostty integration active (ZMX-6.3): its .zshenv restores
                // ZDOTDIR from GHOSTTY_ZSH_ZDOTDIR and sources our shim.
                env["GHOSTTY_ZSH_ZDOTDIR"] = zshInitDir
            } else {
                // ZMX-6.9: no Ghostty resources on this machine — point
                // ZDOTDIR straight at the agent-hook zsh init so the
                // wrapper-bin PATH shim (ZMX-6.8) still runs. Without it,
                // the spawn-time PATH prepend is the only defense and
                // /etc/zprofile's path_helper demotes the wrapper bin to
                // the PATH tail in the login shell zmx spawns.
                env["ZDOTDIR"] = zshInitDir
            }
        }

        // ZMX-6.6/6.7: For non-bash shells (and bash with hooks disabled),
        // omit the positional shell argument so zmx's documented default
        // applies — it spawns $SHELL as a login shell, which sources the
        // profile chain (~/.zprofile, ~/.bash_profile) before the rc file.
        // For bash-with-hooks, keep the positional pointing at the launcher
        // script because login bash discards `--rcfile`.
        let argv: [String]
        if let wrappedShell = AgentHookInstaller.loginSpawnPositionalShell(
            rawUserShell: rawUserShell,
            hooksEnabled: hooksEnabled || shellRunsCommand,
            rootDirectory: agentHooksRoot
        ) {
            argv = launcher.attachArgv(sessionName: sessionName, userShell: wrappedShell)
        } else {
            argv = launcher.attachArgv(sessionName: sessionName)
        }

        return ZmxSpawnConfiguration(
            sessionName: sessionName,
            argv: argv,
            env: env,
            workingDirectory: URL(fileURLWithPath: worktreePath, isDirectory: true),
            shellReadySignalAvailable: shellBasename == "zsh"
                && !(ghosttyResourcesDir?.isEmpty ?? true)
        )
    }

    /// Apply the terminal-capability env (TERM, COLORTERM, TERM_PROGRAM,
    /// TERMINFO when ghostty-terminfo is available) so the inner shell
    /// emits truecolor and unlocks ghostty-specific terminfo features, and
    /// keep Claude Code out of the alternate screen.
    /// Shared between the host-managed pane path (`make`) and the WebSocket
    /// bridge (`WebSession.start`) so whichever `zmx attach` wins the
    /// create-session race produces a shell with identical terminal
    /// capabilities — WEB-4.10.
    static func applyTerminalCapabilities(
        env: inout [String: String],
        ghosttyResourcesDir: String?
    ) {
        // A GUI launcher or test runner can suppress its own tool output.
        // That preference must not disable colors in the interactive terminal.
        // The user's shell startup files can still opt into NO_COLOR.
        env.removeValue(forKey: "NO_COLOR")
        // AGENT-6.60: Graftty supports only inline agent TUIs. Claude's
        // fullscreen mode keeps the transcript in the alternate screen, so
        // it never reaches the scrollback that history and jumps depend on.
        env["CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN"] = "1"
        // AGENT-6.165: always save Claude's session, so a pane's agent can be resumed.
        env["CLAUDE_CODE_FORCE_SESSION_PERSISTENCE"] = "1"
        let terminfoDir = ghosttyResourcesDir.flatMap(availableGhosttyTerminfoDir)
        setDefault("TERM", in: &env, to: terminfoDir == nil ? "xterm-256color" : "xterm-ghostty")
        setDefault("COLORTERM", in: &env, to: "truecolor")
        setDefault("TERM_PROGRAM", in: &env, to: "ghostty")

        if let terminfoDir {
            setDefault("TERMINFO", in: &env, to: terminfoDir.path)
        }
    }

    /// Apply Ghostty's zsh shell-integration env. Sets `ZDOTDIR` to
    /// ghostty's `shell-integration/zsh` dir so the spawned zsh sources
    /// ghostty's prompt hooks — which emit OSC 7 (PWD) and OSC 133 (prompt
    /// marks). Without those, `TerminalManager`'s `onShellReady` callback
    /// never fires, the `maybeRunDefaultCommand` flow never types the
    /// user's configured command, and shell-integration attention pings
    /// stay silent.
    ///
    /// Shared between the host-managed pane path (`make`) and the
    /// WebSocket bridge (`WebSession.start`) — the bridge needs it because
    /// its `zmx attach` can win the create-session race against the
    /// matching host pane's attach (the host pane spends seconds inside
    /// `git worktree add` before its attach starts). WEB-4.10.
    static func applyZshShellIntegration(
        env: inout [String: String],
        userShellPath: String,
        ghosttyResourcesDir: String?
    ) {
        guard let ghosttyResourcesDir, !ghosttyResourcesDir.isEmpty else { return }
        let shellBasename = (userShellPath as NSString).lastPathComponent
        guard shellBasename == "zsh" else { return }
        env["ZDOTDIR"] = (ghosttyResourcesDir as NSString)
            .appendingPathComponent("shell-integration/zsh")
    }

    private static func setDefault(_ key: String, in env: inout [String: String], to value: String) {
        guard env[key]?.isEmpty ?? true else { return }
        env[key] = value
    }

    private static func availableGhosttyTerminfoDir(from resourcesDir: String) -> URL? {
        let resourcesURL = URL(fileURLWithPath: resourcesDir, isDirectory: true)
        let terminfoURL = resourcesURL
            .deletingLastPathComponent()
            .appendingPathComponent("terminfo", isDirectory: true)
        let compiledEntry = terminfoURL
            .appendingPathComponent("78", isDirectory: true)
            .appendingPathComponent("xterm-ghostty")
        let sourceEntry = terminfoURL.appendingPathComponent("ghostty.terminfo")

        guard FileManager.default.fileExists(atPath: compiledEntry.path)
            || FileManager.default.fileExists(atPath: sourceEntry.path) else {
            return nil
        }
        return terminfoURL
    }
}
