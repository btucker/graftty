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
    private var settings = ConversationSettings()
    private var changed: Set<Int> = []
    private var shownCount = 0
    private var unidentifiedCount = 0

    private struct Place { let request: Int; let entry: Int }

    public init() {}

    public mutating func apply(_ events: [ConversationEvent]) -> ConversationChange {
        for event in events {
            switch event {
            case .record(let record):
                if case .turn(let turn) = record.body { apply(turn, record) } else { upsert(Self.attributed(record)) }
            case .textDelta(let id, let delta): append(delta, to: id)
            case .settings(let settings): self.settings = settings
            case .ended(let reason): end(reason)
            case .unknown(let kind):
                unidentifiedCount += 1
                upsert(.init(id: "unknown-\(unidentifiedCount)", actor: .agent, body: .unknown(kind: kind)))
            }
        }
        return publish()
    }

    // MARK: Turns

    private mutating func apply(_ event: ConversationTurn, _ record: ConversationRecord) {
        if case .subagent = record.actor { return }
        switch event {
        case .started:
            let id = record.turnID ?? record.id
            loseOpenTurn(unless: id)
            if case .ended = turns[id]?.phase { return }
            openTurn = id
            turns[id, default: .init()].phase = .open
            if settings.suggestion?.turnID != id { settings.suggestion = nil }
            attach(id, cause: record.causeID, actor: record.actor)
            redraw(id)
        case .ended(let reason):
            guard let id = record.turnID ?? openTurn else { return }
            if openTurn == id { openTurn = nil }
            turns[id, default: .init()].phase = .ended(reason)
            attach(id, cause: record.causeID, actor: record.actor)
            redraw(id)
        }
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
        let waiting = requests.indices.reversed().prefix { requests[$0].isUntouched }.reversed()
        let asked = actor.startsAutomaticTurns ? nil : waiting.first { !requests[$0].isAutomatic }
        if let request = asked ?? waiting.last(where: { requests[$0].isAutomatic }) { assign(turn, to: request) }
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

    private mutating func upsert(_ record: ConversationRecord) {
        if let place = places[record.id] {
            let old = requests[place.request].entries[place.entry].record
            guard old != record, !old.body.isSettled(against: record.body) else { return }
            requests[place.request].entries[place.entry].record = record
            if let turn = record.turnID {
                requests[place.request].entries[place.entry].turn = turn
                if turns[turn]?.request == nil { assign(turn, to: place.request) }
                turns[turn]?.requests.insert(place.request)
            }
            return show(place)
        }
        let turn = record.turnID ?? openTurn
        let request = request(for: record, turn: turn)
        if let turn {
            if turns[turn]?.request == nil { assign(turn, to: request) }
            turns[turn]?.requests.insert(request)
        }
        let place = Place(request: request, entry: requests[request].entries.count)
        requests[request].entries.append(.init(record: record, turn: turn, isLaunch: places.isEmpty && record.isFromGraftty))
        places[record.id] = place
        show(place)
    }

    private mutating func show(_ place: Place) {
        changed.insert(place.request)
        if requests[place.request].shown == nil, requests[place.request].entries[place.entry].isVisible {
            requests[place.request].shown = shownCount
            shownCount += 1
        }
    }

    private mutating func request(for record: ConversationRecord, turn: String?) -> Int {
        let current = turn.flatMap { turns[$0]?.request }
        switch (record.body, record.actor) {
        case (.message, .user), (.message, .peer):
            if let current, !requests[current].isAutomatic { return current }
            if let cause = record.causeID, let place = places[cause] { return place.request }
            if current != nil, let turn {
                // The user joined work that had no request. What follows is for them.
                let request = begin(record)
                assign(turn, to: request)
                return request
            }
            if openTurn == nil || turn == openTurn, let last = requests.indices.last, requests[last].isUntouched,
               requests[last].origin == record.actor { return last }
            return begin(record)
        default:
            if let current { return current }
            if let cause = record.causeID, let place = places[cause] { return place.request }
            if turn == nil, !record.isFromGraftty, let last = requests.indices.last { return last }
            return begin(record)
        }
    }

    private mutating func begin(_ record: ConversationRecord) -> Int {
        requests.append(.init(id: record.id, origin: record.actor))
        return requests.count - 1
    }

    /// The agent is gone, so nothing it was doing still runs or waits.
    private mutating func end(_ reason: String) {
        loseOpenTurn()
        for index in requests.indices where requests[index].stopEverything() { changed.insert(index) }
        guard let last = requests.indices.last(where: { requests[$0].shown != nil }), let entry = requests[last].entries.last?.record,
              !entry.id.hasSuffix("-ended") else { return }
        let id = entry.id + "-ended"
        places[id] = .init(request: last, entry: requests[last].entries.count)
        requests[last].entries.append(.init(record: .init(id: id, actor: .graftty, body: .notice(.init(text: reason))), turn: nil, isLaunch: false))
        changed.insert(last)
    }

    /// Separates the user's words from what Graftty or another agent put in the same input.
    private static func attributed(_ record: ConversationRecord) -> ConversationRecord {
        guard record.actor == .user, case .message(var message) = record.body else { return record }
        let text = ManagedAgentPrompt.userText(message.text)
        let parts = text == WorktreePromptContent.bootstrapPrompt ? [] : WorktreePromptContent.chatParts(in: text)
        let words = parts.filter { $0.source == .user }
        var actor = ConversationActor.user
        if !words.isEmpty {
            message.text = words.map(\.text).joined(separator: "\n\n")
        } else if case .agent(let name)? = parts.first(where: { if case .agent = $0.source { true } else { false } })?.source {
            actor = .peer(name: name ?? "Another agent")
            message.text = parts.filter { $0.source == .agent(name) }.map(\.text).joined(separator: "\n\n")
        } else {
            actor = .graftty
            message.text = parts.isEmpty ? text : parts.map { [$0.text, $0.notice?.detail].compactMap { $0 }.joined(separator: "\n") }.joined(separator: "\n\n")
        }
        return .init(id: record.id, turnID: record.turnID, causeID: record.causeID, actor: actor, at: record.at, body: .message(message))
    }

    // MARK: The view

    private mutating func publish() -> ConversationChange {
        var change = ConversationChange()
        var momentsChanged = false, resultsChanged = false
        let shown = changed.filter { requests[$0].shown != nil }.sorted { requests[$0].shown! < requests[$1].shown! }
        changed = []
        for index in shown {
            let drawn = requests[index].draw(turns, index: index)
            momentsChanged = momentsChanged || drawn.moments != requests[index].moments
            resultsChanged = resultsChanged || drawn.results != requests[index].results
            requests[index].moments = drawn.moments
            requests[index].results = drawn.results
            let position = view.requests.lastIndex { $0.id == drawn.request.id }
            if drawn.isEmpty {
                guard let position else { continue }
                view.requests.remove(at: position)
                change.removed.append(drawn.request.id)
            } else if let difference = ConversationRequestChange(from: position.map { view.requests[$0] }, to: drawn.request) {
                change.requests.append(difference)
                if let position { view.requests[position] = drawn.request } else { view.requests.append(drawn.request) }
            }
        }
        if momentsChanged || resultsChanged {
            let inOrder = requests.filter { $0.shown != nil }.sorted { $0.shown! < $1.shown! }
            if momentsChanged {
                view.moments = inOrder.flatMap(\.moments)
                change.moments = view.moments
            }
            if resultsChanged {
                var seen: Set<[String]> = []
                view.results = inOrder.reversed().flatMap { $0.results.reversed() }.filter { seen.insert(["\($0.kind)", $0.target]).inserted }
                change.results = view.results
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
        case ended(ConversationTurn.Reason)
        case lost
    }

    var phase = Phase.unreported
    /// Where its new records go.
    var request: Int?
    /// Every request that has its records. The user can join a turn that began without them.
    var requests: Set<Int> = []

    var isOver: Bool {
        switch phase {
        case .ended, .lost: true
        case .unreported, .open: false
        }
    }

    /// An ask cannot be answered once its turn broke off.
    var brokeOff: Bool {
        switch phase {
        case .unreported, .open, .ended(.completed), .ended(.unknown): false
        case .ended(.stopped), .ended(.failed), .ended(.cutOff), .lost: true
        }
    }
}

private struct DerivedEntry {
    var record: ConversationRecord { didSet { settle() } }
    var turn: String?
    /// The text that started the session, which Graftty wrote.
    let isLaunch: Bool
    private(set) var isVisible = false

    init(record: ConversationRecord, turn: String?, isLaunch: Bool) {
        self.record = record
        self.turn = turn
        self.isLaunch = isLaunch
        settle()
    }

    private mutating func settle() {
        switch record.body {
        case .message(let message):
            switch record.actor {
            case .user, .peer: isVisible = true
            case .graftty: isVisible = isLaunch
            case .agent, .subagent, .unknown: isVisible = message.text.contains { !$0.isWhitespace }
            }
        case .step(var step):
            isVisible = !GrafttyReportCommand.matches(step)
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
}

private struct DerivedRequest {
    let id: String
    let origin: ConversationActor
    var entries: [DerivedEntry] = []
    /// In the order they began to work on this request.
    var turns: [String] = []
    /// Its position among the requests that show. Nil until it has something for a reader.
    var shown: Int?
    var moments: [ConversationMoment] = []
    var results: [ConversationResult] = []

    init(id: String, origin: ConversationActor) {
        self.id = id
        self.origin = origin
    }

    /// Nobody is known to have asked for it.
    var isAutomatic: Bool {
        switch origin {
        case .user, .peer: false
        case .agent, .subagent, .graftty, .unknown: true
        }
    }

    /// The agent has not begun to work on it.
    var isUntouched: Bool { turns.isEmpty && entries.allSatisfy(\.record.isInput) }

    mutating func stopEverything() -> Bool {
        var stopped = false
        for index in entries.indices {
            switch entries[index].record.body {
            case .task(var task) where task.isRunning:
                task.isRunning = false
                entries[index].record.body = .task(task)
            case .ask(var ask) where ask.state == .open:
                ask.state = .interrupted
                entries[index].record.body = .ask(ask)
            default: continue
            }
            stopped = true
        }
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
        /// It has nothing for a reader.
        var isEmpty = false
    }

    func draw(_ turns: [String: DerivedTurn], index: Int) -> Drawn {
        let visible = entries.filter(\.isVisible)
        let tasks = entries.compactMap { entry in
            if case .task(let task) = entry.record.body, task.isRunning { entry.record } else { nil }
        }
        let state = state(turns, running: tasks)
        var request = ConversationRequest(id: id, state: state, origin: origin, tasks: tasks, rows: [])
        guard !visible.isEmpty else { return Drawn(request: request, isEmpty: true) }

        request.rows = automaticRow(turns) + rows(turns)
        let isWorkedOnHere = self.turns.contains { turns[$0]?.request == index && turns[$0]?.isOver == false }
        if state == .working, isWorkedOnHere, case .steps(var group)? = request.rows.last?.content {
            group.isCurrent = true
            request.rows[request.rows.count - 1].content = .steps(group)
        }
        let results = latestResults()
        let resultsRow = id + "-results"
        if !results.isEmpty { request.rows.append(.init(id: resultsRow, content: .results(results.map(\.result)))) }
        return Drawn(request: request, moments: moments(state, results, resultsRow: resultsRow, lastRow: request.rows.last?.id ?? id),
                     results: results.map(\.result))
    }

    private func state(_ turns: [String: DerivedTurn], running tasks: [ConversationRecord]) -> ConversationRequestState {
        let waits = entries.contains { entry in
            guard case .ask(let ask) = entry.record.body, ask.state == .open else { return false }
            return entry.turn.flatMap { turns[$0]?.brokeOff } != true
        }
        if waits { return .needsYou }
        let phases = self.turns.compactMap { turns[$0]?.phase }
        if phases.contains(where: { if case .open = $0 { true } else { false } }) { return .working }
        let last = phases.last { if case .unreported = $0 { false } else { true } }
        switch last {
        case .ended(.stopped), .ended(.cutOff), .lost: return .stopped
        case .ended(.failed(let reason)): return .failed(reason)
        case .ended(.unknown(let reason)): return .unknown(reason)
        case .ended(.completed): break
        case nil, .open, .unreported:
            if entries.allSatisfy(\.record.isInput) { return unsentState ?? .waitingToStart }
            if entries.contains(where: \.record.body.isUnfinished) { return .working }
        }
        let names = tasks.compactMap { if case .task(let task) = $0.body { task.name } else { nil } }
        return names.isEmpty ? .done : .replied(running: names)
    }

    private var unsentState: ConversationRequestState? {
        let failed = entries.allSatisfy { entry in
            if case .message(let message) = entry.record.body, case .failed? = message.delivery { true } else { false }
        }
        return failed ? .failed("The message wasn't sent.") : nil
    }

    /// Names what started work that nobody is known to have asked for.
    private func automaticRow(_ turns: [String: DerivedTurn]) -> [ConversationRow] {
        guard isAutomatic, !entries.contains(where: \.isLaunch), !entries.contains(where: \.record.isFromGraftty),
              self.turns.contains(where: { if case .unreported? = turns[$0]?.phase { false } else { true } }) else { return [] }
        return [.init(id: id + "-automatic", content: .automatic("Continued on its own"))]
    }

    private func rows(_ turns: [String: DerivedTurn]) -> [ConversationRow] {
        let shown = entries.filter { $0.isVisible || $0.record.isFromGraftty }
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
            case .message(let message) where record.actor == .graftty:
                content = entry.isLaunch ? .notice(.init(text: "Started by Graftty", technicalDetail: message.text))
                    : .automatic(message.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? "Continued on its own")
            case .message: content = .message(record)
            case .ask: content = .ask(record)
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

    private struct DatedResult { var result: ConversationResult; var record: ConversationRecord }

    private func latestResults() -> [DatedResult] {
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

    private func moments(_ state: ConversationRequestState, _ results: [DatedResult], resultsRow: String, lastRow: String) -> [ConversationMoment] {
        var moments: [ConversationMoment] = []
        func add(_ record: ConversationRecord, _ title: String, row: String? = nil) {
            moments.append(.init(id: record.id + "-moment", rowID: row ?? record.id, at: record.at, title: title))
        }
        for (index, entry) in entries.enumerated() {
            let record = entry.record
            switch record.body {
            case .message where index == 0:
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
            default: break
            }
        }
        if case .failed = state { moments.append(.init(id: id + "-failed", rowID: lastRow, at: entries.last?.record.at, title: "Failed")) }
        return moments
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
