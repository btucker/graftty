import GrafttyProtocol
import SwiftUI

/// Draws any row, or a part of one, at the conversation's width.
struct ConversationRowView: View {
    let part: ConversationPart
    let context: ConversationRowContext

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if part.setting.startsNew, part.place.index == 0 { NewSinceDivider(context: context) }
            content.background { if context.isMarked(part), !isBubble { mark } }
        }
            .animation(ConversationMotion.animation(ConversationMotion.markFade, reduceMotion: false), value: context.isMarked(part))
            .frame(maxWidth: ConversationMetrics.maximumTextWidth, alignment: .leading)
            .padding(.leading, context.metrics.leadingPadding)
            .padding(.trailing, context.metrics.trailingPadding)
            .leading()
            .padding(.bottom, space)
    }

    private var isBubble: Bool { if case .message(let record) = part.row.content { record.actor == .user } else { false } }

    private var mark: some View {
        RoundedRectangle(cornerRadius: ConversationMetrics.markRadius).fill(context.palette.selected).padding(-ConversationMetrics.markMargin)
    }

    @ViewBuilder private var content: some View {
        if let end = part.place.requestEnd { RequestEndRow(end: end, context: context) } else { row }
    }

    @ViewBuilder private var row: some View {
        switch part.row.content {
        case .message(let record):
            if case .message(let message) = record.body { MessageRow(record: record, message: message, part: part, context: context) }
        case .steps(let group): StepsRow(group: group, part: part, context: context)
        case .ask(let record):
            if case .ask(let ask) = record.body { AskRow(ask: ask, part: part, context: context) }
        case .results(let results): ResultsRow(results: results, rowID: part.place.rowID, context: context)
        case .automatic(let text): NoticeRow(text: text, part: part, context: context)
        case .notice(let notice): NoticeRow(text: notice.text, detail: notice.technicalDetail, part: part, context: context)
        case .unknown: UnknownRow(context: context)
        }
    }

    private var space: CGFloat {
        guard part.place.isLast else {
            switch (part.row.content, part.place.join) {
            case (.steps, .code(_, below: false)): return ConversationMetrics.codeRadius
            case (.steps, _), (_, .code(_, below: true)), (_, .table(_, _, below: true)): return 0
            default: return ConversationMetrics.blockSpacing
            }
        }
        switch part.row.content {
        case .steps: return ConversationMetrics.spaceAfterSteps
        case .results: return ConversationMetrics.spaceAfterResults
        default: break
        }
        switch part.setting.next {
        case .steps: return ConversationMetrics.spaceBeforeSteps
        case .added: return ConversationMetrics.spaceBeforeAdded
        case .other: return context.metrics.messageSpacing
        }
    }
}
