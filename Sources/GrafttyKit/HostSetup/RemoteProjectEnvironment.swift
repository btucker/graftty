import Foundation
import GrafttyProtocol

/// The source exports Git author fields, marketplace registrations and local-only
/// plugin packages. Each destination uses its own provider configuration and login.
struct RemoteProjectEnvironment: Codable, Sendable {
    struct Author: Codable, Sendable {
        var name: String?
        var email: String?

        var entries: [(String, String)] {
            [("user.name", name), ("user.email", email)].compactMap { key, value in value.map { (key, $0) } }
        }

        func validate() throws {
            for (_, value) in entries {
                guard !value.isEmpty, value.utf8.first != 0x2D, value.utf8.count <= 1024,
                      !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                    throw RemoteSkillError("The configured Git author contains an invalid name or email.")
                }
            }
        }
    }

    struct Plugin: Codable, Sendable {
        let id: String
        var enabled = true
        var marketplaceSource: String?
        var packageIssue: String?
        var files: [RemotePluginPackage.File]?
    }

    let author: Author
    let provider: TeamHookRuntime?
    var plugins: [Plugin]
    var skills: RemoteSkillSnapshot?
    var overwriteExistingSkills: Bool?
    var hasConfiguration: Bool { !plugins.isEmpty || skills?.files.isEmpty == false }
    static let maximumBytes = RemoteSkillSnapshot.maximumEncodedBytes * 2

    static func captureAuthor(at path: String, executor: any CLIExecutor) async throws -> Author {
        func value(_ key: String) async throws -> String? {
            let output = try await executor.capture(command: "git", args: ["config", "--get", key], at: path, timeout: .seconds(10))
            if output.exitCode == 1 { return nil }
            guard output.exitCode == 0 else { throw RemoteSkillError("Could not read Git \(key) on the source host.") }
            let value = output.stdout.hasSuffix("\n") ? String(output.stdout.dropLast()) : output.stdout
            return value.isEmpty ? nil : value
        }
        func authorValue(_ field: String) async throws -> String? {
            if let override = try await value("author." + field) { return override }
            return try await value("user." + field)
        }
        let author = try await Author(name: authorValue("name"), email: authorValue("email"))
        try author.validate()
        return author
    }

    static func applyAuthor(_ author: Author, at path: String) async throws {
        try author.validate()
        guard !author.entries.isEmpty else { return }
        let gitDirectory = try await GitRunner.run(args: ["rev-parse", "--path-format=absolute", "--git-common-dir"], at: path,
                                                   timeout: .seconds(10)).trimmingCharacters(in: .newlines)
        let lock = try ExclusiveFileLock(url: URL(fileURLWithPath: gitDirectory).appendingPathComponent("graftty-author.lock"), wait: false)
        defer { withExtendedLifetime(lock) {} }
        for (key, value) in author.entries {
            _ = try await GitRunner.run(args: ["config", "--local", "--replace-all", "--", key, value], at: path, timeout: .seconds(10))
            let authorKey = key.replacingOccurrences(of: "user.", with: "author.")
            let override = try await GitRunner.capture(args: ["config", "--get", authorKey], at: path, timeout: .seconds(10))
            if override.exitCode == 0, override.stdout != value + "\n" {
                _ = try await GitRunner.run(args: ["config", "--local", "--replace-all", "--", authorKey, value], at: path, timeout: .seconds(10))
            }
        }
    }

    struct InventoryEntry {
        let id: String
        let enabled: Bool
        var path: String?
        var source: String?
        var localMarketplace = false
    }

    private struct CodexInventory: Decodable {
        struct Source: Decodable { let path: String? }
        struct Marketplace: Decodable { let source: String?; let sourceType: String? }
        struct Entry: Decodable {
            let pluginId: String
            let enabled: Bool
            let installed: Bool
            let source: Source?
            let marketplaceSource: Marketplace?
        }
        let installed: [Entry]
    }

    private struct ClaudeEntry: Decodable {
        let id: String
        let scope: String
        let enabled: Bool
        let installPath: String?
    }

    private struct AntigravityEntry: Decodable { let name: String; let enabled: Bool; let path: String? }

    static func installed(_ provider: TeamHookRuntime, json: Data) throws -> [InventoryEntry] {
        let decoder = JSONDecoder()
        switch provider {
        case .codex:
            return try decoder.decode(CodexInventory.self, from: json).installed.filter(\.installed).map {
                InventoryEntry(id: $0.pluginId, enabled: $0.enabled, path: $0.source?.path,
                               source: $0.marketplaceSource?.sourceType == "git" ? $0.marketplaceSource?.source : nil,
                               localMarketplace: $0.marketplaceSource?.sourceType == "local")
            }
        case .claude:
            return try decoder.decode([ClaudeEntry].self, from: json).filter { $0.scope == "user" }.map {
                InventoryEntry(id: $0.id, enabled: $0.enabled, path: $0.installPath)
            }
        case .antigravity:
            return try (decoder.decode([AntigravityEntry]?.self, from: json) ?? []).map {
                InventoryEntry(id: $0.name, enabled: $0.enabled, path: $0.path, localMarketplace: true)
            }
        }
    }

    static func isBundled(_ id: String, _ provider: TeamHookRuntime) -> Bool {
        id == (provider == .antigravity ? "graftty" : "graftty@graftty")
    }

    static func validName(_ name: String) -> Bool {
        name.range(of: #"\A[A-Za-z0-9][A-Za-z0-9_.-]{0,127}\z"#, options: .regularExpression) != nil
    }

    static func parts(_ id: String, provider: TeamHookRuntime) throws -> [String] {
        let parts = id.components(separatedBy: "@")
        guard parts.count == (provider == .antigravity ? 1 : 2), parts.allSatisfy(validName) else {
            throw RemoteSkillError("The provider returned an unsupported plugin identifier.")
        }
        return parts
    }

    // Registry sources may contain a host path or a credential. Reconstruct only
    // a repository URL, without user information, query parameters or fragments.
    static func portableSource(_ value: String?) -> String? {
        guard let value, value.utf8.count <= 1024 else { return nil }
        if value.range(of: #"\A[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\z"#, options: .regularExpression) != nil {
            return portableSource("https://github.com/" + value)
        }
        guard let url = URLComponents(string: value), url.scheme == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.percentEncodedPath.range(of: #"\A(/[A-Za-z0-9_.-]+)+\z"#, options: .regularExpression) != nil,
              !url.path.components(separatedBy: "/").contains(where: { $0 == ".." || $0 == "." }) else { return nil }
        return url.string
    }

    static func providerPath() async throws -> String {
        let home = NSHomeDirectory()
        let env = ProcessInfo.processInfo.environment
        let login = try await HostAgentEnvironment.loginPath(shellPath: env["SHELL"] ?? "/bin/bash", home: home)
        return HostAgentEnvironment.path(inheritedPath: CLIRunner.enrichedEnvironment()["PATH"] ?? "/usr/bin:/bin",
                                         home: home, loginPath: login)
    }

    static func executor() async throws -> any CLIExecutor {
        try await executor(path: providerPath())
    }

    static func executor(path: String) -> any CLIExecutor {
        var runner = CLIRunner(terminatesOnCancellation: true)
        runner.standardInput = URL(fileURLWithPath: "/dev/null")
        runner.environment["GIT_TERMINAL_PROMPT"] = "0"
        return HostAgentEnvironment.executor(path: path, base: runner)
    }

    private static func readInstalledCodexPlugins(environment: [String: String]) throws -> [InventoryEntry] {
        try Task.checkCancellation()
        let session = try CodexPluginSession(directory: URL(fileURLWithPath: NSHomeDirectory()), environment: environment)
        let result = try session.request(2, "plugin/installed", [:])
        guard let marketplaces = result["marketplaces"] as? [[String: Any]],
              let errors = result["marketplaceLoadErrors"] as? [Any], errors.isEmpty else {
            throw RemoteSkillError("Codex could not read its installed plugins.")
        }
        var entries: [InventoryEntry] = []
        for market in marketplaces {
            guard let plugins = market["plugins"] as? [[String: Any]] else {
                throw RemoteSkillError("Missing Codex marketplace plugins.")
            }
            for plugin in plugins {
                guard let installed = plugin["installed"] as? Bool, let id = plugin["id"] as? String,
                      let enabled = plugin["enabled"] as? Bool else {
                    throw RemoteSkillError("Invalid Codex plugin entry.")
                }
                guard installed else { continue }
                let source = plugin["source"] as? [String: Any]
                entries.append(InventoryEntry(id: id, enabled: enabled, path: source?["path"] as? String))
            }
        }
        return entries
    }

    static func inventory(_ provider: TeamHookRuntime, executor: any CLIExecutor,
                          includeSources: Bool = true) async throws -> [InventoryEntry] {
        if provider == .codex, let environment = HostAgentEnvironment.subprocessEnvironment(for: executor) {
            do {
                let task = Task.detached { try readInstalledCodexPlugins(environment: environment) }
                var entries = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
                try Task.checkCancellation()
                // plugin/installed reports package paths even for Git checkouts.
                // Only the local marketplace registry identifies portable Git origins.
                if includeSources, entries.contains(where: { !isBundled($0.id, .codex) }) {
                    let registered = try await markets(.codex, executor: executor)
                    for index in entries.indices {
                        guard let name = try? parts(entries[index].id, provider: .codex)[1],
                              let market = registered[name] else { continue }
                        entries[index].localMarketplace = market.local
                        entries[index].source = market.local ? nil : market.source
                    }
                }
                return entries
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Older Codex versions may not support plugin/installed or its response shape.
                try Task.checkCancellation()
            }
        }
        let out = try await executor.run(command: provider.executable, args: ["plugin", "list", "--json"], at: NSHomeDirectory(), timeout: .seconds(60))
        return try installed(provider, json: Data(out.stdout.utf8))
    }

    static func capture(at path: String, provider: TeamHookRuntime?) async throws -> (Self, [ClaudeProfileSkippedSkill]) {
        let author = try await ProjectSetupFailure.during(.sourceAuthor) {
            try await captureAuthor(at: path, executor: CLIRunner())
        }
        guard let provider else { return (Self(author: author, provider: nil, plugins: []), []) }
        return try await capturePlugins(provider, author: author, executor: executor())
    }

    static func capturePlugins(_ provider: TeamHookRuntime, author: Author = Author(), executor: any CLIExecutor,
                               skillHome: URL = FileManager.default.homeDirectoryForCurrentUser,
                               skillEnvironment: [String: String] = ProcessInfo.processInfo.environment) async throws -> (Self, [ClaudeProfileSkippedSkill]) {
        var profile = Self(author: author, provider: provider, plugins: [])
        var skipped: [ClaudeProfileSkippedSkill] = []
        do {
            let (skills, issues) = try await OffMainIO.run { try captureUserSkills(provider, home: skillHome, environment: skillEnvironment) }
            profile.skills = skills
            skipped += issues
        } catch is CancellationError { throw CancellationError() }
        catch { skipped.append(.init(name: provider.displayName + " skills", reason: RemoteSkillSnapshot.skipReason(error))) }
        let entries: [InventoryEntry]
        do { entries = try await inventory(provider, executor: executor) }
        catch is CancellationError { throw CancellationError() }
        catch {
            skipped.append(.init(name: provider.displayName, reason: "Could not read its installed plugins on the source host."))
            return (profile, skipped)
        }
        var claudeMarkets: [String: Market] = [:]
        if provider == .claude, entries.contains(where: { !isBundled($0.id, provider) }) {
            do { claudeMarkets = try await markets(provider, executor: executor) }
            catch is CancellationError { throw CancellationError() }
            catch { /* Claude’s installed package can still supply a directory-only plugin. */ }
        }
        var remaining = RemoteSkillSnapshot.Limits().maxTotalBytes
        for entry in entries {
            guard let parts = try? parts(entry.id, provider: provider) else {
                skipped.append(.init(name: provider.displayName, reason: "The provider reported an unsupported plugin identifier."))
                continue
            }
            if isBundled(entry.id, provider) {
                profile.plugins.append(Plugin(id: entry.id, enabled: entry.enabled))
                continue
            }
            let market = claudeMarkets[parts.last!]
            let source = portableSource(entry.source ?? market?.source)
            var plugin = Plugin(id: entry.id, enabled: entry.enabled, marketplaceSource: source)
            let hasInstalledClaudePackage = provider == .claude && market == nil && entry.path != nil
            if source == nil, entry.localMarketplace || market?.local == true || entry.source != nil || market?.source != nil || hasInstalledClaudePackage {
                do {
                    let budget = remaining
                    plugin.files = try await OffMainIO.run {
                        try RemotePluginPackage.capture(path: entry.path, provider: provider, name: parts[0], budget: budget)
                    }
                    remaining -= plugin.files?.reduce(0, { $0 + $1.bytes.count }) ?? 0
                } catch is CancellationError { throw CancellationError() }
                catch {
                    plugin.packageIssue = "The source package contains unsupported files or exceeds the transfer limits."
                }
            }
            profile.plugins.append(plugin)
        }
        return (profile, skipped)
    }

    struct Market {
        var source: String?
        var local = false
        var root: String?
    }

    static func markets(_ provider: TeamHookRuntime, executor: any CLIExecutor) async throws -> [String: Market] {
        let out = try await executor.run(command: provider.executable, args: ["plugin", "marketplace", "list", "--json"],
                                         at: NSHomeDirectory(), timeout: .seconds(60))
        let bytes = Data(out.stdout.utf8)
        let rows: [[String: Any]]
        if provider == .claude, let list = try JSONSerialization.jsonObject(with: bytes) as? [[String: Any]] { rows = list }
        else if provider == .codex, let obj = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                let list = obj["marketplaces"] as? [[String: Any]] { rows = list }
        else { throw RemoteSkillError("Could not read \(provider.displayName) marketplaces.") }
        var markets: [String: Market] = [:]
        for row in rows {
            guard let name = row["name"] as? String else { continue }
            let codexSource = row["marketplaceSource"] as? [String: String]
            let kind = row["source"] as? String ?? codexSource?["sourceType"]
            markets[name] = Market(source: row["repo"] as? String ?? row["url"] as? String ?? codexSource?["source"],
                                   local: kind == "directory" || kind == "file" || kind == "local",
                                   root: row["path"] as? String ?? row["root"] as? String)
        }
        return markets
    }
}

extension RemoteProjectEnvironment {
    func installPlugins(root: URL, executor: any CLIExecutor,
                 setCodexStates: @Sendable ([String: Bool], URL) async throws -> Void = { try await setCodexPluginStates($0, directory: $1) }) async throws -> [ClaudeProfileSkippedSkill] {
        guard let provider, !plugins.isEmpty else { return [] }
        guard plugins.count <= 1024 else { throw RemoteSkillError("Too many plugins in the source inventory.") }
        let directory = root.appendingPathComponent(provider.rawValue)
        let lock: ExclusiveFileLock
        do { lock = try ExclusiveFileLock(url: directory.appendingPathComponent(".install.lock"), wait: false) }
        catch { throw RemoteSkillError("Another \(provider.displayName) plugin setup is running or its directory is unavailable. Retry setup.") }
        defer { withExtendedLifetime(lock) {} }
        func states() async throws -> [String: Bool] {
            let entries = try await ProjectSetupFailure.during(.inventory, provider: provider) {
                try await Self.inventory(provider, executor: executor, includeSources: false)
            }
            return Dictionary(entries.map { ($0.id, $0.enabled) }, uniquingKeysWith: { _, latest in latest })
        }
        let installed = try await states()
        let missing = plugins.filter { installed[$0.id] == nil }
        var registered: [String: Market] = [:]
        var failures: [String: String] = [:]
        var catalogConflicts = Set<String>()
        let requested = Set(plugins.map(\.id))
        guard requested.count == plugins.count else { throw RemoteSkillError("Duplicate plugin identifiers in the source inventory.") }
        for id in requested { _ = try Self.parts(id, provider: provider) }

        if provider != .antigravity {
            let sourced = plugins.filter { $0.marketplaceSource != nil || $0.files != nil }
            if !sourced.isEmpty || missing.contains(where: { !Self.isBundled($0.id, provider) && $0.packageIssue == nil }) {
                do { registered = try await Self.markets(provider, executor: executor) }
                catch is CancellationError { throw CancellationError() }
                catch {
                    for plugin in missing + sourced where !Self.isBundled(plugin.id, provider) {
                        catalogConflicts.insert(plugin.id)
                        failures[plugin.id] = plugin.packageIssue ?? "Could not read this provider’s marketplaces on the destination."
                    }
                }
            }
            for plugin in sourced {
                let name = try Self.parts(plugin.id, provider: provider)[1]
                guard let market = registered[name] else { continue }
                let differentSource: Bool
                if plugin.files != nil {
                    let catalog = directory.appendingPathComponent(name)
                    differentSource = market.root.map(CanonicalPath.canonicalize) != CanonicalPath.canonicalize(catalog.path)
                } else {
                    let sourceOrigin = Self.portableSource(plugin.marketplaceSource).flatMap(GitRepositoryOrigin.parse)
                    differentSource = market.local || sourceOrigin == nil || sourceOrigin != Self.portableSource(market.source).flatMap(GitRepositoryOrigin.parse)
                }
                if differentSource {
                    catalogConflicts.insert(plugin.id)
                    failures[plugin.id] = "A different marketplace already uses this name on the destination."
                }
            }
        }

        func run(_ args: [String]) async throws {
            _ = try await executor.run(command: provider.executable, args: ["plugin"] + args, at: directory.path, timeout: .seconds(120))
        }
        func setStates(_ plugins: [Plugin]) async throws {
            guard !plugins.isEmpty else { return }
            if provider == .codex {
                let switches = Dictionary(uniqueKeysWithValues: plugins.map { ($0.id, $0.enabled) })
                try await setCodexStates(switches, directory)
            } else {
                for plugin in plugins {
                    let scope = provider == .claude ? ["--scope", "user"] : []
                    do { try await run([plugin.enabled ? "enable" : "disable", plugin.id] + scope) }
                    catch is CancellationError { throw CancellationError() }
                    catch { /* Verify the provider's resulting state below. */ }
                }
            }
        }

        for plugin in missing where failures[plugin.id] == nil {
            try Task.checkCancellation()
            let parts = try Self.parts(plugin.id, provider: provider)
            if Self.isBundled(plugin.id, provider) {
                // The destination's Graftty package embeds its own CLI hook path.
                do {
                    try await HostAgentSetup.install(configuration: .init(stateDirectory: root.deletingLastPathComponent()),
                                                     provider: provider, executor: executor)
                    if !plugin.enabled { try await setStates([plugin]) }
                } catch is CancellationError { throw CancellationError() }
                catch { failures[plugin.id] = "Could not install this host’s bundled Graftty plugin." }
                continue
            }
            if let issue = plugin.packageIssue {
                failures[plugin.id] = issue
                continue
            }
            let name = parts[0]
            do {
                if provider == .antigravity {
                    guard let files = plugin.files else { throw RemoteSkillError("Its installed package was unavailable on the source.") }
                    let package = try await OffMainIO.run {
                        try RemotePluginPackage.materialize(files, provider: provider, name: name, in: directory.appendingPathComponent("packages"))
                    }
                    try await run(["install", package.path])
                } else {
                    let market = parts[1]
                    let catalog = directory.appendingPathComponent(market)
                    if let files = plugin.files {
                        try await OffMainIO.run {
                            let package = try RemotePluginPackage.materialize(files, provider: provider, name: name, in: catalog.appendingPathComponent("packages"))
                            try RemotePluginPackage.addToCatalog(package: package, name: name, market: market, provider: provider, root: catalog)
                        }
                        if registered[market] == nil {
                            try await run(["marketplace", "add", catalog.path])
                            registered[market] = Market(local: true, root: catalog.path)
                        }
                    } else if registered[market] == nil, let source = plugin.marketplaceSource {
                        guard Self.portableSource(source) == source else { throw RemoteSkillError("The plugin marketplace source is not portable.") }
                        try await run(["marketplace", "add", source])
                        registered[market] = Market(source: source)
                    }
                    if provider == .claude {
                        try await run(["install", plugin.id, "--scope", "user"])
                    } else { try await run(["add", plugin.id]) }
                }
                if !plugin.enabled { try await setStates([plugin]) }
            } catch is CancellationError { throw CancellationError() }
            catch {
                failures[plugin.id] = "Check the plugin’s marketplace, host compatibility and sign-in on the destination, then retry."
            }
        }
        var actual = missing.isEmpty ? installed : try await states()
        let changes = plugins.filter { plugin in
            !catalogConflicts.contains(plugin.id) && actual[plugin.id].map { $0 != plugin.enabled } == true
        }
        if !changes.isEmpty {
            do { try await setStates(changes) }
            catch is CancellationError { throw CancellationError() }
            catch { /* The inventory below identifies any writes that did not take effect. */ }
            actual = try await states()
        }
        return plugins.filter { actual[$0.id] != $0.enabled || catalogConflicts.contains($0.id) }.sorted { $0.id < $1.id }.map { plugin in
            let state = plugin.enabled ? "enabled" : "disabled"
            return ClaudeProfileSkippedSkill(name: plugin.id, reason: failures[plugin.id] ?? "The destination did not report this plugin installed and \(state).")
        }
    }

    /// Codex exposes plugin enablement through its native config API. Write the
    /// individual keys so unrelated plugins and other plugin settings survive.
    static func setCodexPluginStates(_ states: [String: Bool], directory: URL) async throws {
        var environment = CLIRunner.enrichedEnvironment()
        environment["PATH"] = try await providerPath()
        let env = environment
        let task = Task.detached { try writeCodexPluginStates(states, directory: directory, environment: env) }
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private struct CodexPluginSession {
        let stream: AgentJSONLineStream

        init(directory: URL, environment: [String: String]) throws {
            var environment = environment
            environment["GRAFTTY_CODEX_CONFIG_ADMIN"] = "1"
            environment["GIT_TERMINAL_PROMPT"] = "0"
            let child = try DuplexSubprocess(executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", #"cd "$1" && exec codex app-server --listen stdio://"#, "graftty", directory.path],
                environment: environment)
            stream = AgentJSONLineStream(child: child)
            try request(1, "initialize", ["clientInfo": ["name": "graftty_plugin_setup", "version": "1"]])
            try stream.send(["method": "initialized", "params": [:]])
        }

        @discardableResult
        func request(_ id: Int, _ method: String, _ params: [String: Any]) throws -> [String: Any] {
            try stream.send(["id": id, "method": method, "params": params])
            let reply = try stream.receive { $0["id"] as? Int == id }
            guard let result = reply["result"] as? [String: Any], reply["error"] == nil else {
                throw RemoteSkillError("Codex declined the plugin request.")
            }
            return result
        }
    }

    static func writeCodexPluginStates(_ states: [String: Bool], directory: URL, environment: [String: String]) throws {
        let session = try CodexPluginSession(directory: directory, environment: environment)
        let edits = try states.sorted { $0.key < $1.key }.map { id, enabled -> [String: Any] in
            _ = try parts(id, provider: .codex)
            return ["keyPath": "plugins.\"\(id)\".enabled", "value": enabled, "mergeStrategy": "replace"]
        }
        // Bound each pipe write and let Codex update several switches atomically.
        for offset in stride(from: 0, to: edits.count, by: 8) {
            try Task.checkCancellation()
            try session.request(2 + offset, "config/batchWrite", ["edits": Array(edits[offset..<min(offset + 8, edits.count)])])
        }
    }
}
