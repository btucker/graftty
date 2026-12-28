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

    @State private var showsReview = false
    @Environment(\.colorScheme) private var colorScheme
    private func ink(_ opacity: Double) -> Double { AgentSidebarInk.opacity(opacity, isDark: colorScheme == .dark) }

    /// A result to review waits as one row until opened, so it never outweighs its card;
    /// a question needs an answer and stays open (LAYOUT-2.303).
    public static func foldsToARow(context: SidebarWorktreeContext, session: String) -> Bool {
        content(context: context, session: session) == nil
    }

    public var body: some View {
        if Self.foldsToARow(context: context, session: session), !showsReview { reviewRow } else { full }
    }

    private var reviewRow: some View {
        let notices = context.notices(session: session)
        return Button { showsReview = true } label: {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(notices.count > 1 ? "For review · \(notices.count)" : "For review")
                    .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(AgentSidebarInk.attention(isDark: colorScheme == .dark))
                    .padding(.horizontal, 7).padding(.vertical, 1.5)
                    .background(AgentStatusDot.asking.opacity(0.18), in: Capsule()).fixedSize()
                Text(notices.first.map { $0.agentStop?.notice ?? $0.title } ?? "")
                    .font(.system(size: 11.5)).foregroundStyle(foreground.opacity(ink(0.62))).lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.system(size: 8.5, weight: .semibold)).foregroundStyle(foreground.opacity(ink(0.4)))
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            #if os(iOS)
            .frame(minHeight: 40)
            #endif
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("For review: \(notices.first.map { $0.agentStop?.notice ?? $0.title } ?? "")")
        .accessibilityIdentifier("worktree.context.review.open")
    }

    /// Beneath this agent's question: the files it named and the words that started it (CONTEXT-112).
    private func evidence(files: [String], secondary: Color) -> AgentAskEvidenceView? {
        let agent = AgentAskEvidence.agent(context: context, session: session)
        // The card already says who started its agent.
        return AgentAskEvidenceView(files: files, source: agent?.launchSource, secondary: secondary,
                                    showsStartedBy: agent?.startedBy?.isEmpty ?? true)
    }

    private var full: some View {
        let secondary = foreground.opacity(ink(0.6))
        return VStack(alignment: .leading, spacing: 10) {
            if let content = Self.content(context: context, session: session) {
                ProviderQuestionCard(context: context, session: session) { place in
                    switch content {
                    case .ask:
                        WorktreeContextAsk(context: context, secondary: secondary, files: context.questionFiles, answerPlace: place)
                    case .question(let text):
                        VStack(alignment: .leading, spacing: 8) {
                            Text(agentText: text).font(.callout).fixedSize(horizontal: false, vertical: true)
                            AgentAnswerPlaceHint(place: place, secondary: secondary)
                        }
                    }
                }
                evidence(files: [], secondary: secondary)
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

/// Attention identifies the pane. Only a live Chat request can supply answer
/// controls, and they show once: here, or in the Chat beside this card. A stopped turn continues to use the occurrence-checked reply.
struct ProviderQuestionCard<Fallback: View>: View {
    let context: SidebarWorktreeContext
    let session: String?
    /// The request as text, with where to answer it.
    @ViewBuilder let fallback: (AgentAnswerPlace?) -> Fallback
    @Environment(\.worktreeContextActions) private var actions
    @Environment(\.chatSessionsOnStage) private var chatSessionsOnStage

    var body: some View {
        if let session, !(context.questionIsStoppedTurn && context.questionPaneID == session),
           let agent = context.worktree.chatAgent(session: session), let connect = actions?.questionChat {
            LiveRequests(isChatOnStage: chatSessionsOnStage.contains(session),
                         connect: { connect(context.worktree, agent.id) }, fallback: fallback)
                .id("\(agent.id)/\(agent.assignmentID ?? "")")
        } else {
            fallback(.terminal)
        }
    }

    private struct LiveRequests: View {
        let isChatOnStage: Bool
        let connect: @MainActor () -> AgentChatConnection?
        let fallback: (AgentAnswerPlace?) -> Fallback
        @State private var model = AgentChatModel()
        @State private var attempt = 0

        var body: some View {
            AgentLiveRequestsView(model: model, isChatOnStage: isChatOnStage, retry: { attempt += 1 }, fallback: fallback)
                .task(id: attempt) {
                    await model.run(connect() ?? .unavailable("This host isn't connected."))
                }
        }
    }
}

/// The requests of a followed session, or the fallback text when none can be answered here.
struct AgentLiveRequestsView<Fallback: View>: View {
    let model: AgentChatModel
    let isChatOnStage: Bool
    let retry: () -> Void
    @ViewBuilder let fallback: (AgentAnswerPlace?) -> Fallback

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !isChatOnStage, let snapshot = model.snapshot, snapshot.requests.contains(where: \.canAnswerInChat) {
                ForEach(snapshot.requests.filter(\.canAnswerInChat)) { request in
                    if request.questions != nil {
                        AgentChatQuestionsView(model: model, snapshot: snapshot, request: request)
                    } else {
                        AgentApprovalView(model: model, request: request)
                    }
                }
                if let reason = model.unavailable { Text(reason).font(.caption).foregroundStyle(.secondary) }
            } else {
                fallback(AgentAnswerPlace(model: model, isChatOnStage: isChatOnStage))
            }
            if model.unavailable != nil {
                Button("Retry Chat", action: retry).accessibilityIdentifier("agent.card.retry")
            }
        }
    }
}
