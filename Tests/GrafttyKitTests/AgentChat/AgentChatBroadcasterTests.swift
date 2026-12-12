import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

@Suite("AgentChatBroadcaster")
struct AgentChatBroadcasterTests {
    private let binding = AgentChatBinding(agentID: "a", assignmentID: "A", conversationID: "c")

    private func item(_ n: Int) -> AgentChatItem {
        AgentChatItem(id: "i\(n)", turnID: nil, kind: .user, text: "m\(n)", isComplete: true)
    }

    @Test func subscribeTrimsToLimit() {
        var broadcaster = AgentChatBroadcaster(binding: binding)
        for n in 1...450 { broadcaster.emit(.item(item(n))) }
        let (snapshot, _) = broadcaster.subscribe(features: .terminalDraft)
        #expect(snapshot.items.count == 400)
        #expect(snapshot.items.first?.text == "m51")
    }

    @Test func whyIsAdvertisedOnlyForLiveSessionsAndCompatibleViewers() {
        var feed = AgentChatBroadcaster(binding: binding)
        let (modern, _) = feed.subscribe(features: .why)
        let (legacy, _) = feed.subscribe(features: [])
        #expect(modern.supportsWhy == true)
        #expect(legacy.supportsWhy == nil)
        feed.finish(reason: "done")
        let (ended, _) = feed.subscribe(features: .why)
        #expect(ended.supportsWhy == nil)
    }

    @Test func terminalDraftWithheldFromLegacySubscriber() async {
        var broadcaster = AgentChatBroadcaster(binding: binding)
        broadcaster.emit(.terminalDraft("typed"))
        let (legacySnapshot, legacy) = broadcaster.subscribe(features: [])
        let (modernSnapshot, modern) = broadcaster.subscribe(features: .terminalDraft)
        #expect(legacySnapshot.terminalDraft == nil)
        #expect(modernSnapshot.terminalDraft == "typed")

        broadcaster.emit(.terminalDraft("more"))
        broadcaster.emit(.item(item(1)))
        broadcaster.finish(reason: "done")

        var legacyEvents: [AgentChatEvent] = []
        for await update in legacy { legacyEvents.append(update.event) }
        var modernEvents: [AgentChatEvent] = []
        for await update in modern { modernEvents.append(update.event) }
        #expect(!legacyEvents.contains { if case .terminalDraft = $0 { true } else { false } })
        #expect(legacyEvents.contains(.item(item(1))))
        #expect(modernEvents.first == .terminalDraft("more"))
    }

    @Test("@spec AGENT-6.247: When a viewer without the midTurnSteering feature attaches to Agent Chat, the application shall omit queued messages from snapshots and skip queued-message update events.")
    func queueIsOnlyVisibleToNegotiatedViewers() async {
        var feed = AgentChatBroadcaster(binding: binding)
        feed.enqueue(submissionID: "q", text: "Follow up")
        let (legacy, legacyUpdates) = feed.subscribe(features: .terminalDraft)
        let (modern, modernUpdates) = feed.subscribe(features: .midTurnSteering)
        #expect(legacy.queuedMessages == nil)
        #expect(modern.queuedMessages?.map(\.text) == ["Follow up"])
        let edited = feed.editQueued(submissionID: "q", text: "Edited")
        #expect(edited)
        feed.finish(reason: "done")
        var legacyIterator = legacyUpdates.makeAsyncIterator()
        var modernIterator = modernUpdates.makeAsyncIterator()
        #expect(await legacyIterator.next()?.event == .ended(reason: "done"))
        if case .queuedMessages(let queue) = await modernIterator.next()?.event {
            #expect(queue.map(\.text) == ["Edited"])
        } else {
            Issue.record("Missing queue update")
        }
    }

    @Test func finishEndsEveryStream() async {
        var broadcaster = AgentChatBroadcaster(binding: binding)
        let (_, first) = broadcaster.subscribe(features: [])
        let (_, second) = broadcaster.subscribe(features: .terminalDraft)
        broadcaster.finish(reason: "The agent exited.")
        var endings: [String] = []
        for stream in [first, second] {
            for await update in stream {
                if case .ended(let reason) = update.event { endings.append(reason) }
            }
        }
        #expect(endings == ["The agent exited.", "The agent exited."])
        #expect(broadcaster.snapshot.endedReason == "The agent exited.")
    }

    @Test func deltaResumeFiltersQueuedEditsAndAdvancesBothViewers() {
        var feed = AgentChatBroadcaster(binding: binding)
        feed.enqueue(submissionID: "q", text: "Follow up")
        let (modern, _) = feed.subscribe(features: .midTurnSteering)
        let (legacy, _) = feed.subscribe(features: [])
        let edited = feed.editQueued(submissionID: "q", text: "Edited")
        #expect(edited)

        let viewers: [(AgentChatSnapshot, AgentChatFeatures)] = [(modern, .midTurnSteering), (legacy, [])]
        for (base, features) in viewers {
            let cursor = AgentChatResumeCursor(
                binding: binding, sinceSequence: base.sequence, sessionToken: base.sessionToken
            )
            guard case .resumed(_, let sequence, let missed, _, _) =
                feed.subscribe(features: features, resume: cursor) else {
                Issue.record("Expected to replay the queue edit")
                continue
            }
            let current = feed.subscribe(features: features).0
            var transcript = AgentChatTranscript(snapshot: base)
            for update in missed { transcript.apply(update) }
            transcript.advanceSequence(to: sequence)
            #expect(transcript.snapshot == current)
            #expect(missed.count == (features.contains(.midTurnSteering) ? 1 : 0))
        }
    }

    @Test func aViewerAttachingAfterTheEndGetsAFinishedStream() async {
        var broadcaster = AgentChatBroadcaster(binding: binding)
        broadcaster.finish(reason: "The agent exited.")
        let (snapshot, updates) = broadcaster.subscribe(features: [])
        #expect(snapshot.endedReason == "The agent exited.")
        // Bounded, so a regression fails instead of hanging the run.
        let finished = await withTaskGroup(of: Bool.self) { group in
            group.addTask { for await _ in updates {}; return true }
            group.addTask { try? await Task.sleep(for: .seconds(2)); return false }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        #expect(finished)
        #expect(!broadcaster.hasSubscribers)
    }
}
