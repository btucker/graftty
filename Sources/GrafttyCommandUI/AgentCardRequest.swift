import SwiftUI
import GrafttyProtocol

/// What an agent wants from the user, at the foot of its card: its question
/// with background and options, or a result to review (LAYOUT-2.271).
public struct AgentCardRequest: View {
    public enum Content: Equatable {
        /// The worktree's question belongs to this agent: background, options and reply.
        case ask
        /// Another agent holds the worktree's question; this one's shows as text alone.
        case question(String)
    }

    let context: SidebarWorktreeContext
    let session: String
    let foreground: Color

    /// Nil when the agent in `session` asks for nothing and has nothing to review.
    public init?(context: SidebarWorktreeContext?, session: String?, foreground: Color) {
        guard let context, let session,
              Self.content(context: context, session: session) != nil || Self.hasNotice(context: context, session: session)
        else { return nil }
        self.context = context; self.session = session; self.foreground = foreground
    }

    public static func content(context: SidebarWorktreeContext, session: String) -> Content? {
        if context.question != nil, context.questionPaneID == session { return .ask }
        return context.question(session: session).map(Content.question)
    }

    public static func hasNotice(context: SidebarWorktreeContext, session: String) -> Bool {
        !context.notices(session: session).isEmpty
    }

    public var body: some View {
        let secondary = foreground.opacity(0.6)
        VStack(alignment: .leading, spacing: 10) {
            switch Self.content(context: context, session: session) {
            case .ask: WorktreeContextAsk(context: context, secondary: secondary)
            case .question(let text): Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
            case nil: EmptyView()
            }
            if Self.hasNotice(context: context, session: session) {
                WorktreeContextNotices(context: context, secondary: secondary, paneID: session)
            }
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 9).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.08))
        #if os(iOS)
        // The card's own text is small and fixed; its request stays in proportion.
        .dynamicTypeSize(.xSmall)
        #endif
    }
}
