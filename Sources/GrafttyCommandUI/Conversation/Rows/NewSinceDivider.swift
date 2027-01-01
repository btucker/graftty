import SwiftUI

struct NewSinceDivider: View {
    static let words = "New since you left"
    let context: ConversationRowContext

    var body: some View {
        HStack(spacing: ConversationMetrics.linkSpacing) {
            line
            Text(Self.words).conversationText(context.metrics.small).foregroundStyle(context.palette.quiet).fixedSize()
                .accessibilityAddTraits(.isHeader)
            line
        }
        .padding(.top, ConversationMetrics.spaceBeforeList)
        .padding(.bottom, context.metrics.messageSpacing)
    }

    private var line: some View { context.palette.hairline.frame(height: ConversationMetrics.hairline) }
}
