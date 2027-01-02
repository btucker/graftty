import GrafttyProtocol
import SwiftUI

struct ResultsRow: View {
    struct Entry: Equatable {
        let result: ConversationResult
        /// The row that shows it, which its diff is asked for by. Nil when that row is not loaded.
        let rowID: String?
        var at: Date?
    }

    let entries: [Entry]
    let context: ConversationRowContext
    @Environment(\.openURL) private var openURL

    init(entries: [Entry], context: ConversationRowContext) {
        self.entries = entries
        self.context = context
    }

    init(results: [ConversationResult], rowID: String, context: ConversationRowContext) {
        self.init(entries: results.map { .init(result: $0, rowID: rowID) }, context: context)
    }

    var body: some View {
        VStack(spacing: 0) {
            context.palette.hairline.frame(height: ConversationMetrics.hairline)
            ForEach(entries.indices, id: \.self) { index in
                let entry = entries[index], result = entry.result
                HStack(alignment: .top, spacing: ConversationMetrics.stepIndent) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(result.title).conversationText(context.metrics.body, weight: ConversationMetrics.strong).foregroundStyle(context.palette.text)
                        subtitle(entry).conversationText(context.metrics.small).foregroundStyle(context.palette.quiet)
                    }
                    Spacer(minLength: 0)
                    if let open = opening(entry) {
                        Button("Open", action: open).buttonStyle(ConversationLinkStyle(context: context)).accessibilityLabel("Open \(result.title)")
                    }
                }
                .padding(.vertical, ConversationMetrics.blockSpacing)
                context.palette.hairline.frame(height: ConversationMetrics.hairline)
            }
        }
    }

    private func subtitle(_ entry: Entry) -> some View {
        HStack(spacing: ConversationMetrics.smallRadius) {
            let words = ConversationResultText.subtitle(entry.result)
            if !words.isEmpty { Text(words).lineLimit(1).truncationMode(.middle) }
            if entry.result.added != nil || entry.result.removed != nil {
                ChangedLines(added: entry.result.added, removed: entry.result.removed, context: context)
            }
            if let at = entry.at { Text("· \(at.formatted(date: .omitted, time: .shortened))").fixedSize() }
        }
    }

    private func opening(_ entry: Entry) -> (() -> Void)? {
        let result = entry.result
        return switch result.kind {
        case .files: entry.rowID.map { rowID in { context.model.panel = .diff(rowID) } }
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
