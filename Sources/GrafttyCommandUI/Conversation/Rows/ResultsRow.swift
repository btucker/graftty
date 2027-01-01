import GrafttyProtocol
import SwiftUI

/// What the work produced.
struct ResultsRow: View {
    let results: [ConversationResult]
    let rowID: String
    let context: ConversationRowContext
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(spacing: 0) {
            context.palette.hairline.frame(height: ConversationMetrics.hairline)
            ForEach(results.indices, id: \.self) { index in
                let result = results[index]
                HStack(alignment: .top, spacing: ConversationMetrics.stepIndent) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(result.title).conversationText(context.metrics.body, weight: ConversationMetrics.strong).foregroundStyle(context.palette.text)
                        subtitle(result).conversationText(context.metrics.small).foregroundStyle(context.palette.quiet)
                    }
                    Spacer(minLength: 0)
                    if let open = opening(result) {
                        Button("Open", action: open).buttonStyle(ConversationLinkStyle(context: context)).accessibilityLabel("Open \(result.title)")
                    }
                }
                .padding(.vertical, ConversationMetrics.blockSpacing)
                context.palette.hairline.frame(height: ConversationMetrics.hairline)
            }
        }
    }

    private func subtitle(_ result: ConversationResult) -> some View {
        HStack(spacing: ConversationMetrics.smallRadius) {
            let words = ConversationResultText.subtitle(result)
            if !words.isEmpty { Text(words).lineLimit(1).truncationMode(.middle) }
            ChangedLines(added: result.added, removed: result.removed, context: context)
        }
    }

    private func opening(_ result: ConversationResult) -> (() -> Void)? {
        switch result.kind {
        case .files: { context.model.panel = .diff(rowID) }
        case .preview: { context.model.panel = .preview(result.target) }
        case .pullRequest, .link:
            URL(string: result.target).flatMap { url in ["http", "https"].contains(url.scheme?.lowercased()) ? { openURL(url) } : nil }
        case .unknown: nil
        }
    }
}

enum ConversationResultText {
    static func subtitle(_ result: ConversationResult) -> String {
        switch result.kind {
        case .files: "Changed files"
        case .pullRequest: ["Pull request", result.state?.lowercased()].compactMap { $0 }.joined(separator: " · ")
        case .preview: "Preview"
        case .link: URL(string: result.target)?.host() ?? result.target
        case .unknown: ""
        }
    }
}
