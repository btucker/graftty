import GrafttyCommandUI
import SwiftUI

/// One agent's Chat on this Mac or on a remote one.
struct WorkspaceChatTab: Hashable {
    /// Nil for an agent on this Mac.
    let host: RemoteMacIdentity?
    let worktreePath: String
    let agentID: String

    @MainActor static func makeStore() -> AgentChatModelStore<WorkspaceChatTab> { .init(capacity: 24) }
}

private struct WorkspaceChatModelsKey: EnvironmentKey {
    static let defaultValue: AgentChatModelStore<WorkspaceChatTab>? = nil
}

extension EnvironmentValues {
    /// Owned by the window. The workspace view is rebuilt for each worktree, so
    /// a store it owned would lose every draft on a switch (AGENT-6.423).
    var workspaceChatModels: AgentChatModelStore<WorkspaceChatTab>? {
        get { self[WorkspaceChatModelsKey.self] }
        set { self[WorkspaceChatModelsKey.self] = newValue }
    }
}
