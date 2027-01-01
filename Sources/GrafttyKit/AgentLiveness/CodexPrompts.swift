import Foundation

public struct CodexWaitingThread: Equatable, Sendable {
    public let threadID: String
    public let reason: AgentHookAttentionReason

    public init(threadID: String, reason: AgentHookAttentionReason) {
        self.threadID = threadID
        self.reason = reason
    }
}

/// The conversations of one app server that wait for the user.
public struct CodexPromptReading: Equatable, Sendable {
    public var waiting: [CodexWaitingThread]
    /// Only a complete reading proves that a prompt is over.
    public var isComplete: Bool

    public init(waiting: [CodexWaitingThread] = [], isComplete: Bool = false) {
        self.waiting = waiting
        self.isComplete = isComplete
    }
}

public struct CodexPanePrompts: Equatable, Sendable {
    public let paneSessionName: String
    public let threadID: String?
    public let agentID: String?
    public let reading: CodexPromptReading
    public let readAt: Date
}

extension CodexPanePrompts {
    init(record: CodexAppServerSessionRecord, reading: CodexPromptReading, readAt: Date) {
        self.init(paneSessionName: record.paneSessionName, threadID: record.threadID.flatMap { $0.isEmpty ? nil : $0 },
                  agentID: record.agentID, reading: reading, readAt: readAt)
    }
}

extension Sequence where Element == CodexAppServerSessionRecord {
    /// A pane can hold two running servers, as when Codex starts while another one is suspended there.
    func newestByPane() -> [String: CodexAppServerSessionRecord] {
        Dictionary(map { ($0.paneSessionName, $0) }, uniquingKeysWith: { $0.registeredAt < $1.registeredAt ? $1 : $0 })
    }
}

public struct CodexPromptSweep: Equatable, Sendable {
    public var panes: [CodexPanePrompts]
    /// Panes whose app server runs, or nil when the sweep covers one pane.
    public var livePanes: Set<String>?
}

extension AppState {
    /// Returns the notifications to post with the worktrees that own them.
    mutating func applyCodexPrompts(_ sweep: CodexPromptSweep) -> [(AgentStopNotificationContent, String)] {
        if let live = sweep.livePanes { endCodexPrompts(outside: live) }
        return sweep.panes.flatMap { applyCodexPrompts($0) }
    }

    private mutating func applyCodexPrompts(_ pane: CodexPanePrompts) -> [(AgentStopNotificationContent, String)] {
        guard let worktree = OpenResourceRouting.worktree(path: "", paneSessionName: pane.paneSessionName, state: self),
              let slot = worktree.paneSlot(forSessionName: pane.paneSessionName) else { return [] }
        let before = persistenceRevision
        if pane.reading.isComplete {
            let waiting = Set(pane.reading.waiting.map(\.threadID))
            updateWorktree(atPath: worktree.path) {
                $0.endCodexPrompts(in: slot, stillWaiting: waiting, readAt: pane.readAt)
            }
        }
        let notifications = pane.reading.waiting.compactMap { thread in
            recordCodexPrompt(thread, of: pane, in: slot, path: worktree.path).map { ($0, worktree.path) }
        }
        if persistenceRevision != before {
            observePromptWaiting(callerAgentID: pane.agentID, runtime: .codex, sessionID: pane.threadID,
                                 paneSessionName: pane.paneSessionName)
        }
        return notifications
    }

    private mutating func recordCodexPrompt(_ thread: CodexWaitingThread, of pane: CodexPanePrompts, in slot: PaneSlotID,
                                            path: String) -> AgentStopNotificationContent? {
        let sessionID = pane.threadID ?? thread.threadID
        // A pane keeps only one main prompt, and an unbound pane cannot tell which conversation is the main one.
        let subagentID = thread.threadID == pane.threadID ? nil : thread.threadID
        guard let sessionKey = AgentHookAttentionIdentity.key(runtime: .codex, sessionID: sessionID, callerAgentID: nil) else { return nil }
        let key = subagentID.map {
            AgentHookAttentionIdentity.subagentKey(parent: sessionKey, subagentID: $0, toolCall: nil)
        } ?? sessionKey
        let owners = pane.threadID == nil ? [key, sessionKey] : [key]
        let open = owners.flatMap { worktree(forPath: path)?.openPrompts(in: slot, ownedBy: $0) ?? [] }
        // A hook already names the question, but no hook names an approval.
        let isRecorded = subagentID != nil || thread.reason == .question
            ? !open.isEmpty : open.contains { $0.waits(forCall: Attention.codexServerCall) }
        guard !isRecorded else { return nil }
        return recordAgentAttention(
            callerPath: path, callerAgentID: pane.agentID, runtime: .codex, reason: thread.reason, sessionID: sessionID,
            paneSessionName: pane.paneSessionName, subagentID: subagentID,
            toolCall: subagentID == nil ? Attention.codexServerCall : nil, now: pane.readAt)
    }

    private mutating func endCodexPrompts(outside livePanes: Set<String>) {
        for worktree in repos.flatMap(\.worktrees) {
            for (slot, session) in worktree.paneSessions where !livePanes.contains(ZmxLauncher.sessionName(for: session)) {
                updateWorktree(atPath: worktree.path) { $0.endCodexServerPrompts(in: slot) }
            }
        }
    }
}
