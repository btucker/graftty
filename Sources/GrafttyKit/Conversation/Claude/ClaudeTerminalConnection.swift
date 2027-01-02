import Foundation
import GrafttyProtocol

/// A Claude that runs in its terminal. Chat reads what Claude saves, answers through Claude's permission hook,
/// and types into its input box.
public actor ClaudeTerminalConnection: ConversationConnection {
    typealias JSON = ClaudeStreamDecoder.JSON

    private enum Phase {
        case connecting, loading, live, stopped
    }

    /// A message on its way into the input box.
    private struct Sending {
        var message: CodexConversationMessage
        /// Of this attempt. `ClaudeChatSession` takes each ID only once.
        let submissionID: String
        /// Counts up, in the order in which messages began to wait. Nil when this one doesn't wait.
        var place: Int?
        var isQueued: Bool { place != nil }
    }

    private struct Ask {
        /// The hook's own ID, if a hook asks.
        let requestID: String
        let recordID: String
        var callID: String?
        var questions: [AgentChatQuestion]?
        var isAnswerable: Bool
        let isFromHook: Bool
    }

    private enum Refusal {
        static let notConnected = "Chat is no longer connected to this agent."
        static let onlyInTerminal = "Claude takes this answer only in its terminal."
        static let notWaiting = "Claude no longer waits for this."
        static let notInTerminal = "This works only when Claude runs in Chat."
        static let alreadyTyped = "Claude already has this message."
        static let notSaved = "Graftty couldn't save this message."
    }

    /// Claude can write the last row of a turn just after it says that it is idle.
    private static let looksBeforeCutOff = 2
    private static let looksBeforeTerminalAsk = 2
    /// Each look at the screen starts a process.
    private static let everySuggestionLook = 60
    private static let rareSuggestionLook = 10

    private let binding: AgentChatBinding
    private let target: ClaudeChatTarget
    private let pane: ClaudePaneIO
    private let registry: ClaudeChatPermissionRegistry
    private let moveToChat: @Sendable () async -> ConversationOutcome
    private let session: ClaudeChatSession
    private let sights: AsyncStream<ClaudeChatSight>
    private let sightings: AsyncStream<ClaudeChatSight>.Continuation
    private let details: ClaudeSavedDetails

    private var phase = Phase.connecting
    private var history: [JSON] = []
    private var following: Task<Void, Never>?
    private var events: AsyncStream<ConversationEvent>.Continuation?
    private(set) var reported = 0
    private var reader: ClaudeTranscriptImport.Reader
    private var prompts = ClaudeTranscriptImport.Prompts()
    private var settings = ConversationSettings(modes: ClaudeStream.modes)
    private var suggestion: ConversationSettings.Suggestion?
    private var model: String?
    private var status = ClaudeSessionStatus.Status.unknown
    private var turnID: String?
    private var lastTurnID: String?
    private var idleLooks = 0
    private var suggestionLooks = 0

    private var messages: ClaudeTerminalMessages
    private var sending: [String: Sending] = [:]
    private var lastPlace = 0
    private var waiting: [Sending] { sending.values.filter(\.isQueued).sorted { ($0.place ?? 0) < ($1.place ?? 0) } }
    private var seen: Set<String> = []
    private var lastDelivery: Task<Void, Never>?

    private var asks: [Ask] = []
    /// What was shown for each open ask, to show it again.
    private var records: [String: [ConversationEvent]] = [:]
    /// The user's answer is on its way.
    private var answering: Set<String> = []
    private var answeredCalls: Set<String> = []
    private var withdrawnCalls: Set<String> = []
    private var unexplainedLooks = 0
    private var terminalAsks = 0

    /// `runInChat` moves Claude out of its terminal.
    public init(binding: AgentChatBinding, target: ClaudeChatTarget, pane: ClaudePaneIO, registry: ClaudeChatPermissionRegistry,
                stateDirectory: URL = AppState.defaultDirectory, runInChat: @escaping @Sendable () async -> ConversationOutcome) throws {
        try self.init(binding: binding, target: target, pane: pane, registry: registry, stateDirectory: stateDirectory,
                      runInChat: runInChat, tickInterval: ClaudeChatSession.recoveryInterval)
    }

    init(binding: AgentChatBinding, target: ClaudeChatTarget, pane: ClaudePaneIO, registry: ClaudeChatPermissionRegistry,
         stateDirectory: URL, runInChat: @escaping @Sendable () async -> ConversationOutcome, tickInterval: Duration?,
         sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
         readStatus: (@Sendable () -> ClaudeSessionStatus?)? = nil,
         isAlive: @escaping @Sendable (Int32) -> Bool = { TeamPresenceMonitor.kernelIsAlive($0) }) throws {
        guard UUID(uuidString: target.sessionID) != nil else { throw CocoaError(.fileWriteInvalidFileName) }
        self.binding = binding
        self.target = target
        self.pane = pane
        self.registry = registry
        moveToChat = runInChat
        messages = try ClaudeTerminalMessages(
            directory: stateDirectory.appendingPathComponent("chat/claude-terminal-\(target.sessionID.lowercased())", isDirectory: true))
        reader = .init(names: messages.names)
        details = ClaudeSavedDetails { target.transcriptURL }
        (sights, sightings) = AsyncStream.makeStream()
        session = ClaudeChatSession(binding: binding, target: target, pane: pane, registry: registry, sights: sightings,
                                    tickInterval: tickInterval, sleep: sleep, readStatus: readStatus, isAlive: isAlive)
    }

    // MARK: The connection

    public func start() async throws -> AsyncStream<ConversationEvent> {
        guard case .connecting = phase else { throw ClaudeChatError.notRunning }
        let (stream, continuation) = AsyncStream<ConversationEvent>.makeStream()
        events = continuation
        phase = .loading
        following = Task { for await sight in sights { await handle(sight) } }
        do { try await session.start() } catch {
            finish()
            sightings.finish()
            throw error
        }
        // Commands are refused until the history is there.
        await catchUp()
        return stream
    }

    public func stop() async {
        finish()
        await session.stop(reason: Refusal.notConnected)
    }

    private func finish() {
        phase = .stopped
        events?.finish()
        events = nil
    }

    private func report(_ event: ConversationEvent) {
        reported += 1
        events?.yield(event)
    }

    var isLive: Bool { if case .live = phase { true } else { false } }

    /// Looks once, and returns when everything that it found was handled.
    func tick() async {
        await session.tick()
        await catchUp()
    }

    private func catchUp() async {
        let isOver = await withCheckedContinuation { continuation in
            if case .terminated = sightings.yield(.reached { continuation.resume(returning: false) }) { continuation.resume(returning: true) }
        }
        if isOver { await following?.value }
    }

    private func handle(_ sight: ClaudeChatSight) async {
        if case .reached(let then) = sight { return then() }
        switch phase {
        case .connecting: return
        case .stopped:
            // What is saved about a message has to be true when the conversation opens again.
            switch sight {
            case .queued(let submissionID): queued(submissionID)
            case .delivered(let submissionID, let result): await delivered(submissionID, result)
            case .row, .startedOver, .looked, .ended, .reached: break
            }
        case .loading:
            switch sight {
            case .row(let line, _): if let row = ClaudeTranscriptImport.row(line) { history.append(row) }
            case .startedOver: history = []
            case .looked(let status, _):
                load(history, status)
                history = []
            case .queued, .delivered, .ended, .reached: break
            }
        case .live:
            switch sight {
            case .row(let line, let submissionID):
                guard let row = ClaudeTranscriptImport.row(line) else { return }
                guard prompts.add(row) else { return await openAgain() }
                take(row, submissionID: submissionID)
                emit(reader.takeEvents())
            case .startedOver: await openAgain()
            case .looked(let status, let isTimed): await look(status.status, isTimed: isTimed)
            case .queued(let submissionID): queued(submissionID)
            case .delivered(let submissionID, let result): await delivered(submissionID, result)
            case .ended(let reason): ended(reason)
            case .reached: break
            }
        }
    }

    /// The devices hold what the user took back in the terminal, so they have to open the conversation again.
    private func openAgain() async {
        finish()
        await session.stop(reason: AgentChatBackendReason.conversationChanged)
    }

    private func ended(_ reason: String) {
        // The agent goes on in another conversation. Devices open that one.
        if reason != AgentChatBackendReason.conversationChanged {
            for message in waiting { showHeld(message.message) }
            report(.ended(reason: reason))
        }
        finish()
    }

    // MARK: What Claude saves

    private func load(_ rows: [JSON], _ status: ClaudeSessionStatus) {
        self.status = status.status
        reader.tasksCanRunSince = status.startedAt
        for row in rows { prompts.add(row) }
        let takenBack = prompts.rowsTakenBack
        for (number, row) in rows.enumerated() where !takenBack.contains(number) { take(row) }
        if status.status == .idle { reader.endTurn() }
        reader.endBackgroundTasks()
        phase = .live
        emit(reader.takeEvents())
        for message in messages.held.held {
            if seen.contains(message.id) { messages.forget(message.id) } else { emit([.record(message.record(.held(blocked: nil)))]) }
        }
        emit([.settings(settings)])
        report(.historyLoaded)
    }

    private func take(_ row: JSON, submissionID: String? = nil) {
        idleLooks = 0
        if let submissionID, let id = id(of: submissionID), let claudeID = ClaudeTranscriptImport.Reader.messageID(of: row) {
            messages.name(claudeID, id)
            reader.names[claudeID] = id
        }
        let mode = reader.modes.last
        reader.read(row)
        if let now = reader.modes.last, now != mode { reader.feed(["type": "system", "subtype": "status", "permissionMode": now]) }
        if row["type"] as? String == "assistant", row["isSidechain"] as? Bool != true,
           let now = (row["message"] as? JSON)?["model"] as? String, now != "<synthetic>", now != model {
            model = now
            reader.feed(["type": "control_response", "response": ["subtype": "success", "response": ["model": now]] as JSON])
        }
    }

    private func emit(_ new: [ConversationEvent]) {
        for event in new {
            switch event {
            case .settings(let changed):
                settings = changed
                showSettings()
            case .record(let record): emit(record)
            case .textDelta, .removed, .historyLoaded, .ended, .unknown: report(event)
            }
        }
    }

    private func emit(_ record: ConversationRecord) {
        var record = record
        switch record.body {
        case .message(var message) where record.actor == .user && message.delivery == .seen:
            seen.insert(record.id)
            sending[record.id] = nil
            messages.forget(record.id)
            let parts = ClaudeTerminalMessages.parts(of: message.text)
            message.text = parts.text
            message.attachments += parts.attachments
            record.body = .message(message)
        case .task(var task):
            task.canStop = false
            record.body = .task(task)
        case .ask(var ask) where asks.contains { $0.recordID == record.id && !$0.isAnswerable }:
            ask.answerableInChat = false
            record.body = .ask(ask)
        case .turn(.started):
            turnID = record.turnID
            if suggestion != nil {
                suggestion = nil
                showSettings()
            }
        case .turn(.ended):
            turnID = nil
            lastTurnID = record.turnID
            suggestionLooks = 0
            answeredCalls = []
            withdrawnCalls = []
        default: break
        }
        report(.record(record))
    }

    private func showSettings() {
        var shown = settings
        shown.capabilities = ["stop", "runInChat"]
        shown.suggestion = suggestion
        report(.settings(shown))
    }

    private func look(_ status: ClaudeSessionStatus.Status, isTimed: Bool) async {
        self.status = status
        if status != .waiting { unexplainedLooks = 0 }
        if status == .waiting || !asks.isEmpty { await updateAsks(isTimed: isTimed) }
        guard isLive, status == .idle else { return idleLooks = 0 }
        if reader.isInTurn {
            if isTimed { idleLooks += 1 }
            guard reader.isTurnOver || idleLooks >= Self.looksBeforeCutOff else { return }
            reader.endTurn()
            emit(reader.takeEvents())
        } else if isTimed {
            await lookForSuggestion()
        }
    }

    private func lookForSuggestion() async {
        guard let turnID = lastTurnID else { return }
        suggestionLooks += 1
        guard suggestionLooks <= Self.everySuggestionLook || suggestionLooks % Self.rareSuggestionLook == 0,
              let screen = try? await pane.readScreen(), isLive else { return }
        let found = ClaudeInputBoxParser.suggestion(vt: screen).map { ConversationSettings.Suggestion(text: $0, turnID: turnID) }
        guard found != suggestion else { return }
        suggestion = found
        showSettings()
    }

    // MARK: Commands

    public func perform(_ command: ConversationCommand) async -> ConversationOutcome {
        guard isLive else { return .refused(Refusal.notConnected) }
        switch command {
        case .send(let id, let text, let files, let images, let afterThisTurn):
            return await inOrder { await self.send(id, text, files: files, images: images, afterThisTurn: afterThisTurn) }
        case .edit(let id, let text): return await edit(id, text)
        case .takeBack(let id): return await takeBack(id)
        case .answer(let askID, _, let decision, let mode, let note):
            return await answer(askID, decision, mode: mode, note: note.flatMap { $0.isEmpty ? nil : $0 })
        case .stop: return await stopTurn()
        case .runInChat: return await moveToChat()
        case .forceStop, .stopTask, .setModel, .setEffort, .setMode, .continueAfterLimit, .openInTerminal, .read, .unknown:
            return .refused(Refusal.notInTerminal)
        }
    }

    private func stopTurn() async -> ConversationOutcome {
        guard status != .waiting else { return .refused("Claude waits for an answer. Answer it, or stop Claude in its terminal.") }
        // The user doesn't expect Claude to go on with these.
        for message in waiting { await hold(message.message.id) }
        return await session.interrupt() ? .accepted : .refused("Claude isn't working.")
    }

    public func detail(_ recordID: String, offset: Int) async -> Data? {
        await details.detail(recordID, offset: offset)
    }

    // MARK: Messages

    /// Each message goes out after the one before it.
    private func inOrder(_ work: @escaping @Sendable () async -> ConversationOutcome) async -> ConversationOutcome {
        let previous = lastDelivery
        let delivery = Task {
            await previous?.value
            return await work()
        }
        lastDelivery = Task { _ = await delivery.value }
        return await delivery.value
    }

    private func send(_ id: String, _ text: String, files: [AgentChatDocument], images: [Data], afterThisTurn: Bool) async -> ConversationOutcome {
        if seen.contains(id) || sending[id] != nil { return .accepted }
        if messages.wasTyped(id) { return .uncertain }
        var message = messages.held[id] ?? .init(id: id, text: text)
        message.text = text
        do {
            if messages.held[id] == nil {
                if let problem = AgentChatDocument.validationError(files, images: images) { return .refused(problem) }
                (message.files, message.images) = try messages.held.keep(files: files, images: images)
            }
            guard !message.isEmpty else { return .refused("There is nothing to send.") }
            let typed = ClaudeTerminalMessages.text(of: message)
            guard ClaudeChatSession.acceptsPrompt(typed) else { return .refused(Self.startsCommand) }
            try messages.willType(id)
            let attempt = Sending(message: message, submissionID: UUID().uuidString)
            sending[id] = attempt
            let result = await session.submit(
                .init(binding: binding, submissionID: attempt.submissionID, text: typed, mode: afterThisTurn ? .queue : .steer), features: .midTurnSteering)
            await catchUp()
            return finishSending(id, attempt.submissionID, result)
        } catch { return .refused(Refusal.notSaved) }
    }

    private static let startsCommand = "Type a command that starts with / or ! in Claude's terminal."

    private func finishSending(_ id: String, _ submissionID: String, _ result: AgentChatSubmissionResult) -> ConversationOutcome {
        // It waits, or what happened to it since is already shown.
        guard let attempt = sending[id], attempt.submissionID == submissionID, !attempt.isQueued else { return .accepted }
        switch result {
        case .accepted, .uncertain:
            given(id, attempt.message, isCertain: result == .accepted)
            return result == .accepted ? .accepted : .uncertain
        case .rejected(let reason):
            sending[id] = nil
            try? messages.wasNotTyped(id)
            return .refused(Self.refusal(reason))
        }
    }

    private static func refusal(_ reason: AgentChatRejection) -> String {
        switch reason {
        case .draftChanged: "Claude's input box in the terminal has text that wasn't sent. Send it or clear it first."
        case .ended: Refusal.notConnected
        case .unavailable: "Graftty can't read Claude's input box now. Look at the terminal."
        default: "Claude can't take a message now. Try again in a moment."
        }
    }

    private func given(_ id: String, _ message: CodexConversationMessage, isCertain: Bool) {
        // Its submission ID is still needed when Claude saves the message.
        sending[id]?.place = nil
        messages.forget(id)
        if !seen.contains(id) { emit([.record(message.record(isCertain ? .sent : .uncertain))]) }
    }

    private func id(of submissionID: String) -> String? { sending.first { $0.value.submissionID == submissionID }?.key }

    private func queued(_ submissionID: String) {
        guard let id = id(of: submissionID), let message = sending[id]?.message else { return }
        lastPlace += 1
        sending[id]?.place = lastPlace
        try? messages.hold(message)
        try? messages.wasNotTyped(id)
        emit([.record(message.record(.queued, startsNextTurn: true))])
    }

    private func delivered(_ submissionID: String, _ result: AgentChatSubmissionResult) async {
        guard let id = id(of: submissionID), let message = sending[id]?.message else { return }
        switch result {
        case .accepted, .uncertain:
            try? messages.willType(id)
            given(id, message, isCertain: result == .accepted)
        case .rejected(.busy): break
        case .rejected: await hold(id)
        }
    }

    /// Only the user sends it now.
    private func hold(_ id: String) async {
        guard let message = sending[id], message.isQueued, await session.cancelQueued(submissionID: message.submissionID) else { return }
        sending[id] = nil
        showHeld(message.message)
    }

    /// Devices ignore a report that a message waits when they show it as sent, so it has to come as a new one.
    private func showHeld(_ message: CodexConversationMessage) {
        emit([.removed(id: message.id), .record(message.record(.held(blocked: nil)))])
    }

    private func edit(_ id: String, _ text: String) async -> ConversationOutcome {
        guard var message = sending[id].flatMap({ $0.isQueued ? $0.message : nil }) ?? messages.held[id] else { return .refused(Refusal.alreadyTyped) }
        message.text = text
        let typed = ClaudeTerminalMessages.text(of: message)
        guard ClaudeChatSession.acceptsPrompt(typed) else { return .refused(Self.startsCommand) }
        if let attempt = sending[id] {
            guard await session.editQueued(submissionID: attempt.submissionID, text: typed) else { return .refused(Refusal.alreadyTyped) }
            sending[id]?.message = message
        }
        do { try messages.hold(message) } catch { return .refused(Refusal.notSaved) }
        emit([.record(sending[id] == nil ? message.record(.held(blocked: nil)) : message.record(.queued, startsNextTurn: true))])
        return .accepted
    }

    private func takeBack(_ id: String) async -> ConversationOutcome {
        if let attempt = sending[id] {
            guard attempt.isQueued, await session.cancelQueued(submissionID: attempt.submissionID) else { return .refused(Refusal.alreadyTyped) }
            sending[id] = nil
        } else if messages.held[id] == nil { return .refused(Refusal.alreadyTyped) }
        messages.forget(id)
        emit([.removed(id: id)])
        return .accepted
    }

    // MARK: Asks

    private func updateAsks(isTimed: Bool) async {
        let pane = target.paneSessionName
        func isFromThisPane(_ request: ChatPermissionRequest) -> Bool { request.paneSessionName.map { $0 == pane } ?? true }
        // In this order, an answer that the user gives meanwhile can't leave its request in `pending`.
        let isAnswered = await registry.answered(sessionID: target.sessionID).contains(where: isFromThisPane)
        let pending = await registry.pending(sessionID: target.sessionID).filter(isFromThisPane)
        guard isLive else { return }
        var replaced: [(ask: Ask, end: [ConversationEvent])] = []
        for ask in asks where !answering.contains(ask.requestID) && !pending.contains(where: { $0.requestID == ask.requestID }) {
            if status == .waiting, !pending.isEmpty, !ask.isFromHook, ask.callID != nil {
                replaced.append((ask, end(ask)))
                continue
            }
            let isStillOpen = status == .waiting && pending.isEmpty && !isAnswered
                && (ask.callID.map { id in reader.openCalls.contains { $0.id == id } } ?? !ask.isFromHook)
            if !isStillOpen { withdraw(ask) } else if ask.isAnswerable { leaveToTerminal(ask) }
        }
        guard status == .waiting else { return }
        for request in pending where !asks.contains(where: { $0.requestID == request.requestID }) { show(request) }
        // A hook can ask after Claude's dialog was shown. Its request goes on under the same ID, which a withdrawn one can't.
        for old in replaced where !asks.contains(where: { $0.recordID == old.ask.recordID }) { showWithdrawn(old.ask, old.end) }
        guard asks.isEmpty, !isAnswered, answering.isEmpty else { return unexplainedLooks = 0 }
        if isTimed { unexplainedLooks += 1 }
        if unexplainedLooks >= Self.looksBeforeTerminalAsk { showTerminalAsk() }
    }

    private func show(_ request: ChatPermissionRequest) {
        let whole = request.wholeInput.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? JSON }
        let taken = answeredCalls.union(asks.compactMap(\.callID))
        let calls = request.subagentID == nil ? reader.openCalls.filter { $0.name == request.toolName && !taken.contains($0.id) } : []
        func isEqual(_ one: JSON, _ other: JSON) -> Bool { NSDictionary(dictionary: one).isEqual(to: other) }
        // An older hook sends only a part of the input. Nobody can judge a request from that, and calls that differ can share it.
        let matches = calls.filter { call in
            whole.map { isEqual(call.input, $0) } ?? (call.input.compactMapValues { $0 as? String } == request.toolInput)
        }
        let same = matches.first.flatMap { first in matches.allSatisfy { isEqual($0.input, first.input) } ? first : nil }
        let call = same ?? (calls.count == 1 ? calls[0] : nil)
        ask(request.toolName, whole ?? same?.input ?? request.toolInput, requestID: request.requestID, callID: call?.id,
            subagentID: request.subagentID, questions: request.questions, isAnswerable: whole != nil || same != nil, isFromHook: true)
    }

    private func showTerminalAsk() {
        let calls = reader.openCalls.filter { !answeredCalls.contains($0.id) }
        guard !calls.isEmpty || reader.openCalls.isEmpty else { return }
        terminalAsks += 1
        let requestID = "terminal-\(target.sessionID)-\(terminalAsks)"
        // While a subagent works, its own call can be what waits.
        if calls.count == 1, !["Agent", "Task"].contains(calls[0].name) {
            return ask(calls[0].name, calls[0].input, requestID: requestID, callID: calls[0].id, isAnswerable: false, isFromHook: false)
        }
        asks.append(.init(requestID: requestID, recordID: requestID, isAnswerable: false, isFromHook: false))
        emit(terminalAsk(requestID, .open))
    }

    private func terminalAsk(_ id: String, _ state: ConversationAsk.State) -> ConversationRecord {
        .init(id: id, turnID: turnID, actor: .agent, body: .ask(.init(
            kind: .approval, state: state, why: "Claude waits for an answer in its terminal.", answerableInChat: false)))
    }

    private func ask(_ tool: String, _ input: JSON, requestID: String, callID: String?, subagentID: String? = nil,
                     questions: [AgentChatQuestion]? = nil, isAnswerable: Bool, isFromHook: Bool) {
        // Devices ignore a request that comes again under the ID of a withdrawn one.
        let knownCallID = callID.flatMap { withdrawnCalls.contains($0) ? nil : $0 }
        var request: JSON = ["subtype": "can_use_tool", "tool_name": tool, "tool_use_id": knownCallID ?? requestID, "input": input]
        request["agent_id"] = subagentID
        reader.feed(["type": "control_request", "request_id": requestID, "request": request])
        let new = reader.takeEvents()
        guard let recordID = new.lazy.compactMap({ if case .record(let record) = $0 { record.id } else { nil } }).last else { return }
        asks.append(.init(requestID: requestID, recordID: recordID, callID: callID, questions: questions, isAnswerable: isAnswerable, isFromHook: isFromHook))
        records[recordID] = new
        emit(new)
    }

    /// The hook is gone, but Claude's own dialog stays.
    private func leaveToTerminal(_ ask: Ask) {
        guard let index = asks.firstIndex(where: { $0.requestID == ask.requestID }) else { return }
        asks[index].isAnswerable = false
        emit(records[ask.recordID] ?? [])
    }

    private func withdraw(_ ask: Ask) { showWithdrawn(ask, end(ask)) }

    private func showWithdrawn(_ ask: Ask, _ end: [ConversationEvent]) {
        if let call = ask.callID, !end.isEmpty { withdrawnCalls.insert(call) }
        emit(end)
    }

    private func end(_ ask: Ask) -> [ConversationEvent] {
        asks.removeAll { $0.requestID == ask.requestID }
        records[ask.recordID] = nil
        if ask.recordID == ask.requestID, !ask.isFromHook { return [.record(terminalAsk(ask.recordID, .withdrawn))] }
        // The result of a question or a plan tells how the user answered it, if Claude's call is known.
        guard ask.recordID.hasSuffix("-approval") || ask.callID == nil else { return [] }
        reader.feed(["type": "control_cancel_request", "request_id": ask.requestID])
        return reader.takeEvents()
    }

    private func answer(_ askID: String, _ decision: AgentChatDecision, mode: String?, note: String?) async -> ConversationOutcome {
        guard let ask = asks.first(where: { $0.recordID == askID }), !answering.contains(ask.requestID) else { return .refused(Refusal.notWaiting) }
        guard ask.isAnswerable, mode == nil, decision != .acceptForSession else { return .refused(Refusal.onlyInTerminal) }
        let content: JSON
        switch decision {
        case .answers(let answers):
            guard let questions = ask.questions else { return .refused("This needs a yes or a no.") }
            content = ["behavior": "allow", "updatedInput": ["answers": ClaudeChatPermissionRegistry.text(of: answers, note: note, for: questions)]]
        case .accept, .acceptForSession:
            guard note == nil else { return .refused("A note can only go with a no.") }
            content = ["behavior": "allow"]
        case .decline, .cancel: content = ["behavior": "deny"]
        }
        if ask.questions != nil, content["updatedInput"] == nil { return .refused("This question needs an answer.") }
        answering.insert(ask.requestID)
        defer { answering.remove(ask.requestID) }
        guard await registry.decide(requestID: ask.requestID, decision: decision, note: note) else { return .refused(Refusal.notWaiting) }
        asks.removeAll { $0.requestID == ask.requestID }
        records[ask.recordID] = nil
        if let call = ask.callID { answeredCalls.insert(call) }
        reader.feed(["type": "control_response", "response": ["subtype": "success", "request_id": ask.requestID, "response": content] as JSON])
        emit(reader.takeEvents())
        return .accepted
    }
}
