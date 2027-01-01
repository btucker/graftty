import Foundation
import GrafttyProtocol

/// What one publication of a session means for the viewers of today's Chat.
struct ConversationRecordBatch: Sendable {
    let events: [ConversationEvent]
    let turnState: AgentChatTurnState
    /// The asks that can still be answered.
    let openAsks: Set<String>
}

extension ConversationRecordBatch {
    init(events: [ConversationEvent], view: ConversationView) {
        self.events = events
        var waits = false, works = false
        var openAsks: Set<String> = []
        for request in view.requests {
            switch request.state {
            case .working: works = true
            case .needsYou:
                waits = true
                for case .ask(let record) in request.rows.lazy.map(\.content) {
                    if case .ask(let ask) = record.body, ask.state == .open { openAsks.insert(record.id) }
                }
            // Work that only runs in the background leaves today's viewers free to send.
            case .waitingToStart, .replied, .done, .stopped, .failed, .unknown: break
            }
        }
        self.openAsks = openAsks
        turnState = waits ? .waitingOnRequest : works ? .active : .idle
    }
}

/// The newest records of a conversation, for a viewer of today's Chat that opens later.
struct RecentConversationRecords {
    private static let limit = 1000

    private var order: [String] = []
    private var records: [String: ConversationRecord] = [:]

    var events: [ConversationEvent] { order.compactMap { records[$0] }.map(ConversationEvent.record) }

    /// Whether this only repeats that a message is held.
    func alreadyHolds(_ event: ConversationEvent) -> Bool {
        guard case .record(let record) = event else { return false }
        return record.isHeld && records[record.id]?.isHeld == true
    }

    mutating func apply(_ event: ConversationEvent) {
        switch event {
        case .record(let record):
            if records.updateValue(record, forKey: record.id) == nil { order.append(record.id) }
            if order.count > Self.limit * 2 { trim() }
        case .removed(let id):
            if records.removeValue(forKey: id) != nil { order.removeAll { $0 == id } }
        case .textDelta(let id, let delta):
            if records[id] == nil {
                apply(.record(.init(id: id, actor: .agent, body: .message(.init(text: "", isComplete: false)))))
            }
            guard case .message(var message)? = records[id]?.body, !message.isComplete else { return }
            message.text += delta
            records[id]?.body = .message(message)
        case .settings, .historyLoaded, .ended, .unknown: break
        }
    }

    private mutating func trim() {
        let oldest = order.dropLast(Self.limit).filter { records[$0]?.stillMatters != true }
        oldest.forEach { records[$0] = nil }
        order.removeAll { records[$0] == nil }
    }
}

private extension ConversationRecord {
    var isHeld: Bool {
        if case .message(let message) = body, case .held? = message.delivery { true } else { false }
    }

    var stillMatters: Bool {
        switch body {
        case .ask(let ask): ask.state == .open
        case .message(let message): message.isWaiting(turnID: turnID)
        default: false
        }
    }
}

private extension ConversationActor {
    var isSubagent: Bool { if case .subagent = self { true } else { false } }
}

private extension ConversationMessage {
    func isWaiting(turnID: String?) -> Bool {
        switch delivery {
        case .queued, .held: true
        case nil, .sending, .sent, .seen, .failed, .uncertain, .unknown: startsNextTurn && turnID == nil
        }
    }
}

/// Turns an agent's records into the items of today's Chat.
struct LegacyConversationItems {
    private var items: [String: AgentChatItem] = [:]
    private var asks: [String: ConversationAsk] = [:]
    private var opened: Set<String> = []
    private var turnState = AgentChatTurnState.idle
    private var unidentified = 0
    /// Whether the turn that runs already has something in it, so that a message now joins it.
    private var turnHasBegun = false
    private(set) var queue: [AgentChatQueuedMessage] = []

    mutating func events(for batch: ConversationRecordBatch) -> [AgentChatEvent] {
        var events = batch.events.flatMap { convert($0) }
        events += requests(open: batch.openAsks)
        if batch.turnState != turnState {
            turnState = batch.turnState
            events.append(.turnState(turnState))
        }
        // The end comes last, because nothing follows it.
        for case .ended(let reason) in batch.events { events.append(.ended(reason: reason)) }
        return events
    }

