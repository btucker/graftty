import GrafttyProtocol
import SwiftUI

private struct ChatSessionsOnStageKey: EnvironmentKey {
    static let defaultValue: Set<String> = []
}

public extension EnvironmentValues {
    /// The pane sessions whose Chat is on screen beside the agent cards. A card
    /// or banner points there and does not repeat the form (AGENT-6.421).
    var chatSessionsOnStage: Set<String> {
        get { self[ChatSessionsOnStageKey.self] }
        set { self[ChatSessionsOnStageKey.self] = newValue }
    }
}

/// Where the user answers a request that this view shows without controls.
enum AgentAnswerPlace: Equatable {
    case chat, terminal

    var hint: String {
        switch self {
        case .chat: "Answer in Chat."
        case .terminal: "Answer in the agent's terminal."
        }
    }

    /// Nil until it is known where the request can be answered.
    @MainActor init?(model: AgentChatModel, isChatOnStage: Bool) {
        let requests = model.snapshot?.requests ?? []
        if isChatOnStage, requests.contains(where: \.canAnswerInChat) {
            self = .chat
        } else if model.unavailable != nil || !requests.isEmpty || model.snapshot?.turnState == .waitingOnRequest {
            self = .terminal
        } else {
            return nil
        }
    }
}

struct AgentAnswerPlaceHint: View {
    let place: AgentAnswerPlace?
    var secondary: Color = .secondary

    var body: some View {
        if let place {
            Text(place.hint).font(.caption).foregroundStyle(secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A live approval on an agent card: what Chat's card says, and its answers.
struct AgentApprovalView: View {
    let model: AgentChatModel
    let request: AgentChatPendingRequest
    @Environment(\.worktreeContextActions) private var actions
    @State private var isSending = false

    var body: some View {
        let heading = AgentChatView.title(for: request.kind)
        VStack(alignment: .leading, spacing: 10) {
            Text("Waiting for you").font(.caption.weight(.semibold)).foregroundStyle(.orange)
            Text(heading).font(.callout.weight(.semibold))
            if AgentChatView.showsSummary(request.summary, heading: heading) {
                Text(request.summary).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let detail = request.detail, detail != request.summary {
                Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { buttons }
                VStack(alignment: .leading, spacing: 8) { buttons }
            }
            .disabled(isSending || model.isReconnecting || model.unavailable != nil)
            if let notice = model.notice { Text(notice).font(.caption).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent.card.approval")
    }

    @ViewBuilder private var buttons: some View {
        let decisions = AgentChatView.approvalDecisions(for: request)
        if decisions.contains(.accept) {
            Button("Approve") { answer(.accept) }.buttonStyle(.borderedProminent)
                .accessibilityIdentifier("agent.card.approval.accept")
        }
        if decisions.contains(.acceptForSession) {
            Button("Approve for session") { answer(.acceptForSession) }.buttonStyle(.bordered)
        }
        if decisions.contains(.decline) {
            Button("Decline") { answer(.decline) }.buttonStyle(.bordered)
                .accessibilityIdentifier("agent.card.approval.decline")
        }
    }

    private func answer(_ decision: AgentChatDecision) {
        if let key = actions?.departureKey { WorktreeDepartureStore.shared.acted(in: key) }
        isSending = true
        Task {
            await model.answer(request, decision)
            isSending = false
        }
    }
}

/// A question form. Chat keeps the footer, which holds Send, on screen and
/// scrolls the rest; a card or popover already scrolls as a whole.
struct AgentQuestionFormLayout<Content: View, Footer: View>: View {
    let pinsFooter: Bool
    @ViewBuilder let content: Content
    @ViewBuilder let footer: Footer
    @State private var contentHeight: CGFloat = maxContentHeight

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if pinsFooter {
                ScrollView {
                    content.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollDismissesKeyboard(.interactively)
                .frame(maxHeight: min(contentHeight, maxContentHeight))
            } else {
                content
            }
            footer
        }
    }
}

private let maxContentHeight: CGFloat = 380
