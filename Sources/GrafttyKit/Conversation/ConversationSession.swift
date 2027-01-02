import Foundation
import GrafttyProtocol

/// One agent's conversation. It derives the view once and serves it to every device.
public actor ConversationSession {
    typealias Sleep = @Sendable (Duration) async -> Void

    private enum Phase {
        /// Events gather until the history is there.
        case loading([CheckedContinuation<Void, Never>])
        case live
        /// The agent is gone. What it did stays readable.
        case ended
        case disconnected
    }

    private struct Answer {
        let id: String
        let summary: String
        let sending: Task<ConversationOutcome, Never>
    }

    private struct Viewer {
        var window: ConversationWindow
        /// Counts the pages the device asked for. Its cursor names the last one it has.
        var pages = 0
        /// The newest updates, including those not read yet.
        var kept: [ConversationUpdate] = []
        /// A cursor from before this cannot resume.
        var keptSince: Int
        var connection = Connection.left(0)

        enum Connection {
            case attached(UUID, AsyncStream<ConversationUpdate>.Continuation)
            /// Counts up, so that the one that left first is forgotten first.
            case left(Int)
        }

        private static let trimmedAtOnce = 128

        mutating func keep(_ update: ConversationUpdate) {
            kept.append(update)
            guard kept.count >= ConversationSession.keptUpdates + Self.trimmedAtOnce else { return }
            keptSince = kept[Self.trimmedAtOnce - 1].sequence
            kept.removeFirst(Self.trimmedAtOnce)
        }
    }

    static let gathering = Duration.milliseconds(50)
    static let historyDeadline = Duration.seconds(2)
    /// How many updates a device that left can have missed and still resume.
    static let keptUpdates = 1024
    /// How far a device can fall behind. Then its updates stop, and it resumes from the last one it read.
    static let unreadUpdates = 256
    private static let rememberedViewers = 16
    private static let detailPartBytes = 512 * 1024

    let binding: AgentChatBinding
    private let connection: any ConversationConnection
    private let sleep: Sleep
    private var phase = Phase.loading([])
    private var reading: Task<Void, Never>?
    private var deriver = ConversationDeriver()
    private var pending: [ConversationEvent] = []
    private(set) var isGathering = false
    private(set) var sequence = 0
    private var viewers: [UUID: Viewer] = [:]
    private var departures = 0
    private var sends: [String: Task<ConversationOutcome, Never>] = [:]
    /// The names of the files and images sent with a message, by its ID.
    private var attachments: [String: [String]] = [:]
    /// By ask. An answer that the agent did not take is not kept.
    private var answers: [String: Answer] = [:]
    private let reads: ConversationReadStore
    private var read: ConversationReadStore.Position?
    private var recent = RecentConversationRecords()
    private var recordFollowers: [UUID: AsyncStream<ConversationRecordBatch>.Continuation] = [:]

    init(binding: AgentChatBinding, connection: any ConversationConnection, reads: ConversationReadStore = .init(),
         sleep: @escaping Sleep = { try? await Task.sleep(for: $0) }) {
        self.binding = binding
        self.connection = connection
        self.reads = reads
        self.sleep = sleep
    }

    var view: ConversationView { deriver.view }
    var pendingEvents: Int { pending.count }

    /// Whether a device that opens now can join. Otherwise the agent needs a new session.
    var canReuse: Bool { if case .live = phase { true } else { false } }

    // MARK: Following the agent

    /// Returns when the history is there, or after `historyDeadline` with what came until then.
    func start() async throws {
        read = await reads.position(in: binding.conversationID)
        let events = try await connection.start()
        reading = Task { [weak self] in
            for await event in events { await self?.receive(event) }
            await self?.disconnect()
        }
        let deadline = Task { [weak self, sleep] in
            await sleep(Self.historyDeadline)
            await self?.finishLoading()
        }
        defer { deadline.cancel() }
        await withCheckedContinuation { continuation in
            guard case .loading(let waiting) = phase else { return continuation.resume() }
            phase = .loading(waiting + [continuation])
        }
        if case .disconnected = phase { throw AgentChatHostError.sessionReplaced }
    }

    func stop() async {
        disconnect()
        if case .ended = phase { leaveAll() }
        await connection.stop()
    }

    private func receive(_ event: ConversationEvent) {
        if case .historyLoaded = event { return finishLoading() }
        pending.append(namingAttachments(event))
        if case .live = phase, !isGathering { publishAndGather() }
    }

    private func finishLoading() {
        guard case .loading(let waiting) = phase else { return }
        phase = .live
        publish()
        waiting.forEach { $0.resume() }
    }

    private func publishAndGather() {
        publish()
        isGathering = true
        Task { [weak self, sleep] in
            await sleep(Self.gathering)
            await self?.finishGathering()
        }
    }

    private func finishGathering() {
        isGathering = false
        if case .live = phase, !pending.isEmpty { publishAndGather() }
    }

    private func disconnect() {
        finishLoading()
        publish()
        guard case .live = phase else { return }
        leaveAll()
    }

    private func leaveAll() {
        phase = .disconnected
        reading?.cancel()
        for id in viewers.keys { detach(id) }
        recordFollowers.values.forEach { $0.finish() }
        recordFollowers = [:]
    }

    private func publish() {
        guard !pending.isEmpty else { return }
        let events = pending
        pending = []
        let change = deriver.apply(events)
        for event in events {
            if case .record(let record) = event { forgetSend(of: record) }
            recent.apply(event)
        }
        if !recordFollowers.isEmpty {
            let batch = ConversationRecordBatch(events: events, view: view)
            recordFollowers.values.forEach { $0.yield(batch) }
        }
        if change != ConversationChange() { send(change) }
        if events.contains(where: { if case .ended = $0 { true } else { false } }) { phase = .ended }
    }

    // MARK: Devices

    public func subscribe(_ cursor: ConversationCursor?) -> ConversationFeed {
        publish()
        if let cursor, let feed = resume(cursor) { return feed }
        var page = ConversationPage(view: view, cursor: .init(binding: binding, sequence: sequence, token: ""))
        page.view.requests = []
        let newest = ConversationWindow.newest(of: view)
        let id = UUID()
        viewers[id] = Viewer(window: newest.window, keptSince: sequence)
        page.view.requests = newest.requests
        page.cursor = makeCursor(for: id, page: 0, sequence: sequence)
        page.earlier = newest.window.isWhole ? nil : page.cursor.token
        page.readRowID = readRowID
        return .attached(page, attach(id))
    }

    private func resume(_ cursor: ConversationCursor) -> ConversationFeed? {
        guard cursor.binding == binding, let (id, viewer) = viewer(holding: cursor.token),
              (viewer.keptSince...sequence).contains(cursor.sequence) else { return nil }
        detach(id)
        return .resumed(attach(id, missed: viewer.kept.filter { $0.sequence > cursor.sequence }))
    }

    /// The requests before the ones a device holds. From now on it also receives changes to these.
    public func earlier(_ token: String) -> ConversationPage? {
        publish()
        guard let (id, viewer) = viewer(holding: token), !viewer.window.isWhole else { return nil }
        let earlier = viewer.window.earlier(of: view)
        viewers[id]?.window = earlier.window
        viewers[id]?.pages += 1
        // The device merges the page once it has this update. It never sees the ones it was not sent.
        let cursor = makeCursor(for: id, page: viewer.pages + 1, sequence: viewer.kept.last?.sequence ?? viewer.keptSince)
        return .init(view: .init(requests: earlier.requests), cursor: cursor, earlier: earlier.window.isWhole ? nil : cursor.token)
    }

    private func makeCursor(for id: UUID, page: Int, sequence: Int) -> ConversationCursor {
        .init(binding: binding, sequence: sequence, token: "\(id.uuidString)/\(page)")
    }

    private func viewer(holding token: String) -> (UUID, Viewer)? {
        let parts = token.split(separator: "/")
        guard parts.count == 2, let id = UUID(uuidString: String(parts[0])), let viewer = viewers[id],
              Int(parts[1]) == viewer.pages else { return nil }
        return (id, viewer)
    }

    private func attach(_ id: UUID, missed: [ConversationUpdate] = []) -> AsyncStream<ConversationUpdate> {
        let (updates, continuation) = AsyncStream<ConversationUpdate>.makeStream(
            bufferingPolicy: .bufferingOldest(missed.count + Self.unreadUpdates))
        missed.forEach { continuation.yield($0) }
        let attachment = UUID()
        viewers[id]?.connection = .attached(attachment, continuation)
        continuation.onTermination = { [weak self] _ in Task { await self?.leave(id, attachment) } }
        if case .disconnected = phase { detach(id) }
        return updates
    }

    private func leave(_ id: UUID, _ attachment: UUID) {
        if case .attached(attachment, _)? = viewers[id]?.connection { detach(id) }
    }

    private func detach(_ id: UUID) {
        guard case .attached(_, let continuation)? = viewers[id]?.connection else { return }
        departures += 1
        viewers[id]?.connection = .left(departures)
        continuation.finish()
        let left = viewers.compactMap { id, viewer in
            if case .left(let order) = viewer.connection { (id, order) } else { nil }
        }
        if left.count > Self.rememberedViewers, let first = left.min(by: { $0.1 < $1.1 }) { viewers[first.0] = nil }
    }

    private func send(_ change: ConversationChange) {
        sequence += 1
        for id in viewers.keys {
            guard let delivery = viewers[id]?.window.deliver(change, view: view) else { continue }
            switch delivery {
            case .nothing: break
            case .reload:
                detach(id)
                viewers[id] = nil
            case .change(let change): send(.init(sequence: sequence, change: change), to: id)
            }
        }
    }

    private func send(_ update: ConversationUpdate, to id: UUID) {
        viewers[id]?.keep(update)
        guard case .attached(_, let continuation)? = viewers[id]?.connection else { return }
        if case .dropped = continuation.yield(update) { detach(id) }
    }

    // MARK: Commands

    public func perform(_ command: ConversationCommand) async -> ConversationOutcome {
        if case .read(let rowID) = command { return await moveRead(to: rowID) }
        switch phase {
        case .live, .loading: break
        case .ended: return .refused("The agent is no longer running.")
        case .disconnected: return .refused("Chat is no longer connected to this agent.")
        }
        switch command {
        case .send(let id, _, let files, let images, _):
            return await send(command, id: id, attachments: files.map(\.name) + images.map { _ in "Image" })
        case .answer(let askID, let answerID, let decision, let mode, let note):
            return await answer(command, askID: askID, answerID: answerID, decision: decision, mode: mode, note: note)
        case .takeBack(let id): return await takeBack(command, id: id)
        case .setMode(Self.unguardedMode): return .refused("Graftty doesn't offer this mode.")
        case .continueAfterLimit(let isPlanned):
            publish()
            guard view.settings.capabilities.contains(ConversationSettings.continueAfterLimit) else { return .refused("This agent can't continue by itself.") }
            guard !isPlanned || view.isAtLimitThatResets(after: Date()) else { return .refused("It isn't known when the usage limit resets.") }
            return await connection.perform(command)
        case .unknown: return .refused("The Mac that runs this agent needs a newer version of Graftty for that.")
        default: return await connection.perform(command)
        }
    }

    /// An agent does not report the names of what it was sent.
    private func namingAttachments(_ event: ConversationEvent) -> ConversationEvent {
        guard case .record(var record) = event, case .message(var message) = record.body, message.attachments.isEmpty,
              let names = attachments[message.submissionID ?? record.id] else { return event }
        message.attachments = names
        record.body = .message(message)
        return .record(record)
    }

    /// Lets a message be sent again. A record that only repeats its state does not, because the
    /// agent can have taken the message since.
    private func forgetSend(of record: ConversationRecord) {
        guard case .message(let message) = record.body, let resend = message.resend else { return }
        // The deriver knows when a report is older than the delivery.
        guard case .message(let current)? = deriver.record(record.id)?.body, current.resend != nil else { return }
        if case .message(let earlier)? = recent[record.id]?.body, earlier.resend == resend { return }
        sends[record.id] = nil
        if let id = message.submissionID { sends[id] = nil }
    }

    /// A message that was sent before gets the same outcome, unless the agent refused it or gave it back.
    /// Also an uncertain one: sending it again could deliver it twice.
    private func send(_ command: ConversationCommand, id: String, attachments names: [String]) async -> ConversationOutcome {
        if let earlier = sends[id] { return await earlier.value }
        let known = attachments[id]
        if !names.isEmpty { attachments[id] = names }
        let sending = Task { [connection] in await connection.perform(command) }
        sends[id] = sending
        let outcome = await sending.value
        if case .refused = outcome, sends[id] == sending {
            sends[id] = nil
            attachments[id] = known
        }
        return outcome
    }

    /// Another device can send the message again before the agent answers.
    private func takeBack(_ command: ConversationCommand, id: String) async -> ConversationOutcome {
        let sending = sends[id]
        let outcome = await connection.perform(command)
        if outcome == .accepted, sends[id] == nil || sends[id] == sending {
            sends[id] = nil
            attachments[id] = nil
        }
        return outcome
    }

    /// Lets an agent act without asking. Nothing in Graftty turns it on.
    private static let unguardedMode = "bypassPermissions"
    /// Asks before each action.
    private static let strictestMode = "default"

    /// The first answer goes to the agent, and every other device learns which one that was.
    private func answer(_ command: ConversationCommand, askID: String, answerID: String, decision: AgentChatDecision,
                        mode: String?, note: String?) async -> ConversationOutcome {
        publish()
        if let given = answers[askID] {
            let outcome = await given.sending.value
            switch outcome {
            case _ where given.id == answerID: return outcome
            case .accepted: return .alreadyAnswered(summary: ask(askID)?.answer ?? given.summary)
            case .alreadyAnswered(let summary): return .alreadyAnswered(summary: ask(askID)?.answer ?? summary)
            case .uncertain, .unknown: return .uncertain
            case .refused:
                forget(given.sending, for: askID)
                return await answer(command, askID: askID, answerID: answerID, decision: decision, mode: mode, note: note)
            }
        }
        guard let ask = ask(askID) else { return .refused("The agent no longer asks this.") }
        switch ask.state {
        case .open, .unknown: break
        case .answered(let summary): return .alreadyAnswered(summary: summary)
        case .withdrawn, .interrupted: return .refused("The agent no longer waits for this.")
        }
        guard ask.answerableInChat else { return .refused("This can only be answered in the agent's terminal.") }
        if decision == .acceptForSession, ask.sessionRule == nil { return .refused("This can't be allowed for the whole session.") }
        if let mode, mode == Self.unguardedMode || !(ask.modes.contains(mode) || ask.kind == .plan && mode == Self.strictestMode) { return .refused("The agent doesn't offer this mode.") }
        let sending = Task { [connection] in await connection.perform(command) }
        answers[askID] = .init(id: answerID, summary: ask.summary(of: decision, note: note), sending: sending)
        let outcome = await sending.value
        switch outcome {
        case .accepted, .alreadyAnswered: break
        case .refused, .uncertain, .unknown: forget(sending, for: askID)
        }
        return outcome
    }

    /// Another device's answer can already have taken the place of this one.
    private func forget(_ sending: Task<ConversationOutcome, Never>, for askID: String) {
        if answers[askID]?.sending == sending { answers[askID] = nil }
    }

    private func ask(_ id: String) -> ConversationAsk? {
        for request in view.requests.reversed() {
            for row in request.rows.reversed() where row.id == id {
                if case .ask(let record) = row.content, case .ask(let ask) = record.body { return ask }
            }
        }
        return nil
    }

    // MARK: Reading

    private var readRowID: String? {
        guard let read, let place = view.place(ofRow: read.rowID) else { return nil }
        return view.requests[place.request].rows[place.row].id
    }

    /// Only forward, because another device can report late.
    private func moveRead(to rowID: String) async -> ConversationOutcome {
        publish()
        guard view.place(ofRow: rowID) != nil else { return .refused("This is no longer in the conversation.") }
        guard let rowID = view.readingRowID(for: rowID), let place = view.place(ofRow: rowID) else { return .accepted }
        let at = view.date(upTo: place)
        if let read {
            if let current = view.place(ofRow: read.rowID) {
                guard current < place else { return .accepted }
            } else if let before = read.at, let at, at <= before {
                return .accepted
            }
        }
        let position = ConversationReadStore.Position(rowID: rowID, at: at)
        read = position
        send(.init(readRowID: readRowID))
        await reads.save(position, in: binding.conversationID)
        return .accepted
    }

    // MARK: Today's Chat

    /// The newest records, and every later event, for viewers of today's Chat.
    func followRecords() -> (ConversationRecordBatch, AsyncStream<ConversationRecordBatch>) {
        publish()
        let (batches, continuation) = AsyncStream<ConversationRecordBatch>.makeStream()
        if case .disconnected = phase {
            continuation.finish()
        } else {
            let id = UUID()
            recordFollowers[id] = continuation
            continuation.onTermination = { [weak self] _ in Task { await self?.stopFollowingRecords(id) } }
        }
        return (.init(events: recent.events + [.settings(view.settings)], view: view), batches)
    }

    private func stopFollowingRecords(_ id: UUID) { recordFollowers[id] = nil }

    public func detail(_ recordID: String, offset: Int) async -> Data? {
        guard offset >= 0 else { return nil }
        publish()
        guard view.requests.contains(where: { $0.rows.contains { $0.id == recordID && $0.isResults } }) else {
            return await connection.detail(recordID, offset: offset).map { Data($0.prefix(Self.detailPartBytes)) }
        }
        return await diff(of: deriver.filesRecordIDs(ofResultsRow: recordID)).map { Data($0.dropFirst(offset).prefix(Self.detailPartBytes)) }
    }

    /// The whole diffs of these records, as one text.
    private func diff(of recordIDs: [String]) async -> Data? {
        var text: Data?
        for id in recordIDs {
            var diff = Data()
            while let part = await connection.detail(id, offset: diff.count), !part.isEmpty { diff += part }
            guard !diff.isEmpty else { continue }
            if let end = text?.last, end != UInt8(ascii: "\n") { text?.append(UInt8(ascii: "\n")) }
            text = (text ?? Data()) + diff
        }
        return text
    }
}

