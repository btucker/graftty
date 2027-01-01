import GrafttyProtocol
import SwiftUI

struct MessageRow: View {
    let record: ConversationRecord
    let message: ConversationMessage
    let part: ConversationPart
    let context: ConversationRowContext

    var body: some View {
        if record.actor == .user { UserMessage(record: record, message: message, part: part, context: context) } else { said }
    }

    private var said: some View {
        VStack(alignment: .leading, spacing: 0) {
            if part.place.index == 0 { SenderLine(text: ConversationSpokenText.sender(record, in: part, agentName: context.agentName), part: part, context: context) }
            ConversationMarkdownView(text: message.text, part: part, context: context)
            if part.place.isLast, part.setting.wasCutOff {
                Text("This answer was cut off.").conversationText(context.metrics.small).foregroundStyle(context.palette.quiet)
                    .padding(.top, ConversationMetrics.spaceBeforeList)
            }
        }
        .contextMenu { CopyMessage(part: part, context: context) }
    }
}

/// Who and when, with Copy beside it under the pointer.
private struct SenderLine: View {
    let text: String
    let part: ConversationPart
    let context: ConversationRowContext
    var isTrailing = false
    @State private var isHovered = false

    @ViewBuilder private var copy: some View {
        #if os(macOS)
        CopyMessage(part: part, context: context).buttonStyle(ConversationLinkStyle(context: context)).opacity(isHovered ? 1 : 0)
        #endif
    }

    var body: some View {
        HStack(spacing: ConversationMetrics.linkSpacing) {
            if isTrailing { copy }
            Text(text).conversationText(context.metrics.small).foregroundStyle(context.palette.quiet)
            if !isTrailing { copy }
        }
        .padding(.bottom, ConversationMetrics.spaceAfterName)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
    }
}

private struct CopyMessage: View {
    let part: ConversationPart
    let context: ConversationRowContext
    var body: some View {
        Button("Copy Message") { context.open.wholeText(of: part.place.rowID).map(ConversationClipboard.copy) }
    }
}

private struct UserMessage: View {
    let record: ConversationRecord
    let message: ConversationMessage
    let part: ConversationPart
    let context: ConversationRowContext

