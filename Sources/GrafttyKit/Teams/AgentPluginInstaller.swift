#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if os(Linux)
import Glibc

// Declare the GNU directory-exchange extension explicitly for Linux toolchains.
@_silgen_name("renameat2")
private func exchangePluginDirectories(
    _ oldDirectoryFD: Int32, _ oldPath: UnsafePointer<CChar>,
    _ newDirectoryFD: Int32, _ newPath: UnsafePointer<CChar>, _ flags: UInt32
) -> Int32
#endif

/// Each hook runtime ships exactly one provider plugin.
public typealias AgentPluginProvider = TeamHookRuntime

public struct AgentPluginInstallStep: Equatable, Sendable {
    public let provider: AgentPluginProvider
    public let executable: String
    public let arguments: [String]

    public init(
        provider: AgentPluginProvider,
        executable: String,
        arguments: [String]
    ) {
        self.provider = provider
        self.executable = executable
        self.arguments = arguments
    }

    public var shellCommand: String {
        ([executable] + arguments)
            .map(Self.shellToken)
            .joined(separator: " ")
    }

    static func shellToken(_ value: String) -> String {
        let safe = CharacterSet.alphanumerics.union(
            CharacterSet(charactersIn: "_@%+=:,./-")
        )
        if !value.isEmpty,
           value.unicodeScalars.allSatisfy({ safe.contains($0) }) {
            return value
        }
        return "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }
}

public struct AgentPluginSetupPlan: Equatable, Sendable {
    public let rootDirectory: URL
    public let installSteps: [AgentPluginInstallStep]

    public func limited(to providers: [AgentPluginProvider]) -> Self {
        Self(rootDirectory: rootDirectory, installSteps: installSteps.filter { providers.contains($0.provider) })
    }

    public var commands: [String] {
        installSteps.map(\.shellCommand)
    }

    public var shellScript: String {
        commands.joined(separator: "\n")
    }
}

public struct AgentPluginInstallResult: Equatable, Sendable {
    public let step: AgentPluginInstallStep
    public let output: CLIOutput?
    public let errorDescription: String?

    public var succeeded: Bool { errorDescription == nil }
}

public struct AgentPluginInstallationReport: Equatable, Sendable {
    public let results: [AgentPluginInstallResult]

    public var succeeded: Bool {
        results.allSatisfy(\.succeeded)
    }

    public var summary: String {
        let successCount = results.count(where: \.succeeded)
        guard successCount != results.count else {
            let providers = Set(results.map(\.step.provider))
            if providers.count == 1, let provider = providers.first {
                return "Installed the \(provider.displayName) plugin. Start a new \(provider.displayName) session."
            }
            return "Installed all provider plugins. Start new agent sessions."
        }
        let failures = results.compactMap { result -> String? in
            guard let error = result.errorDescription else { return nil }
            return "\(result.step.provider.displayName): \(error)"
        }.joined(separator: " ")
        return "Installed \(successCount) of \(results.count) provider-plugin steps. \(failures)"
    }
}

public enum AgentPluginInstallerError: Error, Equatable {
    case bundledResourcesMissing
    case invalidPluginManifest
}

public enum AntigravityAutoInstallOutcome: Equatable, Sendable {
    case installed
    case optedOut
    case cliNotFound
}

/// @spec AGENT-6.172
/// Each provider's plugin shall report a status of one of: installed,
/// disabled, notInstalled, cliNotFound, error.
public enum AgentPluginProviderStatus: Equatable, Sendable {
    case installed
    case disabled
    case notInstalled
    case cliNotFound
    case error(String)
}

public struct AgentPluginInstaller: Sendable {
    private static let marketplaceProviders: [TeamHookRuntime] = [.codex, .claude]

    /// Bump when the integration changes enough to re-offer first-time setup
    /// to users who declined it. Completed installations refresh per app build.
    /// Revision 10: the plugins became the only agent integration, so users
    /// who declined revision 9 while legacy wrapper hooks still worked must
    /// be offered again.
    // Revision 11: unified agent creation and explicit parent cleanup instructions.
    // Revision 12: bundled graftty MCP server registration for Codex, Claude, and Antigravity.
    public static let integrationRevision = 12

    private let resourceRoot: URL?
    private let grafttyCLIPath: String
    private let pluginVersion: String?
    private let codexConfigurationURL: URL
    private let claudeSettingsURL: URL

