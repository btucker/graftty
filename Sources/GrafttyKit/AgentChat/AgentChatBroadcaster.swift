import Foundation
import GrafttyProtocol

/// The part of a Chat session every provider shares: the transcript, the
/// viewers following it, and the submissions already answered. A backend
/// actor owns one and feeds it provider events in order.
struct AgentChatBroadcaster {
    /// The most rows a viewer receives when it attaches. Older rows stay in
    /// the agent's terminal scrollback.
    static let snapshotItemLimit = 400
    /// Bounded update ring buffer used to replay missed updates when a viewer
    /// reopens Chat with `sinceSequence` + `binding`.
    static let historyRingLimit = 512

    private struct Subscriber {
        let continuation: AsyncStream<AgentChatUpdate>.Continuation
        let features: AgentChatFeatures
        let group: UUID?
    }

    let sessionToken: String
    private var transcript: AgentChatTranscript
    private var history: [AgentChatUpdate] = []
    private var subscribers: [UUID: Subscriber] = [:]
    private var disconnected = false
    private(set) var queuedMessages: [AgentChatQueuedMessage] = []
    private var queuedInFlight: String?
    private var blockedHead: String?
    private var steeredSubmissionIDs: Set<String> = []
    private var submissions: [String: AgentChatSubmissionResult] = [:]

    init(binding: AgentChatBinding, sessionToken: String = UUID().uuidString) {
        self.sessionToken = sessionToken
        transcript = AgentChatTranscript(snapshot: AgentChatSnapshot(binding: binding, sessionToken: sessionToken))
    }

    var snapshot: AgentChatSnapshot { transcript.snapshot }
    var isEnded: Bool { disconnected || transcript.snapshot.endedReason != nil }

    /// Folds `event` into the transcript and sends it to every viewer that
    /// can decode it.
    mutating func emit(_ incoming: AgentChatEvent) {
        guard !isEnded else { return }
        var event = incoming
        if case .item(var item) = event, item.kind == .user,
           let id = item.submissionID, steeredSubmissionIDs.contains(id) {
            item.isSteer = true
            event = .item(item)
        }
        let update = AgentChatUpdate(sequence: transcript.snapshot.sequence + 1, event: event)
        transcript.apply(update)
        if case .ended = event {
            queuedMessages.removeAll()
            queuedInFlight = nil
            blockedHead = nil
            steeredSubmissionIDs.removeAll()
        }
        history.append(update)
        if history.count > Self.historyRingLimit {
            history.removeFirst(history.count - Self.historyRingLimit)
        }
        for subscriber in subscribers.values where Self.delivers(event, to: subscriber.features) {
            subscriber.continuation.yield(update)
        }
    }

    // A request card never needs drafts, queued messages or composer capabilities.
    private static func subscriptionFeatures(_ features: AgentChatFeatures) -> AgentChatFeatures {
        features.contains(.requestsOnly) ? .requestsOnly : features
    }

    /// The current state and every later change, with no gap between them.
    /// `onTermination` runs when the viewer stops listening, so the owner can
    /// call `removeSubscriber`.
    mutating func subscribe(
        features: AgentChatFeatures,
        group: UUID? = nil,
        onTermination: (@Sendable (UUID) -> Void)? = nil
    ) -> (AgentChatSnapshot, AsyncStream<AgentChatUpdate>) {
        let features = Self.subscriptionFeatures(features)
        let stream = makeSubscriberStream(features: features, group: group, onTermination: onTermination)
        var snapshot = transcript.snapshot
        snapshot.sessionToken = group?.uuidString ?? sessionToken
        snapshot.supportsDocuments = !isEnded && features.contains(.documents) ? true : nil
        snapshot.supportsWhy = !isEnded && features.contains(.why) ? true : nil
        snapshot.supportsImages = !isEnded && features.contains(.images) ? true : nil
        if features.contains(.requestsOnly) {
            snapshot.items = []
            snapshot.commands = []
        } else if snapshot.items.count > Self.snapshotItemLimit {
            // Keep the skill invocation when the cutoff falls inside its turn.
            // Otherwise a newly attached viewer would show the hidden commands.
            let start = snapshot.items.count - Self.snapshotItemLimit
            let items = snapshot.items
            if items[start].kind != .user,
               let index = items[..<start].lastIndex(where: { $0.kind == .user && !$0.isAutomatedSteer }),
               AgentChatWhy.requestID(in: items[index].text) != nil,
               items[(index + 1)...start].allSatisfy({ $0.turnID == nil || $0.turnID == (items[index].turnID ?? items[index].id) }) {
                snapshot.items = [items[index]] + items.suffix(Self.snapshotItemLimit - 1)
            } else {
                snapshot.items = Array(items.suffix(Self.snapshotItemLimit))
            }
        }
        if !isEnded, features.contains(.midTurnSteering) {
            snapshot.queuedMessages = queuedMessages
        } else {
            snapshot.queuedMessages = nil
        }
        if !features.contains(.terminalDraft) { snapshot.terminalDraft = nil }
        return (snapshot, stream)
    }

