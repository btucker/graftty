import Foundation
import GrafttyProtocol

/// Installs the existing provider plugin plan only when agent setup is
/// explicitly requested. Plain terminal hosting never depends on providers.
public actor HostAgentSetup {
    private let configuration: HostConfiguration
    private let executor: (any CLIExecutor)?
    private let installer: AgentPluginInstaller?
    private var configured: Set<TeamHookRuntime> = []
    private var tail: Task<Void, Error>?
    public init(configuration: HostConfiguration, executor: (any CLIExecutor)? = nil,
                installer: AgentPluginInstaller? = nil) {
        self.configuration = configuration
        self.executor = executor
        self.installer = installer
    }

    /// Receives only plugin configuration from an authenticated bootstrap shell.
    public static func installPluginProfile(from input: FileHandle, configuration: HostConfiguration) async throws -> [ClaudeProfileSkippedSkill] {
        var bytes = Data()
        while let chunk = try input.read(upToCount: 65536), !chunk.isEmpty {
            guard bytes.count + chunk.count <= RemoteProjectEnvironment.maximumBytes else { throw RemoteSkillError("The plugin profile exceeds the transfer limit.") }
            bytes.append(chunk)
        }
        let profile = try JSONDecoder().decode(RemoteProjectEnvironment.self, from: bytes)
        guard profile.provider != nil, profile.author.entries.isEmpty else { throw RemoteSkillError("Expected a provider plugin inventory.") }
        let root = configuration.stateDirectory.appendingPathComponent("plugin-marketplaces")
        let skipped = try await OffMainIO.run { try profile.installUserSkills(lockRoot: root, overwriteExistingSkills: profile.overwriteExistingSkills == true) }
        guard !profile.plugins.isEmpty else { return skipped }
        return try await skipped + profile.installPlugins(root: root, executor: RemoteProjectEnvironment.executor())
    }

    public func ensure(_ runtime: TeamHookRuntime) async throws {
        if configured.contains(runtime) { return }
        let previous = tail
        let configuration = configuration
        let executor = executor
        let installer = installer
        let task = Task {
            _ = try? await previous?.value
            try await Self.install(configuration: configuration, provider: runtime,
                                   executor: executor, installer: installer, preservingDisabled: true)
        }
        tail = task
        try await task.value
        configured.insert(runtime)
    }

    public static func install(configuration: HostConfiguration, provider: TeamHookRuntime? = nil,
                               executor: (any CLIExecutor)? = nil, installer: AgentPluginInstaller? = nil,
                               preservingDisabled: Bool = false) async throws {
        let cli = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
            .deletingLastPathComponent().appendingPathComponent("graftty").path
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/graftty").path
        let installer = installer ?? AgentPluginInstaller(grafttyCLIPath: FileManager.default.isExecutableFile(atPath: bundled) ? bundled : cli)
        let resolvedExecutor: any CLIExecutor
        if let executor {
            resolvedExecutor = executor
        } else {
            #if os(Linux)
            let home = NSHomeDirectory()
            let loginPath = try await HostAgentEnvironment.loginPath(shellPath: configuration.shell, home: home)
            let path = HostAgentEnvironment.path(
                inheritedPath: ProcessInfo.processInfo.environment["PATH"] ?? "/usr/local/bin:/usr/bin:/bin",
                home: home, loginPath: loginPath)
            resolvedExecutor = HostAgentEnvironment.executor(path: path, base: CLIRunner())
            #else
            resolvedExecutor = CLIRunner()
            #endif
        }
        if preservingDisabled, let provider, await installer.providerStatus(for: provider, executor: resolvedExecutor) == .disabled { return }
        if provider == .antigravity {
            do { try await installer.installAntigravity(executor: resolvedExecutor) }
            catch {
                throw HostRuntimeError.invalid("Install and authenticate the Antigravity CLI on the host, then retry. \(error)")
            }
            return
        }
        let plan: AgentPluginSetupPlan
        do { plan = try installer.prepare(destinationRoot: configuration.stateDirectory.appendingPathComponent("agent-plugins")) }
        catch { throw HostRuntimeError.invalid("Graftty agent plugin resources are missing or unreadable: \(error). Reinstall the host package.") }
        let selected = AgentPluginSetupPlan(rootDirectory: plan.rootDirectory, installSteps: plan.installSteps.filter {
            provider == nil || $0.provider == provider
        })
        let report = await installer.installReplacingLegacy(selected, executor: resolvedExecutor)
        guard report.succeeded else {
            let failures = report.results.filter { !$0.succeeded }.map {
                "\($0.step.provider.displayName): \($0.errorDescription ?? "plugin install failed")"
            }.joined(separator: "; ")
            throw HostRuntimeError.invalid("Install and authenticate the requested provider CLI, then run graftty-runner setup --install-agent-plugins. \(failures)")
        }
        if provider == nil {
            do { _ = try await installer.autoInstallAntigravity(executor: resolvedExecutor) }
            catch {
                throw HostRuntimeError.invalid("Install and authenticate the Antigravity CLI on the host, then retry. \(error)")
            }
        }
    }
}
