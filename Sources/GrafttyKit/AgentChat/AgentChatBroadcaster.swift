import Foundation
import GrafttyProtocol

/// The part of a Chat session every provider shares: the transcript, the
/// viewers following it, and the submissions already answered. A backend
/// actor owns one and feeds it provider events in order.
struct AgentChatBroadcaster {
    /// The most rows a viewer receives when it attaches. Older rows stay in
    /// the agent's terminal scrollback.
    static let snapshotItemLimit = 400

    private struct Subscriber {
        let continuation: AsyncStream<AgentChatUpdate>.Continuation
        let features: AgentChatFeatures
    }

    private var transcript: AgentChatTranscript
    private var subscribers: [UUID: Subscriber] = [:]
    private var submissions: [String: AgentChatSubmissionResult] = [:]

    init(binding: AgentChatBinding) {
        transcript = AgentChatTranscript(snapshot: AgentChatSnapshot(binding: binding))
    }

    var snapshot: AgentChatSnapshot { transcript.snapshot }
    var isEnded: Bool { transcript.snapshot.endedReason != nil }

    /// Folds `event` into the transcript and sends it to every viewer that
    /// can decode it.
    mutating func emit(_ event: AgentChatEvent) {
        let update = AgentChatUpdate(sequence: transcript.snapshot.sequence + 1, event: event)
        transcript.apply(update)
        for subscriber in subscribers.values where Self.delivers(event, to: subscriber.features) {
            subscriber.continuation.yield(update)
        }
    }

    /// The current state and every later change, with no gap between them.
    /// `onTermination` runs when the viewer stops listening, so the owner can
    /// call `removeSubscriber`.
    mutating func subscribe(
        features: AgentChatFeatures,
        onTermination: (@Sendable (UUID) -> Void)? = nil
    ) -> (AgentChatSnapshot, AsyncStream<AgentChatUpdate>) {
        let id = UUID()
        let (stream, continuation) = AsyncStream<AgentChatUpdate>.makeStream()
        if isEnded {
            // Nothing follows the end: a late viewer gets the final state alone.
            continuation.finish()
        } else {
            subscribers[id] = Subscriber(continuation: continuation, features: features)
            if let onTermination {
                continuation.onTermination = { _ in onTermination(id) }
            }
        }
        var snapshot = transcript.snapshot
        if snapshot.items.count > Self.snapshotItemLimit {
            snapshot.items.removeFirst(snapshot.items.count - Self.snapshotItemLimit)
        }
        if !features.contains(.terminalDraft) { snapshot.terminalDraft = nil }
        return (snapshot, stream)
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

    func rememberedResult(for submissionID: String) -> AgentChatSubmissionResult? {
        submissions[submissionID]
    }

    mutating func remember(_ result: AgentChatSubmissionResult, for submissionID: String) {
        submissions[submissionID] = result
    }

    private static func delivers(_ event: AgentChatEvent, to features: AgentChatFeatures) -> Bool {
        if case .terminalDraft = event { return features.contains(.terminalDraft) }
        return true
    }
}
