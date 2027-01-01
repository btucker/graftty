import GrafttyProtocol

/// How a request ended, in a line below its rows. The list adds it, so nobody can read it or jump to it.
struct ConversationRequestEnd: Equatable {
    struct Task: Equatable {
        let id: String
        let name: String
    }

    var words: String
    var isFailure = false
    var reason: String?
    /// The ones that can be stopped.
    var tasks: [Task] = []

    var text: String { [words, reason].compactMap { $0 }.joined(separator: " · ") }

    init(words: String, isFailure: Bool = false, reason: String? = nil, tasks: [Task] = []) {
        self.words = words
        self.isFailure = isFailure
        self.reason = reason
        self.tasks = tasks
    }

    /// Nil while it goes on, when nobody asked for it, and when a row already says it.
    init?(of request: ConversationRequest) {
        guard let first = request.rows.first, Self.wasAskedFor(request, first) else { return nil }
        switch request.state {
        case .waitingToStart, .working, .needsYou: return nil
        case .done: self.init(words: "Done")
        case .replied(let running):
            let tasks = request.tasks.compactMap { record -> Task? in
                if case .task(let task) = record.body, task.isRunning, task.canStop { .init(id: record.id, name: task.name) } else { nil }
            }
            self.init(words: "Replied · \(running.formatted(.list(type: .and))) running", tasks: tasks)
        case .stopped:
            if Self.saysItWasCutOff(request) { return nil }
            self.init(words: "Stopped")
        case .failed(let reason):
            if request.rows.allSatisfy(\.wasNotSent) { return nil }
            self.init(words: "Failed", isFailure: true, reason: reason.isEmpty ? nil : reason)
        case .unknown(let reason):
            if reason.isEmpty { return nil }
            self.init(words: reason)
        }
    }

    private static func wasAskedFor(_ request: ConversationRequest, _ first: ConversationRow) -> Bool {
        switch request.origin {
        case .user, .peer: return true
        // Graftty passes on what started the agent.
        case .graftty: if case .notice = first.content { return true } else { return false }
        case .agent, .subagent, .unknown: return false
        }
    }

    private static func saysItWasCutOff(_ request: ConversationRequest) -> Bool {
        let answer = request.rows.lastIndex { row in
            if case .message(let record) = row.content { record.actor != .user } else { false }
        }
        return answer.map { ConversationRowSetting.all(in: request)[$0].wasCutOff } ?? false
    }
}

private extension ConversationRow {
    var wasNotSent: Bool {
        guard case .message(let record) = content, case .message(let message) = record.body else { return false }
        return switch message.delivery {
        case .failed, .uncertain, .held: true
        default: false
        }
    }
}
