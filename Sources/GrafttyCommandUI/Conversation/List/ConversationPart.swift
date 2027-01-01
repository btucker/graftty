import Foundation
import GrafttyProtocol

/// What the list draws at once: a whole row, or a piece of a large one.
struct ConversationPart: Identifiable, Equatable {
    let id: String
    let row: ConversationRow
    let place: ConversationPartPlace
    let setting: ConversationRowSetting

    private init(row: ConversationRow, place: ConversationPartPlace, setting: ConversationRowSetting) {
        id = row.id
        self.row = row
        self.place = place
        self.setting = setting
    }

    static func end(_ end: ConversationRequestEnd, of requestID: String) -> Self {
        let id = requestID + "-state"
        return .init(row: .init(id: id, content: .automatic(end.text)), place: .init(rowID: id, end: end), setting: .init())
    }

    private struct Piece {
        let content: ConversationRow.Content
        var join = ConversationPartPlace.Join.none
        var detail: ConversationStepPiece?
    }

    /// `outputs` has the open steps.
    static func parts(of row: ConversationRow, setting: ConversationRowSetting = .init(), isOpen: Bool,
                      outputs: [String: ConversationStepOutput] = [:]) -> [ConversationPart] {
        let whole = [ConversationPart(row: row, place: .init(rowID: row.id), setting: setting)]
        let pieces: [Piece]
        switch row.content {
        case .message(let record):
            guard record.actor != .user, case .message(var message) = record.body else { return whole }
            pieces = ConversationMarkdownParts.split(message.text).map { piece in
                var record = record
                message.text = piece.text
                record.body = .message(message)
                return .init(content: .message(record), join: piece.join)
            }
        case .steps(let group) where isOpen && !group.steps.isEmpty:
            pieces = [.init(content: row.content)] + Self.pieces(of: group, outputs: outputs)
        default:
            return whole
        }
        return pieces.enumerated().map { index, piece in
            // The first part keeps the row's ID, so a message that outgrows one part is not drawn anew.
            .init(row: .init(id: index == 0 ? row.id : "\(row.id)#\(index)", content: piece.content),
                  place: .init(rowID: row.id, index: index, isLast: index == pieces.count - 1, join: piece.join, detail: piece.detail),
                  setting: setting)
        }
    }

    private static let stepsPerPart = 20

    private static func pieces(of group: ConversationStepGroup, outputs: [String: ConversationStepOutput]) -> [Piece] {
        var pieces: [Piece] = [], waiting: [ConversationRecord] = []
        func finishWaiting() {
            if !waiting.isEmpty { pieces.append(.init(content: .steps(.init(entries: waiting)))) }
            waiting = []
        }
        for entry in group.entries {
            waiting.append(entry)
            if case .step(let step) = entry.body, let output = outputs[entry.id] {
                finishWaiting()
                let details = ConversationStepPiece.pieces(of: step, output: output)
                pieces += details.enumerated().map { index, detail in
                    .init(content: .steps(.init(entries: [entry])), join: .code(above: index > 0, below: index < details.count - 1), detail: detail)
                }
            } else if waiting.count == stepsPerPart {
                finishWaiting()
            }
        }
        finishWaiting()
        return pieces
    }
}

/// Which piece of its row a view draws.
struct ConversationPartPlace: Equatable {
    enum Join: Equatable {
        case none
        case code(above: Bool, below: Bool)
        /// Each column's share of the width, the same in every part of one table.
        case table(widths: [Double], above: Bool, below: Bool)
    }

    let rowID: String
    var index = 0
    var isLast = true
    var join = Join.none
    var detail: ConversationStepPiece?
    /// For the line below a request.
    var end: ConversationRequestEnd?
}

/// What a row needs to know about the rows around it.
struct ConversationRowSetting: Equatable {
    enum Next { case other, steps, added }

    var next = Next.other
    /// The user sent it while the request was worked on.
    var isAdded = false
    /// The message's request is still worked on.
    var isWorking = false
    var wasCutOff = false
    /// "New since you left" stands above it.
    var startsNew = false
    /// When the current work began.
    var workingSince: Date?

    static func all(in request: ConversationRequest) -> [Self] {
        let isWorking = request.state == .working, goesOn = isWorking || request.state == .needsYou
        var since: Date?
        return request.rows.enumerated().map { index, row in
            var setting = Self()
            switch row.content {
            case .message(let record):
                guard case .message(let message) = record.body else { break }
                if record.actor == .user {
                    since = record.at ?? since
                    setting.isAdded = isAdded(row, at: index)
                    setting.isWorking = isWorking
                } else {
                    setting.wasCutOff = !message.isComplete && !goesOn
                }
            case .steps(let group) where group.isCurrent: setting.workingSince = since ?? group.steps.first?.at
            default: break
            }
            if index + 1 < request.rows.count {
                let next = request.rows[index + 1]
                if case .steps = next.content { setting.next = .steps } else if isAdded(next, at: index + 1) { setting.next = .added }
            }
            return setting
        }
    }

    private static func isAdded(_ row: ConversationRow, at index: Int) -> Bool {
        if index > 0, case .message(let record) = row.content { record.actor == .user } else { false }
    }
}

extension ConversationStepGroup {
    init(entries: [ConversationRecord]) {
        self.init(steps: entries.filter(\.isStep), notes: entries.filter { !$0.isStep })
    }

    /// Steps and notes in the order they came. The host sends them apart, so their times decide.
    var entries: [ConversationRecord] {
        var entries: [ConversationRecord] = [], notes = notes[...]
        for step in steps {
            while let note = notes.first, let said = note.at, let began = step.at, said <= began { entries.append(notes.removeFirst()) }
            entries.append(step)
        }
        return entries + notes
    }
}

private extension ConversationRecord {
    var isStep: Bool { if case .step = body { true } else { false } }
}
