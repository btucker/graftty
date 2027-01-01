import GrafttyProtocol
import SwiftUI

/// The messages that the conversation does not show yet, and why.
struct PendingMessages: View {
    let messages: [SentState.Message]
    let style: MessageBoxStyle
    let takeBack: (String) -> Void
    let sendAgain: (String) -> Void
    let dismiss: (String) -> Void

    var body: some View {
        FittingScroll(maximumHeight: style.pendingMaximumHeight, anchor: .bottom) { list }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("conversation.box.pending")
    }

    private var list: some View {
        VStack(alignment: .trailing, spacing: style.pillSpace) { ForEach(messages) { row($0) } }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.bottom, style.noticeInsets.bottom)
    }

    private func row(_ message: SentState.Message) -> some View {
        VStack(alignment: .trailing, spacing: ConversationMetrics.spaceAfterName) {
            Text(verbatim: words(message.draft)).conversationText(style.metrics.body).lineLimit(style.pendingLines)
                .foregroundStyle(style.theme.background)
                .padding(ConversationMetrics.bubblePadding)
                .background(style.palette.yours, in: RoundedRectangle(cornerRadius: style.metrics.bubbleRadius, style: .circular))
            ViewThatFits(in: .horizontal) {
                HStack(spacing: ConversationMetrics.linkSpacing) { line(message) }
                VStack(alignment: .trailing, spacing: ConversationMetrics.linkSpacing) { line(message) }
            }
            .conversationText(style.metrics.small)
        }
    }

    @ViewBuilder private func line(_ message: SentState.Message) -> some View {
        Text(state(message.outcome)).multilineTextAlignment(.trailing)
            .foregroundStyle(message.outcome == .uncertain ? style.palette.failed : style.palette.quiet)
        HStack(spacing: ConversationMetrics.linkSpacing) {
            switch message.outcome {
            case .waitingForConnection: link("Take back", message, takeBack)
            case .uncertain:
                link("Send again", message, sendAgain)
                link("Dismiss", message, dismiss)
            case .sending: EmptyView()
            }
        }
    }

    private func link(_ title: String, _ message: SentState.Message, _ action: @escaping (String) -> Void) -> some View {
        Button(title) { action(message.id) }
            .buttonStyle(MessageBoxPressStyle(style: style))
            .foregroundStyle(style.palette.yours)
            .contentShape(Rectangle().inset(by: -ConversationMetrics.touchMargin))
    }

    private func words(_ draft: ConversationDraft) -> String {
        let names = draft.files.map(\.name) + (draft.images.isEmpty ? [] : [draft.images.count == 1 ? "1 image" : "\(draft.images.count) images"])
        return ([draft.text].filter { !$0.isEmpty } + names).joined(separator: "\n")
    }

    private func state(_ outcome: SentState.Message.Outcome) -> String {
        switch outcome {
        case .waitingForConnection: "Waits for the connection"
        case .sending: "Sending…"
        case .uncertain: "This may not have arrived. Sending it again can deliver it twice."
        }
    }
}
