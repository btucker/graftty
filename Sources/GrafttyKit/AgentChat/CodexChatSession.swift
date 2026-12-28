import Foundation
import GrafttyProtocol

/// A text-framed JSON-RPC connection to a Codex app-server.
protocol CodexChatTransport: Sendable {
    func send(_ text: String) async throws
    /// The socket can close independently of the server process.
    var serverIsRunning: Bool { get }
    func messages() -> AsyncThrowingStream<String, Error>
    func close() async
}

enum CodexChatTransportError: Error, Equatable {
    case closed
    case rpc(String)
}

/// Chat's connection to the app-server that a Codex tab's own terminal
/// interface already uses. It joins the running thread as a second client, so
/// both views observe the same turns and the same pending requests. It never
/// starts a thread or a provider process.
actor CodexChatSession: AgentChatBackend {
    private typealias Reply = Result<[String: Any], CodexChatTransportError>

    private let transport: any CodexChatTransport
    private let threadID: String
    private var feed: AgentChatBroadcaster
    private var pending: [Int: (Reply) -> Void] = [:]
    private var nextRequestID = 1
    private var reader: Task<Void, Never>?
    private var isLoaded = false
    /// Set once the connection is gone or the session was stopped.
    private var isStopped = false
    private var earlyItems: [AgentChatEvent] = []
    /// The provider's own ID for each request that Chat may still answer.
    private var answerable: [String: Any] = [:]
    private var submittingID: String?
    private var isAdmitting: Bool { submittingID != nil }
    private var activeTurnID: String?
    private var lastIdleSequence = 0
    // Older servers may omit the client ID from the user-message echo.
    private var pendingSteers: [(id: String, turnID: String, text: String, echoText: String)] = []
    private var receivedSkillList = false
    /// A restarted app-server can reuse a JSON-RPC ID for a different question.
    private var questionIDs: [String: String] = [:]
    private var skills: [CodexChatDecoder.Skill] = []

    init(binding: AgentChatBinding, transport: any CodexChatTransport) {
        self.transport = transport
        threadID = binding.conversationID
        feed = AgentChatBroadcaster(binding: binding)
    }

    var snapshot: AgentChatSnapshot { feed.snapshot }
    var canReuse: Bool { !feed.isEnded }
    private var stoppedResult: AgentChatSubmissionResult {
        .rejected(feed.snapshot.endedReason == nil ? .unavailable : .ended)
    }

    private var interruptedDelivery: (AgentChatBroadcaster.Delivery, [CodexChatDecoder.Skill])? {
        feed.interruptedDelivery(submittingID: submittingID).map { ($0, skills) }
    }

    // Only the candidate the host actually publishes may drain this queue.
    private var waitingForFirstViewer = false

    func prepareReconnect(from previous: CodexChatSession) async {
        guard let (delivery, knownSkills) = await previous.interruptedDelivery else { return }
        if !receivedSkillList { skills = knownSkills }
        waitingForFirstViewer = true
        feed.restore(delivery)
    }

    /// Joins the running thread and loads its history.
    func start() async throws {
        let stream = transport.messages()
        reader = Task { [weak self] in
            do {
                for try await text in stream { await self?.receive(text) }
            } catch {}
            await self?.transportClosed()
        }
        _ = try await call("initialize", [
            "clientInfo": ["name": "graftty-chat", "title": "Graftty", "version": "1"],
            "capabilities": ["experimentalApi": true],
        ])
        try await transport.send(Self.encode(["method": "initialized"]))
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            request("thread/resume", ["threadId": threadID]) { reply in
                switch reply {
                case .success(let result):
                    if self.install(history: result) {
                        continuation.resume()
                    } else {
                        // With no history loaded, later events would never be shown.
                        continuation.resume(throwing: CodexChatTransportError.rpc("thread/resume returned no thread"))
                    }
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            } onSendFailure: { continuation.resume(throwing: $0) }
        }
        refreshCommands()
    }

    static let agentExited = AgentChatBackendReason.agentExited
    static let conversationChanged = AgentChatBackendReason.conversationChanged

    /// Ends the session for every viewer before it returns. `reason` is shown
    /// unless the conversation had already ended.
    func stop(reason: String = CodexChatSession.agentExited) async {
        reader?.cancel()
        end(reason: reason)
        await transport.close()
    }

    static let snapshotItemLimit = AgentChatBroadcaster.snapshotItemLimit

    /// The current state and every later change, with no gap between them.
    func subscribe(features: AgentChatFeatures = []) -> (AgentChatSnapshot, AsyncStream<AgentChatUpdate>) {
        feed.subscribe(features: features) { [weak self] id in
            Task { await self?.removeSubscriber(id) }
        }
    }

    func subscribe(features: AgentChatFeatures, resume: AgentChatResumeCursor?) -> AgentChatFeed {
        if waitingForFirstViewer {
            waitingForFirstViewer = false
            scheduleDrain()
        }
        return feed.subscribe(features: features, resume: resume) { [weak self] id in
            Task { await self?.removeSubscriber(id) }
        }
    }

    func submit(_ submission: AgentChatSubmission, features: AgentChatFeatures) async -> AgentChatSubmissionResult {
        let id = submission.submissionID
        if let earlier = feed.rememberedResult(for: id) { return earlier }
        // A terminal selection can be the first interaction with this feed.
        // Give the initial list time to resolve the skill path without
        // delaying ordinary messages or blocking a disconnected session.
        if AgentChatWhy.requestID(in: submission.text) != nil, !receivedSkillList {
            for _ in 0..<60 {
                if receivedSkillList || feed.isEnded { break }
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return .rejected(.unavailable) }
            }
            guard receivedSkillList else { return .rejected(.unavailable) }
        }
        guard submittingID != id else { return .rejected(.busy) }
        guard !feed.isEnded else { return stoppedResult }
        let state = feed.snapshot.turnState
        if (submission.mode == .queue && (state != .idle || !feed.queuedMessages.isEmpty))
            || (submission.mode != nil && (isAdmitting || state == .waitingOnRequest
                || !feed.snapshot.requests.isEmpty)) {
            return enqueue(submission)
        }
        let result = await send(submission, promoting: false)
        if case .rejected = result {} else { feed.remember(result, for: id) }
        scheduleDrain()
        return result
    }

    func submit(submissionID: String, text: String) async -> AgentChatSubmissionResult {
        await submit(.init(binding: feed.snapshot.binding, submissionID: submissionID, text: text), features: [])
    }

    private func enqueue(_ submission: AgentChatSubmission) -> AgentChatSubmissionResult {
        guard !feed.isEnded else { return stoppedResult }
        feed.enqueue(submissionID: submission.submissionID, text: submission.text, stagedImagePaths: submission.stagedImagePaths)
        return .accepted
    }

    private func send(_ submission: AgentChatSubmission, promoting: Bool) async -> AgentChatSubmissionResult {
        guard !feed.isEnded else { return stoppedResult }
        guard !isAdmitting, feed.snapshot.requests.isEmpty else { return .rejected(.busy) }
        submittingID = submission.submissionID
        defer { submittingID = nil }

        let state = feed.snapshot.turnState
        if state == .active, submission.mode == .steer {
            guard let activeTurnID else {
                return promoting ? .rejected(.busy) : enqueue(submission)
            }
            let id = submission.submissionID
            let input = self.input(for: submission)
            pendingSteers.append((id, activeTurnID, submission.text, CodexChatDecoder.userMessageText(input)))
            feed.markSteered(id)
            let params: [String: Any] = [
                "threadId": threadID,
                "expectedTurnId": activeTurnID,
                "clientUserMessageId": id,
                "input": input,
            ]
            var wasSent = false
            do {
                _ = try await call("turn/steer", params) { wasSent = true }
                return .accepted
            } catch CodexChatTransportError.rpc {
                discardSteer(id)
                guard !feed.isEnded else { return stoppedResult }
                if feed.snapshot.turnState == .idle, feed.snapshot.requests.isEmpty {
                    return await startTurn(submission)
                }
                return promoting ? .rejected(.busy) : enqueue(submission)
            } catch {
                if wasSent { return .uncertain }
                discardSteer(id)
                return .rejected(.unavailable)
            }
        }
        guard state == .idle else { return .rejected(.busy) }
        return await startTurn(submission)
    }

    private func input(for submission: AgentChatSubmission) -> [[String: Any]] {
        let paths = submission.stagedImagePaths
        guard !paths.isEmpty else { return CodexChatDecoder.input(text: submission.text, skills: skills) }
        let references = AgentChatSubmission.imageReferences(paths)
        let caption: String
        if submission.text == references {
            caption = ""
        } else if submission.text.hasSuffix("\n\n" + references) {
            caption = String(submission.text.dropLast(references.count + 2))
        } else {
            // A viewer edited the queued text and removed the attachment references.
            return CodexChatDecoder.input(text: submission.text, skills: skills)
        }
        let text = caption.isEmpty ? [] : CodexChatDecoder.input(text: caption, skills: skills)
        return text + paths.map { ["type": "localImage", "path": $0] }
    }

    private func startTurn(_ submission: AgentChatSubmission) async -> AgentChatSubmissionResult {
        let startingSequence = feed.snapshot.sequence
        let params: [String: Any] = [
            "threadId": threadID,
            "clientUserMessageId": submission.submissionID,
            "input": input(for: submission),
        ]
        var wasSent = false
        do {
            let reply = try await call("turn/start", params) { wasSent = true }
            let id = (reply["turn"] as? [String: Any])?["id"] as? String
            // A fast turn can already have gone idle before its RPC reply arrives.
            if !feed.isEnded, lastIdleSequence <= startingSequence {
                if activeTurnID == nil { activeTurnID = id }
                if feed.snapshot.turnState == .idle { emit(.turnState(.active)) }
            }
            return .accepted
        } catch CodexChatTransportError.rpc {
            return .rejected(.unavailable)
        } catch {
            return wasSent ? .uncertain : .rejected(.unavailable)
        }
    }

    private func discardSteer(_ id: String) {
        pendingSteers.removeAll { $0.id == id }
        feed.unmarkSteered(id)
    }

    func cancelQueued(submissionID: String) async -> Bool {
        guard feed.cancelQueued(submissionID: submissionID) else { return false }
        scheduleDrain()
        return true
    }

    func editQueued(submissionID: String, text: String) async -> Bool {
        guard feed.editQueued(submissionID: submissionID, text: text) else { return false }
        scheduleDrain()
        return true
    }

    func promoteQueued(submissionID: String, features: AgentChatFeatures) async -> Bool {
        guard !isAdmitting, let message = feed.claimQueued(submissionID: submissionID) else { return false }
        let result = await deliverQueued(message, steer: true)
        return result == .accepted || result == .uncertain
    }

    func interrupt() async -> Bool {
        guard !feed.isEnded, feed.snapshot.turnState == .active, let activeTurnID else { return false }
        do {
            _ = try await call("turn/interrupt", ["threadId": threadID, "turnId": activeTurnID])
            return true
        } catch {
            return false
        }
    }

    private func scheduleDrain() {
        guard !waitingForFirstViewer, !isAdmitting, feed.canDrainQueue else { return }
        Task { [weak self] in await self?.drainQueue() }
    }

    private func drainQueue() async {
        guard !isAdmitting, let message = feed.claimQueued() else { return }
        _ = await deliverQueued(message, steer: false)
    }

    private func deliverQueued(_ message: AgentChatQueuedMessage, steer: Bool) async -> AgentChatSubmissionResult {
        var submission = AgentChatSubmission(
            binding: feed.snapshot.binding, submissionID: message.id, text: message.text,
            mode: steer ? .steer : nil
        )
        submission.stagedImagePaths = message.stagedImagePaths
        let result = await send(submission, promoting: steer)
        feed.releaseQueued(message.id, result: result)
        if result == .accepted || result == .uncertain || steer { scheduleDrain() }
        return result
    }

    /// Answers a request that is still pending. Returns false for one that the
    /// terminal, another viewer, or the provider already settled.
    func answer(requestID: String, decision: AgentChatDecision) async -> Bool {
        guard !feed.isEnded, let request = feed.snapshot.requests.first(where: { $0.id == requestID }),
              request.allows(decision), let providerID = answerable.removeValue(forKey: requestID) else { return false }
        let result: [String: Any]
        if case .answers(let answers) = decision {
            result = ["answers": answers.mapValues { ["answers": $0] }]
        } else if let approval = decision.approval {
            result = ["decision": approval]
        } else {
            return false
        }
        do {
            try await transport.send(Self.encode(["id": providerID, "result": result]))
            return true
        } catch {
            if !feed.isEnded, feed.snapshot.requests.contains(request) {
                answerable[requestID] = providerID
            }
            return false
        }
    }

    // MARK: Incoming messages

    private func receive(_ text: String) {
        guard let message = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else {
            return
        }
        let method = message["method"] as? String
        let params = message["params"] as? [String: Any] ?? [:]
        if let method, let id = message["id"] {
            receiveRequest(id: id, method: method, params: params)
        } else if let method {
            receiveNotification(method, params)
        } else if let id = message["id"] as? Int, let handler = pending.removeValue(forKey: id) {
            if let error = message["error"] as? [String: Any] {
                handler(.failure(.rpc(error["message"] as? String ?? "request failed")))
            } else {
                handler(.success(message["result"] as? [String: Any] ?? [:]))
            }
        }
    }

    private func receiveRequest(id: Any, method: String, params: [String: Any]) {
        guard let key = CodexChatDecoder.requestID(id),
              var request = CodexChatDecoder.request(id: key, method: method, params: params, threadID: threadID)
        else { return }
        // A shell script can ask about a command inside it while the script itself runs.
        if params["approvalId"] is String,
           feed.snapshot.items.last(where: { $0.id == request.itemID })?.text != request.summary {
            request.itemID = nil
        }
        guard questionIDs[key] == nil else { return }
        if let questions = request.questions {
            let occurrence = UUID().uuidString
            questionIDs[key] = occurrence
            answerable[occurrence] = id
            emit(.requestOpened(.init(id: occurrence, questions: questions)))
        } else {
            answerable[key] = request.canAnswerInChat ? id : nil
            emit(.requestOpened(request))
        }
    }

    private func receiveNotification(_ method: String, _ params: [String: Any]) {
        if method == "skills/changed" {
            refreshCommands()
            return
        }
        if isLoaded, params["threadId"] as? String == threadID {
            let id = (params["turn"] as? [String: Any])?["id"] as? String ?? params["turnId"] as? String
            switch method {
            case "turn/started":
                activeTurnID = id
                pendingSteers.removeAll { $0.turnID != id }
                emit(.turnState(.active))
            case "turn/completed":
                if activeTurnID == nil || id == nil || id == activeTurnID {
                    emit(.turnState(.idle))
                }
            default: break
            }
        }
        for event in CodexChatDecoder.events(notification: method, params: params, threadID: threadID) {
            if case .requestResolved(let id) = event {
                let occurrence = questionIDs.removeValue(forKey: id) ?? id
                answerable[occurrence] = nil
                emit(.requestResolved(id: occurrence))
                continue
            }
            guard isLoaded else {
                // History is newer than any state seen before it arrived.
                // Items are kept: the reducer merges them by ID.
                if case .item = event { earlyItems.append(event) }
                if case .textDelta = event { earlyItems.append(event) }
                continue
            }
            emit(event)
        }
    }

    /// False when the reply carries no conversation to show.
    private func install(history result: [String: Any]) -> Bool {
        guard let history = CodexChatDecoder.history(threadResult: result) else { return false }
        isLoaded = true
        activeTurnID = history.activeTurnID
        for item in history.items { feed.emit(.item(item)) }
        emit(.turnState(history.turnState))
        earlyItems.forEach(emit)
        earlyItems = []
        return true
    }

    private func refreshCommands() {
        request("skills/list", [:]) { reply in
            self.receivedSkillList = true
            guard case .success(let result) = reply else { return }
            self.skills = CodexChatDecoder.skills(skillsResult: result)
            self.emit(.commands(self.skills.map(\.command)))
        } onSendFailure: { _ in self.receivedSkillList = true }
    }

    private func transportClosed() {
        guard !isStopped else { return }
        // A dropped Chat socket leaves the terminal's own connection intact.
        // Finish only the feeds so viewers can re-resolve this tab (WEB-12.12).
        end(reason: transport.serverIsRunning ? nil : Self.agentExited)
    }

    /// Fails whatever waits on the server and ends every viewer's feed.
    private func end(reason: String?) {
        isStopped = true
        let handlers = pending.values
        pending = [:]
        handlers.forEach { $0(.failure(.closed)) }
        answerable = [:]
        questionIDs = [:]
        if let reason { feed.finish(reason: reason) }
        else { feed.disconnect() }
    }

    private func emit(_ event: AgentChatEvent) {
        if case .item(let item) = event, item.kind == .user {
            if let previous = feed.snapshot.items.last(where: { $0.id == item.id }) {
                if previous.isSteer == true {
                    feed.emit(.item(steerEcho(item, submissionID: previous.submissionID)))
                    return
                }
                // A repeat notification for an existing terminal row cannot be
                // the anonymous echo of a later submission with the same text.
                if item.submissionID == nil {
                    feed.emit(event)
                    return
                }
            }
            if let index = pendingSteers.firstIndex(where: {
                $0.id == item.submissionID || (item.submissionID == nil && $0.turnID == item.turnID
                    && ($0.text == item.text || $0.echoText == item.text))
            }) {
                let id = pendingSteers.remove(at: index).id
                feed.emit(.item(steerEcho(item, submissionID: id)))
                return
            }
        }
        feed.emit(event)
        switch event {
        case .turnState(.idle):
            lastIdleSequence = feed.snapshot.sequence
            activeTurnID = nil
            scheduleDrain()
        case .requestResolved: scheduleDrain()
        default: break
        }
    }

    private func steerEcho(_ item: AgentChatItem, submissionID: String?) -> AgentChatItem {
        AgentChatItem(id: item.id, turnID: item.turnID, kind: item.kind, text: item.text,
                      detail: item.detail, submissionID: submissionID, isComplete: item.isComplete, isSteer: true)
    }

    private func removeSubscriber(_ id: UUID) {
        feed.removeSubscriber(id)
    }

    // MARK: Requests

    private func call(
        _ method: String, _ params: [String: Any], onSent: @escaping () -> Void = {}
    ) async throws -> [String: Any] {
        try await withCheckedThrowingContinuation { continuation in
            request(method, params, onSent: onSent) { reply in
                continuation.resume(with: reply.mapError { $0 as Error })
            } onSendFailure: { continuation.resume(throwing: $0) }
        }
    }

    /// Sends a request. `onResult` runs on this actor in arrival order with
    /// the server's other messages, so it can install state before the next
    /// notification is handled.
    private func request(
        _ method: String, _ params: [String: Any], onSent: @escaping () -> Void = {},
        onResult: @escaping (Reply) -> Void, onSendFailure: @escaping (Error) -> Void
    ) {
        // Nothing would ever answer it.
        guard !isStopped else {
            onResult(.failure(.closed))
            return
        }
        let id = nextRequestID
        nextRequestID += 1
        pending[id] = onResult
        let text = Self.encode(["id": id, "method": method, "params": params])
        Task {
            do {
                try await transport.send(text)
                onSent()
            } catch {
                self.sendFailed(id: id, error: error, onSendFailure)
            }
        }
    }

    private func sendFailed(id: Int, error: Error, _ onSendFailure: (Error) -> Void) {
        guard pending.removeValue(forKey: id) != nil else { return }
        onSendFailure(error)
    }

    private static func encode(_ object: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
