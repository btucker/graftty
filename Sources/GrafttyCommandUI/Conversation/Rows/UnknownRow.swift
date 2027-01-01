import SwiftUI

struct UnknownRow: View {
    static let words = "Something Chat can’t show yet"
    let context: ConversationRowContext

    var body: some View {
        HStack(spacing: ConversationMetrics.linkSpacing) {
            Text(Self.words).conversationText(context.metrics.small).foregroundStyle(context.palette.quiet)
            Button("Open the terminal", action: context.openTerminal).buttonStyle(ConversationLinkStyle(context: context))
        }
    }
}