    /// Native plugin caches key by manifest version. Give every app build a
    /// distinct cache version, including builds with only hook-path changes.
    public static var appBuildPluginVersion: String? {
        guard let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String else {
            return nil
        }
        return pluginVersion(forBuild: build)
            ?? bundledResourceRoot().flatMap(developmentPluginVersion(forResourcesAt:))
    }

    /// Development bundles may keep the same nonnumeric CFBundleVersion for
    /// many installs. Fingerprinting their bundled plugin bytes gives both
    /// native caches a stable version that changes with the actual skill.
    static func developmentPluginVersion(forResourcesAt root: URL) -> String? {
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
            return nil
        }
        let files = (enumerator.allObjects as? [URL] ?? []).sorted { $0.path < $1.path }
        var contents = Data()
        var fileCount = 0
        for file in files {
            guard let data = try? Data(contentsOf: file) else { continue }
            let relativePath = String(file.path.dropFirst(root.path.count))
            contents.append(contentsOf: relativePath.utf8)
            contents.append(0)
            contents.append(data)
            contents.append(0)
            fileCount += 1
        }
        guard fileCount > 0 else { return nil }
        let digest = SHA256.hash(data: contents)
        let suffix = digest.prefix(6).map { String(format: "%02x", $0) }.joined()
        return "0.0.0-dev.r\(suffix)"
    }