    private mutating func convert(_ event: ConversationEvent) -> [AgentChatEvent] {
        switch event {
        case .record(let record): return convert(record)
        case .removed(let id):
            queue.removeAll { $0.id == id }
            return []
        case .textDelta(let id, let delta):
            turnHasBegun = true
            guard let known = items[id] else {
                items[id] = .init(id: id, turnID: nil, kind: .agent, text: delta, isComplete: false)
                return [.textDelta(itemID: id, turnID: nil, kind: .agent, delta: delta)]
            }
            guard !known.isComplete else { return [] }
            items[id]?.text += delta
            return [.textDelta(itemID: id, turnID: known.turnID, kind: known.kind, delta: delta)]
        case .settings(let settings): return [.commands(settings.commands)]
        case .unknown:
            unidentified += 1
            return show(.init(id: "unknown-\(unidentified)", turnID: nil, kind: .notice, text: Self.unknownText, isComplete: true))
        case .historyLoaded, .ended: return []
        }
    }

    private mutating func convert(_ record: ConversationRecord) -> [AgentChatEvent] {
        switch record.body {
        case .message(let message): return convert(message, record)
        case .step(let step):
            turnHasBegun = true
            return show(Self.item(step, record))
        case .ask(let ask):
            asks[record.id] = ask
            return []
        case .turn where record.actor.isSubagent: return []
        case .turn(.started):
            turnHasBegun = false
            return []
        case .turn(.ended(let reason)):
            turnHasBegun = false
            guard let text = Self.text(reason) else { return [] }
            return show(.init(id: record.id, turnID: record.turnID, kind: .notice, text: text, isComplete: true))
        case .notice(let notice):
            return show(.init(id: record.id, turnID: record.turnID, kind: .notice, text: notice.text, detail: notice.technicalDetail, isComplete: true))
        case .unknown:
            return show(.init(id: record.id, turnID: record.turnID, kind: .notice, text: Self.unknownText, isComplete: true))
        case .result, .task: return []
        }
    }

    private mutating func convert(_ message: ConversationMessage, _ record: ConversationRecord) -> [AgentChatEvent] {
        if message.isWaiting(turnID: record.turnID) {
            if let index = queue.firstIndex(where: { $0.id == record.id }) {
                queue[index].text = message.text
            } else {
                queue.append(.init(submissionID: record.id, text: message.text, createdAt: record.at ?? Date()))
            }
            return []
        }
        queue.removeAll { $0.id == record.id }
        let kind: AgentChatItem.Kind
        var text = message.text
        switch record.actor {
        case .user, .graftty: kind = .user
        case .peer(let name):
            kind = .user
            text = WorktreePromptContent.peerMessage(from: name, text: text)
        case .agent, .subagent, .unknown: kind = .agent
        }
        let joins = kind == .user && (items[record.id].map { $0.isSteer == true } ?? turnHasBegun)
        if record.turnID != nil || kind == .agent { turnHasBegun = true }
        return show(.init(id: record.id, turnID: record.turnID, kind: kind, text: text, submissionID: message.submissionID,
                          isComplete: message.isComplete, isSteer: joins ? true : nil))
    }

    private mutating func show(_ item: AgentChatItem) -> [AgentChatEvent] {
        if let known = items[item.id], known == item || (known.isComplete && !item.isComplete) { return [] }
        items[item.id] = item
        return [.item(item)]
    }

    private mutating func requests(open: Set<String>) -> [AgentChatEvent] {
        let closed = opened.subtracting(open).sorted()
        let new = open.subtracting(opened).sorted()
        opened = open
        return closed.map { .requestResolved(id: $0) } + new.compactMap { id in
            asks[id].map { .requestOpened(Self.request($0, id: id)) }
        }
    }

    // MARK: Words

    private static let unknownText = "Something Chat can't show yet. Open the terminal to see it."

    private static func text(_ reason: ConversationTurn.Reason) -> String? {
        switch reason {
        case .completed, .stopped, .unknown: nil
        case .failed(let reason): reason
        case .cutOff: "The agent was cut off."
        }
    }

    private static func item(_ step: ConversationStep, _ record: ConversationRecord) -> AgentChatItem {
        let kind: AgentChatItem.Kind, text: String
        if let command = step.command {
            (kind, text) = (.command, command)
        } else if step.added != nil || step.removed != nil {
            (kind, text) = (.fileChange, step.paths.isEmpty ? "Changed files" : step.paths.joined(separator: "\n"))
        } else {
            let detail = step.summary ?? step.paths.first
            (kind, text) = (.tool, detail.map { "\(step.tool): \($0)" } ?? step.tool)
        }
        let outcome: AgentChatItem.Outcome? = switch step.state {
        case .failed: .failed
        case .stopped: .interrupted
        case .running, .finished, .unknown: nil
        }
        return .init(id: record.id, turnID: record.turnID, kind: kind, text: text, detail: step.outputTail.isEmpty ? nil : step.outputTail,
                     isComplete: step.state != .running, outcome: outcome)
    }

