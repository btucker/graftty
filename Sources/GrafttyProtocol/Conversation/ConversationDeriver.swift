import Foundation

/// Turns an agent's events into requests, rows and states. The owning Mac runs
/// one for each agent, and every device draws its view.
public struct ConversationDeriver: Sendable {
    public private(set) var view = ConversationView()

    /// In the order they began. Some never show, so `view.requests` is shorter.
    private var requests: [DerivedRequest] = []
    private var places: [String: Place] = [:]
    private var turns: [String: DerivedTurn] = [:]
    private var openTurn: String?
    private var reportedTurns = 0
    private var settings = ConversationSettings()
    private var changed: Set<Int> = []
    /// Requests the agent works on in a turn, also those that do not show.
    private var atWork: Set<Int> = []
    /// Requests that no longer hold anything for a reader.
    private var hidden: [String] = []
    private var usedIDs: Set<String> = []
    private var shownCount = 0
    private var unidentifiedCount = 0
    /// Messages that turns named as their cause. The agent may have them.
    private var causes: Set<String> = []

    private struct Place { let request: Int; let entry: Int }

    public init() {}

    public mutating func apply(_ events: [ConversationEvent]) -> ConversationChange {
        for event in events {
            switch event {
            case .record(let record):
                if case .turn(let turn) = record.body { apply(turn, record) } else { receive(record) }
            case .removed(let id): remove(id)
            case .textDelta(let id, let delta): append(delta, to: id)
            case .settings(let settings): self.settings = settings
            case .ended(let reason): end(reason)
            case .historyLoaded: break
            case .unknown(let kind):
                unidentifiedCount += 1
                upsert(.init(id: "unknown-\(unidentifiedCount)", actor: .agent, body: .unknown(kind: kind)))
            }
        }
        return publish()
    }

    public func record(_ id: String) -> ConversationRecord? {
        places[id].map { requests[$0.request].entries[$0.entry].record }
    }

    /// The records of the changed files that a results row shows, oldest first.
    public func filesRecordIDs(ofResultsRow rowID: String) -> [String] {
        guard let request = requests.last(where: { $0.shown != nil && $0.resultsRowID == rowID }) else { return [] }
        let files = Set(request.latestResults().filter { $0.result.kind == .files }.map(\.record.id))
        return request.entries.map(\.record.id).filter(files.contains)
    }

    // MARK: Turns

    private mutating func apply(_ event: ConversationTurn, _ record: ConversationRecord) {
        if case .subagent = record.actor { return }
        if let cause = record.causeID {
            causes.insert(cause)
            if let place = places[cause] { receive(requests[place.request].entries[place.entry].record) }
        }
        switch event {
        case .started:
            let id = record.turnID ?? record.id
            numberIfNew(id)
            // An old start can arrive last. It does not cut off the newer turn that runs.
            if let openTurn, turns[openTurn, default: .init()].number > turns[id, default: .init()].number { return }
            loseOpenTurn(unless: id)
            if case .ended = turns[id]?.phase { return }
            openTurn = id
            turns[id, default: .init()].phase = .open
            if settings.suggestion?.turnID != id { settings.suggestion = nil }
            attach(id, cause: record.causeID, actor: record.actor)
            redraw(id)
        case .ended(let reason):
            guard let id = record.turnID ?? openTurn else { return }
            numberIfNew(id)
            if openTurn == id { openTurn = nil }
            if case .unreported = turns[id, default: .init()].phase { attach(id, cause: record.causeID, actor: record.actor) }
            turns[id, default: .init()].phase = .ended(reason, cause: record.failureCause)
            redraw(id)
        }
    }

    private mutating func numberIfNew(_ turn: String) {
        guard turns[turn, default: .init()].number == 0 else { return }
        reportedTurns += 1
        turns[turn, default: .init()].number = reportedTurns
    }

    private mutating func redraw(_ turn: String) { changed.formUnion(turns[turn]?.requests ?? []) }

    /// A turn whose end was never reported. It can open again, for example
    /// when the connection to a working agent returns.
    private mutating func loseOpenTurn(unless id: String? = nil) {
        guard let openTurn, openTurn != id else { return }
        turns[openTurn]?.phase = .lost
        redraw(openTurn)
        self.openTurn = nil
    }

