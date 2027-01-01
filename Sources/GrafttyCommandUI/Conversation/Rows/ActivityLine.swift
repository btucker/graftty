import GrafttyProtocol
import SwiftUI

/// What the agent does now, and for how long.
struct ActivityLine: View {
    let group: ConversationStepGroup
    let since: Date?
    let context: ConversationRowContext

    var body: some View {
        HStack(spacing: 0) {
            Text(ConversationActivity.text(group)).lineLimit(1).truncationMode(.tail)
            if let since {
                TimelineView(.periodic(from: since, by: 1)) { time in
                    Text(" · \(ConversationActivity.clock(time.date.timeIntervalSince(since)))").monospacedDigit().fixedSize()
                }
                .accessibilityHidden(true)
            }
        }
    }
}
