import GrafttyProtocol
import SwiftUI

/// An agent's drawing of today or of one choice, with what limits that choice in words.
struct PanelPicture: View {
    let state: ConversationPicture.State
    let limits: [String]
    let agentName: String
    let metrics: PanelMetrics
    let style: PanelStyle

    static let unsafe = "This picture can’t be shown safely."

    var body: some View {
        VStack(alignment: .leading, spacing: metrics.shared.messageSpacing) {
            if let svg = PanelSVG(state.svg) {
                PanelDrawingView(svg: svg)
                    .accessibilityElement().accessibilityLabel(state.about ?? state.title).accessibilityAddTraits(.isImage)
            } else {
                VStack(alignment: .leading, spacing: ConversationMetrics.blockSpacing) {
                    Text(Self.unsafe).foregroundStyle(style.palette.quiet)
                    if let about = state.about { Text(about).foregroundStyle(style.palette.text).textSelection(.enabled) }
                }
                .conversationText(metrics.shared.body)
            }
            if !limits.isEmpty {
                VStack(alignment: .leading, spacing: ConversationMetrics.itemSpacing) {
                    Text("\(agentName)’s proposed limits").fontWeight(ConversationMetrics.strong).foregroundStyle(style.palette.text).accessibilityAddTraits(.isHeader)
                    ForEach(limits.indices, id: \.self) { Text(limits[$0]).foregroundStyle(style.palette.quiet).textSelection(.enabled) }
                }
                .conversationText(metrics.shared.body)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("conversation.panel.limits")
            }
        }
    }
}
