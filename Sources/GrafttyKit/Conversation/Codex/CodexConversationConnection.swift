import Foundation
import GrafttyProtocol

/// Chat's connection to the app server that a Codex in a terminal uses. It joins the conversation as
/// one more client, and never starts a conversation or a process.
public actor CodexConversationConnection: ConversationConnection {
    typealias JSON = [String: Any]
    private typealias Reply = Result<JSON, Failure>

    private enum Failure: Error {
        /// Codex said no.
        case refused(String)
        /// It never left Graftty.
        case notSent
        /// Codex may have it.
        case noAnswer
    }

    private enum Phase { case connecting, loading, live, stopped }

    private struct Queued {
        let entryID: String
        var message: ConversationUserMessage
        /// As Codex has it. Another client can attach what Chat has no place for.
        let input: [JSON]
    }

    private struct Terminal {
        let process: String
        let command: String
    }

    static let notResponding = "Codex is not responding. Try again."
    private static let isReading = "Codex is already reading this message."
    private static let notSaved = "Graftty couldn't save this message."
    private static let notConnected = "Chat is no longer connected to this agent."

    private let threadID: String
    private let transport: any CodexChatTransport
    private let patience: Duration
    private var phase = Phase.connecting
    private var decoder: CodexConversationDecoder
    private var events: AsyncStream<ConversationEvent>.Continuation?
    private var reader: Task<Void, Never>?
    private var pending: [Int: (Reply) -> Void] = [:]
    private var deadlines: [Int: Task<Void, Never>] = [:]
    private var nextRequestID = 1
    private var early: [JSON] = []
    private var agentsInHistory: [String] = []
    private var skills: [CodexChatDecoder.Skill] = []
    private var lastDelivery: Task<Void, Never>?

    private var held: ConversationHeldMessages
    /// What waits in the queue of Codex, in its order.
    private var queue: [Queued] = []
    /// Held messages that the queue of Codex may still have.
    private var unremoved: Set<String> = []
    /// The user sent it, and the queue of Codex can have it before the disk says so.
    private var enqueuing: String?
    /// Given to a turn, in order. Codex reads them later, and forgets them when the turn is stopped before that.
    private var unread: [ConversationUserMessage] = []
    private var startingTurnID: String?
    private var stopCount = 0
    private var lastDetail: (id: String, content: Data)?

    init(threadID: String, transport: any CodexChatTransport, directory: URL, patience: Duration = .seconds(10)) throws {
        self.threadID = threadID
        self.transport = transport
        self.patience = patience
        decoder = CodexConversationDecoder(threadID: threadID)
        held = try ConversationHeldMessages(directory: directory)
    }

    #if os(macOS)
    /// Nil for a Codex that has only today's Chat.
    public static func connect(threadID: String, socketPath: String, stateDirectory: URL = AppState.defaultDirectory) async throws -> CodexConversationConnection? {
        let transport = try await AgentChatHost.offActor { try CodexAppServerSocketTransport(socketPath: socketPath) }
        return try await connect(threadID: threadID, transport: transport, stateDirectory: stateDirectory)
    }
    #endif

    static func connect(threadID: String, transport: any CodexChatTransport, stateDirectory: URL,
                        patience: Duration = .seconds(10)) async throws -> CodexConversationConnection? {
        do {
            guard UUID(uuidString: threadID) != nil else { throw CocoaError(.fileWriteInvalidFileName) }
            let directory = stateDirectory.appendingPathComponent("chat/codex-\(threadID.lowercased())", isDirectory: true)
            let connection = try CodexConversationConnection(threadID: threadID, transport: transport, directory: directory, patience: patience)
            guard try await connection.introduce() else {
                await connection.stop()
                return nil
            }
            return connection
        } catch {
            await transport.close()
            throw error
        }
    }

    /// False when this Codex is too old.
    private func introduce() async throws -> Bool {
        let messages = transport.messages()
        reader = Task { [weak self] in
            do { for try await text in messages { await self?.receive(text) } } catch {}
            await self?.transportClosed()
        }
        let server = try await call("initialize", [
            "clientInfo": ["name": "graftty-chat", "title": "Graftty", "version": "1"], "capabilities": ["experimentalApi": true],
        ])
        guard CodexAppServerClient.acceptsTeamToolOutput(userAgent: server["userAgent"] as? String ?? "") else { return false }
        try await transport.send(Self.encode(["method": "initialized"]))
        return true
    }

    // MARK: The connection

    public func start() async throws -> AsyncStream<ConversationEvent> {
        guard case .connecting = phase else { throw CodexChatTransportError.closed }
        let (stream, continuation) = AsyncStream<ConversationEvent>.makeStream()
        events = continuation
        phase = .loading
        try await withCheckedThrowingContinuation { (loaded: CheckedContinuation<Void, any Error>) in
            request("thread/resume", ["threadId": threadID]) { reply in
                loaded.resume(with: reply.mapError { $0 as any Error }.flatMap { reply in
                    self.install(reply) ? .success(()) : .failure(CodexChatTransportError.rpc("thread/resume returned no thread"))
                })
            }
        }
        await showWaiting()
        emit([.historyLoaded])
        Task { await self.loadRest() }
        return stream
    }

    public func stop() async {
        finish()
        await transport.close()
    }

    /// Runs in the order that Codex sends, so nothing that follows the history is lost or comes before it.
    private func install(_ reply: JSON) -> Bool {
        guard let history = decoder.history(reply) else { return false }
        agentsInHistory = decoder.takeSubagentsToFollow()
        phase = .live
        emit(history)
        let waiting = early
        early = []
        // The history has the text so far.
        for message in waiting where message["method"] as? String != "item/agentMessage/delta" { handle(message) }
        return true
    }

    private func loadRest() async {
        if let list = try? await call("model/list", [:])["data"] as? [JSON] { emit(decoder.learn(models: list)) }
        await loadSkills()
        if decoder.isAtLimitWithoutReset, let limits = try? await call("account/rateLimits/read", [:]) {
            emit(decoder.learn(limit: limits["rateLimits"] as? JSON))
        }
        let commands = decoder.backgroundCommands
        if let running = try? await terminals(of: threadID) {
            emit(decoder.endLostCommands(except: decoder.backgroundCommands.subtracting(commands).union(running.keys)))
            emit(decoder.addCommands(running.mapValues(\.command)))
        }
        await followLoaded(agentsInHistory)
    }

    private func loadSkills() async {
        guard let list = try? await call("skills/list", [:]) else { return }
        skills = CodexChatDecoder.skills(skillsResult: list)
        emit(decoder.learn(skills: skills))
    }

    /// Codex gives the requests of a subagent only to clients that joined its own conversation.
    private func follow(_ subagent: String) {
        request("thread/resume", ["threadId": subagent]) { reply in
            guard case .success(let reply) = reply, let history = self.decoder.history(reply) else { return }
            self.emit(history)
            let found = self.decoder.takeSubagentsToFollow()
            Task { await self.followLoaded(found) }
        }
    }

    /// Joining an agent that Codex no longer has would load it again.
    private func followLoaded(_ found: [String]) async {
        guard !found.isEmpty, let loaded = try? await call("thread/loaded/list", [:])["data"] as? [String] else { return }
        emit(decoder.endSubagents(except: decoder.runningSubagents.subtracting(found).union(loaded)))
        found.filter(loaded.contains).forEach(follow)
    }

    private func finish(reason: String? = nil) {
        guard phase != .stopped else { return }
        phase = .stopped
        reader?.cancel()
        for id in pending.keys { settle(id, .failure(.noAnswer)) }
        if let reason { events?.yield(.ended(reason: reason)) }
        events?.finish()
        events = nil
    }

    private func transportClosed() {
        guard !transport.serverIsRunning else { return finish() }
        // Nobody reads them any more.
        try? held.hold(unread)
        finish(reason: AgentChatBackendReason.agentExited)
    }

    // MARK: What Codex sends

    private func receive(_ text: String) {
        guard phase != .stopped, let message = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? JSON else { return }
        if message["method"] is String {
            guard case .live = phase else { return early.append(message) }
            return handle(message)
        }
        guard let id = message["id"] as? Int else { return }
        if let error = message["error"] as? JSON {
            settle(id, .failure(.refused(error["message"] as? String ?? "Codex refused this.")))
        } else {
            settle(id, .success(message["result"] as? JSON ?? [:]))
        }
    }

    private func handle(_ message: JSON) {
        let before = decoder.currentTurnID
        emit(decoder.decode(message))
        decoder.takeSubagentsToFollow().forEach(follow)
        let now = decoder.currentTurnID
        if now != nil || before != nil { startingTurnID = nil }
        if before != nil, now != before { turnEnded() }
        if now != nil, now != before, !unremoved.isEmpty { Task { await self.readQueue() } }
        guard (message["params"] as? JSON)?["threadId"] as? String == threadID || message["method"] as? String == "skills/changed" else { return }
        switch message["method"] as? String {
        case "skills/changed": Task { await self.loadSkills() }
        case "thread/queue/changed": Task { await self.readQueue() }
        case "thread/reverted":
            // The devices hold what the user took back in the terminal, so they have to open the conversation again.
            finish()
            Task { await self.transport.close() }
        default: break
        }
    }

    private func emit(_ new: [ConversationEvent]) {
        for event in new {
            if case .record(let record) = event, case .message(let message) = record.body, message.delivery == .seen { wasRead(record.id) }
            events?.yield(event)
        }
    }

    private func wasRead(_ id: String) {
        forgetUnread(id)
        unremoved.remove(id)
        queue.removeAll { $0.message.id == id }
        try? held.forget(id)
    }

    private func isUnread(_ id: String) -> Bool { unread.contains { $0.id == id } }
    private func forgetUnread(_ id: String) { unread.removeAll { $0.id == id } }

    private func turnEnded() {
        let left = unread
        unread = []
        guard !left.isEmpty else { return }
        try? held.hold(left)
        showHeld(left)
    }

    /// Devices ignore a report that a message waits when they show it as sent, so it has to come as a new one.
    private func showHeld(_ messages: [ConversationUserMessage]) {
        for message in messages { emit([.removed(id: message.id), .record(message.record(.held(blocked: nil)))]) }
    }

    // MARK: Requests to Codex

    /// `onReply` runs in the order of everything that Codex sends.
    private func request(_ method: String, _ params: JSON, onReply: @escaping (Reply) -> Void) {
        guard phase != .stopped else { return onReply(.failure(.notSent)) }
        let id = nextRequestID
        nextRequestID += 1
        pending[id] = onReply
        let text = Self.encode(["id": id, "method": method, "params": params])
        deadlines[id] = Task { [patience] in
            guard (try? await Task.sleep(for: patience)) != nil else { return }
            settle(id, .failure(.noAnswer))
        }
        Task { do { try await transport.send(text) } catch { settle(id, .failure(.notSent)) } }
    }

    private func settle(_ id: Int, _ reply: Reply) {
        deadlines.removeValue(forKey: id)?.cancel()
        pending.removeValue(forKey: id)?(reply)
    }

    private func call(_ method: String, _ params: JSON) async throws -> JSON {
        try await withCheckedThrowingContinuation { continuation in
            request(method, params) { continuation.resume(with: $0.mapError { $0 as any Error }) }
        }
    }

    private func callThread(_ method: String, _ params: JSON = [:]) async throws -> JSON {
        try await call(method, params.merging(["threadId": threadID]) { old, _ in old })
    }

    private static func encode(_ object: JSON) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: object)) ?? Data(), as: UTF8.self)
    }

    private static func outcome(of error: any Error) -> ConversationOutcome {
        switch error {
        case Failure.refused(let reason): .refused(reason)
        case Failure.notSent: .refused(notConnected)
        case Failure.noAnswer: .uncertain
        case is CodexConversationAsk.Refusal: .refused((error as? CodexConversationAsk.Refusal)?.reason ?? "")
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
        case .edit(let id, let text): return await inOrder { await self.edit(id, text) }
        case .takeBack(let id): return await inOrder { await self.takeBack(id) }
        case .answer(let askID, let answerID, let decision, _, let note): return await answer(askID, answerID, decision, note: note)
        case .stop: return await stopTurn()
        case .forceStop:
            let outcome = await stopTurn()
            for terminal in ((try? await terminals(of: threadID)) ?? [:]).values { _ = try? await terminate(terminal.process, of: threadID) }
            return outcome
        case .stopTask(let id): return await stopTask(id)
        case .setModel(let model):
            var settings = ["model": model]
            settings["effort"] = decoder.effortToReplace(for: model)
            return await set(settings)
        case .setEffort(let effort): return await set(["effort": effort])
        case .setMode(let mode): return await setMode(mode)
        case .continueAfterLimit, .read, .runInChat, .openInTerminal, .unknown: return .refused("Codex can't do this in Chat.")
        }
    }

    /// Each message goes out after the one before it, also when Codex takes long.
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

    /// `stops` is how often the user had pressed Stop when they sent it.
    private func send(_ id: String, _ text: String, files: [AgentChatDocument], images: [Data], afterThisTurn: Bool, stops: Int) async -> ConversationOutcome {
        // Codex doesn't check whether it has a message already.
        if decoder.hasRead(id) || isUnread(id) || queue.contains(where: { $0.message.id == id }) { return .accepted }
        var message = held[id] ?? .init(id: id, text: text)
        let isHeld = held[id] != nil
        message.text = text
        if isHeld {
            do {
                guard try await removeFromQueue([id]).isEmpty else { return .refused(Self.notResponding) }
            } catch { return .refused(Self.notResponding) }
            if decoder.hasRead(id) { return .accepted }
        } else {
            if let problem = AgentChatDocument.validationError(files, images: images) { return .refused(problem) }
            do { (message.files, message.images) = try held.keep(files: files, images: images) } catch { return .refused(Self.notSaved) }
        }
        guard !message.isEmpty else { return .refused("There is nothing to send.") }
        if text.trimmingCharacters(in: .whitespacesAndNewlines) == "/" + CodexConversationProtocol.compactCommand, message.attachments.isEmpty {
            return await compact(id)
        }
        return await deliver(message, afterThisTurn: afterThisTurn, stops: stops)
    }

    /// Codex would stop its turn to do this.
    private func compact(_ id: String) async -> ConversationOutcome {
        guard decoder.currentTurnID == nil, startingTurnID == nil else { return .refused("Codex can only shorten the conversation when it isn't working.") }
        do { _ = try await callThread("thread/compact/start") } catch { return Self.outcome(of: error) }
        emit([.record(.init(id: id, actor: .user, at: Date(), body: .notice(.init(text: "/" + CodexConversationProtocol.compactCommand))))])
        return .accepted
    }

    private func deliver(_ message: ConversationUserMessage, afterThisTurn: Bool, stops: Int) async -> ConversationOutcome {
        guard stops == stopCount else { return await holdAfterStop(message) }
        guard let turnID = decoder.currentTurnID ?? startingTurnID else { return await startTurn(message) }
        guard !afterThisTurn else { return await enqueue(message, stops: stops) }
        unread.append(message)
        do {
            _ = try await callThread("turn/steer", ["expectedTurnId": turnID, "clientUserMessageId": message.id, "input": message.input(skills: skills)])
            return given(message, as: .sent)
        } catch Failure.refused {
            forgetUnread(message.id)
            guard stops == stopCount else { return await holdAfterStop(message) }
            // The turn ended, or it is one that takes no messages.
            return decoder.currentTurnID == nil ? await startTurn(message) : await enqueue(message, stops: stops)
        } catch Failure.notSent {
            forgetUnread(message.id)
            return .refused(Self.notConnected)
        } catch { return given(message, as: .uncertain) }
    }

    private func holdAfterStop(_ message: ConversationUserMessage) async -> ConversationOutcome {
        await hold([message]) ? .accepted : .refused(Self.notSaved)
    }

    private func startTurn(_ message: ConversationUserMessage) async -> ConversationOutcome {
        unread.append(message)
        do {
            let reply = try await callThread("turn/start", ["clientUserMessageId": message.id, "input": message.input(skills: skills)])
            // A fast turn can be over before this reply is here.
            if isUnread(message.id), decoder.currentTurnID == nil { startingTurnID = (reply["turn"] as? JSON)?["id"] as? String }
            return given(message, as: .sending)
        } catch Failure.noAnswer { return given(message, as: .uncertain) } catch {
            forgetUnread(message.id)
            return Self.outcome(of: error)
        }
    }

    /// Codex can have read it before it says that it took it.
    private func given(_ message: ConversationUserMessage, as delivery: ConversationMessage.Delivery) -> ConversationOutcome {
        let isRead = decoder.hasRead(message.id)
        // When its turn is over already, it is held.
        guard isRead || isUnread(message.id) else { return .accepted }
        // An uncertain one stays on disk, so that it isn't lost when Graftty starts again.
        if delivery != .uncertain { try? held.forget(message.id) }
        if !isRead { emit([.record(message.record(delivery, at: Date()))]) }
        return delivery == .uncertain && !isRead ? .uncertain : .accepted
    }

    private func enqueue(_ message: ConversationUserMessage, stops: Int) async -> ConversationOutcome {
        enqueuing = message.id
        defer { enqueuing = nil }
        do {
            try held.willQueue(message.id)
            let input = message.input(skills: skills)
            let reply = try await callThread("thread/queue/add", ["clientUserMessageId": message.id, "input": input])
            guard !decoder.hasRead(message.id) else { return .accepted }
            let entryID = (reply["queuedSubmission"] as? JSON)?["id"] as? String ?? ""
            if !queue.contains(where: { $0.message.id == message.id }) { queue.append(.init(entryID: entryID, message: message, input: input)) }
            guard stops == stopCount else {
                // The user pressed Stop in the meantime.
                enqueuing = nil
                _ = await hold([message])
                return .accepted
            }
            try held.forgetHeld(message.id)
            emit([.record(message.record(.queued, at: Date(), startsNextTurn: true))])
            return .accepted
        } catch Failure.noAnswer {
            if !decoder.hasRead(message.id) { emit([.record(message.record(.uncertain, at: Date(), startsNextTurn: true))]) }
            return decoder.hasRead(message.id) ? .accepted : .uncertain
        } catch {
            if held[message.id] == nil { try? held.forget(message.id) }
            return Self.outcome(of: error)
        }
    }

    private func edit(_ id: String, _ text: String) async -> ConversationOutcome {
        if var message = held[id] {
            message.text = text
            guard !message.isEmpty else { return .refused("There is nothing to send.") }
            do { try held.hold([message]) } catch { return .refused(Self.notSaved) }
            emit([.record(message.record(.held(blocked: nil)))])
            return .accepted
        }
        guard var entry = queue.first(where: { $0.message.id == id }) else { return refusalToChange(id) }
        entry.message.text = text
        guard !entry.message.isEmpty else { return .refused("There is nothing to send.") }
        do {
            _ = try await callThread("thread/queue/update", ["queuedSubmissionId": entry.entryID, "input": entry.message.input(skills: skills, keeping: entry.input)])
        } catch Failure.refused { return .refused(Self.isReading) } catch { return Self.outcome(of: error) }
        if let index = queue.firstIndex(where: { $0.message.id == id }) {
            queue[index] = entry
            emit([.record(entry.message.record(.queued, at: Date(), startsNextTurn: true))])
        }
        return .accepted
    }

    private func takeBack(_ id: String) async -> ConversationOutcome {
        guard held[id] != nil || queue.contains(where: { $0.message.id == id }) else { return refusalToChange(id) }
        do {
            guard try await removeFromQueue([id]).isEmpty else { return .refused(Self.notResponding) }
        } catch { return .refused(Self.notResponding) }
        guard !decoder.hasRead(id), held[id] != nil || !queue.contains(where: { $0.message.id == id }) else { return .refused(Self.isReading) }
        do { try held.forget(id) } catch { return .refused(Self.notSaved) }
        emit([.removed(id: id)])
        return .accepted
    }

    private func refusalToChange(_ id: String) -> ConversationOutcome {
        .refused(decoder.hasRead(id) || isUnread(id) ? Self.isReading : "This message is no longer there.")
    }

    // MARK: The queue of Codex

    private func entriesInQueue() async throws -> [Queued] {
        var entries: [Queued] = [], cursor: String?
        repeat {
            let page = try await callThread("thread/queue/list", cursor.map { ["cursor": $0] } ?? [:])
            entries += (page["data"] as? [JSON] ?? []).compactMap { entry in
                guard let entryID = entry["id"] as? String, let id = entry["clientUserMessageId"] as? String else { return nil }
                let input = entry["input"] as? [JSON] ?? []
                return .init(entryID: entryID, message: .init(id: id, input: input), input: input)
            }
            cursor = page["nextCursor"] as? String
        } while cursor != nil
        return entries
    }

    /// Returns the messages that Codex still may have.
    private func removeFromQueue(_ ids: Set<String>) async throws -> Set<String> {
        var left = Set<String>()
        for entry in try await entriesInQueue() where ids.contains(entry.message.id) {
            do {
                let isGone = try await callThread("thread/queue/delete", ["queuedSubmissionId": entry.entryID])["deleted"] as? Bool == true
                // Codex took it just now, and returns it as read.
                if !isGone, held[entry.message.id] == nil { left.insert(entry.message.id) }
            } catch { left.insert(entry.message.id) }
        }
        for id in ids.subtracting(left) {
            unremoved.remove(id)
            queue.removeAll { $0.message.id == id }
        }
        return left
    }

    private func readQueue() async {
        guard let entries = try? await entriesInQueue(), case .live = phase else { return }
        let waiting = entries.filter { !decoder.hasRead($0.message.id) }, ids = Set(waiting.map(\.message.id))
        let heldIDs = Set(held.held.map(\.id)).subtracting([enqueuing].compactMap { $0 })
        let before = queue
        queue = waiting.filter { !heldIDs.contains($0.message.id) }
        unremoved.formIntersection(ids)
        emit(queue.filter { entry in !before.contains { $0.message == entry.message } }
            .map { .record($0.message.record(.queued, at: Date(), startsNextTurn: true)) })
        for gone in before where !ids.contains(gone.message.id) && !decoder.hasRead(gone.message.id) { Task { await self.forgetIfUnread(gone) } }
        // A turn must not take what the user stopped.
        if !heldIDs.isDisjoint(with: ids) {
            unremoved.formUnion(heldIDs.intersection(ids))
            _ = try? await removeFromQueue(heldIDs.intersection(ids))
        }
    }

    /// Codex removes a message from its queue before it returns it as read, and can shorten the conversation in between.
    private func forgetIfUnread(_ gone: Queued) async {
        let id = gone.message.id
        var hasWaited = false
        while case .live = phase, !decoder.hasRead(id), held[id] == nil, !isUnread(id), !queue.contains(where: { $0.message.id == id }) {
            if decoder.turnWaitsForMessage {
                if held.isQueuedByGraftty(id) { return unread.append(gone.message) }
            } else if hasWaited {
                try? held.forget(id)
                return emit([.removed(id: id)])
            }
            try? await Task.sleep(for: .seconds(1))
            hasWaited = true
        }
    }

    /// What waited when Graftty last ran.
    private func showWaiting() async {
        for id in held.held.map(\.id) + held.queued where decoder.hasRead(id) { try? held.forget(id) }
        let waiting = held.held
        unremoved = Set(waiting.map(\.id))
        emit(waiting.map { .record($0.record(.held(blocked: nil))) })
        await readQueue()
    }

    // MARK: Stop

    private func stopTurn() async -> ConversationOutcome {
        stopCount += 1
        // First on disk, then out of the queue, and only then the turn ends: an idle Codex takes the next message by itself.
        let entries = (try? await entriesInQueue()) ?? queue
        let waiting = entries.map(\.message).filter { held.isQueuedByGraftty($0.id) && !decoder.hasRead($0.id) }
        let isSaved = await hold(waiting, unread: unread)
        guard let turnID = decoder.currentTurnID ?? startingTurnID else { return .accepted }
        do {
            _ = try await callThread("turn/interrupt", ["turnId": turnID])
        } catch Failure.refused(let reason) {
            // The turn ended by itself, and another one may have begun.
            guard let next = decoder.currentTurnID else { return .accepted }
            guard next != turnID else { return .refused(reason) }
            do { _ = try await callThread("turn/interrupt", ["turnId": next]) } catch { return .refused(Self.notResponding) }
        } catch { return .refused(Self.notResponding) }
        return isSaved ? .accepted : .refused("Codex stopped, but Graftty couldn't save the messages that wait. Codex sends them after the next turn.")
    }

    /// False when they couldn't be saved. Then Codex keeps them, because a message must not be lost.
    private func hold(_ messages: [ConversationUserMessage], unread: [ConversationUserMessage] = []) async -> Bool {
        do { try held.hold(messages + unread) } catch { return messages.isEmpty && unread.isEmpty }
        guard !messages.isEmpty else { return true }
        let ids = Set(messages.map(\.id))
        unremoved.formUnion(ids)
        queue.removeAll { ids.contains($0.message.id) }
        showHeld(messages)
        _ = try? await removeFromQueue(ids)
        return true
    }

    private func stopTask(_ id: String) async -> ConversationOutcome {
        switch decoder.work(id) {
        case .command(let itemID, let thread):
            do {
                guard let terminal = try await terminals(of: thread)[itemID] else {
                    emit(decoder.endLostCommands(except: decoder.backgroundCommands.subtracting([itemID])))
                    return .accepted
                }
                return try await terminate(terminal.process, of: thread) ? .accepted : .refused("Codex couldn't stop this.")
            } catch { return .refused(Self.notResponding) }
        case .subagent(let thread, let turnID?):
            do { _ = try await call("turn/interrupt", ["threadId": thread, "turnId": turnID]) } catch { return Self.outcome(of: error) }
            return .accepted
        case .subagent(_, nil): return .refused("This agent is not working.")
        case nil: return .refused("This no longer runs.")
        }
    }

    /// Each command that runs in the background, by item.
    private func terminals(of thread: String) async throws -> [String: Terminal] {
        let list = try await call("thread/backgroundTerminals/list", ["threadId": thread])["data"] as? [JSON] ?? []
        return list.reduce(into: [:]) { terminals, entry in
            guard let id = entry["itemId"] as? String, let process = entry["processId"] as? String else { return }
            terminals[id] = .init(process: process, command: entry["command"] as? String ?? "Command")
        }
    }

    private func terminate(_ process: String, of thread: String) async throws -> Bool {
        try await call("thread/backgroundTerminals/terminate", ["threadId": thread, "processId": process])["terminated"] as? Bool == true
    }

    // MARK: Answers and settings

    private func answer(_ askID: String, _ answerID: String, _ decision: AgentChatDecision, note: String?) async -> ConversationOutcome {
        guard let request = decoder.request(askID) else { return .refused("Codex no longer waits for this.") }
        let note = note.flatMap { $0.isEmpty ? nil : $0 }
        if note != nil, decision == .decline || decision == .cancel, request.threadID != threadID {
            return .refused("A note can't reach an agent that Codex started. Say no without it.")
        }
        let stops = stopCount
        do {
            let answer = try request.answer(decision, note: note)
            decoder.give(answer.summary, to: askID)
            do { try await transport.send(Self.encode(["id": request.requestID, "result": answer.result])) } catch {
                decoder.give(nil, to: askID)
                return .refused(Self.notConnected)
            }
            emit(decoder.answered(askID, summary: answer.summary))
        } catch { return Self.outcome(of: error) }
        // Codex has no place for words in a no, so they follow as a message.
        if let note, decision == .decline, request.ask.kind != .question {
            return await inOrder { await self.deliver(.init(id: answerID, text: note), afterThisTurn: false, stops: stops) }
        }
        return .accepted
    }

    private func set(_ settings: JSON) async -> ConversationOutcome {
        do { _ = try await callThread("thread/settings/update", settings) } catch { return Self.outcome(of: error) }
        return .accepted
    }

    private func setMode(_ mode: String) async -> ConversationOutcome {
        guard CodexConversationProtocol.modes.contains(where: { $0.id == mode }) else { return .refused("Codex doesn't offer this mode.") }
        guard let model = decoder.settings.model else { return .refused(Self.notResponding) }
        let isPlan = mode == CodexConversationProtocol.planMode
        let details: JSON = ["model": model, "reasoning_effort": decoder.settings.effort ?? NSNull(), "developer_instructions": NSNull()]
        // A Codex that never asks would refuse by itself what these modes need approval for. One that asks more often stays so.
        var settings: JSON = ["collaborationMode": ["mode": isPlan ? "plan" : "default", "settings": details] as JSON]
        if !isPlan {
            settings["permissions"] = mode
            if decoder.neverAsks { settings["approvalPolicy"] = "on-request" }
        }
        return await set(settings)
    }

    // MARK: Details

    public func detail(_ recordID: String, offset: Int) async -> Data? {
        if let text = decoder.text(of: recordID) { return Data(text.utf8.dropFirst(offset)) }
        // A long one is asked for in parts.
        if offset > 0, let lastDetail, lastDetail.id == recordID { return Data(lastDetail.content.dropFirst(offset)) }
        guard let place = decoder.place(ofItem: recordID),
              let list = try? await call("thread/items/read", ["threadId": place.threadID, "turnId": place.turnID, "itemIds": [recordID]])["data"] as? [JSON],
              let item = list.first?["item"] as? JSON else { return nil }
        let content = Data(decoder.detail(item).utf8)
        lastDetail = (recordID, content)
        return Data(content.dropFirst(offset))
    }
}
