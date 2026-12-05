import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

struct RemoteProjectEnvironmentTests {
    @Test("@spec REMOTE-28.27: When preparing a remote checkout from a source project, the application shall copy its configured Git author name and email into that checkout so linked worktrees inherit them.")
    @MainActor func repositoryAuthor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["source", "target"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
            _ = try await GitRunner.run(args: ["init", name], at: root.path)
        }
        let source = root.appendingPathComponent("source").path
        let target = root.appendingPathComponent("target").path
        for (key, value) in [("user.name", "S. O'Brien"), ("user.email", "fixture@example.invalid")] {
            _ = try await GitRunner.run(args: ["config", key, value], at: source)
        }
        let url = "https://example.invalid/team/fixture.git"
        let origin = try #require(GitRepositoryOrigin.parse(url)).identityKey
        let setup = PairedProjectSetup(root: root)
        func channel(_ path: String) async throws -> ProjectSetupSend {
            _ = try await GitRunner.run(args: ["remote", "add", "origin", url], at: path)
            let sessions = ProjectSetupSessions()
            let repo = RepoEntry(path: path, displayName: "Fixture", worktrees: [])
            return { request in
                guard case .projectSetup(let action) = request else { throw CancellationError() }
                return await sessions.handle(action, setup: setup, repositories: [repo],
                                             pluginDirectory: root.appendingPathComponent("plugins")) { _ in throw CancellationError() }
            }
        }
        let issues = try await RunnerClaudeSetup.copyEnvironment(repositoryID: source, destinationID: target,
            origin: origin, provider: nil, source: channel(source), destination: channel(target))
        #expect(issues.isEmpty)
        _ = try await GitRunner.run(args: ["commit", "--allow-empty", "-m", "fixture"], at: target)
        let authorOfCommit = try await GitRunner.run(args: ["log", "-1", "--format=%an <%ae>"], at: target)
        #expect(authorOfCommit == "S. O'Brien <fixture@example.invalid>\n")
        #expect(try await GitRunner.run(args: ["config", "--local", "user.name"], at: target) == "S. O'Brien\n")
        #expect(try await GitRunner.run(args: ["config", "--local", "user.email"], at: target) == "fixture@example.invalid\n")
    }

    @Test("@spec REMOTE-28.28: When a user selects a provider for remote plugin setup, the application shall install its user plugins with their source enabled or disabled state, preserve unrelated installations, and report plugins it cannot reproduce.")
    func providerInventories() throws {
        func plugins(_ provider: TeamHookRuntime, _ json: String) throws -> [String: Bool] {
            try Dictionary(uniqueKeysWithValues: RemoteProjectEnvironment.installed(provider, json: Data(json.utf8)).map { ($0.id, $0.enabled) })
        }
        #expect(try plugins(.claude, #"[{"id":"one@catalog","enabled":true,"scope":"user"},{"id":"two@catalog","enabled":false,"scope":"user"},{"id":"project@catalog","enabled":true,"scope":"project"}]"#) == ["one@catalog": true, "two@catalog": false])
        #expect(try plugins(.codex, #"{"installed":[{"pluginId":"one@catalog","enabled":true,"installed":true},{"pluginId":"two@catalog","enabled":false,"installed":true},{"pluginId":"uninstalled@catalog","enabled":true,"installed":false}]}"#) == ["one@catalog": true, "two@catalog": false])
        #expect(try plugins(.antigravity, #"[{"name":"one","enabled":true},{"name":"two","enabled":false}]"#) == ["one": true, "two": false])
    }
}

