#if canImport(UIKit)
import GrafttyCommandUI
import GrafttyProtocol
import SwiftUI

/// One agent tab on one host. The assignment is left out: the model itself tells
/// one conversation in a tab from the next.
struct MobileChatTab: Hashable {
    let hostID: UUID
    let worktreePath: String
    let sessionName: String

    @MainActor static func makeStore() -> AgentChatModelStore<MobileChatTab> { .init(capacity: 24) }
}

private struct MobileChatModelsKey: EnvironmentKey {
    static let defaultValue: AgentChatModelStore<MobileChatTab>? = nil
}

extension EnvironmentValues {
    /// Owned by the root, so moving between worktrees keeps each draft and place.
    var mobileChatModels: AgentChatModelStore<MobileChatTab>? {
        get { self[MobileChatModelsKey.self] }
        set { self[MobileChatModelsKey.self] = newValue }
    }
}

/// Chat for one agent tab, through this device's connection to its host.
struct MobileAgentChatView: View {
    let host: Host
    let worktreePath: String
    let agent: AgentSessionInfo
    let model: AgentChatModel
    let theme: GhosttyThemeColors
    var isPaneFocused: Bool = true
    var railTopInset: CGFloat = 0
    let attentionContext: SidebarWorktreeContext?
    let showTerminal: () -> Void
    @Environment(\.remoteConnectionCoordinator) private var coordinator

    var body: some View {
        AgentChatView(
            model: model, tabID: "\(agent.id)/\(agent.assignmentID ?? "")", agentName: agent.name,
            connection: coordinator?.agentChatConnection(worktreePath: worktreePath, agentID: agent.id, on: host)
                ?? .unavailable("The host connection is unavailable."),
            theme: theme, worktreePath: worktreePath, isPaneFocused: isPaneFocused,
            railTopInset: railTopInset,
            attentionContext: attentionContext, session: agent.sessionName, showTerminal: { _ in showTerminal() }
        )
    }
}
#endif
