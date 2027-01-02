import Foundation
@testable import GrafttyKit
import Testing
@testable import GrafttyCLI

@Suite("Subagent hooks send only their own prompt (AGENT-3.61)")
struct SubagentHookCLITests {
    private func message(_ event: TeamHookEvent, reason: AgentHookAttentionReason? = nil,
                         projectDirectory: String? = "/repo", currentDirectory: String = "/repo/.claude/worktrees/agent-1",
                         tracked: Set<String> = ["/repo", "/repo/.claude/worktrees/agent-1"],
                         payload: [String: Any] = ["agent_id": "sub-a", "tool_name": "Bash", "tool_input": ["command": "touch a"]])
        throws -> TeamHookRequest? {
        let sent = TeamHook.promptOnlyMessage(
            runtime: .claude, event: event, attentionReason: reason,
            payload: payload,
            sessionID: "session", paneSessionName: "pane", projectDirectory: projectDirectory,
            currentDirectory: currentDirectory, resolveWorktree: { tracked.contains($0) ? $0 : nil })
        guard let sent else { return nil }
        guard case .teamHook(let request) = sent else {
            Issue.record("expected teamHook")
            return nil
        }
        return request
    }

    @Test func isolatedSubagentReportsToTheSessionsWorktree() throws {
        #expect(try message(.permissionRequest, reason: .permission)?.callerWorktree == "/repo")
        #expect(try message(.permissionRequest, reason: .permission, tracked: ["/repo"])?.callerWorktree == "/repo")
        #expect(try message(.permissionRequest, reason: .permission, projectDirectory: nil,
                            currentDirectory: "/repo")?.callerWorktree == "/repo")
        #expect(try message(.permissionRequest, reason: .permission, tracked: []) == nil)
    }

    /// A host that predates subagent prompts takes these hooks for the parent's. There, any tool
    /// event clears the parent's own question and marks it busy, and PostToolUse also marks
    /// queued team messages read. The app can be older than the CLI until it restarts.
    @MainActor
    @Test func olderHostIgnoresSubagentHooks() throws {
        for sent in [try message(.permissionRequest, reason: .permission), try message(.postToolUse),
                     try message(.postToolUseFailure), try message(.stop)] {
            let sent = try #require(sent)
            #expect(ControlRequestCore.isAttentionOnlyTeamHook(runtime: .claude, event: sent.event))
            #expect(AgentHookAttentionTransition.action(event: sent.event, reason: sent.attentionReason) == AgentHookAttentionAction.none)
            let liveness = ClaudeSessionRegistry()
            liveness.recordHook(runtime: .claude, event: sent.event, sessionID: "session", paneSessionName: "pane",
                                attentionReason: sent.attentionReason)
            #expect(liveness.livenessBySession.isEmpty)
        }
    }

    @Test func promptNamesItsAction() throws {
        #expect(try message(.permissionRequest, reason: .permission)?.attentionAction == "run touch a")
        #expect(try message(.permissionRequest, reason: .question)?.attentionAction == nil)
        #expect(try message(.postToolUse)?.attentionAction == nil)
    }

    @Test func finishedToolCarriesItsPromptsKey() throws {
        let prompt = try #require(try message(.permissionRequest, reason: .permission))
        let finished = try #require(try message(.postToolUse))
        #expect(prompt.subagentAttentionReason == .permission)
        #expect(finished.subagentAttentionReason == nil)
        #expect(prompt.subagentToolCall != nil)
        #expect(finished.subagentToolCall == prompt.subagentToolCall)
    }

    /// Claude ends a batch once every call in it has finished or been denied, and
    /// a denied call sends no PostToolUse, so the batch settles all of its prompts.
    @Test func finishedBatchClearsItsDeniedPrompt() throws {
        let sent = try #require(try message(.postToolUse, payload: [
            "hook_event_name": "PostToolBatch", "agent_id": "sub-a",
            "tool_calls": [["tool_name": "Bash", "tool_input": ["command": "touch a"]]]]))
        #expect(sent.subagentAttentionReason == nil)
        #expect(sent.subagentID == "sub-a")
        #expect(sent.subagentToolCall == nil)
    }

    /// The full hook would deliver team messages twice.
    @Test func parentBatchOnlyEndsTheParentsPrompts() throws {
        let payload: [String: Any] = ["hook_event_name": "PostToolBatch", "session_id": "session"]
        #expect(AgentStopHookFilter.isSubagentStop(stdinJSON: payload))
        let sent = try #require(try message(.postToolUse, payload: payload))
        #expect(sent.endsPrompts == true)
        #expect(sent.subagentID == nil)
        #expect(sent.event == .permissionRequest)
        #expect(sent.attentionReason == nil)
    }

    /// Never forwarded as a Stop, which would end the parent's turn.
    @Test func finishedSubagentClearsAllItsPrompts() throws {
        let sent = try #require(try message(.stop, payload: ["hook_event_name": "SubagentStop", "agent_id": "sub-a"]))
        #expect(sent.subagentAttentionReason == nil)
        #expect(sent.subagentID == "sub-a")
        #expect(sent.subagentToolCall == nil)
        #expect(try message(.stop, payload: ["hook_event_name": "SubagentStop"]) == nil)
    }
}

