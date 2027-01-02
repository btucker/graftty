import Foundation

/// The requests that one Claude in Chat waits for, read from its helper.
public struct ClaudeChatPrompts: Equatable, Sendable {
    public struct Request: Equatable, Sendable {
        public let id: String
        public let reason: AgentHookAttentionReason
        public var subagentID: String?
    }

    public let paneSessionName: String
    public let sessionID: String
    public let waiting: [Request]
    /// False while Claude runs in its terminal, where its hooks report its prompts.
    public let isInChat: Bool
    public let readAt: Date
}

public struct ClaudeChatPromptSweep: Equatable, Sendable {
    public var panes: [ClaudeChatPrompts]
    /// Sessions whose helper runs, or nil when the sweep doesn't cover them all.
    public var liveSessions: Set<String>?
}

extension AppState {
    /// Returns the notifications to post with the worktrees that own them.
    mutating func applyChatPrompts(_ sweep: ClaudeChatPromptSweep) -> [(AgentStopNotificationContent, String)] {
        if let live = sweep.liveSessions {
            let liveKeys = Set(live.compactMap(Self.chatKey))
            updateEveryWorktree { $0.endChatRequests { owner, _ in !liveKeys.contains(owner) } }
        }
        return sweep.panes.flatMap { applyChatPrompts($0) }
    }

    private static func chatKey(_ sessionID: String) -> String? {
        AgentHookAttentionIdentity.key(runtime: .claude, sessionID: sessionID, callerAgentID: nil)
    }

    private mutating func applyChatPrompts(_ pane: ClaudeChatPrompts) -> [(AgentStopNotificationContent, String)] {
        guard let key = Self.chatKey(pane.sessionID) else { return [] }
        let before = persistenceRevision
        let waiting = Set(pane.waiting.map { Attention.chatCall($0.id) })
        if pane.isInChat {
            updateEveryWorktree { $0.endAnsweredItemsInChat(ownedBy: key, stillWaiting: waiting) }
        }
        updateEveryWorktree { $0.endChatRequests { owner, call in owner == key && !waiting.contains(call) } }
        if pane.isInChat, waiting.isEmpty {
            updateEveryWorktree { $0.endHookPromptsInChat(ownedBy: key, readAt: pane.readAt) }
        }
        var notifications: [(AgentStopNotificationContent, String)] = []
        if let worktree = OpenResourceRouting.worktree(path: "", paneSessionName: pane.paneSessionName, state: self),
           let slot = worktree.paneSlot(forSessionName: pane.paneSessionName) {
            let path = worktree.path, open = worktree.openPrompts(in: slot) { AgentHookAttentionIdentity.isOwned($0, bySession: key) }
            let new = pane.waiting.filter { request in !open.contains { $0.waits(forCall: Attention.chatCall(request.id)) } }
            // The newest hook belongs to the newest request.
            let withoutHook = new.reversed().filter { request in
                !updateWorktree(atPath: path) { $0.nameHookPrompt(for: request, of: key, in: slot) }
            }
            notifications = withoutHook.reversed().compactMap { request in
                recordAgentAttention(
                    callerPath: path, callerAgentID: nil, runtime: .claude, reason: request.reason, sessionID: pane.sessionID,
                    paneSessionName: pane.paneSessionName, subagentID: request.subagentID,
                    toolCall: Attention.chatCall(request.id), now: pane.readAt).map { ($0, path) }
            }
        }
        if persistenceRevision != before {
            observePromptWaiting(callerAgentID: nil, runtime: .claude, sessionID: pane.sessionID, paneSessionName: pane.paneSessionName)
        }
        return notifications
    }
}