private extension ConversationMessage {
    enum Resend: Equatable { case held(until: Date?), failed }

    /// Why it reaches the agent only when it is sent again.
    var resend: Resend? {
        switch delivery {
        case .held: .held(until: waitsUntil)
        case .failed(retrySafe: true): .failed
        case nil, .sending, .queued, .sent, .seen, .failed, .uncertain, .unknown: nil
        }
    }
}

private extension ConversationView {
    func isAtLimitThatResets(after now: Date) -> Bool {
        let newest = requests.last { $0.state != .waitingToStart }
        guard case .usageLimit(let resetsAt?)? = newest?.failureCause else { return false }
        return resetsAt > now
    }
}

private extension ConversationRow {
    var isResults: Bool { if case .results = content { true } else { false } }
}

private extension ConversationAsk {
    var answer: String? { if case .answered(let summary) = state { summary } else { nil } }

    func summary(of decision: AgentChatDecision, note: String?) -> String {
        switch decision {
        case .accept: return "Approved"
        case .acceptForSession: return "Approved for this session"
        case .decline: return "Declined"
        case .cancel: return "Cancelled"
        case .answers(let answers):
            let picked = questions.flatMap { answers[$0.id] ?? [] }.joined(separator: ", ")
            return picked.isEmpty ? note ?? "" : picked
        }
    }
}
