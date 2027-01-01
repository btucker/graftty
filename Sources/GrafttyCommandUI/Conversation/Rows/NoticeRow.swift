import GrafttyProtocol
import SwiftUI

/// A quiet line, such as what started work on its own. One with more to say opens.
struct NoticeRow: View {
    let text: String
    var detail: String?
    let part: ConversationPart
    let context: ConversationRowContext

    var body: some View {
        let isOpen = context.open.ids.contains(part.id)
        VStack(alignment: .leading, spacing: ConversationMetrics.itemSpacing) {
            HStack(spacing: ConversationMetrics.linkSpacing) {
                Text(text).foregroundStyle(context.palette.quiet).textSelection(.enabled)
                if detail != nil {
                    Button(isOpen ? "Hide" : "Show") { context.open.toggle(part.id, in: part.id) }.buttonStyle(ConversationLinkStyle(context: context))
                }
            }
            .conversationText(context.metrics.small)
            if isOpen, let detail {
                ConversationLongText(AttributedString(detail), id: part.id, partID: part.id, context: context)
                    .conversationText(context.metrics.detail)
                    .foregroundStyle(context.palette.text)
                    .modifier(ConversationCodeBox(context: context))
            }
        }
    }
}
