import Foundation

public enum SidebarAgentTitle {
    public static func display(terminalTitle: String, agentName: String?, tabProvider: String? = nil) -> String {
        if let glyph = terminalTitle.first, let tabProvider {
            // These providers put a rotating, space-delimited glyph in their OSC title.
            let isSpinner = switch tabProvider {
            case "codex": "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏".contains(glyph)
            case "claude": "◐◑".contains(glyph)
            default: false
            }
            let remainder = terminalTitle.dropFirst()
            if isSpinner, remainder.first?.isWhitespace != false {
                let title = remainder.drop(while: \.isWhitespace)
                return title.isEmpty ? agentName ?? "" : String(title)
            }
        }
        return terminalTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? agentName ?? "" : terminalTitle
    }
}

public extension WorktreePanes {
    /// The agent whose conversation the host can show in Chat for this tab.
    /// Nil for a host that does not serve Chat, another provider, and a
    /// finished agent.
    func chatAgent(session: String) -> AgentSessionInfo? {
        agents?.first { $0.sessionName == session && $0.chatAvailable == true && !$0.isCompleted }
    }

    /// The drawer shows only terminals, so an agent started in one of its shells stays there.
    func offersChat(_ session: String, in layout: WorkspaceLayout<String>) -> Bool {
        chatAgent(session: session) != nil && !layout.terminals.contains(session)
    }

    func showsChat(_ tab: AgentTabKey, views: AgentViewState, in layout: WorkspaceLayout<String>) -> Bool {
        views.showsChat(tab, chatAvailable: offersChat(tab.session, in: layout))
    }

    func workspaceSessionTitle(_ session: String) -> String {
        let title = layout?.leaves.first { $0.sessionName == session }?.title ?? ""
        guard let agent = agents?.first(where: { $0.presentationSessionName == session }) else {
            return TerminalTabTitle.label(title: title, worktreePath: path)
        }
        return SidebarAgentTitle.display(terminalTitle: title, agentName: agent.name, tabProvider: agent.provider)
    }

    /// The primary active agent's ID, used to anchor worktree-level milestones and live diffs.
    var primaryAgentID: String? {
        agents?.first(where: { !$0.isCompleted && $0.isPrimary == true })?.id
            ?? agents?.first(where: { !$0.isCompleted && $0.isPrimary == nil && $0.parentAgentID == nil })?.id
            ?? agents?.first(where: { !$0.isCompleted && $0.isPrimary == nil })?.id
    }
}