extension RemoteProjectEnvironmentTests {
    @Test(arguments: TeamHookRuntime.allCases)
    func installsDirectoryPluginAndVerifiesInventory(provider: TeamHookRuntime) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let manifest = source.appendingPathComponent(RemotePluginPackage.manifest(provider))
        try fm.createDirectory(at: manifest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"name":"orchid","version":"1.0.0"}"#.utf8).write(to: manifest)
        let files = try RemotePluginPackage.capture(path: source.path, provider: provider, name: "orchid", budget: 4096)
        let plugin = provider == .antigravity ? "orchid" : "orchid@flowers"
        var profile = RemoteProjectEnvironment(author: .init(), provider: provider, plugins: [.init(id: plugin, enabled: false, files: files)])
        let executor = PluginExecutor(provider: provider, plugin: plugin)
        let installRoot = root.appendingPathComponent("managed")
        for enabled in [false, false, true, true] {
            profile.plugins[0].enabled = enabled
            let issues = try await profile.installPlugins(root: installRoot, executor: executor) { states, _ in
                #expect(provider == .codex)
                try await executor.switchCodex(states)
            }
            #expect(issues.isEmpty)
            #expect(await executor.enabled == enabled)
        }
        #expect(await executor.switchCount == 2)
        #expect(await executor.installCount == 1)
        let dotEnv = source.appendingPathComponent(".env")
        try Data("SYNTHETIC_FIXTURE=example".utf8).write(to: dotEnv)
        #expect(throws: RemoteSkillError.self) {
            try RemotePluginPackage.capture(path: source.path, provider: provider, name: "orchid", budget: 4096)
        }
    }

    /// Opt in with a PATH containing the native provider binaries. All provider
    /// state belongs to this test's temporary home. No authentication is needed.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["GRAFTTY_TEST_PLUGIN_PATH"] != nil), arguments: TeamHookRuntime.allCases)
    func nativeDisabledPluginSurvivesSetup(provider: TeamHookRuntime) async throws {
        let path = try #require(ProcessInfo.processInfo.environment["GRAFTTY_TEST_PLUGIN_PATH"])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let env = ["PATH": path, "HOME": root.path, "CODEX_HOME": root.path + "/.codex", "CLAUDE_CONFIG_DIR": root.path + "/.claude",
                   "XDG_DATA_HOME": root.path + "/data", "XDG_CONFIG_HOME": root.path + "/config", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1"]
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        let executor = IsolatedProviderExecutor(environment: env)
        func plugin(_ name: String, enabled: Bool) -> RemoteProjectEnvironment.Plugin {
            .init(id: provider == .antigravity ? name : name + "@flowers", enabled: enabled,
                  files: [.init(path: RemotePluginPackage.manifest(provider),
                                bytes: Data("{\"name\":\"\(name)\",\"version\":\"1.0.0\",\"description\":\"Synthetic fixture\"}".utf8), executable: false)])
        }
        let orchid = plugin("orchid", enabled: true)
        var violet = plugin("violet", enabled: false)
        let managed = root.appendingPathComponent("managed")
        for enabled in [false, true, false] {
            violet.enabled = enabled
            let profile = RemoteProjectEnvironment(author: .init(), provider: provider, plugins: [orchid, violet])
            let issues = try await profile.installPlugins(root: managed, executor: executor) { states, cwd in
                try RemoteProjectEnvironment.writeCodexPluginStates(states, directory: cwd, environment: env)
            }
            #expect(issues.isEmpty)
            let inventory = try await RemoteProjectEnvironment.inventory(provider, executor: executor)
            #expect(inventory.contains { $0.id == violet.id && $0.enabled == enabled })
            #expect(inventory.contains { $0.id == orchid.id && $0.enabled })
        }
    }

    @Test func comparesTheFinalInventoryAfterAnInstallerReportsSuccess() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let plugin = "orchid@flowers"
        let executor = PluginExecutor(provider: .claude, plugin: plugin, publishes: false)
        let profile = RemoteProjectEnvironment(author: .init(), provider: .claude,
            plugins: [.init(id: plugin, marketplaceSource: "https://example.invalid/flowers/catalog.git")])
        #expect(try await profile.installPlugins(root: root, executor: executor).map(\.name) == [plugin])
        #expect(RemoteProjectEnvironment.portableSource("https://user:password@example.invalid/flowers") == nil)
    }
}

private actor PluginExecutor: CLIExecutor {
    let provider: TeamHookRuntime
    let plugin: String
    let publishes: Bool
    var installCount = 0
    var switchCount = 0
    var enabled = true

    func switchCodex(_ states: [String: Bool]) throws {
        #expect(states.count == 1)
        enabled = try #require(states[plugin] as Bool?)
        switchCount += 1
    }

    init(provider: TeamHookRuntime, plugin: String, publishes: Bool = true) {
        self.provider = provider
        self.plugin = plugin
        self.publishes = publishes
    }

    func run(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        #expect(command == provider.executable)
        var text = ""
        switch Array(args.prefix(2)) {
        case ["plugin", "list"]:
            let names = (installCount > 0 && publishes ? [plugin] : []) + [provider == .antigravity ? "existing" : "existing@other"]
            let rows = names.map { ["name": $0, "id": $0, "pluginId": $0, "enabled": $0 == plugin ? enabled : true, "installed": true, "scope": "user"] as [String: Any] }
            let object: Any = provider == .codex ? ["installed": rows] as Any : rows
            text = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        case ["plugin", "marketplace"]:
            if args[2] == "list" { text = provider == .codex ? #"{"marketplaces":[]}"# : "[]" }
        case ["plugin", "add"], ["plugin", "install"]:
            if provider == .antigravity {
                #expect(FileManager.default.fileExists(atPath: args[2] + "/plugin.json"))
            } else { #expect(args[2] == plugin) }
            installCount += 1
        case ["plugin", "enable"], ["plugin", "disable"]:
            #expect(args[2] == plugin)
            #expect(provider != .codex)
            enabled = args[1] == "enable"
            switchCount += 1
        default: Issue.record("Unexpected provider mutation")
        }
        return .init(stdout: text, stderr: "", exitCode: 0)
    }

    func capture(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        try await run(command: command, args: args, at: directory)
    }
}

private struct IsolatedProviderExecutor: CLIExecutor {
    let environment: [String: String]

    func run(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        try await CLIRunner().run(command: "/usr/bin/env", args: ["-i"] + environment.map { "\($0.key)=\($0.value)" } + [command] + args,
                                  at: environment["HOME"]!, timeout: .seconds(60))
    }

    func capture(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        try await run(command: command, args: args, at: directory)
    }
}
