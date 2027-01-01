import GrafttyProtocol

/// How a request ended, in a line below its rows. The list adds it, so nobody can read it or jump to it.
struct ConversationRequestEnd: Equatable {
    struct Task: Equatable {
        let id: String
        let name: String
        let stopTitle: String
    }

    var words: String
    var isFailure = false
    var reason: String?
    var stoppableTasks: [Task] = []

    var text: String { [words, reason].compactMap { $0 }.joined(separator: " · ") }

    init(words: String, isFailure: Bool = false, reason: String? = nil, stoppableTasks: [Task] = []) {
        self.words = words
        self.isFailure = isFailure
        self.reason = reason
        self.stoppableTasks = stoppableTasks
    }

    /// Nil while it goes on and when a row already says it. Of what nobody asked for, it says only what still runs.
    init?(of request: ConversationRequest) {
        guard let first = request.rows.first else { return nil }
        switch request.state {
        case .waitingToStart, .working, .needsYou: return nil
        case .replied(let running):
            let tasks = request.tasks.compactMap { record -> Task? in
                guard case .task(let task) = record.body, task.isRunning, task.canStop else { return nil }
                return .init(id: record.id, name: task.name, stopTitle: running.count == 1 ? "Stop" : "Stop \(task.name)")
            }
            let words = running.formatted(.list(type: .and)) + " running"
            self.init(words: Self.wasAskedFor(request, first) ? "Replied · " + words : words, stoppableTasks: tasks)
        case _ where !Self.wasAskedFor(request, first): return nil
        case .done:
            if request.rows.allSatisfy(\.isNotice) { return nil }
            self.init(words: "Done")
        case .stopped:
            if Self.saysItWasStopped(request) { return nil }
            self.init(words: "Stopped")
        case .failed(let reason):
            if request.rows.allSatisfy({ $0.wasNotSent(with: first) }) { return nil }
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

    private static func saysItWasStopped(_ request: ConversationRequest) -> Bool {
        for (row, setting) in zip(request.rows, ConversationRowSetting.all(in: request)).reversed() {
            switch row.content {
            case .message(let record) where record.actor == .agent: return setting.wasCutOff
            case .ask(let record): if case .ask(let ask) = record.body { return ask.state == .interrupted }
            default: continue
            }
        }
        return false
    }
}

private extension ConversationRow {
    var isNotice: Bool { if case .notice = content { true } else { false } }

    /// The words of another sender in the same input have no delivery of their own.
    func wasNotSent(with first: ConversationRow) -> Bool {
        guard case .message(let record) = content, case .message(let message) = record.body else { return false }
        if case .failed = message.delivery { return true }
        if case .peer = record.actor { return record.causeID == first.id }
        return false
    }
}
