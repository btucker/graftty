import Foundation
import GrafttyProtocol
@testable import GrafttyKit

/// An agent's connection that does what the test says.
actor ScriptedConnection: ConversationConnection {
    private let events: AsyncStream<ConversationEvent>
    private nonisolated let continuation: AsyncStream<ConversationEvent>.Continuation
    private let failsToStart: Bool
    private var outcome: @Sendable (ConversationCommand) async -> ConversationOutcome
    private(set) var performed: [ConversationCommand] = []
    private(set) var isStopped = false
    private let details: [String: Data]

    init(history: [ConversationEvent] = [], isLoaded: Bool = true, failsToStart: Bool = false, details: [String: Data] = [:],
         outcome: @escaping @Sendable (ConversationCommand) async -> ConversationOutcome = { _ in .accepted }) {
        (events, continuation) = AsyncStream.makeStream()
        self.failsToStart = failsToStart
        self.outcome = outcome
        self.details = details
        history.forEach { continuation.yield($0) }
        if isLoaded { continuation.yield(.historyLoaded) }
    }

    nonisolated func emit(_ events: ConversationEvent...) { events.forEach { continuation.yield($0) } }
    nonisolated func disconnect() { continuation.finish() }

    func start() throws -> AsyncStream<ConversationEvent> {
        if failsToStart { throw AgentChatHostError.missingCredential }
        return events
    }

    func perform(_ command: ConversationCommand) async -> ConversationOutcome {
        performed.append(command)
        return await outcome(command)
    }

    func detail(_ recordID: String, offset: Int) -> Data? { details[recordID].map { Data($0.dropFirst(offset)) } }

    func stop() {
        isStopped = true
        continuation.finish()
    }
}

/// Time that passes when the test says so.
final class ManualSleep: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [(duration: Duration, continuation: CheckedContinuation<Void, Never>)] = []
    private var skipped: Set<Duration> = []

    func callAsFunction(_ duration: Duration) async {
        await withCheckedContinuation { continuation in
            let passes = lock.withLock {
                if !skipped.contains(duration) { waiting.append((duration, continuation)) }
                return skipped.contains(duration)
            }
            if passes { continuation.resume() }
        }
    }

    /// Ends one wait of this length, or the next one if none runs.
    func end(_ duration: Duration) async {
        while !Task.isCancelled {
            let next = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                waiting.firstIndex { $0.duration == duration }.map { waiting.remove(at: $0).continuation }
            }
            if let next { return next.resume() }
            await Task.yield()
        }
    }

    /// Every wait of this length ends at once, from now on.
    func skip(_ duration: Duration) {
        let ended = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            skipped.insert(duration)
            defer { waiting.removeAll { $0.duration == duration } }
            return waiting.filter { $0.duration == duration }.map(\.continuation)
        }
        ended.forEach { $0.resume() }
    }
}

enum Sample {
    static let binding = AgentChatBinding(agentID: "agent", assignmentID: "assignment", conversationID: "conversation")

    static func record(_ id: String, _ body: ConversationBody, turn: String? = nil, cause: String? = nil,
                       actor: ConversationActor = .agent) -> ConversationEvent {
        .record(.init(id: id, turnID: turn, causeID: cause, actor: actor, body: body))
    }

    static func you(_ id: String, _ text: String = "Fix the test") -> ConversationEvent {
        record(id, .message(.init(text: text)), actor: .user)
    }

    static func says(_ id: String, _ text: String, turn: String? = nil) -> ConversationEvent {
        record(id, .message(.init(text: text)), turn: turn)
    }

    static func start(_ turn: String, cause: String? = nil, actor: ConversationActor = .agent) -> ConversationEvent {
        record("\(turn)-start", .turn(.started), turn: turn, cause: cause, actor: actor)
    }

    static func end(_ turn: String) -> ConversationEvent { record("\(turn)-end", .turn(.ended(.completed)), turn: turn) }

    static func question(_ id: String, turn: String? = nil, state: ConversationAsk.State = .open) -> ConversationEvent {
        record(id, .ask(.init(kind: .question, state: state, questions: [
            .init(id: "q", text: "Merge?", options: [.init(label: "Merge"), .init(label: "Not yet")]),
        ])), turn: turn)
    }

    static func finishedRequests(_ range: ClosedRange<Int>) -> [ConversationEvent] {
        range.flatMap { [you("u\($0)", "Request \($0)"), start("t\($0)"), says("a\($0)", "Done \($0).", turn: "t\($0)"), end("t\($0)")] }
    }
}

/// What a device shows, folded from a feed as `ConversationModel` does it.
struct Device {
    var view: ConversationView
    var cursor: ConversationCursor
    var earlier: String?
    private var updates: AsyncStream<ConversationUpdate>.Iterator
    private(set) var received: [ConversationUpdate] = []

    init?(_ feed: ConversationFeed) {
        guard case .attached(let page, let updates) = feed else { return nil }
        view = page.view
        cursor = page.cursor
        earlier = page.earlier
        self.updates = updates.makeAsyncIterator()
    }

    mutating func resume(_ feed: ConversationFeed) -> Bool {
        guard case .resumed(let updates) = feed else { return false }
        self.updates = updates.makeAsyncIterator()
        return true
    }

    /// Folds the next update. False when the updates stopped or one does not fit.
    mutating func follow() async -> Bool {
        guard let update = await updates.next(), view.apply(update.change) else { return false }
        received.append(update)
        cursor = .init(binding: cursor.binding, sequence: update.sequence, token: cursor.token)
        return true
    }

    /// Puts an earlier page before what the device holds.
    mutating func add(_ page: ConversationPage) {
        var requests = page.view.requests
        if let last = requests.last, let split = view.requests.first, last.id == split.id {
            view.requests[0].rows = last.rows + split.rows
            requests.removeLast()
        }
        view.requests = requests + view.requests
        earlier = page.earlier
        cursor = page.cursor
    }

    func text(of rowID: String) -> String? {
        for row in view.requests.flatMap(\.rows) where row.id == rowID {
            if case .message(let record) = row.content, case .message(let message) = record.body { return message.text }
        }
        return nil
    }
}