    /// Finds the request a turn works on. A turn with none yet gets one from its first record.
    private mutating func attach(_ turn: String, cause: String?, actor: ConversationActor) {
        guard turns[turn]?.request == nil else { return }
        if let cause, let place = places[cause] { return assign(turn, to: place.request) }
        let waiting = requests.indices.reversed().prefix { requests[$0].isUntouched || requests[$0].hasNothingForATurn }
        // An automatic turn can run while a message waits for its own.
        let sinceLastAnswered = requests.indices.reversed().prefix { requests[$0].isUntouched || requests[$0].isAutomatic || requests[$0].hasNothingForATurn }.last ?? requests.endIndex
        let asked = actor.startsAutomaticTurns ? nil : requests.indices.first {
            !requests[$0].takesNoTurn
                && (requests[$0].isHeld || ($0 >= sinceLastAnswered && requests[$0].isUntouched && !requests[$0].isAutomatic))
        }
        if let request = asked ?? waiting.first(where: { requests[$0].isAutomatic && requests[$0].isUntouched && !requests[$0].takesNoTurn }) { assign(turn, to: request) }
    }

    private mutating func assign(_ turn: String, to request: Int) {
        turns[turn, default: .init()].request = request
        turns[turn]?.requests.insert(request)
        if !requests[request].turns.contains(turn) { requests[request].turns.append(turn) }
        redraw(turn)
    }

    // MARK: Records

    private mutating func append(_ delta: String, to id: String) {
        guard let place = places[id] else {
            return upsert(.init(id: id, turnID: openTurn, actor: .agent, body: .message(.init(text: delta, isComplete: false))))
        }
        requests[place.request].entries[place.entry].append(delta)
        show(place)
    }

    private mutating func upsert(_ record: ConversationRecord, isLaunch: Bool = false) {
        if let place = places[record.id] {
            let old = requests[place.request].entries[place.entry]
            guard old.record != record, old.isAbandoned || !old.record.body.isSettled(against: record.body) else { return }
            let isSentAgain = reachedNoTurn(old.record) && !record.failedToSend
            if isSentAgain || old.record.awaitsSend != record.awaitsSend {
                // It takes its place among the messages as if it just arrived.
                remove(record.id)
                requests[place.request].nameOriginAgain()
                return upsert(record, isLaunch: old.isLaunch)
            }
            let wasWaiting = requests[place.request].isHeld || requests[place.request].isUntouched
            requests[place.request].entries[place.entry].record = record
            if let turn = record.takenBy {
                requests[place.request].entries[place.entry].turn = turn
                if wasWaiting || turns[turn]?.request == nil { assign(turn, to: place.request) }
                turns[turn]?.requests.insert(place.request)
            }
            show(place)
            if record.canBeSentAgain { removeOtherSenders(of: record.id) }
            return
        }
        let turn = record.takenBy ?? (record.startsNextTurn || record.awaitsSend ? nil : openTurn)
        let isFirst = requests.isEmpty
        if let turn, !record.isInput, turns[turn, default: .init()].isUnreported { attach(turn, cause: record.causeID, actor: record.actor) }
        let request = request(for: record, turn: turn)
        if let turn {
            if turns[turn]?.request == nil { assign(turn, to: request) }
            turns[turn]?.requests.insert(request)
        }
        let place = Place(request: request, entry: requests[request].entries.count)
        requests[request].entries.append(.init(record: record, turn: turn, isLaunch: isLaunch || isFirst && record.isFromGraftty && !record.isWhyRequest))
        places[record.id] = place
        show(place)
    }

    private mutating func remove(_ id: String) {
        guard let place = places.removeValue(forKey: id) else { return }
        requests[place.request].entries.remove(at: place.entry)
        for (entry, rest) in requests[place.request].entries.enumerated().dropFirst(place.entry) {
            places[rest.record.id] = .init(request: place.request, entry: entry)
        }
        changed.insert(place.request)
        hideIfEmpty(place.request)
        removeOtherSenders(of: id)
    }

    private mutating func removeOtherSenders(of id: String) {
        Self.otherSenders(of: id).prefix { places[$0] != nil }.forEach { remove($0) }
    }

    private mutating func show(_ place: Place) {
        changed.insert(place.request)
        guard requests[place.request].entries[place.entry].isVisible else { return hideIfEmpty(place.request) }
        if requests[place.request].shown == nil, !requests[place.request].isHiddenWhy {
            requests[place.request].shown = shownCount
            shownCount += 1
        }
    }

    private mutating func hideIfEmpty(_ request: Int) {
        guard requests[request].shown != nil, !requests[request].entries.contains(where: \.isVisible) else { return }
        requests[request].shown = nil
        hidden.append(requests[request].id)
    }