    var body: some View {
        let beginning = ConversationOwnText.beginning(of: message.text), isOpen = context.open.ids.contains(part.id)
        VStack(alignment: .trailing, spacing: 0) {
            SenderLine(text: ConversationSpokenText.sender(record, in: part, agentName: context.agentName), part: part, context: context, isTrailing: true)
            ConversationBubble(context: context, isMarked: context.isMarked(part)) {
                let shown = isOpen ? message.text : beginning ?? message.text
                let text = Text(verbatim: shown).conversationText(context.metrics.body)
                if shown.utf16.count > ConversationMetrics.longestLine { text } else { text.textSelection(.enabled) }
                if beginning != nil {
                    Button(isOpen ? "Show less" : "Show more") { context.open.toggle(part.id, in: part.id) }
                        .buttonStyle(.plain)
                        .conversationText(context.metrics.small, weight: ConversationMetrics.strong)
                        .padding(.top, ConversationMetrics.spaceBeforeList)
                        .contentShape(Rectangle().inset(by: -ConversationMetrics.touchMargin))
                }
            }
            .contextMenu { CopyMessage(part: part, context: context) }
            if let delivery = message.delivery { DeliveryLine(delivery: delivery, record: record, message: message, isWorking: part.setting.isWorking, context: context) }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

/// The user's own words.
struct ConversationBubble<Content: View>: View {
    let context: ConversationRowContext
    var isMarked = false
    @ViewBuilder let content: Content

    private var shape: UnevenRoundedRectangle {
        .init(topLeadingRadius: context.metrics.bubbleRadius, bottomLeadingRadius: context.metrics.bubbleRadius,
              bottomTrailingRadius: context.metrics.bubbleTailRadius, topTrailingRadius: context.metrics.bubbleRadius)
    }

    var body: some View {
        TrailingFraction(fraction: ConversationMetrics.bubbleWidthFraction) {
            VStack(alignment: .leading, spacing: 0) { content }
                // The palette keeps this color readable on the background, and so the other way round.
                .foregroundStyle(context.theme.background)
                .padding(ConversationMetrics.bubblePadding)
                .background(context.palette.yours, in: shape)
                .overlay { if isMarked { shape.stroke(context.palette.text, lineWidth: ConversationMetrics.markOutline) } }
        }
    }
}

private struct TrailingFraction: Layout {
    let fraction: CGFloat

    private func size(_ view: LayoutSubview, in width: CGFloat) -> CGSize { view.sizeThatFits(.init(width: width * fraction, height: nil)) }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions().width
        return .init(width: width, height: subviews.first.map { size($0, in: width).height } ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let view = subviews.first else { return }
        view.place(at: .init(x: bounds.maxX, y: bounds.minY), anchor: .topTrailing, proposal: .init(size(view, in: bounds.width)))
    }
}

/// What became of a message.
enum ConversationDeliveryText {
    enum Action: Equatable { case edit, takeBack, sendAgain }

    /// Nil when there is nothing to say any more.
    static func words(_ message: ConversationMessage, isWorking: Bool) -> (text: String, actions: [Action])? {
        guard let delivery = message.delivery else { return nil }
        return switch delivery {
        case .sending: ("Sending…", [])
        case .queued: (message.startsNextTurn ? "Waits for the next turn" : "Queued", [.edit, .takeBack])
        case .sent: isWorking ? ("Sent", []) : nil
        case .seen: isWorking ? ("Seen", []) : nil
        case .failed(let isSafe): isSafe ? ("Not sent. It’s safe to send again.", [.sendAgain]) : ("Not sent.", [])
        case .uncertain: ("It’s not known whether this message arrived.", [])
        case .unknown: nil
        }
    }
}

private struct DeliveryLine: View {
    let delivery: ConversationMessage.Delivery
    let record: ConversationRecord
    let message: ConversationMessage
    let isWorking: Bool
    let context: ConversationRowContext
    @State private var refusal: String?
    @State private var isWaiting = false

    var body: some View {
        if let (text, actions) = ConversationDeliveryText.words(message, isWorking: isWorking) {
            HStack(spacing: ConversationMetrics.linkSpacing) {
                Text(refusal ?? text).conversationText(context.metrics.small).foregroundStyle(context.palette.quiet)
                ForEach(actions.indices, id: \.self) { index in button(actions[index]) }
            }
            .buttonStyle(ConversationLinkStyle(context: context))
            .padding(.top, ConversationMetrics.spaceBeforeList)
            .onChange(of: delivery) { refusal = nil }
        }
    }

    @ViewBuilder private func button(_ action: ConversationDeliveryText.Action) -> some View {
        switch action {
        case .edit: Button("Edit") { takeBack(toEdit: true) }
        case .takeBack: Button("Take back") { takeBack(toEdit: false) }
        case .sendAgain: Button("Send again") { perform(.send(id: record.id, text: message.text, files: [], images: [], afterThisTurn: message.startsNextTurn)) }
        }
    }

    private func takeBack(toEdit: Bool) {
        perform(.takeBack(id: record.id)) {
            guard toEdit else { return }
            context.model.draft.text = [message.text, context.model.draft.text].filter { !$0.isEmpty }.joined(separator: "\n")
        }
    }

    private func perform(_ command: ConversationCommand, then: @escaping @MainActor () -> Void = {}) {
        guard !isWaiting else { return }
        isWaiting = true
        Task { @MainActor in
            let outcome = await context.model.perform(command)
            isWaiting = false
            refusal = nil
            switch outcome {
            case .accepted: then()
            case .refused(let reason): refusal = reason
            case .uncertain, .alreadyAnswered, .unknown: refusal = "It’s not known whether that worked."
            }
        }
    }
}
