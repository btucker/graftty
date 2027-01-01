import Foundation
import GrafttyProtocol

/// What VoiceOver says for a part that is not drawn, and who and when above a message.
enum ConversationSpokenText {
    static let cutOff = "This answer was cut off."

    static func sender(_ record: ConversationRecord, in part: ConversationPart, agentName: String) -> String {
        let name = switch record.actor {
        case .user: part.setting.isAdded ? "You added" : "You"
        case .agent: agentName
        case .subagent(_, let name): name ?? agentName
        case .peer(let name): name
        case .graftty: "Graftty"
        case .unknown: "Someone"
        }
        return [name, record.at?.formatted(date: .omitted, time: .shortened)].compactMap { $0 }.joined(separator: " · ")
    }

    static func text(_ part: ConversationPart, agentName: String) -> String {
        let text = content(part, agentName: agentName)
        return part.setting.startsNew && part.place.index == 0 ? NewSinceDivider.words + ". " + text : text
    }

    private static func content(_ part: ConversationPart, agentName: String) -> String {
        switch part.row.content {
        case .message(let record):
            guard case .message(let message) = record.body else { return "" }
            let before = part.place.index == 0 ? [sender(record, in: part, agentName: agentName)] : []
            let delivery = ConversationDeliveryText.words(message, isOwn: record.actor == .user, isWorking: part.setting.isWorking)?.text
            let after = part.place.isLast ? message.attachments + [part.setting.wasCutOff ? cutOff : nil, delivery].compactMap { $0 } : []
            return (before + [message.text] + after).filter { !$0.isEmpty }.joined(separator: ". ")
        case .ask(let record):
            guard case .ask(let ask) = record.body else { return "" }
            let question = ask.state == .open ? [] : ConversationAskText.questions(ask) + [ask.why, ask.command].compactMap { $0 }
            return (question + [ConversationAskText.outcome(ask)]).filter { !$0.isEmpty }.joined(separator: ". ")
        case .steps(let group):
            if let detail = part.place.detail { return text(detail) }
            if part.place.index > 0 { return group.entries.compactMap(name).joined(separator: ". ") }
            return group.isCurrent ? ConversationActivity.text(group) : ConversationStepText.summary(group)
        case .results(let results): return results.map(\.title).joined(separator: ", ")
        case .automatic(let text): return text
        case .notice(let notice): return notice.text
        case .unknown: return UnknownRow.words
        }
    }

    private static func name(_ entry: ConversationRecord) -> String? {
        switch entry.body {
        case .step(let step): [ConversationStepText.name(step), ConversationStepText.approval(step)].compactMap { $0 }.joined(separator: ". ")
        case .message(let note): note.text
        default: nil
        }
    }

    private static func text(_ piece: ConversationStepPiece) -> String {
        switch piece {
        case .reason(let title, let lines): ([title] + lines).joined(separator: ". ")
        case .command(let command): command
        case .text(let lines): lines.map(\.text).joined(separator: "\n")
        case .diff(let lines): lines.map(\.source).joined(separator: "\n")
        case .image: "Picture"
        case .words(let words): words
        }
    }
}