    private mutating func request(for record: ConversationRecord, turn: String?) -> Int {
        let current = turn.flatMap { turns[$0]?.request }
        let cause = record.causeID.flatMap { places[$0]?.request }.flatMap { requests[$0].awaitsSend ? nil : $0 }
        if record.awaitsSend { return begin(record) }
        switch (record.body, record.actor) {
        case (.message, .user), (.message, .peer):
            if record.startsNextTurn {
                if let cause { return cause }
                let request = begin(record)
                if let turn { assign(turn, to: request) }
                return request
            }
            if let current, !requests[current].isAutomatic { return current }
            if let cause { return cause }
            if current != nil, let turn, !reachedNoTurn(record) {
                // The user joined work that had no request. What follows is for them.
                let request = begin(record)
                assign(turn, to: request)
                return request
            }
            if openTurn == nil || turn == openTurn,
               let last = requests.indices.last(where: { !requests[$0].isVacant && !requests[$0].takesNoTurn }), requests[last].isUntouched, !requests[last].isHeld,
               requests[last].origin == record.actor { return last }
            return begin(record)
        default:
            if let current { return current }
            if let cause { return cause }
            if turn == nil, !record.isFromGraftty, let last = requests.indices.last(where: { !requests[$0].isHeld && !requests[$0].isVacant }) { return last }
            return begin(record)
        }
    }

    private func reachedNoTurn(_ record: ConversationRecord) -> Bool {
        record.failedToSend && record.turnID == nil && !causes.contains(record.id)
    }

    private mutating func begin(_ record: ConversationRecord) -> Int {
        let id = usedIDs.contains(record.id) ? "\(record.id)-again-\(requests.count)" : record.id
        usedIDs.insert(id)
        requests.append(.init(id: id, origin: record.actor, isWhy: record.isWhyRequest))
        return requests.count - 1
    }

    /// The agent is gone, so nothing it was doing still runs or waits.
    private mutating func end(_ reason: String) {
        loseOpenTurn()
        for index in requests.indices where requests[index].stopEverything() { changed.insert(index) }
        guard requests.contains(where: { $0.shown != nil && !$0.isHeld }) else {
            if let held = requests.last(where: { $0.shown != nil }) {
                let notice = ConversationRecord(id: unusedEndID(after: held.id), actor: .graftty, body: .notice(.init(text: reason)))
                let place = Place(request: begin(notice), entry: 0)
                requests[place.request].entries.append(.init(record: notice, turn: nil, isLaunch: false))
                places[notice.id] = place
                show(place)
            }
            return
        }
        guard let last = requests.indices.last(where: { requests[$0].shown != nil && !requests[$0].isHeld }), let entry = requests[last].entries.last?.record,
              !entry.id.hasSuffix("-ended") else { return }
        let id = unusedEndID(after: entry.id)
        places[id] = .init(request: last, entry: requests[last].entries.count)
        requests[last].entries.append(.init(record: .init(id: id, actor: .graftty, body: .notice(.init(text: reason))), turn: nil, isLaunch: false))
        changed.insert(last)
    }

    private func unusedEndID(after id: String) -> String {
        if places["\(id)-ended"] == nil { return "\(id)-ended" }
        return (2...).lazy.map { "\(id)-\($0)-ended" }.first { places[$0] == nil }!
    }

    /// History and live events overlap, so the news that a message waits or failed can
    /// arrive after its delivery. Sending it again would then deliver it twice.
    private mutating func receive(_ record: ConversationRecord) {
        var record = record
        if let place = places[record.id], record.isOutdated(by: requests[place.request].entries[place.entry].record) { return }
        if causes.contains(record.id), record.canBeSentAgain, case .message(var message) = record.body {
            message.delivery = .sent
            record.body = .message(message)
        }
        Self.attributed(record).forEach { upsert($0) }
    }

    private static func otherSenders(of id: String) -> some Sequence<String> { (2...).lazy.map { "\(id)-sender-\($0)" } }

    /// Separates the user's words from what Graftty or another agent put in the same input.
    /// Before the user sends a message that waits or failed, they have to see all of it.
    private static func attributed(_ record: ConversationRecord) -> [ConversationRecord] {
        guard record.actor == .user, case .message(var message) = record.body else { return [record] }
        let text = ManagedAgentPrompt.userText(message.text)
        let parts = text.hasPrefix(WorktreePromptContent.bootstrapPrompt) ? [] : WorktreePromptContent.chatParts(in: text)
        var senders: [(actor: ConversationActor, texts: [String])] = []
        for part in parts {
            let actor: ConversationActor
            switch part.source {
            case .user: actor = .user
            case .agent(let address): actor = .peer(name: WorktreePromptContent.senderName(address) ?? "Another agent")
            case .generated: continue
            }
            if let known = senders.firstIndex(where: { $0.actor == actor }) {
                senders[known].texts.append(part.text)
            } else {
                senders.insert((actor, [part.text]), at: actor == .user ? 0 : senders.endIndex)
            }
        }
        if senders.isEmpty {
            senders = [(.graftty, parts.isEmpty ? [text] : parts.map { [$0.text, $0.notice?.detail].compactMap { $0 }.joined(separator: "\n") })]
        }
        if record.canBeSentAgain {
            return [.init(id: record.id, turnID: record.turnID, causeID: record.causeID, actor: senders[0].actor, at: record.at, body: record.body)]
        }
        message.text = senders[0].texts.joined(separator: "\n\n")
        let first = ConversationRecord(id: record.id, turnID: record.turnID, causeID: record.causeID, actor: senders[0].actor, at: record.at,
                                       body: .message(message))
        return [first] + zip(otherSenders(of: record.id), senders.dropFirst()).map { id, sender in
            ConversationRecord(id: id, turnID: record.turnID, causeID: record.id, actor: sender.actor, at: record.at,
                               body: .message(.init(text: sender.texts.joined(separator: "\n\n"), startsNextTurn: message.startsNextTurn)))
        }
    }