    private static func request(_ ask: ConversationAsk, id: String) -> AgentChatPendingRequest {
        if ask.answerableInChat, ask.kind == .question, !ask.questions.isEmpty { return .init(id: id, questions: ask.questions) }
        let decisions: [AgentChatDecision] = [.accept] + (ask.sessionRule == nil ? [] : [.acceptForSession]) + [.decline]
        switch ask.kind {
        case .approval:
            return .init(id: id, kind: ask.command == nil && ask.diff != nil ? .fileChangeApproval : .commandApproval,
                         summary: ask.command ?? (ask.diff == nil ? "The agent asks for permission" : "Apply file changes"),
                         detail: ask.why ?? ask.diff, canAnswerInChat: ask.answerableInChat, decisions: decisions)
        case .plan:
            return .init(id: id, kind: .other, summary: "Approve the plan", detail: ask.plan, canAnswerInChat: ask.answerableInChat, decisions: decisions)
        case .question, .unknown:
            return .init(id: id, kind: .other, summary: ask.questions.first?.text ?? "The agent is waiting for an answer",
                         detail: ask.why, canAnswerInChat: false)
        }
    }
}

/// Serves today's Chat from a new conversation, so that an agent needs only one connection.
actor LegacyConversationBackend: AgentChatBackend {
    private let session: ConversationSession
    private var feed: AgentChatBroadcaster
    private var items = LegacyConversationItems()
    private var following: Task<Void, Never>?
    private var submitting: Set<String> = []

    init(session: ConversationSession) {
        self.session = session
        feed = AgentChatBroadcaster(binding: session.binding)
    }

    var snapshot: AgentChatSnapshot { feed.snapshot }
    var canReuse: Bool { !feed.isEnded }

    func start() async throws {
        let (recent, batches) = await session.followRecords()
        show(recent)
        following = Task { [weak self] in
            for await batch in batches { await self?.show(batch) }
            await self?.disconnect()
        }
    }

    private func show(_ batch: ConversationRecordBatch) {
        for event in items.events(for: batch) { feed.emit(event) }
        feed.setQueuedMessages(items.queue)
    }

    private func disconnect() { feed.disconnect() }

    func stop(reason: String) {
        following?.cancel()
        feed.finish(reason: reason)
    }

    func subscribe(features: AgentChatFeatures) -> (AgentChatSnapshot, AsyncStream<AgentChatUpdate>) {
        feed.subscribe(features: features) { [weak self] id in Task { await self?.removeSubscriber(id) } }
    }

    func subscribe(features: AgentChatFeatures, resume: AgentChatResumeCursor?) -> AgentChatFeed {
        feed.subscribe(features: features, resume: resume) { [weak self] id in Task { await self?.removeSubscriber(id) } }
    }

    private func removeSubscriber(_ id: UUID) { feed.removeSubscriber(id) }

    func submit(_ submission: AgentChatSubmission, features: AgentChatFeatures) async -> AgentChatSubmissionResult {
        if let earlier = feed.rememberedResult(for: submission.submissionID) { return earlier }
        guard !feed.isEnded else { return .rejected(.ended) }
        let isIdle = feed.snapshot.canStartTurn && submitting.isSubset(of: [submission.submissionID])
        guard isIdle || submission.mode != nil else { return .rejected(.busy) }
        submitting.insert(submission.submissionID)
        defer { submitting.remove(submission.submissionID) }
        let outcome = await session.perform(.send(id: submission.submissionID, text: submission.text, files: submission.documents ?? [],
                                                  images: submission.images ?? [],
                                                  afterThisTurn: submission.mode == .queue && !isIdle))
        let result: AgentChatSubmissionResult
        switch outcome {
        case .accepted: result = .accepted
        case .uncertain, .unknown: result = .uncertain
        case .refused, .alreadyAnswered: return .rejected(.unavailable)
        }
        feed.remember(result, for: submission.submissionID)
        return result
    }

    func cancelQueued(submissionID: String) async -> Bool { await session.perform(.takeBack(id: submissionID)) == .accepted }

    /// The new conversation has no way to send a waiting message into the turn that runs.
    func promoteQueued(submissionID: String, features: AgentChatFeatures) -> Bool { false }

    func editQueued(submissionID: String, text: String) async -> Bool {
        await session.perform(.edit(id: submissionID, text: text)) == .accepted
    }

    func interrupt() async -> Bool { await session.perform(.stop) == .accepted }

    func answer(requestID: String, decision: AgentChatDecision) async -> Bool {
        guard feed.snapshot.requests.first(where: { $0.id == requestID })?.allows(decision) == true else { return false }
        return await session.perform(.answer(askID: requestID, answerID: UUID().uuidString, decision: decision, mode: nil, note: nil)) == .accepted
    }
}
