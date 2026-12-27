#if canImport(UIKit)
import GrafttyCommandUI
import GrafttyProtocol
import SwiftUI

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
            attentionContext: attentionContext, session: agent.sessionName, showTerminal: showTerminal
        )
    }
}
#endif