    public static func pluginVersion(forBuild build: String) -> String? {
        let parts = build.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count),
              parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else { return nil }
        let numbers = parts.compactMap { UInt($0) }
        guard numbers.count == parts.count else { return nil }
        return (numbers + Array(repeating: 0, count: 3 - numbers.count))
            .map(String.init).joined(separator: ".")
    }

    public init(
        resourceRoot: URL? = nil,
        grafttyCLIPath: String = "graftty",
        pluginVersion: String? = Self.appBuildPluginVersion,
        codexConfigurationURL: URL? = nil,
        claudeSettingsURL: URL? = nil
    ) {
        self.resourceRoot = resourceRoot
        self.grafttyCLIPath = grafttyCLIPath
        self.pluginVersion = pluginVersion
        let configuredHome = ProcessInfo.processInfo.environment["CODEX_HOME"].flatMap {
            $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true)
        }
        let home = configuredHome == CodexHomeMirror.defaultMirrorDirectory()
            ? CodexHomeMirror.defaultSourceDirectory()
            : configuredHome ?? CodexHomeMirror.defaultSourceDirectory()
        self.codexConfigurationURL = codexConfigurationURL ?? home.appendingPathComponent("config.toml")
        let claudeHome = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let claudeRoot = claudeHome.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude", isDirectory: true)
        self.claudeSettingsURL = claudeSettingsURL ?? claudeRoot.appendingPathComponent("settings.json")
    }

    /// Materializes an app-owned marketplace snapshot. Provider configuration
    /// remains untouched until installation or an automatic refresh runs.
    public func prepare(
        destinationRoot: URL = AppState.defaultDirectory
            .appendingPathComponent("agent-plugins", isDirectory: true)
    ) throws -> AgentPluginSetupPlan {
        guard let sourceRoot = resourceRoot ?? Self.bundledResourceRoot() else {
            throw AgentPluginInstallerError.bundledResourcesMissing
        }
        try FileManager.default.createDirectory(
            at: destinationRoot,
            withIntermediateDirectories: true
        )
        for provider in Self.marketplaceProviders {
            let source = sourceRoot.appendingPathComponent(provider.rawValue, isDirectory: true)
            guard FileManager.default.fileExists(atPath: source.path) else {
                throw AgentPluginInstallerError.bundledResourcesMissing
            }
            let destination = destinationRoot.appendingPathComponent(
                provider.rawValue,
                isDirectory: true
            )
            // The destination path is registered with the provider plugin
            // marketplaces, so it must never be observed missing or partially
            // written. Materialize into a staging sibling on the same volume,
            // then swap it into place atomically.
            let staging = destinationRoot.appendingPathComponent(
                ".staging-\(provider.rawValue)-\(UUID().uuidString)",
                isDirectory: true
            )
            defer { try? FileManager.default.removeItem(at: staging) }
            try materializeResource(source, at: staging)
            try materializeHookCommands(at: staging.appendingPathComponent("plugins/graftty/hooks/hooks.json"))
            try materializeMCPConfig(at: staging.appendingPathComponent("plugins/graftty/.mcp.json"))
            for path in [
                "skills/graftty/SKILL.md", "skills/graftty-team/SKILL.md",
                "skills/graftty-open/SKILL.md", "skills/graftty-preview/SKILL.md",
                "skills/graftty-why/SKILL.md", "skills/graftty-blocked/SKILL.md",
                "skills/project-setup/SKILL.md", "skills/remote-host/SKILL.md",
                ".\(provider.rawValue)-plugin/plugin.json",
                ".mcp.json",
            ] {
                let file = staging.appendingPathComponent("plugins/graftty/\(path)")
                let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
                guard attributes[.type] as? FileAttributeType == .typeRegular else {
                    throw AgentPluginInstallerError.bundledResourcesMissing
                }
            }
            try stampPluginVersion(
                at: staging.appendingPathComponent("plugins/graftty/.\(provider.rawValue)-plugin/plugin.json")
            )
            if FileManager.default.fileExists(atPath: destination.path) {
                #if os(Linux)
                // Foundation replacement cannot overwrite nonempty Linux
                // directories. Exchange both sibling trees atomically; the
                // deferred staging cleanup then removes the old snapshot.
                let result = staging.path.withCString { stagedPath in
                    destination.path.withCString { installedPath in
                        exchangePluginDirectories(AT_FDCWD, stagedPath, AT_FDCWD, installedPath, 2) // RENAME_EXCHANGE
                    }
                }
                guard result == 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno),
                        userInfo: [NSFilePathErrorKey: destination.path])
                }
                #else
                _ = try FileManager.default.replaceItemAt(
                    destination,
                    withItemAt: staging
                )
                #endif
            } else {
                try FileManager.default.moveItem(at: staging, to: destination)
            }
        }

        let codexRoot = destinationRoot.appendingPathComponent("codex", isDirectory: true).path
        let claudeRoot = destinationRoot.appendingPathComponent("claude", isDirectory: true).path
        return AgentPluginSetupPlan(
            rootDirectory: destinationRoot,
            installSteps: [
                AgentPluginInstallStep(
                    provider: .codex,
                    executable: "codex",
                    arguments: ["plugin", "marketplace", "add", codexRoot]
                ),
                AgentPluginInstallStep(
                    provider: .codex,
                    executable: "codex",
                    arguments: ["plugin", "add", "graftty@graftty"]
                ),
                AgentPluginInstallStep(
                    provider: .claude,
                    executable: "claude",
                    arguments: ["plugin", "marketplace", "add", claudeRoot]
                ),
                AgentPluginInstallStep(
                    provider: .claude,
                    executable: "claude",
                    arguments: ["plugin", "install", "graftty@graftty", "--scope", "user"]
                ),
                AgentPluginInstallStep(
                    provider: .claude,
                    executable: "claude",
                    arguments: ["plugin", "update", "graftty@graftty", "--scope", "user"]
                ),
            ]
        )
    }

    /// Antigravity copies a local plugin into its own profile. Stage it
    /// separately so existing Codex and Claude installations never require agy.
    public func installAntigravity(
        executor: any CLIExecutor = CLIRunner(),
        timeout: Duration = .seconds(60)
    ) async throws {
        guard let sourceRoot = resourceRoot ?? Self.bundledResourceRoot() else {
            throw AgentPluginInstallerError.bundledResourcesMissing
        }
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-antigravity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: staging) }
        let plugin = staging.appendingPathComponent("graftty", isDirectory: true)
        try materializeResource(sourceRoot.appendingPathComponent("antigravity"), at: plugin)
        let skills = sourceRoot.appendingPathComponent("codex/plugins/graftty/skills", isDirectory: true)
        let destination = plugin.appendingPathComponent("skills", isDirectory: true)
        try materializeResource(skills, at: destination)
        try materializeHookCommands(at: plugin.appendingPathComponent("hooks.json"))
        try materializeMCPConfig(at: plugin.appendingPathComponent("mcp_config.json"))
        try stampPluginVersion(at: plugin.appendingPathComponent("plugin.json"))
        _ = try await executor.run(command: TeamHookRuntime.antigravity.executable,
            args: ["plugin", "install", plugin.path], at: staging.path, timeout: timeout)
    }

    /// Native plugin caches key by manifest version, so every provider's
    /// manifest carries this build's version.
    private func stampPluginVersion(at manifestURL: URL) throws {
        guard let pluginVersion else { return }
        let contents = try Data(contentsOf: manifestURL)
        guard var manifest = try JSONSerialization.jsonObject(with: contents) as? [String: Any] else {
            throw AgentPluginInstallerError.invalidPluginManifest
        }
        manifest["version"] = pluginVersion
        try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
            .write(to: manifestURL)
    }

    /// Automatically installs or refreshes the Antigravity plugin when the
    /// `agy` CLI is available, unless the user explicitly disabled it in
    /// Antigravity. Returns `.cliNotFound` without throwing when `agy` is
    /// absent.
    public func autoInstallAntigravity(
        executor: any CLIExecutor = CLIRunner(),
        timeout: Duration = .seconds(60)
    ) async throws -> AntigravityAutoInstallOutcome {
        let enabled: Bool?
        do {
            enabled = try await antigravityPluginEnabled(executor: executor, timeout: timeout)
        } catch let error where Self.isMissingCLI(error) {
            return .cliNotFound
        }
        if enabled == false { return .optedOut }
        try await installAntigravity(executor: executor, timeout: timeout)
        return .installed
    }

    /// Whether Antigravity's inventory lists Graftty's plugin as enabled, or
    /// `nil` when it does not list the plugin.
    private func antigravityPluginEnabled(
        executor: any CLIExecutor,
        timeout: Duration
    ) async throws -> Bool? {
        let output = try await executor.run(
            command: TeamHookRuntime.antigravity.executable,
            args: ["plugin", "list", "--json"],
            at: FileManager.default.temporaryDirectory.path,
            timeout: timeout
        )
        let entries = try JSONDecoder().decode([AntigravityPluginEntry]?.self, from: Data(output.stdout.utf8)) ?? []
        let states = entries.filter { $0.name == "graftty" }.map(\.enabled)
        return states.isEmpty ? nil : !states.contains(false)
    }

    /// Graftty's launch wrappers exit 127 when no real CLI is on `PATH`.
    /// Also accepts the raw GNU `env` diagnostic from older executors.
    private static func isMissingCLI(_ error: Error) -> Bool {
        switch error {
        case CLIError.notFound:
            return true
        case CLIError.nonZeroExit(_, 127, let stderr):
            return stderr.contains("No such file or directory")
                || stderr.contains("graftty: unable to find real")
        default:
            return false
        }
    }

    /// Queries one provider's native plugin inventory and durable settings to
    /// report whether Graftty's plugin is installed, disabled, missing, or
    /// unavailable because the provider CLI is not on PATH.
    public func providerStatus(
        for provider: AgentPluginProvider,
        executor: any CLIExecutor = CLIRunner(),
        timeout: Duration = .seconds(15)
    ) async -> AgentPluginProviderStatus {
        do {
            switch provider {
            case .codex, .claude:
                let state = try await installedPlugins(
                    for: provider,
                    directory: FileManager.default.temporaryDirectory.path,
                    executor: executor,
                    timeout: timeout
                )
                if state.currentDisabled { return .disabled }
                if state.currentEnabled { return .installed }
                return .notInstalled
            case .antigravity:
                switch try await antigravityPluginEnabled(executor: executor, timeout: timeout) {
                case .some(true): return .installed
                case .some(false): return .disabled
                case .none: return .notInstalled
                }
            }
        } catch let error where Self.isMissingCLI(error) {
            return .cliNotFound
        } catch {
            return .error(Self.describe(error, action: "status check"))
        }
    }

    /// Probes every supported provider concurrently.
    public func providerStatuses(
        executor: any CLIExecutor = CLIRunner(),
        timeout: Duration = .seconds(15)
    ) async -> [AgentPluginProvider: AgentPluginProviderStatus] {
        await withTaskGroup(of: (AgentPluginProvider, AgentPluginProviderStatus).self) { group in
            for provider in TeamHookRuntime.allCases {
                group.addTask {
                    (provider, await self.providerStatus(for: provider, executor: executor, timeout: timeout))
                }
            }
            var result: [AgentPluginProvider: AgentPluginProviderStatus] = [:]
            for await (provider, status) in group {
                result[provider] = status
            }
            return result
        }
    }

    /// Prepares and installs the Graftty plugin for a single provider without
    /// touching other providers.
    public func install(
        provider: AgentPluginProvider,
        destinationRoot: URL = AppState.defaultDirectory
            .appendingPathComponent("agent-plugins", isDirectory: true),
        executor: any CLIExecutor = CLIRunner(),
        timeout: Duration = .seconds(60)
    ) async -> AgentPluginInstallationReport {
        if provider == .antigravity {
            let step = AgentPluginInstallStep(
                provider: .antigravity,
                executable: TeamHookRuntime.antigravity.executable,
                arguments: ["plugin", "install", "graftty"]
            )
            do {
                try await installAntigravity(executor: executor, timeout: timeout)
                return AgentPluginInstallationReport(results: [
                    AgentPluginInstallResult(step: step, output: nil, errorDescription: nil)
                ])
            } catch {
                return AgentPluginInstallationReport(results: [
                    AgentPluginInstallResult(step: step, output: nil, errorDescription: Self.describe(error))
                ])
            }
        }
        do {
            // Settings can ask for the manual commands while an install runs.
            // Both rewrite the snapshots the provider marketplaces point at,
            // so they take turns on the one queue.
            let plan = try await OffMainIO.run { try prepare(destinationRoot: destinationRoot) }
            let selected = AgentPluginSetupPlan(
                rootDirectory: plan.rootDirectory,
                installSteps: plan.installSteps.filter { $0.provider == provider }
            )
            return await installReplacingLegacy(selected, executor: executor, timeout: timeout)
        } catch {
            let step = AgentPluginInstallStep(provider: provider, executable: provider.executable, arguments: [])
            return AgentPluginInstallationReport(results: [
                AgentPluginInstallResult(step: step, output: nil, errorDescription: Self.describe(error))
            ])
        }
    }

    /// Prepares the local plugin snapshots and returns manual shell commands
    /// for all providers so users can inspect or run them in a terminal.
    public func manualCommandsScript(
        destinationRoot: URL = AppState.defaultDirectory
            .appendingPathComponent("agent-plugins", isDirectory: true)
    ) throws -> String {
        let plan = try prepare(destinationRoot: destinationRoot)
        let antigravityCommand = "\(AgentPluginInstallStep.shellToken(grafttyCLIPath)) agent install-antigravity"
        return plan.shellScript + "\n" + antigravityCommand
    }

    /// Package resources may be owned by root. Create the snapshot as the invoking
    /// user and expand bundled links so the provider can cache it independently.
    private func materializeResource(_ source: URL, at destination: URL, ancestors: Set<URL> = []) throws {
        let fm = FileManager.default
        let resolved = source.resolvingSymlinksInPath()
        let attributes = try fm.attributesOfItem(atPath: resolved.path)
        switch attributes[.type] as? FileAttributeType {
        case .typeDirectory where !ancestors.contains(resolved):
            try fm.createDirectory(at: destination, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let parents = ancestors.union([resolved])
            for child in try fm.contentsOfDirectory(at: resolved, includingPropertiesForKeys: nil) {
                try materializeResource(child, at: destination.appendingPathComponent(child.lastPathComponent), ancestors: parents)
            }
        case .typeRegular:
            let executable = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
            try Data(contentsOf: resolved).write(to: destination, options: .withoutOverwriting)
            try fm.setAttributes([.posixPermissions: executable & 0o111 == 0 ? 0o600 : 0o700], ofItemAtPath: destination.path)
        default:
            throw CocoaError(.fileReadInvalidFileName, userInfo: [NSFilePathErrorKey: source.path])
        }
    }

    private func materializeHookCommands(at hooksURL: URL) throws {
        let data = try Data(contentsOf: hooksURL)
        let document = try JSONSerialization.jsonObject(with: data)
        let commandPrefix = AgentPluginInstallStep.shellToken(grafttyCLIPath)

        func rewrite(_ value: Any) -> Any {
            if let dictionary = value as? [String: Any] {
                return dictionary.mapValues(rewrite)
            }
            if let array = value as? [Any] {
                return array.map(rewrite)
            }
            if let string = value as? String {
                return string.replacingOccurrences(
                    of: "graftty team hook",
                    with: "\(commandPrefix) team hook"
                )
            }
            return value
        }

        let rewritten = try JSONSerialization.data(
            withJSONObject: rewrite(document),
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        try rewritten.write(to: hooksURL, options: .atomic)
    }

    /// Rewrites `"command": "graftty"` in a provider MCP configuration to the
    /// raw, unquoted `grafttyCLIPath` because MCP hosts spawn `command` via
    /// `execve` / `posix_spawn` rather than evaluating a shell string.
    private func materializeMCPConfig(at configURL: URL) throws {
        let data = try Data(contentsOf: configURL)
        guard var document = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              var servers = document["mcpServers"] as? [String: Any] else {
            throw AgentPluginInstallerError.invalidPluginManifest
        }
        for (name, value) in servers {
            guard var entry = value as? [String: Any] else { continue }
            if entry["command"] as? String == "graftty" {
                entry["command"] = grafttyCLIPath
                servers[name] = entry
            }
        }
        document["mcpServers"] = servers
        let rewritten = try JSONSerialization.data(
            withJSONObject: document,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        try rewritten.write(to: configURL, options: .atomic)
    }

    /// Runs the structured installation plan only after the caller has
    /// obtained installation consent, including refreshes of that installation.
    /// Each step is a direct executable invocation,
    /// not a shell string, and failures do not prevent the other provider from
    /// being attempted.
    public func install(
        _ plan: AgentPluginSetupPlan,
        executor: any CLIExecutor = CLIRunner(),
        timeout: Duration = .seconds(60)
    ) async -> AgentPluginInstallationReport {
        var results: [AgentPluginInstallResult] = []
        for step in plan.installSteps {
            do {
                let output = try await executor.run(
                    command: step.executable,
                    args: step.arguments,
                    at: plan.rootDirectory.path,
                    timeout: timeout
                )
                results.append(AgentPluginInstallResult(
                    step: step,
                    output: output,
                    errorDescription: nil
                ))
            } catch {
                results.append(AgentPluginInstallResult(
                    step: step,
                    output: nil,
                    errorDescription: Self.describe(error)
                ))
            }
        }
        return AgentPluginInstallationReport(results: results)
    }

    /// Manual installation may replace an older Graftty Team plugin. Remove
    /// its hooks only after the new plugin is installed and enabled.
    public func installReplacingLegacy(
        _ plan: AgentPluginSetupPlan,
        executor: any CLIExecutor = CLIRunner(),
        timeout: Duration = .seconds(60)
    ) async -> AgentPluginInstallationReport {
        let installation = await install(plan, executor: executor, timeout: timeout)
        var results = installation.results
        for provider in Self.marketplaceProviders {
            let providerResults = installation.results.filter { $0.step.provider == provider }
            guard !providerResults.isEmpty, providerResults.allSatisfy(\.succeeded) else { continue }
            results.append(contentsOf: await verifyAndRemoveLegacy(
                for: provider, plan: plan, executor: executor, timeout: timeout
            ))
        }
        return AgentPluginInstallationReport(results: results)
    }

    /// Refresh only enabled, currently installed user plugins. Replaying the
    /// initial installation unconditionally would undo provider-side removal
    /// or disabling. Inventory failures remain retryable installation errors.
    public func refresh(
        _ plan: AgentPluginSetupPlan,
        executor: any CLIExecutor = CLIRunner(),
        timeout: Duration = .seconds(60)
    ) async -> AgentPluginInstallationReport {
        var results: [AgentPluginInstallResult] = []
        for provider in Self.marketplaceProviders {
            let listStep = Self.listStep(for: provider)
            do {
                guard plan.installSteps.contains(where: { $0.provider == provider }) else { continue }
                let state = try await installedPlugins(for: provider, plan: plan, executor: executor, timeout: timeout)
                guard !state.currentDisabled else { continue }
                guard state.currentEnabled || state.legacyEnabled else { continue }
                let steps = plan.installSteps.filter {
                    $0.provider == provider && (!state.currentEnabled || $0.arguments.prefix(2) != ["plugin", "install"])
                }
                let report = await install(
                    AgentPluginSetupPlan(rootDirectory: plan.rootDirectory, installSteps: steps),
                    executor: executor,
                    timeout: timeout
                )
                results.append(contentsOf: report.results)
                if report.succeeded {
                    results.append(contentsOf: await verifyAndRemoveLegacy(
                        for: provider, plan: plan, executor: executor, timeout: timeout
                    ))
                }
            } catch {
                results.append(AgentPluginInstallResult(
                    step: listStep, output: nil, errorDescription: Self.describe(error)
                ))
            }
        }
        return AgentPluginInstallationReport(results: results)
    }

    /// Native inventories may omit registrations after a marketplace drops
    /// their plugin name. Read each provider's durable registration too;
    /// a successful command alone does not prove the old registration is gone.
    private func installedPlugins(
        for provider: AgentPluginProvider,
        plan: AgentPluginSetupPlan,
        executor: any CLIExecutor,
        timeout: Duration
    ) async throws -> InstalledPlugins {
        try await installedPlugins(
            for: provider,
            directory: plan.rootDirectory.path,
            executor: executor,
            timeout: timeout
        )
    }

    private func installedPlugins(
        for provider: AgentPluginProvider,
        directory: String,
        executor: any CLIExecutor,
        timeout: Duration
    ) async throws -> InstalledPlugins {
        let step = Self.listStep(for: provider)
        let output = try await executor.run(
            command: step.executable, args: step.arguments,
            at: directory, timeout: timeout
        )
        var state = try Self.installedPlugins(for: provider, data: Data(output.stdout.utf8))
        let registrations: [String: Bool]
        do {
            switch provider {
            case .antigravity:
                registrations = [:]
            case .codex:
                registrations = CodexHomeMirror.pluginEnablement(
                    in: try String(contentsOf: codexConfigurationURL, encoding: .utf8)
                )
            case .claude:
                registrations = try JSONDecoder().decode(
                    ClaudePluginSettings.self, from: Data(contentsOf: claudeSettingsURL)
                ).enabledPlugins ?? [:]
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            registrations = [:]
        }
        state.currentDisabled = state.currentDisabled || registrations["graftty@graftty"] == false
        if let enabled = registrations["graftty-team@graftty"] {
            state.legacySettingsOnly = provider == .claude && !state.legacyInstalled
            state.legacyInstalled = true
            state.legacyEnabled = enabled
        }
        return state
    }

    private func verifyAndRemoveLegacy(
        for provider: AgentPluginProvider,
        plan: AgentPluginSetupPlan,
        executor: any CLIExecutor,
        timeout: Duration
    ) async -> [AgentPluginInstallResult] {
        let listStep = Self.listStep(for: provider)
        var results: [AgentPluginInstallResult] = []
        do {
            let state = try await installedPlugins(for: provider, plan: plan, executor: executor, timeout: timeout)
            guard state.currentEnabled, !state.currentDisabled else {
                throw PluginMigrationError.replacementNotEnabled
            }
            guard state.legacyInstalled else { return [] }
            var verified = state
            if !state.legacySettingsOnly {
                let removal = await install(
                    AgentPluginSetupPlan(rootDirectory: plan.rootDirectory, installSteps: [Self.legacyRemovalStep(for: provider)]),
                    executor: executor, timeout: timeout
                )
                results.append(contentsOf: removal.results)
                guard removal.succeeded else { return results }
                verified = try await installedPlugins(for: provider, plan: plan, executor: executor, timeout: timeout)
            }
            guard verified.currentEnabled, !verified.currentDisabled else {
                throw PluginMigrationError.replacementNotEnabled
            }
            if verified.legacySettingsOnly {
                // Claude refuses to uninstall a settings-only orphan because
                // it has no installed plugin record. Remove only its old flag
                // after verifying the replacement and native absence.
                try removeOrphanedClaudeRegistration()
                verified = try await installedPlugins(for: provider, plan: plan, executor: executor, timeout: timeout)
            }
            guard !verified.legacyInstalled else { throw PluginMigrationError.legacyStillInstalled }
            guard verified.currentEnabled, !verified.currentDisabled else {
                throw PluginMigrationError.replacementNotEnabled
            }
        } catch {
            results.append(AgentPluginInstallResult(step: listStep, output: nil, errorDescription: Self.describe(error)))
        }
        return results
    }

    private static let claudeSettingsMutationLock = NSLock()

    private func removeOrphanedClaudeRegistration() throws {
        try Self.claudeSettingsMutationLock.withLock {
            let original = try Data(contentsOf: claudeSettingsURL)
            let switches = try JSONDecoder().decode(ClaudePluginSettings.self, from: original).enabledPlugins ?? [:]
            guard switches["graftty@graftty"] != false else {
                throw PluginMigrationError.replacementNotEnabled
            }
            guard switches["graftty-team@graftty"] != nil else { return }
            guard var settings = try JSONSerialization.jsonObject(with: original) as? [String: Any],
                  var plugins = settings["enabledPlugins"] as? [String: Any] else {
                throw PluginMigrationError.invalidClaudeSettings
            }
            plugins.removeValue(forKey: "graftty-team@graftty")
            settings["enabledPlugins"] = plugins
            let updated = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            // Detect a settings edit made while encoding before replacing
            // the file, and retry rather than overwrite that edit.
            guard try Data(contentsOf: claudeSettingsURL) == original else {
                throw PluginMigrationError.claudeSettingsChanged
            }
            try updated.write(to: claudeSettingsURL, options: .atomic)
        }
    }

    private struct ClaudePluginSettings: Decodable {
        let enabledPlugins: [String: Bool]?
    }

    private enum PluginMigrationError: Error, CustomStringConvertible {
        case replacementNotEnabled
        case legacyStillInstalled
        case invalidClaudeSettings
        case claudeSettingsChanged

        var description: String {
            switch self {
            case .replacementNotEnabled: "new Graftty plugin is not enabled; migration is incomplete"
            case .legacyStillInstalled: "legacy Graftty Team plugin is still installed; migration is incomplete"
            case .invalidClaudeSettings: "Claude user settings are not a JSON object; migration is incomplete"
            case .claudeSettingsChanged: "Claude user settings changed during cleanup; migration will retry"
            }
        }
    }

    private struct InstalledPlugins {
        var currentEnabled: Bool
        var legacyEnabled: Bool
        var legacyInstalled: Bool
        var legacySettingsOnly = false
        var currentDisabled: Bool
    }

    private static func listStep(for provider: AgentPluginProvider) -> AgentPluginInstallStep {
        AgentPluginInstallStep(
            provider: provider,
            executable: provider.rawValue,
            arguments: provider == .codex
                ? ["plugin", "list", "--marketplace", "graftty", "--json"]
                : ["plugin", "list", "--json"]
        )
    }

    private static func legacyRemovalStep(for provider: AgentPluginProvider) -> AgentPluginInstallStep {
        AgentPluginInstallStep(
            provider: provider,
            executable: provider.rawValue,
            arguments: provider == .codex
                ? ["plugin", "remove", "graftty-team@graftty"]
                : ["plugin", "uninstall", "graftty-team@graftty", "--scope", "user"]
        )
    }

    private static func installedPlugins(for provider: AgentPluginProvider, data: Data) throws -> InstalledPlugins {
        switch provider {
        case .antigravity:
            return InstalledPlugins(currentEnabled: false, legacyEnabled: false, legacyInstalled: false, currentDisabled: false)
        case .codex:
            let entries = try JSONDecoder().decode(CodexPluginInventory.self, from: data).installed
            return InstalledPlugins(
                currentEnabled: entries.contains { $0.pluginId == "graftty@graftty" && $0.installed && $0.enabled },
                legacyEnabled: entries.contains { $0.pluginId == "graftty-team@graftty" && $0.installed && $0.enabled },
                legacyInstalled: entries.contains { $0.pluginId == "graftty-team@graftty" && $0.installed },
                currentDisabled: entries.contains { $0.pluginId == "graftty@graftty" && $0.installed && !$0.enabled }
            )
        case .claude:
            let entries = try JSONDecoder().decode([ClaudePluginEntry].self, from: data)
            return InstalledPlugins(
                currentEnabled: entries.contains { $0.id == "graftty@graftty" && $0.scope == "user" && $0.enabled },
                legacyEnabled: entries.contains { $0.id == "graftty-team@graftty" && $0.scope == "user" && $0.enabled },
                legacyInstalled: entries.contains { $0.id == "graftty-team@graftty" && $0.scope == "user" },
                currentDisabled: entries.contains { $0.id == "graftty@graftty" && $0.scope == "user" && !$0.enabled }
            )
        }
    }

    private struct CodexPluginInventory: Decodable {
        let installed: [Entry]
        struct Entry: Decodable {
            let pluginId: String
            let installed: Bool
            let enabled: Bool
        }
    }

    private struct ClaudePluginEntry: Decodable {
        let id: String
        let scope: String
        let enabled: Bool
    }

    private struct AntigravityPluginEntry: Decodable {
        let name: String
        let enabled: Bool
    }

    /// SwiftPM's flat bundle keeps resources at its root, but Foundation
    /// reports its `Resources` subdirectory (the web assets) as
    /// `resourceURL`; Swift Build nests them under `Contents/Resources`.
    /// Use whichever location actually holds the plugins.
    static func bundledResourceRoot(in bundle: Bundle = GrafttyKitResourceBundle.bundle) -> URL? {
        [bundle.resourceURL, bundle.bundleURL]
            .compactMap { $0?.appendingPathComponent("AgentPlugins", isDirectory: true) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private static func describe(_ error: Error, action: String = "installation") -> String {
        switch error {
        case CLIError.notFound(let command):
            return "\(command) was not found on Graftty's PATH."
        case CLIError.nonZeroExit(_, let exitCode, let stderr):
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return detail.isEmpty
                ? "\(action) exited with status \(exitCode)."
                : "\(action) exited with status \(exitCode): \(detail)"
        case CLIError.launchFailed(_, let message):
            return "\(action) could not start: \(message)"
        case CLIError.timedOut(_, let seconds):
            return "\(action) timed out after \(seconds) seconds."
        default:
            return String(describing: error)
        }
    }
}
