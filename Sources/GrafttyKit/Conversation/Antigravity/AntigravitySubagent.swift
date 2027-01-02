import Foundation
import GrafttyProtocol

/// An agent that Antigravity started. It works in a conversation of its own, and its requests reach only who follows that.
struct AntigravitySubagent {
    let conversationID: String
    let name: String
    /// The step that started it.
    let causeID: String
    let turnID: String
    private(set) var decoder = AntigravityConversationDecoder()

    init(conversationID: String, name: String, causeID: String, turnID: String) {
        self.conversationID = conversationID
        self.name = name
        self.causeID = causeID
        self.turnID = turnID
    }

    mutating func decode(_ data: Data, history: [[String: Any]]) -> [ConversationEvent] { attributed(decoder.decode(data, history: history)) }
    mutating func startOver() -> [ConversationEvent] { attributed(decoder.startOver()) }
    mutating func interruptRequests() -> [ConversationEvent] { attributed(decoder.interruptRequests()) }
    mutating func setSubagent(_ id: String, isRunning: Bool) -> [ConversationEvent] { attributed(decoder.setSubagent(id, isRunning: isRunning)) }
    mutating func stopWork() -> [ConversationEvent] { attributed(decoder.stopWork()) }

    private func attributed(_ events: [ConversationEvent]) -> [ConversationEvent] {
        events.compactMap { event in
            if case .removed = event { return event }
            guard case .record(let record) = event, isShown(record.body) else { return nil }
            return .record(.init(id: record.id, turnID: turnID, causeID: causeID, actor: .subagent(id: conversationID, name: name), at: record.at, body: record.body))
        }
    }

    /// Its messages and turns are for the agent that started it.
    private func isShown(_ body: ConversationBody) -> Bool {
        switch body {
        case .step, .task, .unknown: true
        case .ask(let ask): ask.kind != .plan
        case .message, .result, .turn, .notice: false
        }
    }

    /// Those that it started are shown in the same turn.
    mutating func takeSubagentsToFollow() -> [AntigravitySubagent] {
        decoder.takeSubagentsToFollow().map { .init(conversationID: $0.conversationID, name: $0.name, causeID: $0.causeID, turnID: turnID) }
    }
}
