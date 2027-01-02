import Foundation

/// Keeps host Git commands from running programs that a repository's configuration names.
/// A Dev Container can write that configuration at any time, so every override is fixed
/// before Git starts instead of being derived from what the repository contains.
enum GitIsolation {
    private static let transferCommands: Set = ["clone", "fetch", "ls-remote", "pull", "push"]
    /// These never sign in or check a signature. Reading the user's programs for them would take another Git process.
    private static let localQueries: Set = [
        "branch", "check-ignore", "check-ref-format", "config", "for-each-ref", "merge-base", "remote", "rev-list", "rev-parse",
        "show-ref", "status", "symbolic-ref",
    ]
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

    /// `remotes.<name>` can turn a name into a group, and Git then drops the upload-pack option.
    /// Git refuses groups when it reads refspecs from its input, so that input must be empty.
    static func refusingRemoteGroups(_ args: [String]) -> [String] {
        guard let index = commandIndex(args), args[index] == "fetch" else { return args }
        return Array(args[...index]) + ["--stdin"] + Array(args[(index + 1)...])
    }

    /// A submodule has its own configuration, and Git runs its filters to see whether its files changed.
    static func ignoringSubmoduleFiles(_ args: [String], at directory: String) -> [String] {
        guard let index = commandIndex(args), ["diff", "status"].contains(args[index]),
              containerCheckout(for: args, at: directory) != nil else { return args }
        return Array(args[...index]) + ["--ignore-submodules=dirty"] + Array(args[(index + 1)...])
    }

    /// The project at `directory` when Git must use a clean copy of its settings. Commands that read or change settings, or
    /// that report the repository's location, need the project's own directory. They run none of its programs.
    static func containerCheckout(for args: [String], at directory: String) -> DevContainerProjects.Checkout? {
        guard let index = commandIndex(args), !["config", "remote"].contains(args[index]),
              !(args[index] == "worktree" && ["list", "prune", "repair"].contains(args.dropFirst(index + 1).first)),
              !(args[index] == "rev-parse" && args.contains { ["--git-common-dir", "--git-path"].contains($0) }) else { return nil }
        return DevContainerProjects.shared.checkout(at: directory)
    }

    private static func commandIndex(_ args: [String]) -> Int? {
        var index = 0
        while index < args.count, ["-c", "--no-optional-locks"].contains(args[index]) { index += args[index] == "-c" ? 2 : 1 }
        return index < args.count ? index : nil
    }

    static func environment(
        for args: [String], at directory: String, using runner: CLIRunner, timeout: Duration?
    ) async throws -> [String: String] {
        let inherited = CLIRunner.enrichedEnvironment().merging(runner.environment) { $1 }
        let command = commandIndex(args).map { args[$0] } ?? ""
        async let personalSettings = localQueries.contains(command)
            ? [] : PersonalGitSettings.shared.read(at: directory, using: runner, timeout: timeout)
        var environment = [
            // `protocol.*.allow` in the repository would override any such setting made here, but not this variable.
            "GIT_ALLOW_PROTOCOL": "https:http:ssh:git:graftty",
            // Git ignores `core.gitProxy` when this variable exists.
            "GIT_PROXY_COMMAND": inherited["GIT_PROXY_COMMAND"] ?? "",
        ]
        if let checkout = containerCheckout(for: args, at: directory) {
            environment["GIT_COMMON_DIR"] = try await CleanGitDirectories.shared.path(for: checkout, using: runner, timeout: timeout)
        }
        // Any command can fetch missing objects, and Git then takes the upload-pack command from the repository.
        // A remote on this computer runs that command here. A command may therefore use such a remote or
        // fetch missing objects, but not both. Either choice is safe if the repository changes meanwhile.
        if transferCommands.contains(command), !(await hasNetworkOrigin(at: directory, using: runner, timeout: timeout)) {
            environment["GIT_ALLOW_PROTOCOL"]? += ":file"
            environment["GIT_NO_LAZY_FETCH"] = "1"
        }
        let settings = fixedSettings + [.init(key: "core.askPass", value: inherited["SSH_ASKPASS"] ?? "")] + (try await personalSettings)
        let first = max(0, inherited["GIT_CONFIG_COUNT"].flatMap { Int($0) } ?? 0)
        environment["GIT_CONFIG_COUNT"] = String(first + settings.count)
        // A caller that replaces the whole environment needs the entries that the count includes.
        environment.merge(inherited.filter { $0.key.hasPrefix("GIT_CONFIG_KEY_") || $0.key.hasPrefix("GIT_CONFIG_VALUE_") }) { $1 }
        for (index, setting) in zip(first..., settings) {
            environment["GIT_CONFIG_KEY_\(index)"] = setting.key
            environment["GIT_CONFIG_VALUE_\(index)"] = setting.value
        }
        return environment
    }

    private static func hasNetworkOrigin(at directory: String, using runner: CLIRunner, timeout: Duration?) async -> Bool {
        guard let output = try? await runner.capture(command: "git", args: ["remote", "get-url", "origin"], at: directory, timeout: timeout),
              output.exitCode == 0, !output.stdout.hasPrefix("file://") else { return false }
        // Git reads an address as a path unless a colon comes before the first slash.
        return output.stdout.first { $0 == ":" || $0 == "/" } == ":"
    }

    private static let fixedSettings: [PersonalGitSettings.Setting] = {
        // An empty value clears a list. The user's own entries follow these.
        var settings = [
            ("credential.helper", ""),
            // Maintenance runs every `gc.recentObjectsHook`, and an empty value does not clear that list.
            ("maintenance.auto", "false"),
            // What Git does without this setting.
            ("core.alternateRefsCommand", #"f() { git --git-dir="$1" for-each-ref --format="%(objectname)"; }; f"#),
            ("gpg.program", "gpg"), ("gpg.x509.program", "gpgsm"), ("gpg.ssh.program", "ssh-keygen"), ("gpg.ssh.defaultKeyCommand", ""),
            ("alias.remote-graftty", relayCommand),
        ]
        // `remote.<name>.vcs` can name any allowed protocol, and Git looks for an alias when it has no such helper.
        settings += ["file", "git", "http", "https", "ssh"].map { ("alias.remote-" + $0, "!false") }
        // Git 2.54 and later also read hooks from configuration, which core.hooksPath does not disable.
        // These settings need Git 2.55. Git 2.54 can only disable a hook by the name that the repository chose.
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
    /// Throws when Git does not answer, because the command would then fail for lack of a sign-in.
    func read(at directory: String, using runner: CLIRunner, timeout: Duration?) async throws -> [Setting] {
        let key = Key(directory: directory, environment: runner.environment)
        let now = ContinuousClock.now
        if let entry = entries[key], entry.expires > now { return entry.settings }
        let pattern = #"^(credential\.(.*\.)?helper|core\.askpass|gpg\.(.*\.)?program|gpg\.ssh\.defaultkeycommand)$"#
        // Git exits with 1 when nothing matches.
        let output = try await runner.capture(command: "git", args: ["config", "--null", "--show-scope", "--get-regexp", pattern],
                                              at: directory, timeout: timeout)
        guard output.exitCode <= 1 else { return [] }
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