    // MARK: The view

    private mutating func publish() -> ConversationChange {
        var change = ConversationChange()
        for id in hidden {
            guard let position = view.requests.lastIndex(where: { $0.id == id }) else { continue }
            view.requests.remove(at: position)
            change.removed.append(id)
        }
        var momentsChanged = !hidden.isEmpty, resultsChanged = !hidden.isEmpty
        hidden = []
        for index in changed {
            if requests[index].isAtWork(turns) { atWork.insert(index) } else { atWork.remove(index) }
        }
        let isTurnRunning = openTurn != nil || !atWork.isEmpty
        if view.isTurnRunning != isTurnRunning {
            view.isTurnRunning = isTurnRunning
            change.isTurnRunning = isTurnRunning
        }
        let shown = changed.filter { requests[$0].shown != nil }.sorted { requests[$0].shown! < requests[$1].shown! }
        changed = []
        for index in shown {
            let drawn = requests[index].draw(turns, index: index)
            momentsChanged = momentsChanged || drawn.moments != requests[index].moments
            resultsChanged = resultsChanged || drawn.results != requests[index].results
            requests[index].moments = drawn.moments
            requests[index].results = drawn.results
            let position = view.requests.lastIndex { $0.id == drawn.request.id }
            if let difference = ConversationRequestChange(from: position.map { view.requests[$0] }, to: drawn.request) {
                change.requests.append(difference)
                if let position { view.requests[position] = drawn.request } else { view.requests.append(drawn.request) }
            }
        }
        if momentsChanged || resultsChanged {
            let inOrder = requests.filter { $0.shown != nil }.sorted { $0.shown! < $1.shown! }
            if momentsChanged {
                let moments = inOrder.flatMap(\.moments)
                if moments != view.moments { change.moments = moments }
                view.moments = moments
            }
            if resultsChanged {
                var seen: Set<[String]> = []
                let results = inOrder.reversed().flatMap { $0.results.reversed() }.filter { seen.insert(["\($0.kind)", $0.target]).inserted }
                if results != view.results { change.results = results }
                view.results = results
            }
        }
        if view.settings != settings {
            view.settings = settings
            change.settings = settings
        }
        return change
    }
}

// MARK: - State

private struct DerivedTurn {
    enum Phase {
        /// A record named it, and neither its start nor its end was reported.
        case unreported
        case open
        case ended(ConversationTurn.Reason, cause: ConversationFailureCause?)
        case lost
    }

    var phase = Phase.unreported
    /// Counts up in the order that turns were first reported. Zero before that.
    var number = 0
    /// Where its new records go.
    var request: Int?
    /// Every request that has its records. The user can join a turn that began without them.
    var requests: Set<Int> = []

    var isUnreported: Bool { if case .unreported = phase { true } else { false } }

    var isOver: Bool {
        switch phase {
        case .ended, .lost: true
        case .unreported, .open: false
        }
    }

    var wasCutOff: Bool { if case .ended(.cutOff, _) = phase { true } else { false } }

    /// An ask cannot be answered once its turn broke off.
    var brokeOff: Bool {
        switch phase {
        case .unreported, .open, .ended(.completed, _), .ended(.unknown, _): false
        case .ended(.stopped, _), .ended(.failed, _), .ended(.cutOff, _), .lost: true
        }
    }
}

private struct DerivedEntry {
    var record: ConversationRecord { didSet { settle() } }
    var turn: String?
    /// The text that started the session, which Graftty wrote.
    let isLaunch: Bool
    private(set) var isVisible = false
    /// What the agent reported as decided with this step, which the conversation does not show.
    private(set) var decision: String?
    /// The agent left before this finished. Any newer state of it counts again.
    private(set) var isAbandoned = false

    init(record: ConversationRecord, turn: String?, isLaunch: Bool) {
        self.record = record
        self.turn = turn
        self.isLaunch = isLaunch
        settle()
    }

