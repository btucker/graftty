import GrafttyProtocol
import SwiftUI

/// Results remain reviewable without presenting an answer field.
struct WorktreeContextNotices: View {
    let context: SidebarWorktreeContext
    let secondary: Color
    /// Limits the list to one agent's results, as on its card.
    var paneID: String? = nil
    /// The exact results to list, in place of those `paneID` selects.
    var items: [SidebarActivityItem]? = nil
    @Environment(\.worktreeContextActions) private var actions
    @State private var isSending = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(items ?? paneID.map(context.notices(session:)) ?? context.pending.filter { $0.agentStop?.notice != nil }) { item in
                VStack(alignment: .leading, spacing: 8) {
                    Text("For review").font(.caption).foregroundStyle(secondary)
                        .worktreeHeaderWashText()
                    Text(item.agentStop?.notice ?? item.title).fixedSize(horizontal: false, vertical: true)
                        .worktreeHeaderWashText()
                    if let dismiss = actions?.dismissNotice, let occurrence = item.occurrence {
                        Button("Dismiss") {
                            isSending = true
                            failure = nil
                            Task { @MainActor in
                                failure = await dismiss(context.worktree, occurrence)
                                isSending = false
                            }
                        }
                        .buttonStyle(.bordered)
                        .disabled(isSending)
                        .accessibilityIdentifier("worktree.context.notice.dismiss")
                    }
                }
            }
            if let failure {
                Text(failure).font(.callout).foregroundStyle(secondary)
                    .worktreeHeaderWashText()
            }
        }
        .accessibilityIdentifier("worktree.context.notices")
    }
}

/// @spec CONTEXT-104
/// While a worktree has an unread result whose agent has no card, the sidebar shall show that result with its dismissal control between the worktree's panel and the agent cards.
public struct WorktreeUnroutedNotices: View {
    let context: SidebarWorktreeContext
    let items: [SidebarActivityItem]
    let foreground: Color

    /// Nil when every unread result has a card to show it.
    public init?(context: SidebarWorktreeContext?, cardSessions: Set<String>, foreground: Color) {
        guard let context else { return nil }
        let items = context.notices(outside: cardSessions)
        guard !items.isEmpty else { return nil }
        self.context = context; self.items = items; self.foreground = foreground
    }

    public var body: some View {
        WorktreeContextNotices(context: context, secondary: foreground.opacity(0.7), items: items)
            .font(.callout)
            .foregroundStyle(foreground)
            .padding(.horizontal, 10).padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: AgentCard.cornerRadius, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: AgentCard.cornerRadius, style: .continuous).strokeBorder(Color.orange.opacity(0.3)) }
    }
}
