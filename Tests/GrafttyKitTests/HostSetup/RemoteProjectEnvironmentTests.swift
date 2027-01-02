import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

struct RemoteProjectEnvironmentTests {
    @Test func inventoryDoesNotRequestInteractiveInput() async throws {
        let fixture = try SkillFixture()
        defer { fixture.remove() }
        try fixture.write("claude", """
        #!/bin/sh
        [ "$GIT_TERMINAL_PROMPT" = 0 ] && [ /dev/stdin -ef /dev/null ] || exit 1
        echo '[]'
        """, executable: true)
        let executor = RemoteProjectEnvironment.executor(path: fixture.root.path)
        let entries = try await RemoteProjectEnvironment.inventory(.claude, executor: executor)
        #expect(entries.isEmpty)
    }

    @Test(arguments: TeamHookRuntime.allCases)
    func pluginInventoryTimeout(provider: TeamHookRuntime) async throws {
        let fixture = try SkillFixture()
        defer { fixture.remove() }
        let base = FakeCLIExecutor()
        let executor = HostAgentEnvironment.executor(path: fixture.root.path, base: base)
        let args = ["PATH=" + fixture.root.path, provider.executable, "plugin", "list", "--json"]
        base.stub(command: "/usr/bin/env", args: args, error: .timedOut(command: "/usr/bin/env", seconds: 60))
        let id = provider == .antigravity ? "graftty" : "graftty@graftty"
        let profile = RemoteProjectEnvironment(author: .init(), provider: provider, plugins: [.init(id: id)])
        do {
            _ = try await profile.installPlugins(root: fixture.root, executor: executor)
            Issue.record("Expected inventory timeout")
        } catch {
            let message = error.localizedDescription
            #expect(message.contains(provider.displayName))
            #expect(message.contains("plugin inventory timed out"))
            #expect(!message.contains("/usr/bin/env") && !message.contains(fixture.root.path))
        }
    }