    private mutating func settle() {
        isAbandoned = false
        switch record.body {
        case .message(let message):
            switch record.actor {
            case .user, .peer: isVisible = true
            case .graftty: isVisible = isLaunch || record.needsSender && !record.isWhyRequest
            case .agent, .subagent, .unknown: isVisible = message.text.contains { !$0.isWhitespace }
            }
        case .step(var step):
            isVisible = !GrafttyReportCommand.matches(step)
            decision = GrafttyReportCommand.decision(in: step)
            if step.state != .running, !step.outputTail.isEmpty {
                step.outputTail = ""
                record.body = .step(step)
            }
        case .result(let result): isVisible = result.kind != .files || !result.target.isEmpty
        case .ask, .notice, .unknown: isVisible = true
        case .task, .turn: isVisible = false
        }
    }

    mutating func append(_ delta: String) {
        guard case .message(var message) = record.body, !message.isComplete else { return }
        message.text += delta
        record.body = .message(message)
    }

    /// Whether it still ran or waited.
    mutating func abandon() -> Bool {
        switch record.body {
        case .task(var task) where task.isRunning:
            task.isRunning = false
            record.body = .task(task)
        case .ask(var ask) where ask.state == .open:
            ask.state = .interrupted
            record.body = .ask(ask)
        case let body where body.isUnfinished && !isAbandoned: break
        default: return false
        }
        isAbandoned = true
        return true
    }
}

private struct DerivedRequest {
    let id: String
    private(set) var origin: ConversationActor
    private let isWhy: Bool
    var resultsRowID: String { id + "-results" }
    var entries: [DerivedEntry] = []
    /// In the order they began to work on this request.
    var turns: [String] = []
    /// Its position among the requests that show. Nil until it has something for a reader.
    var shown: Int?
    var moments: [ConversationMoment] = []
    var results: [ConversationResult] = []

    init(id: String, origin: ConversationActor, isWhy: Bool) {
        self.id = id
        self.origin = origin
        self.isWhy = isWhy
    }

    /// Nobody is known to have asked for it.
    var isAutomatic: Bool {
        switch origin {
        case .user, .peer: false
        case .agent, .subagent, .graftty, .unknown: true
        }
    }

    /// Its answer shows where the user asked Why, and not in the conversation. Only here can the user answer what it asks.
    var isHiddenWhy: Bool {
        isWhy && !entries.contains { if case .ask = $0.record.body { true } else { false } }
    }

    /// The agent has not begun to work on it.
    var isUntouched: Bool { turns.isEmpty && !entries.isEmpty && entries.allSatisfy(\.record.isInput) }

    /// It waits for a turn of its own.
    var isHeld: Bool { awaitsSend || turns.isEmpty && entries.first?.record.startsNextTurn == true }

    /// No turn takes it before the user sends its message again.
    var awaitsSend: Bool { entries.first?.record.awaitsSend == true }

    var takesNoTurn: Bool { awaitsSend || wasNotSent }

    var wasNotSent: Bool {
        guard turns.isEmpty, let first = entries.first?.record, first.failedToSend else { return false }
        return entries.allSatisfy { $0.record.failedToSend || $0.record.isInput && $0.record.causeID == first.id }
    }

    var hasNothingForATurn: Bool {
        turns.isEmpty && entries.allSatisfy { if case .notice = $0.record.body { true } else { false } }
    }

    /// Everything in it was taken back.
    var isVacant: Bool { turns.isEmpty && entries.isEmpty }

    /// The message it began with has left.
    mutating func nameOriginAgain() {
        origin = entries.first(where: \.record.isInput)?.record.actor ?? .agent
    }

    mutating func stopEverything() -> Bool {
        var stopped = false
        for index in entries.indices where entries[index].abandon() { stopped = true }
        return stopped
    }
}

private extension ConversationActor {
    var startsAutomaticTurns: Bool {
        switch self {
        case .user, .agent, .unknown: false
        case .graftty, .peer, .subagent: true
        }
    }
}

private extension ConversationRecord {
    var isFromGraftty: Bool {
        if case .message = body { actor == .graftty } else { false }
    }

    var startsNextTurn: Bool {
        if case .message(let message) = body { message.startsNextTurn } else { false }
    }

    var awaitsSend: Bool {
        if case .message(let message) = body, case .held = message.delivery { true } else { false }
    }

    var canBeSentAgain: Bool {
        guard case .message(let message) = body else { return false }
        return switch message.delivery {
        case .held, .failed(retrySafe: true): true
        case .sending, .queued, .sent, .seen, .failed, .uncertain, .unknown, nil: false
        }
    }

    var failedToSend: Bool {
        if case .message(let message) = body, case .failed? = message.delivery { true } else { false }
    }