    /// Resumes from `resume` by replaying only missed updates from the bounded
    /// ring buffer when the binding, session token, and sequence window match;
    /// otherwise falls back to a full snapshot.
    mutating func subscribe(
        features: AgentChatFeatures,
        resume: AgentChatResumeCursor?,
        group: UUID? = nil,
        onTermination: (@Sendable (UUID) -> Void)? = nil
    ) -> AgentChatFeed {
        let token = group?.uuidString ?? sessionToken
        if let resume,
           resume.binding == transcript.snapshot.binding,
           resume.sessionToken == token,
           resume.sinceSequence >= 0,
           resume.sinceSequence <= transcript.snapshot.sequence {
            let currentSequence = transcript.snapshot.sequence
            let canReplay: Bool
            if resume.sinceSequence == currentSequence {
                canReplay = true
            } else if let oldest = history.first?.sequence, oldest <= resume.sinceSequence + 1 {
                canReplay = true
            } else {
                canReplay = false
            }
            if canReplay {
                let features = Self.subscriptionFeatures(features)
                let stream = makeSubscriberStream(features: features, group: group, onTermination: onTermination)
                let missed = history.filter {
                    $0.sequence > resume.sinceSequence && Self.delivers($0.event, to: features)
                }
                return .resumed(transcript.snapshot.binding, sequence: currentSequence, missed, stream, sessionToken: token)
            }
        }
        let (snapshot, stream) = subscribe(features: features, group: group, onTermination: onTermination)
        return .attached(snapshot, stream)
    }

