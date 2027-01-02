import GrafttyProtocol
import SwiftUI

/// A question, plan or approval. While it is open its card shows it, and this is only its place.
struct AskRow: View {
    let ask: ConversationAsk
    let part: ConversationPart
    let context: ConversationRowContext

    var body: some View {
        VStack(alignment: .leading, spacing: ConversationMetrics.blockSpacing) {
            let outcome = ConversationAskText.outcome(ask)
            switch ask.state {
            case .open: quiet(outcome)
            case .answered:
                question
                ConversationBubble(context: context) {
                    Text(verbatim: outcome).conversationText(context.metrics.body).textSelection(.enabled)
                }
                opening
            case .withdrawn, .interrupted, .unknown:
                question
                quiet(outcome)
            }
        }
    }

    /// The open question's card has its own way to these.
    @ViewBuilder private var opening: some View {
        if case .ask(let record) = part.row.content, let link = ask.panelLink(record.id) {
            Button(link.title) { context.model.panel = link.item }.buttonStyle(ConversationLinkStyle(context: context))
        }
    }

    private func quiet(_ text: String) -> some View {
        Text(text).conversationText(context.metrics.small).foregroundStyle(context.palette.quiet)
    }

    @ViewBuilder private var question: some View {
        VStack(alignment: .leading, spacing: ConversationMetrics.spaceBeforeList) {
            ForEach(ConversationAskText.questions(ask), id: \.self) { question in
                Text(question).conversationText(context.metrics.body, weight: ConversationMetrics.strong)
            }
            if let why = ask.why, !why.isEmpty { Text(why).conversationText(context.metrics.body) }
        }
        .foregroundStyle(context.palette.text)
        .textSelection(.enabled)
        .leading()
        if let command = ask.command, !command.isEmpty {
            ConversationLongText(AttributedString(ConversationStepText.command(command)), id: part.id, partID: part.id, context: context)
                .conversationText(context.metrics.stepCode, design: .monospaced)
                .foregroundStyle(context.palette.text)
                .modifier(ConversationCodeBox(context: context))
        }
    }
}

enum ConversationAskText {
    static func outcome(_ ask: ConversationAsk) -> String {
        switch ask.state {
        case .open: "Asked you"
        case .answered(let summary): summary.isEmpty ? "Answered" : summary
        case .withdrawn: "No longer needed"
        case .interrupted: "Stopped before you answered"
        case .unknown: UnknownRow.words
        }
    }

    static func questions(_ ask: ConversationAsk) -> [String] {
        switch ask.kind {
        case .question: ask.questions.map(\.text)
        case .plan: ["Plan"]
        case .approval:
            if let diff = ask.diff, case let files = ConversationDiffLine.files(in: diff), !files.isEmpty { files }
            else if ask.command?.isEmpty != false, ask.why?.isEmpty != false { ["Permission request"] }
            else { [] }
        case .unknown: []
        }
    }
}

private extension ConversationAsk {
    func panelLink(_ id: String) -> (title: String, item: ConversationPanelItem)? {
        if plan != nil { return ("Open the plan", .plan(id)) }
        if diff != nil { return ("Open the change", .diff(id)) }
        return picture != nil ? ("Open the picture", .ask(id)) : nil
    }
}
