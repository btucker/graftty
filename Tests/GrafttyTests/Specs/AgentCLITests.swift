import Foundation
import ArgumentParser
import Testing
@testable import GrafttyCLI
import GrafttyKit
import GrafttyProtocol

struct AgentCLITests {
    @Test("@spec AGENT-6.357: When the user runs graftty agent lead <id>, the CLI shall require one managed agent ID and request that agent as the worktree lead.")
    func makeLeadCommand() throws {
        #expect(throws: (any Error).self) { _ = try Agent.parseAsRoot(["lead"]) }
        #expect(Agent.helpMessage().contains("lead"))
        _ = try Agent.parseAsRoot(["lead", "claude-123456789abc", "--json"])
    }

    @Test("@spec AGENT-6.190: When invoking agent log, the CLI shall require a managed agent ID and expose the command in agent help.")
    func agentLogArguments() throws {
        #expect(throws: (any Error).self) { _ = try Agent.parseAsRoot(["log"]) }
        #expect(Agent.helpMessage().contains("log"))
        _ = try Agent.parseAsRoot(["log", "codex-123456789abc"])
    }

    @Test("@spec AGENT-6.191: When an exact managed Codex or Claude agent has a local JSONL transcript, the CLI shall print its absolute path, including for ended sessions with saved logs.")
    func findsSavedSessionLogs() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: home) }
        let worktree = "/repo/feature"
        let codexHome = home.appendingPathComponent("Codex config")
        let claudeHome = home.appendingPathComponent("Claude config")
        let environment = ["CODEX_HOME": codexHome.path, "CLAUDE_CONFIG_DIR": claudeHome.path]

        var codex = ManagedAgent(name: "Codex", provider: .codex, parent: nil, status: .closed)
        let codexSession = UUID().uuidString.lowercased()
        codex.providerSessionID = codexSession
        let active = codexHome.appendingPathComponent("sessions/2026/11/30/rollout-\(codexSession).jsonl")
        let archived = codexHome.appendingPathComponent("archived_sessions/rollout-\(codexSession).jsonl")
        try writeLog("""
        {"type":"session_meta","payload":{"id":"\(codexSession)","cwd":"\(worktree)-other"}}

        """, at: active)
        try writeLog("""
        {"type":"session_meta","payload":{"id":"\(codexSession)","cwd":"\(worktree)"}}

        """, at: archived)

        var claude = ManagedAgent(name: "Claude", provider: .claude, parent: nil)
        let claudeSession = UUID().uuidString.lowercased()
        claude.providerSessionID = claudeSession
        let transcript = claudeHome.appendingPathComponent("projects/project-directory/\(claudeSession).jsonl")
        try writeLog("{}\n", at: transcript)

        for (agent, expected) in [(codex, archived), (claude, transcript)] {
            let command = try AgentLog.parse([agent.id])
            let path = try command.logPath(request: .init(action: .list, callerWorktree: "/repo"),
                                           environment: environment, homeDirectory: home) { request in
                #expect(request.action == .list)
                #expect(request.agentID == agent.id)
                return [.init(worktree: worktree, agent: agent.summary())]
            }
            #expect(path == expected.path)
        }
    }

    @Test("@spec AGENT-6.195: When a first managed Codex session starts from a worktree subdirectory and saves its log in the managed Codex home, the CLI shall find the log without a CODEX_HOME override.")
    func findsFirstManagedCodexLog() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: home) }
        let mirror = home.appendingPathComponent("managed-codex")
        let worktree = "/repo/feature"
        var agent = ManagedAgent(name: "Codex", provider: .codex, parent: nil)
        let session = UUID().uuidString.lowercased()
        agent.providerSessionID = session
        let file = mirror.appendingPathComponent("sessions/rollout-\(session).jsonl")
        try writeLog("""
        {"type":"session_meta","payload":{"id":"\(session)","cwd":"\(worktree)/Sources"}}

        """, at: file)
        let command = try AgentLog.parse([agent.id])
        let path = try command.logPath(request: .init(action: .list, callerWorktree: "/repo"),
                                       environment: [:], homeDirectory: home, codexMirrorDirectory: mirror) { _ in
            [.init(worktree: worktree, agent: agent.summary())]
        }
        #expect(path == file.path)
    }

    @Test("@spec AGENT-6.192: If the requested managed agent or its provider transcript is unavailable, then agent log shall exit with an error.")
    func rejectsUnavailableLogs() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        var agent = ManagedAgent(name: "Claude", provider: .claude, parent: nil)
        let session = UUID().uuidString.lowercased()
        agent.providerSessionID = session
        try writeLog("{}\n", at: home.appendingPathComponent(".claude/projects/repo/other-session/subagents/\(session).jsonl"))
        let record = AgentControlRecord(worktree: "/repo", agent: agent)
        let command = try AgentLog.parse([agent.id])
        let request = AgentControlRequest(action: .list, callerWorktree: "/repo")
        #expect(throws: AgentLog.LookupError.unavailable(.claude)) {
            _ = try command.logPath(request: request, environment: [:], homeDirectory: home) { _ in [record] }
        }
        #expect(throws: AgentControlError.unknownAgent) {
            _ = try command.logPath(request: request, environment: [:], homeDirectory: home) { _ in [] }
        }
        let unsupported = ManagedAgent(name: "Antigravity", provider: .antigravity, parent: nil)
        let unsupportedCommand = try AgentLog.parse([unsupported.id])
        #expect(throws: AgentLog.LookupError.unsupported(.antigravity)) {
            _ = try unsupportedCommand.logPath(request: request, environment: [:], homeDirectory: home) { _ in
                [.init(worktree: "/repo", agent: unsupported)]
            }
        }
    }

    private func writeLog(_ contents: String, at file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: file, atomically: true, encoding: .utf8)
    }

    @Test("@spec AGENT-6.127: When invoking agent add, the CLI shall launch in the background by default and accept --select-tab to explicitly select the new agent.")
    func explicitAgentTabSelection() throws {
        #expect(try AgentAdd.parse(["review", "--select-tab"]).selectTab)
        #expect(try !AgentAdd.parse(["review"]).selectTab)
        #expect(AgentAdd.helpMessage().contains("--select-tab"))
    }

    @Test("@spec AGENT-6.114: When reconstructing agent details, the CLI shall reject changed or missing snapshot identities, mismatched managed IDs, and noncontiguous chunks instead of combining revisions.")
    func detailReaderValidatesSnapshotIdentity() throws {
        let agent = ManagedAgent(name: "Archive", provider: .codex, parent: nil)
        let bytes = try JSONEncoder().encode(agent)
        let split = bytes.count / 2
        let token = UUID()
        let request = AgentControlRequest(action: .show, callerWorktree: "/repo", agentID: agent.id)
        var calls = 0
        let actual = try AgentCLI.readDetails(request) { request in
            calls += 1
            if calls == 1 {
                return [.init(worktree: "/repo", agent: agent.summary(), detail: bytes.prefix(split),
                              nextOffset: split, detailToken: token)]
            }
            #expect(request.offset == split && request.detailToken == token)
            return [.init(worktree: "/repo", agent: agent.summary(), detail: bytes.dropFirst(split), detailToken: token)]
        }
        #expect(actual == bytes)
        for failure in 0..<4 {
            var calls = 0
            #expect(throws: (any Error).self) {
                _ = try AgentCLI.readDetails(request) { _ in
                    calls += 1
                    if calls == 1 {
                        return [.init(worktree: "/repo", agent: agent.summary(), detail: bytes.prefix(split),
                                      nextOffset: split, detailToken: token)]
                    }
                    let responseAgent = failure == 2 ? ManagedAgent(name: "Replacement", provider: .codex, parent: nil) : agent
                    return [.init(worktree: "/repo", agent: responseAgent.summary(), detail: bytes.dropFirst(split),
                                  nextOffset: failure == 3 ? split - 1 : nil,
                                  detailToken: failure == 0 ? UUID() : failure == 1 ? nil : token)]
                }
            }
        }
    }
    @Test("@spec AGENT-6.96: When an agent command runs after changing directory, the CLI shall resolve its owning terminal session before its current directory and retain explicit cross-project pane launch compatibility.")
    func callerUsesOwningSessionBeforeCWD() throws {
        let slot = PaneSlotID()
        let session = PaneSessionID()
        var owner = WorktreeEntry(path: "/repo/assigned", branch: "assigned", state: .running)
        owner.paneSessions[slot] = session
        let sibling = WorktreeEntry(path: "/repo/other", branch: "other")
        let foreign = WorktreeEntry(path: "/foreign", branch: "main")
        let state = AppState(repos: [RepoEntry(path: "/repo", displayName: "repo", worktrees: [owner, sibling]),
            RepoEntry(path: "/foreign", displayName: "foreign", worktrees: [foreign])])
        let name = ZmxLauncher.sessionName(for: session)
        #expect(try AgentCLI.callerWorktree(state: state, paneSessionName: name, cwdWorktree: { sibling.path }) == owner.path)
        #expect(try AgentCLI.callerWorktree(targetFallback: foreign.path, state: state,
            paneSessionName: name, cwdWorktree: { sibling.path }) == foreign.path)
        #expect(try AgentCLI.callerWorktree(targetFallback: owner.path, state: state,
            paneSessionName: nil, cwdWorktree: { throw CLIError.notInsideWorktree }) == owner.path)
    }

    @Test("@spec AGENT-6.97: When invoking agent show with an exact managed ID, the CLI shall display a bounded summary by default and retain full detail output through --retained or --json.")
    func detailAndPageArguments() throws {
        let id = "codex-123456789abc"
        let show = try AgentShow.parse([id])
        #expect(!show.retained && !show.json)
        #expect(try AgentShow.parse([id, "--retained"]).retained)
        #expect(try AgentShow.parse(["codex-123456789abc", "--json"]).json)
        #expect(throws: (any Error).self) { _ = try AgentShow.parse([]) }
        let list = try AgentList.parse(["--offset", "100", "--limit", "25", "--json"])
        #expect(list.offset == 100 && list.limit == 25)
        #expect(throws: (any Error).self) { _ = try AgentList.parse(["--limit", "201"]) }
    }

    @Test("@spec AGENT-6.193: When agent show prints an agent summary, the CLI shall include commands for its bound terminal and supported provider log when available, and a command for its full retained details.")
    func showPrintsAvailableCommands() throws {
        var agent = ManagedAgent(name: "Review", provider: .codex, parent: nil)
        agent.providerSessionID = UUID().uuidString
        agent.transcript = "Full retained transcript"
        let worktree = "/repo/agent's work"
        let summary = AgentShow.summary(.init(worktree: worktree, agent: agent.summary(), paneNumber: 2))
        #expect(summary.contains("graftty pane show '/repo/agent'\\''s work:2'"))
        #expect(summary.contains("graftty agent log \(agent.id)"))
        #expect(summary.contains("graftty agent show \(agent.id) --json"))
        #expect(!summary.contains("Full retained transcript"))

        let unsupported = ManagedAgent(name: "Review", provider: .antigravity, parent: nil, status: .closed)
        let closed = AgentShow.summary(.init(worktree: worktree, agent: unsupported.summary()))
        #expect(!closed.contains("graftty pane show"))
        #expect(!closed.contains("graftty agent log"))
        #expect(closed.contains("graftty agent show \(unsupported.id) --json"))
    }
    @Test("@spec AGENT-6.72: When invoking agent add, the CLI shall accept an optional existing worktree and provider, preserve the prompt, and reject conflicting prompt sources or an unsupported provider.")
    func creationArguments() throws {
        // Agent, pane, and worktree CLI launches share this request factory.
        #expect(try AgentCLI.request(.add, targetFallback: "/repo").launchOrigin == .cliAgentAdd)
        #expect(try AgentCLI.request(.list, targetFallback: "/repo").launchOrigin == nil)
        let command = try AgentAdd.parse(["review", "--worktree", "current", "--provider", "claude", "--prompt-stdin"])
        #expect(command.worktree == "current")
        #expect(command.provider == "claude")
        #expect(command.promptStdin)
        let defaultCommand = try AgentAdd.parse(["new-work"])
        #expect(defaultCommand.worktree == nil)
        #expect(defaultCommand.provider == nil)
        for args in [["a", "--provider", "unknown"], ["a", "--prompt", "x", "--prompt-stdin"], ["a", "--worktree", "w", "--base", "main"]] {
            #expect(throws: (any Error).self) { _ = try AgentAdd.parse(args) }
        }
        #expect(GrafttyCLI.helpMessage().contains("agent"))
    }

    @Test("@spec AGENT-6.73: When invoking agent close, the CLI shall require the completion identity so cleanup cannot target a newer assignment by accident.")
    func closeRequiresCompletion() throws {
        let id = UUID().uuidString
        let command = try AgentClose.parse(["codex-123456789abc", "--completion", id])
        #expect(command.completion == id)
        #expect(throws: (any Error).self) { _ = try AgentClose.parse(["codex-123456789abc"]) }
        #expect(throws: (any Error).self) { _ = try AgentClose.parse(["codex-123456789abc", "--completion", "wrong"]) }
    }
}
