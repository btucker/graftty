import Foundation
import Testing
@testable import GrafttyKit

struct AgentPreferenceTests {
    @Test("@spec AGENT-6.64: When an agent launch resolves its provider, the application shall prefer an explicit provider over the host's default agent and require a choice if neither exists.")
    func providerResolution() throws {
        #expect(try AgentPreference.resolve(explicit: .claude, configured: .codex) == .claude)
        #expect(try AgentPreference.resolve(explicit: nil, configured: .codex) == .codex)
        #expect(throws: AgentPreference.Error.noDefault) {
            try AgentPreference.resolve(explicit: nil, configured: nil)
        }
    }

    @Test("@spec AGENT-6.342: If no default agent is configured, then the application shall start the first installed agent in the order Codex, Claude, Antigravity, unless a legacy startup command with custom options still needs an explicit choice.")
    func installedAgentIsTheDefault() {
        let name = "AgentPreferenceTests-\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(AgentPreference.provider(in: defaults, installed: [.antigravity, .claude]) == .claude)
        #expect(AgentPreference.provider(in: defaults, installed: []) == nil)
        defaults.set("codex --resume", forKey: "defaultCommand")
        #expect(AgentPreference.provider(in: defaults, installed: [.claude]) == nil)
        defaults.set("antigravity", forKey: AgentPreference.key)
        #expect(AgentPreference.provider(in: defaults, installed: [.claude]) == .antigravity)
    }

    @Test("@spec AGENT-6.343: If an agent launch has no provider to use, then the application shall name the Agents tab in Settings without naming a command-line option, and each command-line or MCP caller shall add its own option for choosing a provider.")
    func adviceNamesTheCallersOwnOption() throws {
        let message = try #require(AgentPreference.Error.noDefault.errorDescription)
        #expect(message.contains("Settings → Agents"))
        #expect(!message.contains("--"))
        #expect(AgentPreference.explain(message, option: "--agent").contains("--agent"))
        #expect(!AgentPreference.explain(message, option: "--agent").contains("--provider"))
        #expect(AgentPreference.explain("Another failure.", option: "--agent") == "Another failure.")
    }

    @Test("An installed agent is an executable on the host's PATH, not a Graftty launch wrapper or a file without execute permission.")
    func installedAgentScan() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("installed-agents-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        func add(_ directory: String, _ name: String, mode: Int) throws -> String {
            let folder = root.appendingPathComponent(directory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent(name)
            try Data("#!/bin/sh\n".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
            return folder.path
        }
        let path = try [add("bin", "claude", mode: 0o755), add("plain", "codex", mode: 0o644),
                        add("agent-hooks/bin", "agy", mode: 0o755)].joined(separator: ":")
        #expect(InstalledAgents.scan(path: path, home: root.path) == [.claude])
    }

    @Test("If the login shell's PATH cannot be read again, the last one stays in use, so installed agents are not forgotten.")
    @MainActor func failedLoginShellKeepsInstalledAgents() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("installed-agents-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let claude = root.appendingPathComponent("claude")
        try Data("#!/bin/sh\n".utf8).write(to: claude)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path)
        var now = ContinuousClock.now
        var login: String? = root.path
        var reads = 0
        let agents = InstalledAgents(readEnvironment: { ["HOME": root.path] }, now: { now },
                                     readLoginPath: { _, _ in reads += 1; return login })
        await agents.refresh()
        #expect(agents.found == [.claude] && agents.latest == [.claude])
        login = nil
        now += .seconds(600)
        await agents.refresh()
        #expect(reads == 2)
        #expect(agents.found == [.claude] && agents.latest == [.claude])
        // The failed read is retried soon, not after another ten minutes.
        now += .seconds(30)
        await agents.refresh()
        #expect(reads == 3)
    }

    @Test("A launch that names no agent finds a first one in a directory that its installer just added to the PATH.")
    @MainActor func launchFindsFirstAgentInNewDirectory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("installed-agents-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let added = root.appendingPathComponent("node/bin")
        try FileManager.default.createDirectory(at: added, withIntermediateDirectories: true)
        var now = ContinuousClock.now
        var login = root.path
        var reads = 0
        let agents = InstalledAgents(readEnvironment: { ["HOME": root.path] }, now: { now },
                                     readLoginPath: { _, _ in reads += 1; return login })
        await agents.refresh()
        #expect(agents.latest == [])
        let codex = added.appendingPathComponent("codex")
        try Data("#!/bin/sh\n".utf8).write(to: codex)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: codex.path)
        login = root.path + ":" + added.path
        // A retry of a launch that just failed does not start another login shell.
        await agents.refreshForLaunch()
        #expect(reads == 1)
        // Nor does an open view, which searches for as long as it is shown.
        now += .seconds(60)
        await agents.refresh()
        #expect(reads == 1)
        await agents.refreshForLaunch()
        #expect(reads == 2)
        #expect(agents.latest == [.codex])
        now += .seconds(60)
        await agents.refreshForLaunch()
        #expect(reads == 2)
        // Another agent does not stand in for a default that is still missing.
        let claude = root.appendingPathComponent("claude/bin")
        try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: codex, to: claude.appendingPathComponent("claude"))
        login += ":" + claude.path
        await agents.refreshForLaunch(of: .codex)
        #expect(reads == 2)
        await agents.refreshForLaunch(of: .claude)
        #expect(reads == 3)
        #expect(agents.latest == [.codex, .claude])
    }

    @Test("While no agent is known, the login shell's PATH is read again after two minutes instead of ten.")
    @MainActor func noAgentsShortensPathCache() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("installed-agents-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var now = ContinuousClock.now
        var login = "/nonexistent"
        var reads = 0
        let agents = InstalledAgents(readEnvironment: { ["HOME": root.path] }, now: { now },
                                     readLoginPath: { _, _ in reads += 1; return login })
        await agents.refresh()
        let codex = root.appendingPathComponent("codex")
        try Data("#!/bin/sh\n".utf8).write(to: codex)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: codex.path)
        login = root.path
        now += .seconds(119)
        await agents.refresh()
        #expect(reads == 1)
        now += .seconds(5)
        await agents.refresh()
        #expect(reads == 2)
        #expect(agents.latest == [.codex])
        now += .seconds(300)
        await agents.refresh()
        #expect(reads == 2)
    }

    @Test("Waiting for an agent ignores other agents, ends once one is installed, and stops when cancelled.")
    @MainActor func waitsUntilAgentIsInstalled() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("installed-agents-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        func install(_ name: String) throws {
            let file = root.appendingPathComponent(name)
            try Data("#!/bin/sh\n".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        var now = ContinuousClock.now
        let agents = InstalledAgents(readEnvironment: { ["HOME": root.path] }, now: { now },
                                     readLoginPath: { _, _ in root.path })
        #expect(await agents.waitForAny(of: [.codex, .claude], pause: { throw CancellationError() }) == nil)
        var pauses = 0
        let found = await agents.waitForAny(of: [.codex, .claude]) {
            pauses += 1
            now += .seconds(10)
            try install(pauses == 1 ? "agy" : "claude")
        }
        #expect(pauses == 2)
        #expect(found == [.antigravity, .claude])
        #expect(agents.latest == [.antigravity, .claude])
    }

    @Test("@spec AGENT-6.65: When migrating a legacy default command, the application shall recognize a bare Claude or Codex command, retain the original command, and require an explicit choice for commands with custom arguments or shell syntax.")
    func legacyMigration() {
        let name = "AgentPreferenceTests-\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("  claude  ", forKey: "defaultCommand")
        AgentPreference.migrate(in: defaults)
        #expect(AgentPreference.provider(in: defaults) == .claude)
        #expect(defaults.string(forKey: "defaultCommand") == "  claude  ")
        defaults.removeObject(forKey: AgentPreference.key)
        defaults.set("codex --resume", forKey: "defaultCommand")
        AgentPreference.migrate(in: defaults)
        #expect(AgentPreference.provider(in: defaults) == nil)
        #expect(AgentPreference.needsMigrationChoice(in: defaults))
        defaults.set("claude; touch /tmp/unwanted", forKey: "defaultCommand")
        AgentPreference.migrate(in: defaults)
        #expect(AgentPreference.provider(in: defaults) == nil)
        defaults.set("codex", forKey: AgentPreference.key)
        AgentPreference.migrate(in: defaults)
        #expect(AgentPreference.provider(in: defaults) == .codex)
    }
}
