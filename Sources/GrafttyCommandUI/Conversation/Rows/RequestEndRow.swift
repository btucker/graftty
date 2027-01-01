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
        HStack(alignment: .firstTextBaseline, spacing: ConversationMetrics.linkSpacing) {
            if let refusal = commands.refusal { Text(refusal).foregroundStyle(context.palette.quiet) } else { text.textSelection(.enabled) }
            ForEach(end.tasks, id: \.id) { task in
                Button(end.tasks.count == 1 ? "Stop" : "Stop \(task.name)") { commands.perform(.stopTask(id: task.id), in: context.model) }
                    .accessibilityLabel("Stop \(task.name)")
            }
            .buttonStyle(ConversationLinkStyle(context: context))
        }
        .conversationText(context.metrics.small)
        .onChange(of: end) { commands.forget() }
    }
}