    @Test("@spec REMOTE-28.33: When copying Codex configuration between hosts, the application shall query installed plugins without fetching the full catalog and fall back to the CLI inventory if the installed-only API is unavailable.", arguments: [true, false])
    func installedCodexPlugins(includeLocal: Bool) async throws {
        let local = includeLocal ? #"{"name":"flowers","plugins":[{"id":"lily@flowers","enabled":false,"installed":true,"source":{"type":"local","path":"/lily"}}]},"# : ""
        let fixture = try SkillFixture()
        defer { fixture.remove() }
        try fixture.write("codex", #"""
        #!/bin/sh
        case "$*" in
          "app-server --listen stdio://")
            [ "$GRAFTTY_CODEX_CONFIG_ADMIN" = 1 ] && [ "$GIT_TERMINAL_PROMPT" = 0 ] || exit 1
            read -r init
            echo '{"id":1,"result":{}}'
            read -r initialized
            read -r query
            case "$query" in *installed*) ;; *) exit 1 ;; esac
            echo '{"id":2,"result":{"marketplaceLoadErrors":[],"marketplaces":[\#(local){"name":"garden","plugins":[{"id":"rose@garden","installed":true,"enabled":true,"source":{"type":"git","url":"https://example.invalid/rose.git","path":null}},{"id":"seed@garden","installed":false,"enabled":false}]}]}}'
            ;;
          "plugin marketplace list --json")
            [ ! -e "$0.registry" ] || exit 1
            : > "$0.registry"
            echo '{"marketplaces":[{"name":"flowers","marketplaceSource":{"sourceType":"local","source":"/flowers"}},{"name":"garden","marketplaceSource":{"sourceType":"git","source":"https://example.invalid/garden.git"}}]}'
            ;;
          *) exit 1 ;;
        esac
        """#, executable: true)
        let executor = HostAgentEnvironment.executor(path: fixture.root.path, base: CLIRunner())
        let entries = try await RemoteProjectEnvironment.inventory(.codex, executor: executor)
        #expect(entries.count == (includeLocal ? 2 : 1))
        if includeLocal {
            let lily = try #require(entries.first { $0.id == "lily@flowers" })
            #expect(!lily.enabled && lily.localMarketplace && lily.path == "/lily")
        }
        let rose = try #require(entries.first { $0.id == "rose@garden" })
        #expect(rose.enabled && !rose.localMarketplace && rose.source == "https://example.invalid/garden.git")

        // Verification only needs state. The fixture refuses a second registry query.
        let profile = RemoteProjectEnvironment(author: .init(), provider: .codex,
            plugins: [.init(id: "rose@garden", enabled: true)])
        let issues = try await profile.installPlugins(root: fixture.root.appendingPathComponent("managed"), executor: executor)
        #expect(issues.isEmpty)
    }

    @Test func olderCodexFallsBackToCLIInventory() async throws {
        let fixture = try SkillFixture()
        defer { fixture.remove() }
        try fixture.write("codex", #"""
        #!/bin/sh
        if [ "$1" = app-server ]; then
            read -r init
            echo '{"id":1,"result":{}}'
            read -r initialized
            read -r query
            echo '{"id":2,"error":{"code":-32601,"message":"Method not found"}}'
        elif [ "$*" = "plugin list --json" ]; then
            echo '{"installed":[{"pluginId":"rose@garden","enabled":false,"installed":true}]}'
        else
            exit 1
        fi
        """#, executable: true)
        let executor = HostAgentEnvironment.executor(path: fixture.root.path, base: CLIRunner())
        let entries = try await RemoteProjectEnvironment.inventory(.codex, executor: executor)
        #expect(entries.map(\.id) == ["rose@garden"])
        #expect(entries.first?.enabled == false)
    }

    @Test("@spec REMOTE-28.30: When applying Git author configuration to a remote checkout, the application shall reject author names and email addresses that begin with a hyphen.")
    func authorRejectsLeadingDash() throws {
        #expect(throws: RemoteSkillError.self) { try RemoteProjectEnvironment.Author(name: "-name").validate() }
        #expect(throws: RemoteSkillError.self) { try RemoteProjectEnvironment.Author(email: "-name@example.com").validate() }
        try RemoteProjectEnvironment.Author(name: "A-B", email: "a-b@example.com").validate()
    }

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
        for (key, value) in [("user.name", "Source User"), ("author.name", "S. O'Brien"), ("user.email", "fixture@example.invalid")] {
            _ = try await GitRunner.run(args: ["config", key, value], at: source)
        }
        _ = try await GitRunner.run(args: ["config", "author.email", "stale@example.invalid"], at: target)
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
            let manifest = provider == .antigravity ? ".antigravity-plugin/plugin.json" : RemotePluginPackage.manifest(provider)
            return .init(id: provider == .antigravity ? name : name + "@flowers", enabled: enabled,
                  files: [.init(path: manifest,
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

    @Test("@spec REMOTE-28.29: When preparing a remote provider configuration, the application shall install the source's compatible user-level skills in the provider's native discovery locations before launch and report skills it cannot copy.", arguments: TeamHookRuntime.allCases)
    func synchronizesNativeUserSkills(provider: TeamHookRuntime) throws {
        let fixture = try SkillFixture()
        defer { fixture.remove() }
        let locations: [String]
        switch provider {
        case .claude: locations = [".claude/skills"]
        case .codex: locations = [".agents/skills", ".codex/skills"]
        case .antigravity: locations = [".gemini/config/skills", ".gemini/antigravity-cli/skills", ".gemini/skills"]
        }
        let source = fixture.root.appendingPathComponent("home")
        let target = fixture.root.appendingPathComponent("target")
        let worktree = fixture.root.appendingPathComponent("project")
        for (index, location) in locations.enumerated() {
            try fixture.write("home/\(location)/flower-\(index)/SKILL.md", "flower")
            try fixture.write("home/\(location)/flower-\(index)/run", "fixture", executable: true)
        }
        let location = try #require(locations.first)
        try fixture.write("home/\(location)/private/SKILL.md", "private")
        try fixture.write("home/\(location)/private/.env", "fixture")
        try fixture.write("project/.agents/skills/repo-skill/SKILL.md", "repo")
        try fixture.write("target/\(location)/existing/SKILL.md", "keep")
        let (skills, skipped) = try RemoteProjectEnvironment.captureUserSkills(provider, home: source, environment: [:])
        #expect(skipped.map(\.name) == ["private"])
        #expect(skills.files.count == locations.count * 2)
        let profile = RemoteProjectEnvironment(author: .init(), provider: provider, plugins: [], skills: skills)
        let transferred = try JSONDecoder().decode(RemoteProjectEnvironment.self, from: JSONEncoder().encode(profile))
        for _ in 0..<2 {
            #expect(try transferred.installUserSkills(home: target, environment: [:], lockRoot: worktree).isEmpty)
        }
        for (index, location) in locations.enumerated() {
            let root = target.appendingPathComponent("\(location)/flower-\(index)")
            #expect(try String(contentsOf: root.appendingPathComponent("SKILL.md"), encoding: .utf8) == "flower")
            #expect(FileManager.default.isExecutableFile(atPath: root.appendingPathComponent("run").path))
        }
        #expect(try String(contentsOf: target.appendingPathComponent("\(location)/existing/SKILL.md"), encoding: .utf8) == "keep")
    }

    @Test("@spec REMOTE-28.32: When a local user skill changes on the source host, the application shall keep the destination skill and report a collision by default, and replace the destination skill with the new version (including removed files) when overwriting existing skills is enabled, while preserving unrelated destination skills.")
    func overwritesChangedUserSkillsOnlyWhenRequested() throws {
        let fixture = try SkillFixture()
        defer { fixture.remove() }
        let source = fixture.root.appendingPathComponent("home")
        let target = fixture.root.appendingPathComponent("target")
        let lockRoot = fixture.root.appendingPathComponent("locks")
        try FileManager.default.createDirectory(at: lockRoot, withIntermediateDirectories: true)

        try fixture.write("home/.claude/skills/flower/SKILL.md", "version 1")
        try fixture.write("home/.claude/skills/flower/obsolete.txt", "remove me")
        try fixture.write("target/.claude/skills/unrelated/SKILL.md", "keep unrelated")

        let (initialSkills, _) = try RemoteProjectEnvironment.captureUserSkills(.claude, home: source, environment: [:])
        let initial = RemoteProjectEnvironment(author: .init(), provider: .claude, plugins: [], skills: initialSkills)
        #expect(try initial.installUserSkills(home: target, environment: [:], lockRoot: lockRoot).isEmpty)

        // Update the local skill: modify SKILL.md, delete obsolete.txt, add helper script.
        try fixture.write("home/.claude/skills/flower/SKILL.md", "version 2")
        try FileManager.default.removeItem(at: source.appendingPathComponent(".claude/skills/flower/obsolete.txt"))
        try fixture.write("home/.claude/skills/flower/helper.sh", "#!/bin/sh\necho ok\n", executable: true)

        let (updatedSkills, _) = try RemoteProjectEnvironment.captureUserSkills(.claude, home: source, environment: [:])
        let defaultProfile = RemoteProjectEnvironment(author: .init(), provider: .claude, plugins: [], skills: updatedSkills)
        let skipped = try defaultProfile.installUserSkills(home: target, environment: [:], lockRoot: lockRoot)
        #expect(skipped == [.init(name: "flower", reason: ClaudeProfileSkippedSkill.differentSkillReason)])
        #expect(try String(contentsOf: target.appendingPathComponent(".claude/skills/flower/SKILL.md"), encoding: .utf8) == "version 1")
        #expect(FileManager.default.fileExists(atPath: target.appendingPathComponent(".claude/skills/flower/obsolete.txt").path))

        // Overwrite enabled replaces the changed skill cleanly and removes deleted files.
        let overwriteProfile = RemoteProjectEnvironment(author: .init(), provider: .claude, plugins: [], skills: updatedSkills, overwriteExistingSkills: true)
        let afterOverwrite = try overwriteProfile.installUserSkills(home: target, environment: [:], lockRoot: lockRoot)
        #expect(afterOverwrite.isEmpty)
        #expect(try String(contentsOf: target.appendingPathComponent(".claude/skills/flower/SKILL.md"), encoding: .utf8) == "version 2")
        #expect(!FileManager.default.fileExists(atPath: target.appendingPathComponent(".claude/skills/flower/obsolete.txt").path))
        #expect(FileManager.default.isExecutableFile(atPath: target.appendingPathComponent(".claude/skills/flower/helper.sh").path))
        #expect(try String(contentsOf: target.appendingPathComponent(".claude/skills/unrelated/SKILL.md"), encoding: .utf8) == "keep unrelated")

        // Removing only a secondary file while SKILL.md stays identical must also be detected as a change.
        try FileManager.default.removeItem(at: source.appendingPathComponent(".claude/skills/flower/helper.sh"))
        let (trimmedSkills, _) = try RemoteProjectEnvironment.captureUserSkills(.claude, home: source, environment: [:])
        let trimmedDefault = RemoteProjectEnvironment(author: .init(), provider: .claude, plugins: [], skills: trimmedSkills)
        #expect(try trimmedDefault.installUserSkills(home: target, environment: [:], lockRoot: lockRoot) == [.init(name: "flower", reason: ClaudeProfileSkippedSkill.differentSkillReason)])
        #expect(try trimmedDefault.installUserSkills(home: target, environment: [:], lockRoot: lockRoot, overwriteExistingSkills: true).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: target.appendingPathComponent(".claude/skills/flower/helper.sh").path))
    }

    @Test func leavesDifferentMarketplaceAlone() async throws {
        let fixture = try SkillFixture()
        defer { fixture.remove() }
        let id = "orchid@flowers"
        let executor = PluginExecutor(provider: .codex, plugin: id,
            marketplaces: #"{"marketplaces":[{"name":"flowers","marketplaceSource":{"sourceType":"git","source":"https://example.invalid/team/different.git"}}]}"#)
        let profile = RemoteProjectEnvironment(author: .init(), provider: .codex,
            plugins: [.init(id: id, enabled: false, marketplaceSource: "https://example.invalid/team/original.git")])
        let issues = try await profile.installPlugins(root: fixture.root, executor: executor)
        #expect(issues.map(\.name) == [id])
        #expect(await executor.installCount == 0)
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
    let marketplaces: String?
    var installCount = 0
    var switchCount = 0
    var enabled = true

    func switchCodex(_ states: [String: Bool]) throws {
        #expect(states.count == 1)
        enabled = try #require(states[plugin] as Bool?)
        switchCount += 1
    }

    init(provider: TeamHookRuntime, plugin: String, publishes: Bool = true, marketplaces: String? = nil) {
        self.provider = provider
        self.plugin = plugin
        self.publishes = publishes
        self.marketplaces = marketplaces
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
            if args[2] == "list" { text = marketplaces ?? (provider == .codex ? #"{"marketplaces":[]}"# : "[]") }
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