    private mutating func makeSubscriberStream(
        features: AgentChatFeatures,
        group: UUID?,
        onTermination: (@Sendable (UUID) -> Void)?
    ) -> AsyncStream<AgentChatUpdate> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<AgentChatUpdate>.makeStream()
        if isEnded {
            // Nothing follows the end: a late viewer gets the final state alone.
            continuation.finish()
        } else {
            subscribers[id] = Subscriber(continuation: continuation, features: features, group: group)
            if let onTermination {
                continuation.onTermination = { _ in onTermination(id) }
            }
        }
        return stream
    }

    mutating func removeSubscriber(_ id: UUID) {
        subscribers[id] = nil
    }

    var hasSubscribers: Bool { !subscribers.isEmpty }

    /// Whether any viewer mirrors the terminal draft.
    var hasDraftSubscribers: Bool {
        subscribers.values.contains { $0.features.contains(.terminalDraft) }
    }

    /// Ends the conversation for every viewer. `reason` is shown unless the
    /// conversation had already ended.
    mutating func finish(reason: String) {
        if !isEnded { emit(.ended(reason: reason)) }
        disconnect()
    }

    /// Close the streams without inventing an end event. A viewer that
    /// races the disconnect also gets a finished stream and can retry.
    mutating func disconnect() {
        disconnected = true
        subscribers.values.forEach { $0.continuation.finish() }
        subscribers = [:]
    }

    /// The provider's thread history cannot restore host-only submissions.
    struct Delivery: Sendable {
        let queue: [AgentChatQueuedMessage]
        let uncertainQueuedID: String?
        let blockedHead: String?
        let results: [String: AgentChatSubmissionResult]
    }

    func interruptedDelivery(submittingID: String?) -> Delivery? {
        guard disconnected, snapshot.endedReason == nil else { return nil }
        var results = submissions
        if let id = queuedInFlight ?? submittingID { results[id] = .uncertain }
        return Delivery(queue: queuedMessages.filter { $0.id != queuedInFlight }, uncertainQueuedID: queuedInFlight,
                        blockedHead: blockedHead, results: results)
    }

    mutating func restore(_ delivery: Delivery) {
        submissions = delivery.results
        queuedMessages = delivery.queue
        blockedHead = delivery.blockedHead
        if !queuedMessages.isEmpty { emit(.queuedMessages(queuedMessages)) }
        if let id = delivery.uncertainQueuedID,
           !snapshot.items.contains(where: { $0.kind == .user && $0.submissionID == id }) {
            reportUncertainDelivery(id)
        }
    }

    /// Only the revoked group sees the terminal event. A new group gets its
    /// own resume token, so it cannot replay from this synthetic sequence.
    mutating func disconnect(group: UUID, reason: String) {
        let end = AgentChatUpdate(sequence: transcript.snapshot.sequence + 1, event: .ended(reason: reason))
        for (id, subscriber) in subscribers where subscriber.group == group {
            subscriber.continuation.yield(end)
            subscriber.continuation.finish()
            subscribers[id] = nil
        }
    }

    func rememberedResult(for submissionID: String) -> AgentChatSubmissionResult? {
        submissions[submissionID]
    }

    mutating func remember(_ result: AgentChatSubmissionResult, for submissionID: String) {
        submissions[submissionID] = result
    }

    mutating func markSteered(_ submissionID: String) {
        steeredSubmissionIDs.insert(submissionID)
    }

    mutating func unmarkSteered(_ submissionID: String) {
        steeredSubmissionIDs.remove(submissionID)
    }

    mutating func enqueue(submissionID: String, text: String, stagedImagePaths: [String] = []) {
        guard !isEnded, rememberedResult(for: submissionID) == nil else { return }
        remember(.accepted, for: submissionID)
        var message = AgentChatQueuedMessage(submissionID: submissionID, text: text, createdAt: Date())
        message.stagedImagePaths = stagedImagePaths
        queuedMessages.append(message)
        emit(.queuedMessages(queuedMessages))
    }

    /// For an agent that keeps the queue itself.
    mutating func setQueuedMessages(_ messages: [AgentChatQueuedMessage]) {
        guard !isEnded, messages != queuedMessages else { return }
        queuedMessages = messages
        emit(.queuedMessages(messages))
    }

    mutating func cancelQueued(submissionID: String) -> Bool {
        guard !isEnded, queuedInFlight != submissionID,
              let index = queuedMessages.firstIndex(where: { $0.id == submissionID }) else { return false }
        queuedMessages.remove(at: index)
        if blockedHead == submissionID { blockedHead = nil }
        emit(.queuedMessages(queuedMessages))
        return true
    }

    mutating func editQueued(submissionID: String, text: String) -> Bool {
        guard !isEnded, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              queuedInFlight != submissionID,
              let index = queuedMessages.firstIndex(where: { $0.id == submissionID }) else { return false }
        queuedMessages[index].text = text
        if blockedHead == submissionID { blockedHead = nil }
        emit(.queuedMessages(queuedMessages))
        return true
    }

    var canDrainQueue: Bool {
        guard !isEnded, queuedInFlight == nil, let head = queuedMessages.first else { return false }
        return snapshot.turnState == .idle && snapshot.requests.isEmpty && head.id != blockedHead
    }

    /// Keep a claimed item in place until the provider answers. A competing
    /// viewer cannot edit or cancel a message while it is being delivered.
    mutating func claimQueued(submissionID: String? = nil) -> AgentChatQueuedMessage? {
        guard !isEnded, queuedInFlight == nil else { return nil }
        let message: AgentChatQueuedMessage?
        if let submissionID {
            message = queuedMessages.first { $0.id == submissionID }
        } else {
            guard canDrainQueue else { return nil }
            message = queuedMessages.first
        }
        queuedInFlight = message?.id
        return message
    }

    mutating func releaseQueued(_ id: String, result: AgentChatSubmissionResult) {
        // Keep the claim on a disconnected feed. A late RPC completion must
        // not turn an uncertain send back into a waiting message.
        guard !isEnded, queuedInFlight == id else { return }
        queuedInFlight = nil
        switch result {
        case .accepted, .uncertain:
            _ = cancelQueued(submissionID: id)
            if result == .uncertain { reportUncertainDelivery(id) }
        case .rejected(let reason):
            // A busy provider can retry once it settles. A draft conflict or
            // other refusal stays at the head until a viewer edits or removes it.
            if reason != .busy, queuedMessages.first?.id == id { blockedHead = id }
        }
    }

    private mutating func reportUncertainDelivery(_ id: String) {
        emit(.item(.init(id: "queued-delivery-" + id, turnID: nil, kind: .notice,
            text: "The agent may have received a queued message.", isComplete: true)))
    }

    private static func delivers(_ event: AgentChatEvent, to features: AgentChatFeatures) -> Bool {
        if features.contains(.requestsOnly) {
            switch event {
            case .requestOpened, .requestResolved, .turnState, .ended: return true
            default: return false
            }
        }
        if case .terminalDraft = event { return features.contains(.terminalDraft) }
        if case .queuedMessages = event { return features.contains(.midTurnSteering) }
        return true
    }
}
