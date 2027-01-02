import GrafttyProtocol
import SwiftUI

/// Every result of the conversation, newest first.
struct PanelResults: View {
    let context: ConversationRowContext

    var body: some View {
        let entries = Self.entries(in: context.model.view)
        VStack(alignment: .leading, spacing: ConversationMetrics.blockSpacing) {
            if entries.isEmpty {
                Text("Nothing yet").conversationText(context.metrics.body).foregroundStyle(context.palette.quiet)
            } else {
                ResultsRow(entries: entries, context: context)
            }
            if context.model.earlier != nil {
                Button("Show earlier results") { Task { await context.model.loadEarlier() } }.buttonStyle(ConversationLinkStyle(context: context))
            }
        }
    }

    static func entries(in view: ConversationView) -> [ResultsRow.Entry] {
        var seen: Set<[String]> = [], entries: [ResultsRow.Entry] = []
        func isNew(_ result: ConversationResult) -> Bool { seen.insert(["\(result.kind)", result.target]).inserted }
        for request in view.requests.reversed() {
            let at = request.rows.reversed().lazy.compactMap(\.date).first
            for row in request.rows.reversed() {
                guard case .results(let results) = row.content else { continue }
                // The same files can change again, and each change has its own diff.
                for result in results.reversed() where isNew(result) || result.kind == .files {
                    entries.append(.init(result: result, rowID: row.id, at: at))
                }
            }
        }
        // The host also names results of requests that are not loaded. A diff needs its request.
        return entries + view.results.filter { isNew($0) && $0.kind != .files }.map { .init(result: $0, rowID: nil) }
    }
}

private extension ConversationRow {
    var date: Date? {
        switch content {
        case .message(let record), .ask(let record): record.at
        case .steps(let group): group.steps.last?.at
        case .results, .automatic, .notice, .unknown: nil
        }
    }
}