@Suite("@spec CHAT-2.40: While Claude runs in Chat, the permission hooks of the plugin shall return at once without asking or reporting anything.")
struct ChatDirectHookTests {
    @MainActor
    @Test(.timeLimit(.minutes(1)), arguments: [
        ("chat-permission", "PermissionRequest", "Bash"), ("permission-request", "PermissionRequest", "Bash"),
        ("pre-tool-use", "PreToolUse", "AskUserQuestion"), ("pre-tool-use", "PreToolUse", "ExitPlanMode"),
    ], [nil, "sub-a"])
    func standsAside(hook: (event: String, name: String, tool: String), subagent: String?) async throws {
        let host = try HookHost()
        var payload: [String: Any] = ["session_id": "session", "hook_event_name": hook.name, "tool_name": hook.tool,
                                      "tool_input": ["command": "touch a", "questions": [[String: Any]]()]]
        payload["agent_id"] = subagent
        let process = try host.run(["claude", hook.event], payload: payload, environment: ["GRAFTTY_CHAT_DIRECT": "1"])
        while process.isRunning {
            #expect(!host.wasContacted)
            if host.wasContacted { process.terminate() }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(process.terminationStatus == 0 && !host.wasContacted)
        #expect(try host.queued().isEmpty)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func otherHooksStillReport() async throws {
        let host = try HookHost()
        let process = try host.run(["claude", "user-prompt-submit"], payload: [
            "session_id": "session", "hook_event_name": "UserPromptSubmit", "prompt": "Hello",
        ], environment: ["GRAFTTY_CHAT_DIRECT": "1"])
        defer { process.terminate(); process.waitUntilExit() }
        while process.isRunning, !host.wasContacted { try await Task.sleep(for: .milliseconds(5)) }
        #expect(try !host.queued().isEmpty)
    }
}

/// A host that accepts no connection, and a repository that it tracks.
@MainActor
private final class HookHost {
    private let root = URL(fileURLWithPath: "/private/tmp/graftty-hook-\(UUID().uuidString.prefix(8))")
    private let listener: Int32

    init() throws {
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try AppState(repos: [RepoEntry(path: repo.path, displayName: "Repo", worktrees: [
            WorktreeEntry(path: repo.path, branch: "main", state: .running)])]).save(to: root.appendingPathComponent("Library/Application Support/Graftty"))
        listener = try LocalIPC.makeUnixListener(path: root.appendingPathComponent("s").path, backlog: 8)
    }

    deinit {
        close(listener)
        try? FileManager.default.removeItem(at: root)
    }

    var wasContacted: Bool {
        var pending = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        return poll(&pending, 1, 0) != 0
    }

    func run(_ hook: [String], payload: [String: Any], environment: [String: String] = [:]) throws -> Process {
        let process = Process(), input = Pipe()
        process.executableURL = try OpenCLITests().openExecutable()
        process.arguments = ["team", "hook"] + hook
        process.currentDirectoryURL = root.appendingPathComponent("repo")
        process.environment = [
            "PATH": "/usr/bin:/bin", "HOME": root.path, "CFFIXED_USER_HOME": root.path, "GRAFTTY_SOCK": root.appendingPathComponent("s").path,
            "GRAFTTY_ATTENTION_DIR": root.appendingPathComponent("attention").path, "ZMX_SESSION": "pane",
        ].merging(environment) { $1 }
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: payload))
        try input.fileHandleForWriting.close()
        return process
    }

    /// The events that wait for the host.
    func queued() throws -> [AttentionFileActivityEvent] {
        var queued: [AttentionFileActivityEvent] = []
        try AttentionFileHandoff(rootDirectory: root.appendingPathComponent("attention"))
            .consumeActivities(acceptingWorktree: { _ in true }) { queued.append($0) }
        return queued
    }
}

/// A provider can end a hook while it waits for a host that accepts no connection.
@Suite("Prompt hooks queue their events before they contact the host")
struct PromptHookQueueTests {
    @Test(.timeLimit(.minutes(1)))
    func promptIsQueuedFirst() async throws {
        let queued = try await queuedAtFirstConnection(["claude", "permission-request"], payload: [
            "session_id": "session", "hook_event_name": "PermissionRequest",
            "tool_name": "Bash", "tool_input": ["command": "touch a"]])
        #expect(queued.contains { if case .prompt(let event) = $0 { event.request.attentionReason == .permission } else { false } })
    }

    @Test(.timeLimit(.minutes(1)))
    func finishedQuestionIsQueuedFirst() async throws {
        let payload: [String: Any] = ["session_id": "session", "hook_event_name": "PostToolUse",
                                      "tool_name": "request_user_input", "tool_input": ["questions": []]]
        let queued = try await queuedAtFirstConnection(["codex", "post-tool-use"], payload: payload)
        #expect(queued.contains {
            guard case .progress(let event) = $0 else { return false }
            return event.hookEvent == .postToolUse && event.toolCall == AgentStopHookFilter.toolCallKey(stdinJSON: payload)
        })
    }

    /// The events that wait in the queue when the hook first connects to the host.
    @MainActor
    private func queuedAtFirstConnection(_ hook: [String], payload: [String: Any]) async throws -> [AttentionFileActivityEvent] {
        let host = try HookHost()
        let process = try host.run(hook, payload: payload)
        defer { process.terminate(); process.waitUntilExit() }
        while !host.wasContacted {
            try #require(process.isRunning, "The hook ended without contacting its host")
            try await Task.sleep(for: .milliseconds(5))
        }
        return try host.queued()
    }
}
