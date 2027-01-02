import Foundation
import GrafttyProtocol

/// Chat's connection to the local server of an Antigravity in a terminal. It joins the conversation as one more
/// client, and never starts a conversation or a process.
public actor AntigravityConversationConnection: ConversationConnection {
    typealias JSON = [String: Any]

    private enum Failure: Error {
        /// Antigravity said no.
        case refused(code: String?, words: String)
        /// It never left Graftty.
        case notSent
        /// Antigravity may have it.
        case noAnswer
    }

    private enum Phase { case connecting, loading, live, stopped }
    private enum Removal { case removed, alreadyRead, unknown }

    static let unreachable = ConversationUnavailable(
        reason: "Chat can't reach this Antigravity. Quit Antigravity and start it again, or continue in its terminal.")
    private static let notResponding = "Antigravity is not responding. Try again."
    private static let isReading = "Antigravity is already reading this message."
    private static let isUnclear = "Graftty doesn't know whether Antigravity has this message, so it can't be changed."
    private static let isFromElsewhere = "This message was not sent from Chat, so Chat can't change it."
    private static let notSaved = "Graftty couldn't save this message."
    private static let notConnected = "Chat is no longer connected to this agent."
    private static let noLongerWaits = "Antigravity no longer waits for this."

    private let conversationID: String
    private let rpc: any AntigravityRPC
    private let grace: Duration
    private var phase = Phase.connecting
    private var decoder: AntigravityConversationDecoder
    private var held: ConversationHeldMessages
    private var events: AsyncStream<ConversationEvent>.Continuation?
    private var loaded: CheckedContinuation<Void, any Error>?
    private var reader: Task<Void, Never>?
    private var subagents: [String: AntigravitySubagent] = [:]
    private var subagentsBeingRead: Set<String> = []
    /// What waits in these conversations is not known until Graftty reads them again.
    private(set) var conversationsOutOfSight: Set<String> = []
    private var subagentReaders: [Task<Void, Never>] = []
    private var lastDelivery: Task<Void, Never>?

    /// Antigravity took them, and has not shown them yet.
    private var given: [String: ConversationUserMessage] = [:]
    private var uncertain: Set<String> = []
    /// On their way from the queue of Antigravity to the disk, so they can be in both.
    private var holding: Set<String> = []
    /// The user pressed Stop before these came into the queue.
    private var toHold: Set<String> = []
    /// Antigravity did not say whether it removed these, so the next report of its queue has to.
    private var unclearRemovals: [String: ConversationUserMessage] = [:]
    private var stopCount = 0
    private var lastDetail: (id: String, content: Data)?

    init(conversationID: String, rpc: any AntigravityRPC, directory: URL, grace: Duration = .seconds(2)) throws {
        self.conversationID = conversationID
        self.rpc = rpc
        self.grace = grace
        decoder = AntigravityConversationDecoder(readPlan: Self.readPlan)
        held = try ConversationHeldMessages(directory: directory)
    }

    public static func connect(conversationID: String, port: Int, tokenPath: String, pid: Int32, processStart: Int64,
                               stateDirectory: URL = AppState.defaultDirectory) async throws -> AntigravityConversationConnection {
        guard (tokenPath as NSString).lastPathComponent == "\(pid).token",
              let token = try? await AgentChatHost.offActor({ AntigravityServerBinder.readToken(atPath: tokenPath) }) else { throw unreachable }
        return try connect(conversationID: conversationID, rpc: AntigravityHTTPRPC(port: port, token: token, pid: pid, processStart: processStart),
                           stateDirectory: stateDirectory)
    }

    static func connect(conversationID: String, rpc: any AntigravityRPC, stateDirectory: URL, grace: Duration = .seconds(2)) throws -> AntigravityConversationConnection {
        guard UUID(uuidString: conversationID) != nil else { throw unreachable }
        let directory = stateDirectory.appendingPathComponent("chat/antigravity-\(conversationID.lowercased())", isDirectory: true)
        return try .init(conversationID: conversationID, rpc: rpc, directory: directory, grace: grace)
    }

    private static let longestPlan = 1 << 20

    private static func readPlan(_ file: URL) -> String? {
        guard file.isFileURL, let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: longestPlan + 1), data.count <= longestPlan else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: The connection

    public func start() async throws -> AsyncStream<ConversationEvent> {
        guard case .connecting = phase else { throw Self.unreachable }
        let (stream, continuation) = AsyncStream<ConversationEvent>.makeStream()
        events = continuation
        phase = .loading
        let messages = try updates(of: conversationID)
        reader = Task { [weak self] in
            do { for try await message in messages { await self?.receive(message) } } catch {}
            await self?.streamEnded()
        }
        try await withCheckedThrowingContinuation { loaded = $0 }
        return stream
    }

    public func stop() async { finish() }

    private func updates(of conversation: String) throws -> AsyncThrowingStream<Data, Error> {
        let request: JSON = ["conversationId": conversation, "subscriberId": "graftty-\(UUID().uuidString)", "trajectoryVerbosity": "CLIENT_TRAJECTORY_VERBOSITY_PROD_UI"]
        return rpc.stream("StreamAgentStateUpdates", try JSONSerialization.data(withJSONObject: request))
    }

    /// Nil when Antigravity doesn't give the steps that its first message leaves out.
    private func history(before first: Data, of conversation: String) async -> [JSON]? {
        guard AntigravityConversationDecoder.missesSteps(first) else { return [] }
        let reply = try? await call("GetCascadeTrajectorySteps", ["cascadeId": conversation, "trajectoryVerbosity": "CLIENT_TRAJECTORY_VERBOSITY_PROD_UI"])
        return reply?["steps"] as? [JSON]
    }

    private func receive(_ message: Data) async {
        switch phase {
        case .connecting, .stopped: return
        case .loading: await load(message)
        case .live:
            let before = decoder.queue
            emit(decoder.decode(message))
            // The devices hold what the user took back in the terminal, so they have to open the conversation again.
            guard !decoder.hasMoved else { return finish() }
            decoder.takeSubagentsToFollow().forEach(follow)
            await queueChanged(from: before)
        }
    }

    private func load(_ first: Data) async {
        guard let history = await history(before: first, of: conversationID) else { return finish() }
        guard case .loading = phase else { return }
        emit(decoder.decode(first, history: history))
        showWaiting()
        emit([.historyLoaded])
        phase = .live
        loaded?.resume()
        loaded = nil
        Task { await self.loadModels() }
        decoder.takeSubagentsToFollow().forEach(follow)
    }

    // MARK: Subagents

    private func follow(_ subagent: AntigravitySubagent) {
        let id = subagent.conversationID
        guard id != conversationID, subagentsBeingRead.insert(id).inserted else { return }
        subagents[id] = subagents[id] ?? subagent
        subagentReaders.append(Task { [weak self] in
            var emptyReads = 0, refusals = 0
            repeat {
                guard let messages = try? await self?.updates(of: id) else { return }
                var isFirst = true
                do {
                    for try await message in messages {
                        guard await self?.receive(message, isFirst: isFirst, from: id) == true else { break }
                        isFirst = false
                        (emptyReads, refusals) = (0, 0)
                    }
                } catch AntigravityRPCError.streamEnded(let words) where words.hasPrefix("not_found") { refusals += 1 } catch {}
                if isFirst { emptyReads += 1 }
            } while await self?.hasMoreToRead(of: id, emptyReads: emptyReads, isGone: refusals == 3) == true
        })
    }

    /// False when what Chat shows of the subagent is no longer true.
    func receive(_ message: Data, isFirst: Bool, from id: String) async -> Bool {
        guard let history = isFirst ? await history(before: message, of: id) : [], case .live = phase, var subagent = subagents[id] else { return false }
        let events = subagent.decode(message, history: history), started = subagent.takeSubagentsToFollow()
        subagents[id] = subagent
        if subagent.decoder.hasMoved { conversationsOutOfSight.insert(id) } else { conversationsOutOfSight.remove(id) }
        emit(events)
        emit(setSubagent(id, isRunning: !subagent.decoder.isFullyIdle))
        started.forEach(follow)
        return !subagent.decoder.hasMoved
    }

    /// The agent that started it shows whether it runs.
    private func setSubagent(_ id: String, isRunning: Bool) -> [ConversationEvent] {
        if decoder.started(id) { return decoder.setSubagent(id, isRunning: isRunning) }
        guard let parent = subagents.first(where: { $0.value.decoder.started(id) })?.key else { return [] }
        return subagents[parent]?.setSubagent(id, isRunning: isRunning) ?? []
    }

    private func hasMoreToRead(of id: String, emptyReads: Int, isGone: Bool) async -> Bool {
        guard case .live = phase, let subagent = subagents[id] else { return false }
        conversationsOutOfSight.insert(id)
        if subagent.decoder.hasMoved {
            emit(subagents[id]?.startOver() ?? [])
            return true
        }
        if isGone { emit(setSubagent(id, isRunning: false)) } else { try? await Task.sleep(for: emptyReads > 1 ? grace * 2 : grace) }
        guard case .live = phase else { return false }
        if decoder.runsSubagent(id) || subagents.values.contains(where: { $0.decoder.runsSubagent(id) }) { return true }
        emit((subagents[id]?.interruptRequests() ?? []) + (subagents[id]?.stopWork() ?? []))
        subagentsBeingRead.remove(id)
        return false
    }

    /// The conversation of Antigravity that something in Chat comes from.
    private func source(where isIn: (AntigravityConversationDecoder) -> Bool) -> (decoder: AntigravityConversationDecoder, id: String) {
        subagents.values.first { isIn($0.decoder) }.map { ($0.decoder, $0.conversationID) } ?? (decoder, conversationID)
    }

    /// Waits while Graftty connects again, because something else can have taken the place of what the user saw.
    private func currentSource(orSay gone: String, where isIn: (AntigravityConversationDecoder) -> Bool) async throws
        -> (decoder: AntigravityConversationDecoder, id: String) {
        let id = source(where: isIn).id
        for _ in 0..<30 where phase == .live && conversationsOutOfSight.contains(id) { try? await Task.sleep(for: grace / 10) }
        guard case .live = phase else { throw AntigravityConversationAsk.Refusal(reason: Self.notConnected) }
        guard !conversationsOutOfSight.contains(id) else { throw AntigravityConversationAsk.Refusal(reason: Self.notResponding) }
        let found = source(where: isIn)
        guard isIn(found.decoder) else { throw AntigravityConversationAsk.Refusal(reason: gone) }
        return found
    }

    private func loadModels() async {
        guard let list = try? await rpc.call("GetCascadeModelConfigData", [:])["clientModelConfigs"] as? [JSON] else { return }
        emit(decoder.learn(models: list))
    }

    private func streamEnded() async {
        conversationsOutOfSight.insert(conversationID)
        // When Antigravity ends, it closes its streams first and answers for a moment longer.
        let limit = ContinuousClock.now + .seconds(1)
        while phase != .stopped, ContinuousClock.now < limit {
            do { _ = try await call("GetCascadeModelConfigData") } catch Failure.notSent { return finish(reason: AgentChatBackendReason.agentExited) } catch {}
            try? await Task.sleep(for: .milliseconds(100))
        }
        finish()
    }

    private func finish(reason: String? = nil) {
        guard phase != .stopped else { return }
        phase = .stopped
        // The queue ends with Antigravity, and that can happen before the next connection.
        try? held.hold(decoder.queue.filter { held.isQueuedByGraftty($0.id) }.map(\.message)
            + (Array(given.values) + unclearRemovals.values).filter { held[$0.id] == nil })
        reader?.cancel()
        subagentReaders.forEach { $0.cancel() }
        loaded?.resume(throwing: Self.unreachable)
        loaded = nil
        if let reason { events?.yield(.ended(reason: reason)) }
        events?.finish()
        events = nil
    }

    private func emit(_ new: [ConversationEvent]) {
        for event in new {
            if case .record(let record) = event, case .message(let message) = record.body, record.actor == .user {
                if message.delivery == .seen { wasRead(record.id) }
                // Devices ignore a report that a message waits when it may have been delivered.
                if [.queued, .sent].contains(message.delivery), uncertain.remove(record.id) != nil { events?.yield(.removed(id: record.id)) }
            }
            events?.yield(event)
        }
    }

    private func wasRead(_ id: String) {
        given[id] = nil
        uncertain.remove(id)
        toHold.remove(id)
        unclearRemovals[id] = nil
        try? held.forget(id)
    }

    // MARK: Requests to Antigravity

    @discardableResult
    private func call(_ method: String, _ body: JSON = [:]) async throws -> JSON {
        do { return try await rpc.call(method, body.merging(["cascadeId": conversationID]) { old, _ in old }) } catch { throw Self.failure(error) }
    }

    private static func failure(_ error: any Error) -> Failure {
        switch error {
        case AntigravityAgentClientError.http(let status, let body) where (400..<500).contains(status):
            let reply = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? JSON
            return .refused(code: reply?["code"] as? String, words: reply?["message"] as? String ?? "Antigravity refused this.")
        case is AgentChatHostError: return .notSent
        case let error as URLError where [.cannotConnectToHost, .cannotFindHost].contains(error.code): return .notSent
        default: return .noAnswer
        }
    }

    private static func outcome(of error: any Error) -> ConversationOutcome {
        switch error {
        case Failure.refused(_, let words): .refused(words)
        case Failure.notSent: .refused(notConnected)
        case Failure.noAnswer: .uncertain
        case let refusal as AntigravityConversationAsk.Refusal: .refused(refusal.reason)
        default: .refused(notSaved)
        }
    }

    // MARK: Commands

    public func perform(_ command: ConversationCommand) async -> ConversationOutcome {
        guard case .live = phase else { return .refused(Self.notConnected) }
        switch command {
        case .send(let id, let text, let files, let images, let afterThisTurn):
            let stops = stopCount
            return await inOrder { await self.send(id, text, files: files, images: images, afterThisTurn: afterThisTurn, stops: stops) }
        case .edit(let id, let text):
            let stops = stopCount
            return await inOrder { await self.edit(id, text, stops: stops) }
        case .takeBack(let id): return await inOrder { await self.takeBack(id) }
        case .answer(let askID, let answerID, let decision, _, let note): return await answer(askID, answerID, decision, note: note)
        case .stop: return await stopTurn(withTasks: false)
        case .forceStop: return await stopTurn(withTasks: true)
        case .stopTask(let id): return await stopTask(id)
        case .setModel, .setEffort, .setMode: return .refused("Change this in Antigravity's terminal.")
        case .continueAfterLimit, .read, .runInChat, .openInTerminal, .unknown: return .refused("Antigravity can't do this in Chat.")
        }
    }

    /// Each message goes out after the one before it, also when Antigravity takes long.
    private func inOrder(_ work: @escaping @Sendable () async -> ConversationOutcome) async -> ConversationOutcome {
        let previous = lastDelivery
        let delivery = Task {
            await previous?.value
            return await work()
        }
        lastDelivery = Task { _ = await delivery.value }
        return await delivery.value
    }

    // MARK: Messages

    private func queued(_ id: String) -> AntigravityQueuedMessage? { decoder.queue.first { $0.id == id } }

    /// `stops` is how often the user had pressed Stop when they sent it.
    private func send(_ id: String, _ text: String, files: [AgentChatDocument], images: [Data], afterThisTurn: Bool, stops: Int) async -> ConversationOutcome {
        // Antigravity delivers a message twice when it gets it twice.
        if uncertain.contains(id) { return .uncertain }
        if decoder.hasRead(id) || given[id] != nil || queued(id) != nil { return .accepted }
        var message = held[id] ?? .init(id: id, text: text)
        message.text = text
        if held[id] == nil {
            if let problem = AgentChatDocument.validationError(files, images: images) { return .refused(problem) }
            do { (message.files, message.images) = try held.keep(files: files, images: images) } catch { return .refused(Self.notSaved) }
        }
        guard !message.isEmpty else { return .refused("There is nothing to send.") }
        return await deliver(message, afterThisTurn: afterThisTurn, stops: stops)
    }

    private func deliver(_ message: ConversationUserMessage, afterThisTurn: Bool, stops: Int) async -> ConversationOutcome {
        let id = message.id, wasHeld = held[id] != nil
        guard stops == stopCount else {
            do { try held.hold([message]) } catch { return .refused(Self.notSaved) }
            showHeld(message)
            return .accepted
        }
        guard let body = Self.body(of: message) else { return .refused("Graftty can't read the image of this message any more.") }
        let isWorking = !decoder.isIdle, waits = afterThisTurn && isWorking
        do {
            try held.willQueue(id)
            given[id] = message
            toHold.remove(id)
            _ = try await call("SendUserCascadeMessage", waits ? body.merging(["deliveryStrategy": "MESSAGE_DELIVERY_STRATEGY_WHEN_IDLE"]) { $1 } : body)
            // Stop can have saved it before this reply came.
            guard !decoder.hasRead(id), held.isQueuedByGraftty(id) else { return .accepted }
            try? held.forgetHeld(id)
            if queued(id) == nil { emit([.record(message.record(waits ? .queued : isWorking ? .sent : .sending, at: Date(), startsNextTurn: waits))]) }
            if stops != stopCount {
                toHold.insert(id)
                await holdWhatArrived()
            }
            return .accepted
        } catch Failure.noAnswer {
            guard !decoder.hasRead(id), queued(id) == nil, held.isQueuedByGraftty(id) else { return .accepted }
            given[id] = nil
            uncertain.insert(id)
            // When Graftty starts again and Antigravity doesn't have it, the user can send it.
            try? held.hold([message])
            emit([.record(message.record(.uncertain, at: Date(), startsNextTurn: waits))])
            return .uncertain
        } catch {
            given[id] = nil
            if wasHeld { try? held.hold([message]) } else { try? held.forget(id) }
            return Self.outcome(of: error)
        }
    }

    private static func body(of message: ConversationUserMessage) -> JSON? {
        var media: [JSON] = []
        for path in message.images {
            guard let image = FileManager.default.contents(atPath: path) else { return nil }
            let type = image.starts(with: [0xFF, 0xD8]) ? "image/jpeg" : "image/png"
            media.append(["mimeType": type, "displayName": (path as NSString).lastPathComponent, "inlineData": image.base64EncodedString()])
        }
        let words = message.input(skills: []).filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }
        return ["clientMessageId": message.id, "items": words.map { ["text": $0] }, "media": media]
    }

    /// Devices ignore a report that a message waits when they show it as sent, so it has to come as a new one.
    private func showHeld(_ message: ConversationUserMessage) {
        decoder.forget(message.id)
        emit([.removed(id: message.id), .record(message.record(.held(blocked: nil)))])
    }

    private func edit(_ id: String, _ text: String, stops: Int) async -> ConversationOutcome {
        guard !uncertain.contains(id) else { return .refused(Self.isUnclear) }
        guard var message = held[id] ?? queued(id)?.message else { return refusalToChange(id) }
        message.text = text
        guard !message.isEmpty else { return .refused("There is nothing to send.") }
        guard let entry = queued(id) else {
            do { try held.hold([message]) } catch { return .refused(Self.notSaved) }
            emit([.record(message.record(.held(blocked: nil)))])
            return .accepted
        }
        guard held.isQueuedByGraftty(id) else { return .refused(Self.isFromElsewhere) }
        let behind = decoder.queue.drop { $0.id != id }.dropFirst().filter { $0.isForNextTurn == entry.isForNextTurn && held.isQueuedByGraftty($0.id) }
        do { try held.hold([message]) } catch { return .refused(Self.notSaved) }
        switch await remove(entry) {
        case .alreadyRead: return .refused(Self.isReading)
        case .unknown: return .refused(Self.notResponding)
        case .removed: break
        }
        let outcome = await deliver(message, afterThisTurn: entry.isForNextTurn, stops: stops)
        if case .refused = outcome {
            showHeld(message)
            return .accepted
        }
        if outcome == .accepted { await moveToEnd(behind, stops: stops) }
        return outcome
    }

    /// Antigravity adds a message only at the end, so the ones behind an edited message have to follow it again.
    private func moveToEnd(_ entries: [AntigravityQueuedMessage], stops: Int) async {
        for entry in entries where queued(entry.id)?.entryID == entry.entryID {
            do { try held.hold([entry.message]) } catch { return }
            guard case .removed = await remove(entry) else { return }
            if case .refused = await deliver(entry.message, afterThisTurn: entry.isForNextTurn, stops: stops) { showHeld(entry.message) }
        }
    }

    private func takeBack(_ id: String) async -> ConversationOutcome {
        guard !uncertain.contains(id) else { return .refused(Self.isUnclear) }
        if let entry = queued(id) {
            guard held.isQueuedByGraftty(id) else { return .refused(Self.isFromElsewhere) }
            switch await remove(entry) {
            case .alreadyRead: return .refused(Self.isReading)
            case .unknown: return .refused(Self.notResponding)
            case .removed: break
            }
        } else if held[id] == nil { return refusalToChange(id) }
        do { try held.forget(id) } catch { return .refused(Self.notSaved) }
        decoder.forget(id)
        emit([.removed(id: id)])
        return .accepted
    }

    private func refusalToChange(_ id: String) -> ConversationOutcome {
        .refused(decoder.hasRead(id) || given[id] != nil ? Self.isReading : "This message is no longer there.")
    }

    // MARK: The queue of Antigravity

    /// What the disk says follows from the result: only a message that is certainly gone from the queue stays held.
    private func remove(_ entry: AntigravityQueuedMessage) async -> Removal {
        let id = entry.id
        holding.insert(id)
        defer { holding.remove(id) }
        do {
            try await call("DeleteAgentMessage", ["messageId": entry.entryID, "recipient": conversationID])
        } catch Failure.refused(let code, _) where code == "not_found" && !decoder.hasRead(id) {
        } catch Failure.refused(let code, _) where code == "not_found" || code == "failed_precondition" {
            try? held.forget(id)
            decoder.dropQueued(entry.entryID)
            if !decoder.hasRead(id) { given[id] = entry.message }
            return .alreadyRead
        } catch Failure.noAnswer where queued(id) == nil {
            try? await Task.sleep(for: grace)
            if decoder.hasRead(id) { return .alreadyRead }
        } catch {
            if case Failure.noAnswer = error { unclearRemovals[id] = entry.message }
            keepQueued(id)
            return .unknown
        }
        decoder.dropQueued(entry.entryID)
        given[id] = nil
        unclearRemovals[id] = nil
        return .removed
    }

    private func keepQueued(_ id: String) {
        // After the end, only the disk has the words.
        guard phase != .stopped else { return }
        do {
            try held.willQueue(id)
            try held.forgetHeld(id)
        } catch {}
    }

    /// The queue of Antigravity decides about a message that is also on disk.
    private func settleQueue() {
        for entry in decoder.queue where held[entry.id] != nil && !holding.contains(entry.id) { keepQueued(entry.id) }
    }

    private func queueChanged(from before: [AntigravityQueuedMessage]) async {
        settleQueue()
        let now = Set(decoder.queue.map(\.id))
        for id in now { given[id] = nil }
        for gone in before where !now.contains(gone.id) && !decoder.hasRead(gone.id) { Task { await self.forgetIfUnread(gone.id) } }
        await holdWhatArrived()
    }

    /// Antigravity takes a message out of its queue before it shows it as read.
    private func forgetIfUnread(_ id: String) async {
        try? await Task.sleep(for: grace)
        guard case .live = phase, !decoder.hasRead(id), queued(id) == nil, held[id] == nil, given[id] == nil, !uncertain.contains(id),
              !holding.contains(id), decoder.shows(id) else { return }
        if let message = unclearRemovals.removeValue(forKey: id) {
            try? held.hold([message])
            return showHeld(message)
        }
        try? held.forget(id)
        decoder.forget(id)
        emit([.removed(id: id)])
    }

    /// What waited when Graftty last ran.
    private func showWaiting() {
        for id in held.held.map(\.id) + held.queued where decoder.hasRead(id) { try? held.forget(id) }
        settleQueue()
        for id in held.queued where queued(id) == nil { try? held.forget(id) }
        emit(held.held.map { .record($0.record(.held(blocked: nil))) })
    }

    // MARK: Stop

    /// First on disk, then out of the queue, and only then the turn ends: the next message would take what waits with it.
    private func stopTurn(withTasks: Bool) async -> ConversationOutcome {
        stopCount += 1
        toHold.formUnion(given.keys)
        let isSaved = await hold(decoder.queue.filter { held.isQueuedByGraftty($0.id) })
        do {
            try await call("CancelCascadeInvocation", withTasks ? ["killBackgroundTasks": true] : [:])
        } catch { return .refused(Self.notResponding) }
        return isSaved ? .accepted : .refused("Antigravity stopped, but Graftty couldn't save the messages that wait. Antigravity still has them.")
    }

    private func holdWhatArrived() async {
        let arrived = decoder.queue.filter { toHold.contains($0.id) }
        guard !arrived.isEmpty else { return }
        toHold.subtract(arrived.map(\.id))
        _ = await hold(arrived)
    }

    /// False when they couldn't be saved. Then Antigravity keeps them, because a message must not be lost.
    private func hold(_ entries: [AntigravityQueuedMessage]) async -> Bool {
        let entries = entries.filter { !holding.contains($0.id) }, ids = Set(entries.map(\.id))
        guard !entries.isEmpty else { return true }
        holding.formUnion(ids)
        defer { holding.subtract(ids) }
        do { try held.hold(entries.map(\.message)) } catch { return false }
        for entry in entries {
            if case .removed = await remove(entry) { showHeld(entry.message) }
        }
        return true
    }

    private func stopTask(_ id: String) async -> ConversationOutcome {
        do {
            let worker = try await currentSource(orSay: "This no longer runs.") { $0.work(id) != nil }
            try await call("CancelCascadeSteps", ["cascadeId": worker.id, "stepIndices": [worker.decoder.work(id)].compactMap { $0 }])
        } catch { return Self.outcome(of: error) }
        return .accepted
    }

    // MARK: Answers

    private func answer(_ askID: String, _ answerID: String, _ decision: AgentChatDecision, note: String?) async -> ConversationOutcome {
        let note = note.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        do {
            let asker = try await currentSource(orSay: Self.noLongerWaits) { $0.request(askID) != nil }
            switch asker.decoder.request(askID) {
            case nil: return .refused(Self.noLongerWaits)
            case .step(let index, let ask):
                let interaction: JSON = ["trajectoryId": asker.decoder.trajectoryID ?? "", "stepIndex": index]
                try await call("HandleCascadeUserInteraction", [
                    "cascadeId": asker.id, "interaction": interaction.merging(try ask.answer(decision, note: note)) { $1 },
                ])
            case .plan(let uri):
                try await call("SendUserCascadeMessage", ["clientMessageId": answerID, "artifactComments": [try Self.review(of: uri, decision, note: note)]])
            }
        } catch Failure.refused(let code, _) where code == "failed_precondition" { return .refused(Self.noLongerWaits) } catch { return Self.outcome(of: error) }
        return .accepted
    }

    private static func review(of uri: String, _ decision: AgentChatDecision, note: String?) throws -> JSON {
        var review: JSON = ["artifactUri": uri, "fullFile": JSON()]
        switch decision {
        case .accept: review["approvalStatus"] = "ARTIFACT_APPROVAL_STATUS_APPROVED"
        case .decline:
            guard note != nil else { throw AntigravityConversationAsk.Refusal(reason: "Say what should change.") }
            review["approvalStatus"] = "ARTIFACT_APPROVAL_STATUS_REQUESTED_CHANGES"
        case .acceptForSession, .cancel, .answers: throw AntigravityConversationAsk.Refusal(reason: "A plan can be approved, or you can say what should change.")
        }
        review["comment"] = note
        return review
    }

    // MARK: Details

    public func detail(_ recordID: String, offset: Int) async -> Data? {
        if let text = source(where: { $0.text(of: recordID) != nil }).decoder.text(of: recordID) { return Data(text.utf8.dropFirst(offset)) }
        // A long one is asked for in parts.
        if offset > 0, let lastDetail, lastDetail.id == recordID { return Data(lastDetail.content.dropFirst(offset)) }
        let worker = source { $0.step(of: recordID) != nil }
        guard let index = worker.decoder.step(of: recordID),
              let steps = try? await call("GetCascadeTrajectorySteps", ["cascadeId": worker.id, "stepOffset": index, "trajectoryVerbosity": "CLIENT_TRAJECTORY_VERBOSITY_DEBUG"])["steps"] as? [JSON],
              let step = steps.first else { return nil }
        let content = Data(AntigravityConversationDecoder.detail(step).utf8)
        lastDetail = (recordID, content)
        return Data(content.dropFirst(offset))
    }
}
