import GrafttyProtocol
import SwiftUI

struct RequestEndRow: View {
    let end: ConversationRequestEnd
    let context: ConversationRowContext
    @State private var commands = ConversationRowCommands()

    private var text: Text {
        guard end.isFailure else { return Text(end.text).foregroundColor(context.palette.quiet) }
        let words = Text(end.words).foregroundColor(context.palette.failed)
        return end.reason.map { words + Text(" · \($0)").foregroundColor(context.palette.text) } ?? words
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: ConversationMetrics.linkSpacing) { content }
            VStack(alignment: .leading, spacing: ConversationMetrics.linkSpacing) { content }
        }
        .conversationText(context.metrics.small)
        .onChange(of: end) { commands.forget() }
    }

    @ViewBuilder private var content: some View {
        if let refusal = commands.refusal, !end.stoppableTasks.isEmpty { Text(refusal).foregroundStyle(context.palette.quiet) } else { text.textSelection(.enabled) }
        ForEach(end.stoppableTasks, id: \.id) { task in
            Button(task.stopTitle) { commands.perform(.stopTask(id: task.id), for: task.id, in: context.model) }
                .accessibilityLabel("Stop \(task.name)")
        }
        .buttonStyle(ConversationLinkStyle(context: context))
    }
}
