import Foundation
@testable import GrafttyKit
import Testing

@Suite("@spec CHAT-2.44: When Graftty on a Mac starts Claude while the new Chat is on, the pane shall run the helper with the same agent, assignment and task, and shall run Claude in its terminal if the helper cannot start.")
final class ChatLaunchCommandTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("chat-launch-\(UUID().uuidString)")
    private let task = "- Review $(false) and 'quotes'\nThen report.\n"

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try script("claude", "exit 5")
        try script("graftty's tool", "exit \"$HELPER_EXIT\"")
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    /// Notes who it was started as, its arguments, and the task that it finds in the prompt file.
    private func script(_ name: String, _ end: String) throws {
        let file = root.appendingPathComponent(name)
        try """
        #!/bin/sh
        { printf '%s\\0' "$GRAFTTY_MANAGED_AGENT_ID" "$GRAFTTY_ASSIGNMENT_ID" "$@"; } > "$0.ran"
        while [ $# -gt 0 ]; do if [ "$1" = --prompt-file ]; then /bin/cp "$2" "$0.task"; fi; shift; done
        \(end)
        """.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
    }

    private var helper: String { root.appendingPathComponent("graftty's tool").path }

    private func ran(_ name: String) -> [String]? {
        (try? Data(contentsOf: root.appendingPathComponent(name + ".ran")))?.split(separator: 0, omittingEmptySubsequences: false).dropLast()
            .map { String(decoding: $0, as: UTF8.self) }
    }

    private func prepare(_ provider: TeamHookRuntime = .claude, agent: ManagedAgent? = nil, prompt: String? = nil,
                         chatHelper: String?) throws -> PreparedWorktreeAgentLaunch {
        try WorktreeAgentLaunchCommand.prepare(agent: provider, prompt: prompt ?? task, exactCommand: nil, managedAgent: agent,
                                               chatHelper: chatHelper, promptDirectory: root.appendingPathComponent("prompts"))
    }

    private func run(_ launch: PreparedWorktreeAgentLaunch, helperExit: Int32) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", try #require(launch.command)]
        process.environment = ["PATH": root.path, "HELPER_EXIT": String(helperExit)]
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    private func managed(parent: TeamInboxEndpoint? = nil) -> ManagedAgent {
        var agent = ManagedAgent(name: "Chat", provider: .claude, parent: parent)
        agent.paneSessionID = PaneSessionID()
        return agent
    }

    @Test func theHelperRunsInClaudesPlace() throws {
        var agent = managed()
        agent.launchModel = "opus"
        agent.launchEffort = "high"
        let launch = try prepare(agent: agent, chatHelper: helper), file = try #require(launch.promptFile)
        #expect(try run(launch, helperExit: 3) == 3)
        let ran = try #require(ran("graftty's tool"))
        #expect(Array(ran.prefix(5)) == [agent.id, agent.assignmentID.uuidString, "internal", "chat-helper", "--session"])
        #expect(UUID(uuidString: ran[5]) != nil)
        #expect(Array(ran.dropFirst(6)) == ["--claude", root.appendingPathComponent("claude").path, "--model", "opus", "--effort", "high",
                                            "--prompt-file", file.path])
        #expect(try String(contentsOf: root.appendingPathComponent("graftty's tool.task"), encoding: .utf8) == agent.launchPrompt(task))
        #expect(self.ran("claude") == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        let event = try #require(AgentLifecycleHandoff(directory: root.appendingPathComponent("prompts/lifecycle")).pending().first?.1)
        #expect(event.exitCode == 3 && event.assignmentID == agent.assignmentID)
    }

    @Test func aHelperThatCannotStartLeavesClaudeInItsTerminal() throws {
        let agent = managed(), launch = try prepare(agent: agent, chatHelper: helper)
        #expect(try run(launch, helperExit: ChatHelper.cannotRun) == 5)
        #expect(ran("claude") == [agent.id, agent.assignmentID.uuidString, "--", agent.launchPrompt(task)])
    }

    @Test func onlyTheUsersOwnTaskIsTheirs() throws {
        let parent = TeamInboxEndpoint(member: "main", worktree: "/repo", runtime: "claude")
        for (agent, prompt, isTheirs) in [(managed(), task, true), (managed(), " ", false), (managed(parent: parent), task, false)] {
            _ = try run(prepare(agent: agent, prompt: prompt, chatHelper: helper), helperExit: 0)
            #expect(ran("graftty's tool")?.contains("--prompt-is-not-from-user") == !isTheirs)
        }
    }

    private func resumed(_ conversation: String) throws -> ManagedAgent {
        var agent = ManagedAgent(name: "Chat", provider: .claude, parent: nil, launchOrigin: .cliAgentAdd, isPrimary: false)
        agent.providerSessionID = conversation
        let completion = try agent.finish(assignment: agent.assignmentID, result: "Done")
        try agent.beginClose(completion: completion.id)
        agent.didClose()
        try agent.restartConversation()
        return agent
    }

    @Test(arguments: [(Int32(0), false), (ChatHelper.cannotRun, true)])
    func aSavedConversationContinues(helperExit: Int32, opensTerminal: Bool) throws {
        let conversation = UUID().uuidString.lowercased()
        let launch = try prepare(agent: resumed(conversation), chatHelper: helper)
        #expect(launch.promptFile == nil)
        #expect(try run(launch, helperExit: helperExit) == (opensTerminal ? 5 : 0))
        #expect(ran("graftty's tool")?.dropFirst(2) == ["internal", "chat-helper", "--session", conversation, "--claude", root.appendingPathComponent("claude").path])
        #expect(ran("claude")?.dropFirst(2) == (opensTerminal ? ["--resume", conversation] : nil))
    }

    @Test func aConversationWithAnotherKindOfIDStaysInItsTerminal() throws {
        let agent = try resumed("exact conversation's ID")
        #expect(try run(prepare(agent: agent, chatHelper: helper), helperExit: 0) == 5)
        #expect(ran("graftty's tool") == nil && ran("claude")?.dropFirst(2) == ["--resume", "exact conversation's ID"])
    }

    @Test(arguments: [TeamHookRuntime.codex, .antigravity])
    func otherAgentsStartAsToday(provider: TeamHookRuntime) throws {
        let command = try #require(prepare(provider, chatHelper: helper).command)
        #expect(!command.contains("chat-helper") && command.contains(provider.executable))
    }
}
