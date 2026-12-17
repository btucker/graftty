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
    private var submissions: [String: AgentChatSubmissionResult] = [:]

    init(binding: AgentChatBinding, sessionToken: String = UUID().uuidString) {
        self.sessionToken = sessionToken
        transcript = AgentChatTranscript(snapshot: AgentChatSnapshot(binding: binding, sessionToken: sessionToken))
    }

    var snapshot: AgentChatSnapshot { transcript.snapshot }
    var isEnded: Bool { transcript.snapshot.endedReason != nil }

    /// Folds `event` into the transcript and sends it to every viewer that
    /// can decode it.
    mutating func emit(_ event: AgentChatEvent) {
        let update = AgentChatUpdate(sequence: transcript.snapshot.sequence + 1, event: event)
        transcript.apply(update)
        history.append(update)
        if history.count > Self.historyRingLimit {
            history.removeFirst(history.count - Self.historyRingLimit)
        }
        for subscriber in subscribers.values where Self.delivers(event, to: subscriber.features) {
            subscriber.continuation.yield(update)
        }
    }

    /// The current state and every later change, with no gap between them.
    /// `onTermination` runs when the viewer stops listening, so the owner can
    /// call `removeSubscriber`.
    mutating func subscribe(
        features: AgentChatFeatures,
        group: UUID? = nil,
        onTermination: (@Sendable (UUID) -> Void)? = nil
    ) -> (AgentChatSnapshot, AsyncStream<AgentChatUpdate>) {
        let stream = makeSubscriberStream(features: features, group: group, onTermination: onTermination)
        var snapshot = transcript.snapshot
        snapshot.sessionToken = group?.uuidString ?? sessionToken
        if features.contains(.requestsOnly) {
            snapshot.items = []
            snapshot.commands = []
            snapshot.terminalDraft = nil
        } else if snapshot.items.count > Self.snapshotItemLimit {
            snapshot.items.removeFirst(snapshot.items.count - Self.snapshotItemLimit)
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
        subscribers.values.forEach { $0.continuation.finish() }
        subscribers = [:]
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

    private static func delivers(_ event: AgentChatEvent, to features: AgentChatFeatures) -> Bool {
        if features.contains(.requestsOnly) {
            switch event {
            case .requestOpened, .requestResolved, .ended: return true
            default: return false
            }
        }
        if case .terminalDraft = event { return features.contains(.terminalDraft) }
        return true
    }
}