    var isBeforeDelivery: Bool {
        guard case .message(let message) = body else { return false }
        return switch message.delivery {
        case .sending, .queued, .held: true
        case .sent, .seen, .failed, .uncertain, .unknown, nil: false
        }
    }

    var takenBy: String? { awaitsSend ? nil : turnID }

    func isOutdated(by known: ConversationRecord) -> Bool {
        isBeforeDelivery && known.mayBeDelivered || failedToSend && known.hasFinalDelivery
    }

    var mayBeDelivered: Bool {
        guard case .message(let message) = body else { return false }
        return switch message.delivery {
        case .sent, .seen, .uncertain, .failed(retrySafe: false): true
        case .sending, .queued, .held, .failed, .unknown: false
        case nil: turnID != nil || !message.startsNextTurn
        }
    }

    /// A message that was only sent, or is uncertain, can still turn out to have failed.
    var hasFinalDelivery: Bool {
        guard case .message(let message) = body else { return false }
        return switch message.delivery {
        case .seen, .failed(retrySafe: false): true
        case .sending, .queued, .held, .sent, .failed, .uncertain, .unknown, nil: false
        }
    }

    /// The user has to read it and decide whether to send it again.
    var needsSender: Bool {
        guard case .message(let message) = body else { return false }
        return switch message.delivery {
        case .held, .failed, .uncertain: true
        case .sending, .queued, .sent, .seen, .unknown, nil: false
        }
    }

    var isWhyRequest: Bool {
        guard isFromGraftty, case .message(let message) = body else { return false }
        return AgentChatWhy.requestID(in: message.text) != nil
    }

    /// Something put to the agent, and not its own work.
    var isInput: Bool {
        guard case .message = body else { return false }
        return switch actor {
        case .user, .peer, .graftty: true
        case .agent, .subagent, .unknown: false
        }
    }
}

private extension ConversationBody {
    /// Whether this already holds the outcome that `other` is an earlier state of.
    /// History and live events overlap, so an old state can arrive last.
    func isSettled(against other: ConversationBody) -> Bool {
        switch (self, other) {
        case (.message(let old), .message(let new)): return old.isComplete && !new.isComplete
        case (.step(let old), .step(let new)): return old.state != .running && new.state == .running
        case (.task(let old), .task(let new)): return !old.isRunning && new.isRunning
        case (.ask(let old), .ask(let new)):
            guard new.state == .open else { return false }
            switch old.state {
            case .answered, .withdrawn: return true
            case .open, .interrupted, .unknown: return false
            }
        default: return false
        }
    }
}

// MARK: - Drawing

private extension DerivedRequest {
    struct Drawn {
        var request: ConversationRequest
        var moments: [ConversationMoment] = []
        var results: [ConversationResult] = []
    }

    func draw(_ turns: [String: DerivedTurn], index: Int) -> Drawn {
        let tasks = entries.compactMap { entry in
            if case .task(let task) = entry.record.body, task.isRunning { entry.record } else { nil }
        }
        let state = state(turns, running: tasks)
        var request = ConversationRequest(id: id, state: state, failureCause: failureCause(turns, state), origin: origin, tasks: tasks, rows: [])
        request.rows = automaticRow(turns) + rows(turns)
        let isWorkedOnHere = self.turns.contains { turns[$0]?.request == index && turns[$0]?.isOver == false }
        if state == .working, isWorkedOnHere, case .steps(var group)? = request.rows.last?.content {
            group.isCurrent = true
            request.rows[request.rows.count - 1].content = .steps(group)
        }
        let results = latestResults()
        let resultsRow = resultsRowID
        if !results.isEmpty { request.rows.append(.init(id: resultsRow, content: .results(results.map(\.result)))) }
        return Drawn(request: request, moments: moments(state, results, rows: request.rows, resultsRow: resultsRow),
                     results: results.map(\.result))
    }

    private func state(_ turns: [String: DerivedTurn], running tasks: [ConversationRecord]) -> ConversationRequestState {
        let waits = entries.contains { entry in
            if case .ask(let ask) = entry.record.body { ask.state == .open && !brokeOff(entry, turns) } else { false }
        }
        if waits { return .needsYou }
        let phases = self.turns.compactMap { turns[$0]?.phase }
        if phases.contains(where: { if case .open = $0 { true } else { false } }) { return .working }
        switch lastReportedPhase(turns) {
        case .ended(.stopped, _), .ended(.cutOff, _), .lost: return .stopped
        case .ended(.failed(let reason), _): return .failed(reason)
        case .ended(.unknown(let reason), _): return .unknown(reason)
        case .ended(.completed, _): break
        case nil, .open, .unreported:
            if wasNotSent { return .failed("The message wasn't sent.") }
            if entries.allSatisfy(\.record.isInput) { return .waitingToStart }
            let unfinished = entries.filter(\.record.body.isUnfinished)
            if !unfinished.isEmpty { return unfinished.allSatisfy(\.isAbandoned) ? .stopped : .working }
        }
        let names = tasks.compactMap { if case .task(let task) = $0.body { task.name } else { nil } }
        return names.isEmpty ? .done : .replied(running: names)
    }

