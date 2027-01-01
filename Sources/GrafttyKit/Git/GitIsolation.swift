import Foundation

/// Keeps host Git commands from running programs that a repository's configuration names.
/// A Dev Container can write that configuration at any time, so every override is fixed
/// before Git starts instead of being derived from what the repository contains.
enum GitIsolation {
    private static let transferCommands: Set = ["clone", "fetch", "ls-remote", "pull", "push"]
    private static let hookEvents = [
        "applypatch-msg", "commit-msg", "post-applypatch", "post-checkout", "post-commit", "post-index-change", "post-merge",
        "post-rewrite", "pre-applypatch", "pre-auto-gc", "pre-commit", "pre-merge-commit", "pre-push", "pre-rebase",
        "prepare-commit-msg", "reference-transaction",
    ]

    /// Adds the flags that configuration cannot override. Git uses the first configured upload-pack
    /// command, so a later `-c` loses to the repository's. Submodules have their own configuration.
    static func arguments(_ args: [String]) -> [String] {
        guard let index = commandIndex(args), ["fetch", "pull"].contains(args[index]) else { return args }
        return Array(args[...index]) + transferOptions + Array(args[(index + 1)...])
    }
    static let transferOptions = ["--no-recurse-submodules", "--upload-pack=git-upload-pack"]

    private static func commandIndex(_ args: [String]) -> Int? {
        var index = 0
        while index < args.count, args[index] == "-c" { index += 2 }
        return index < args.count ? index : nil
    }

    static func environment(
        for args: [String], at directory: String, using runner: CLIRunner, timeout: Duration?
    ) async -> [String: String] {
        let isTransfer = commandIndex(args).map { transferCommands.contains(args[$0]) } ?? false
        // `protocol.*.allow` in the repository would override any such setting made here, but not this variable.
        // Any command can fetch missing objects from a remote that the repository names. A remote on this
        // computer runs its upload-pack command here, so only commands that fix that command may use one.
        var environment = ["GIT_ALLOW_PROTOCOL": "https:http:ssh:graftty" + (isTransfer ? ":file" : "")]
        let settings = fixedSettings + (await PersonalGitSettings.shared.read(at: directory, using: runner, timeout: timeout))
        environment["GIT_CONFIG_COUNT"] = String(settings.count)
        for (index, setting) in settings.enumerated() {
            environment["GIT_CONFIG_KEY_\(index)"] = setting.key
            environment["GIT_CONFIG_VALUE_\(index)"] = setting.value
        }
        return environment
    }

    private static let fixedSettings: [PersonalGitSettings.Setting] = {
        // An empty value clears a list. The user's own entries follow these.
        var settings = [
            ("credential.helper", ""), ("core.askPass", ""), ("gc.recentObjectsHook", ""),
            ("gpg.program", "gpg"), ("gpg.x509.program", "gpgsm"), ("gpg.ssh.program", "ssh-keygen"), ("gpg.ssh.defaultKeyCommand", ""),
            ("alias.remote-graftty", relayCommand),
        ]
        // `remote.<name>.vcs` can name any allowed protocol, and Git looks for an alias when it has no such helper.
        settings += ["file", "http", "https", "ssh"].map { ("alias.remote-" + $0, "!false") }
        // Newer Git versions also read hooks from configuration, which core.hooksPath does not disable.
        settings += hookEvents.map { ("hook.\($0).enabled", "false") }
        return settings.map { .init(key: $0.0, value: $0.1) }
    }()

    /// A host without its own sign-in reaches origin through this helper.
    private static var relayCommand: String {
        let paths = [Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/graftty").path, HostSetup.cliPath]
        guard let path = paths.first(where: FileManager.default.isExecutableFile) else { return "!false" }
        return "!" + WorktreeAgentLaunchCommand.shellLiteral(path) + " internal git-relay"
    }
}

/// The user's own credential helpers, password prompt and signing programs.
actor PersonalGitSettings {
    struct Setting { let key, value: String }
    private struct Key: Hashable { let directory: String; let environment: [String: String] }
    private struct Entry { let settings: [Setting]; let expires: ContinuousClock.Instant }

    static let shared = PersonalGitSettings()
    private var entries: [Key: Entry] = [:]

    /// Reads from the repository's directory, because the user's configuration can depend on it.
    /// Polling runs several commands per repository, so a result is reused briefly.
    func read(at directory: String, using runner: CLIRunner, timeout: Duration?) async -> [Setting] {
        let key = Key(directory: directory, environment: runner.environment)
        let now = ContinuousClock.now
        if let entry = entries[key], entry.expires > now { return entry.settings }
        let pattern = #"^(credential\.(.*\.)?helper|core\.askpass|gpg\.(.*\.)?program|gpg\.ssh\.defaultkeycommand|gc\.recentobjectshook)$"#
        // Git exits with 1 when nothing matches.
        guard let output = try? await runner.capture(command: "git",
                args: ["config", "--null", "--show-scope", "--get-regexp", pattern], at: directory, timeout: min(timeout ?? .seconds(5), .seconds(5))),
              output.exitCode <= 1 else { return [] }
        let fields = output.stdout.split(separator: "\0", omittingEmptySubsequences: false).dropLast()
        var settings: [Setting] = []
        for index in stride(from: 0, to: fields.count - 1, by: 2) where !["local", "worktree"].contains(fields[index]) {
            let parts = fields[index + 1].split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2 { settings.append(.init(key: String(parts[0]), value: String(parts[1]))) }
        }
        entries = entries.filter { $0.value.expires > now }
        entries[key] = Entry(settings: settings, expires: now + .seconds(60))
        return settings
    }
}