    private func lastReportedPhase(_ turns: [String: DerivedTurn]) -> DerivedTurn.Phase? {
        self.turns.compactMap { turns[$0]?.phase }.last { if case .unreported = $0 { false } else { true } }
    }

    private func failureCause(_ turns: [String: DerivedTurn], _ state: ConversationRequestState) -> ConversationFailureCause? {
        switch (state, lastReportedPhase(turns)) {
        case (.failed, .ended(.failed, let cause)), (.stopped, .ended(.cutOff, let cause)): cause
        default: nil
        }
    }

    /// Graftty can connect after a turn began. Then only its records say that it runs.
    func isAtWork(_ turns: [String: DerivedTurn]) -> Bool {
        let phases = self.turns.compactMap { turns[$0]?.phase }
        if phases.contains(where: { if case .open = $0 { true } else { false } }) { return true }
        guard phases.allSatisfy({ if case .unreported = $0 { true } else { false } }) else { return false }
        return entries.contains { entry in
            if case .ask(let ask) = entry.record.body { return ask.state == .open }
            return !entry.record.isInput && entry.record.body.isUnfinished && !entry.isAbandoned
        }
    }

    /// A subagent can outlive the turn that started it, and then still waits for its answer.
    /// It does not outlive the agent's process, whose end cuts the turn off.
    private func brokeOff(_ entry: DerivedEntry, _ turns: [String: DerivedTurn]) -> Bool {
        guard let turn = entry.turn.flatMap({ turns[$0] }) else { return false }
        if case .subagent = entry.record.actor { return turn.wasCutOff }
        return turn.brokeOff
    }

    /// Names what started work that nobody is known to have asked for.
    private func automaticRow(_ turns: [String: DerivedTurn]) -> [ConversationRow] {
        guard isAutomatic, !entries.contains(where: \.isLaunch), !entries.contains(where: \.record.isFromGraftty),
              self.turns.contains(where: { if case .unreported? = turns[$0]?.phase { false } else { true } }) else { return [] }
        return [.init(id: id + "-automatic", content: .automatic("Continued on its own"))]
    }

    private func rows(_ turns: [String: DerivedTurn]) -> [ConversationRow] {
        let shown = entries.filter { $0.isVisible || $0.record.isFromGraftty && !$0.record.isWhyRequest }
        let folds = foldingNotes(shown, turns)
        let unchanged = unchangedTurns()
        var rows: [ConversationRow] = []
        var notes: [ConversationRecord] = []
        var steps: [DerivedEntry] = []

        func closeGroup() {
            if steps.isEmpty {
                rows += notes.map { .init(id: $0.id, content: .message($0)) }
            } else {
                rows.append(.init(id: steps[0].record.id, content: .steps(Self.group(steps, notes: notes, unchanged: unchanged))))
            }
            notes = []
            steps = []
        }

        for (index, entry) in shown.enumerated() {
            let record = entry.record
            let content: ConversationRow.Content
            switch record.body {
            case .step:
                steps.append(entry)
                continue
            case .message where folds.contains(index):
                notes.append(record)
                continue
            case .message(let message) where record.actor == .graftty && !(record.needsSender && (self.turns.isEmpty || record.id != entries.first?.record.id)):
                content = entry.isLaunch ? .notice(.init(text: "Started by Graftty", technicalDetail: message.text))
                    : .automatic(message.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? "Continued on its own")
            case .message: content = .message(record)
            case .ask(var ask):
                var record = record
                if ask.state == .open, brokeOff(entry, turns) {
                    ask.state = .interrupted
                    record.body = .ask(ask)
                }
                content = .ask(record)
            case .notice(let notice): content = .notice(notice)
            case .unknown(let kind): content = .unknown(kind: kind)
            case .result, .task, .turn: continue
            }
            closeGroup()
            rows.append(.init(id: record.id, content: content))
        }
        closeGroup()
        return rows
    }

    /// Indices of the texts that fold: a subagent's, and a finished turn's short remarks between steps.
    private func foldingNotes(_ shown: [DerivedEntry], _ turns: [String: DerivedTurn]) -> Set<Int> {
        var folds: Set<Int> = []
        var turn: String?
        var stepFollows = false, textFollows = false
        for (index, entry) in shown.enumerated().reversed() {
            if entry.turn != turn {
                turn = entry.turn
                stepFollows = false
                textFollows = false
            }
            switch entry.record.body {
            case .step: stepFollows = true
            case .ask:
                stepFollows = false
                textFollows = false
            case .message(let message):
                if case .subagent = entry.record.actor {
                    folds.insert(index)
                } else if entry.record.actor == .agent {
                    if let turn, turns[turn]?.isOver == true,
                       ConversationFolding.isNote(message.text, followedByStep: stepFollows && textFollows, finalAnswer: message.finalAnswer) {
                        folds.insert(index)
                    }
                    stepFollows = false
                    textFollows = true
                }
            case .result, .task, .turn, .notice, .unknown: break
            }
        }
        return folds
    }

    private static func group(_ entries: [DerivedEntry], notes: [ConversationRecord], unchanged: Set<String>) -> ConversationStepGroup {
        var changed: Set<String> = []
        var failed = 0
        for case .step(let step) in entries.lazy.map(\.record.body) {
            if step.state == .failed {
                failed += 1
            } else if step.added != nil || step.removed != nil {
                changed.formUnion(step.paths)
            }
        }
        return .init(steps: entries.map(\.record), notes: notes, changedFiles: changed.count, failed: failed,
                     provenUnchanged: changed.isEmpty && entries.allSatisfy { $0.turn.map(unchanged.contains) ?? false })
    }

    /// The turns after which the worktree was compared and no file had changed.
    private func unchangedTurns() -> Set<String> {
        var unchanged: Set<String> = []
        for entry in entries {
            guard let turn = entry.turn, case .result(let result) = entry.record.body, result.kind == .files else { continue }
            if result.target.isEmpty { unchanged.insert(turn) } else { unchanged.remove(turn) }
        }
        return unchanged
    }

    struct DatedResult { var result: ConversationResult; var record: ConversationRecord }

    func latestResults() -> [DatedResult] {
        var results: [DatedResult] = []
        for entry in entries where entry.isVisible {
            guard case .result(let result) = entry.record.body else { continue }
            let dated = DatedResult(result: result, record: entry.record)
            if let index = results.firstIndex(where: { $0.result.kind == result.kind && $0.result.target == result.target }) {
                results[index] = dated
            } else {
                results.append(dated)
            }
        }
        return results
    }

    private func moments(_ state: ConversationRequestState, _ results: [DatedResult], rows: [ConversationRow], resultsRow: String) -> [ConversationMoment] {
        var moments: [ConversationMoment] = []
        let lastRow = rows.last?.id ?? id
        /// The row that shows the nearest entry before this one.
        func row(before index: Int) -> String {
            for entry in entries[..<index].reversed() {
                if let row = rows.first(where: { $0.shows(entry.record.id) }) { return row.id }
            }
            return rows.first?.id ?? id
        }
        func add(_ record: ConversationRecord, _ title: String, row: String? = nil) {
            moments.append(.init(id: record.id + "-moment", rowID: row ?? record.id, at: record.at, title: title))
        }
        for (index, entry) in entries.enumerated() {
            let record = entry.record
            switch record.body {
            case .message where index == 0 && record.isInput:
                switch origin {
                case .user: add(record, "You asked")
                case .peer(let name): add(record, "\(name) asked")
                case .agent, .subagent, .graftty, .unknown: break
                }
            case .ask(let ask):
                switch (ask.kind, ask.state) {
                case (.question, .answered): add(record, "You answered")
                case (.plan, .answered(let summary)): add(record, summary.isEmpty ? "Plan answered" : "Plan: \(summary)")
                case (.question, _): add(record, "Asked you")
                case (.plan, _): add(record, "Plan proposed")
                case (.approval, _), (.unknown, _): break
                }
            case .result(let result) where result.kind == .pullRequest:
                guard results.contains(where: { $0.record.id == record.id }) else { break }
                switch result.state?.lowercased() {
                case "merged": add(record, "Pull request merged", row: resultsRow)
                case "closed": add(record, "Pull request closed", row: resultsRow)
                default: add(record, "Pull request opened", row: resultsRow)
                }
            case .step:
                if let decision = entry.decision { add(record, decision, row: row(before: index)) }
            default: break
            }
        }
        if case .failed = state { moments.append(.init(id: id + "-failed", rowID: lastRow, at: entries.last?.record.at, title: "Failed")) }
        return moments
    }
}

private extension ConversationRow {
    func shows(_ recordID: String) -> Bool {
        if case .steps(let group) = content { return group.steps.contains { $0.id == recordID } || group.notes.contains { $0.id == recordID } }
        return id == recordID
    }
}

private extension ConversationBody {
    var isUnfinished: Bool {
        switch self {
        case .message(let message): !message.isComplete
        case .step(let step): step.state == .running
        default: false
        }
    }
}
