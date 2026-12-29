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

    @Test func trimmingInsideWhyPreservesTheTurnMarker() {
        var feed = AgentChatBroadcaster(binding: binding)
        // The agent can start other work just before it takes the request, which then joins that turn.
        let marker = AgentChatItem(id: "why", turnID: nil, kind: .user, text: AgentChatWhy.invocation(UUID()), isComplete: true, isSteer: true)
        feed.emit(.item(marker))
        // A background task that reports during the turn does not end it.
        feed.emit(.item(.init(id: "task", turnID: nil, kind: .user, text: "<task-notification>\n<summary>Done</summary>\n</task-notification>",
                              isComplete: true, isSteer: true)))
        for n in 0...AgentChatBroadcaster.snapshotItemLimit {
            feed.emit(.item(.init(id: "tool-\(n)", turnID: nil, kind: .tool, text: "step", isComplete: true)))
        }
        let (snapshot, _) = feed.subscribe(features: .why)
        #expect(snapshot.items.count == AgentChatBroadcaster.snapshotItemLimit)
        #expect(snapshot.items.first?.id == marker.id)
        #expect(snapshot.items.last?.id == "tool-400")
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

    @Test("@spec AGENT-6.258: While a Needs Attention card follows provider requests, the host shall send request changes, turn state changes and the end of the session without sending transcript rows or terminal drafts.")
    func requestsOnly() async {
        var broadcaster = AgentChatBroadcaster(binding: binding)
        broadcaster.emit(.item(item(1)))
        broadcaster.emit(.terminalDraft("unfinished"))
        let request = AgentChatPendingRequest(id: "r", questions: [.init(id: "q", text: "When?")])
        broadcaster.emit(.requestOpened(request))
        let (snapshot, updates) = broadcaster.subscribe(features: .init(names: ["requestsOnly"]))
        #expect(snapshot.items.isEmpty)
        #expect(snapshot.terminalDraft == nil)
        #expect(snapshot.requests == [request])
        broadcaster.emit(.item(item(2)))
        broadcaster.emit(.requestResolved(id: "r"))
        broadcaster.emit(.turnState(.active))
        broadcaster.finish(reason: "done")
        var events: [AgentChatEvent] = []
        for await update in updates { events.append(update.event) }
        #expect(events == [.requestResolved(id: "r"), .turnState(.active), .ended(reason: "done")])
    }

    @Test func requestsOnlyTakesPrecedenceOverConversationFeatures() {
        var broadcaster = AgentChatBroadcaster(binding: binding)
        broadcaster.emit(.item(item(1)))
        broadcaster.enqueue(submissionID: "next", text: "Later")
        let (chat, _) = broadcaster.subscribe(features: .fullChat)
        #expect(chat.items == [item(1)])
        #expect(chat.queuedMessages?.map(\.id) == ["next"])
        let (card, _) = broadcaster.subscribe(features: [.fullChat, .requestsOnly])
        #expect(card.items.isEmpty)
        #expect(card.queuedMessages == nil)
    }

    @Test func pairedRequestCardKeepsItsFiltersAndRevocationOnResume() async {
        var feed = AgentChatBroadcaster(binding: binding)
        let group = UUID()
        let features: AgentChatFeatures = [.fullChat, .requestsOnly]
        let (card, initial) = feed.subscribe(features: features, group: group)
        #expect(card.sessionToken == group.uuidString)
        #expect(card.supportsWhy == nil)
        #expect(card.supportsImages == nil)
        #expect(card.supportsDocuments == nil)
        feed.emit(.terminalDraft("private draft"))
        feed.enqueue(submissionID: "q", text: "Follow up")
        let cursor = AgentChatResumeCursor(binding: binding, sinceSequence: card.sequence, sessionToken: card.sessionToken)
        guard case .resumed(_, _, let missed, let resumed, let token) =
            feed.subscribe(features: features, resume: cursor, group: group) else {
            Issue.record("Expected the paired card to resume")
            return
        }
        #expect(token == card.sessionToken)
        #expect(missed.isEmpty)
        #expect(!feed.hasDraftSubscribers)
        feed.disconnect(group: group, reason: "Sharing disabled")
        feed.finish(reason: "Session ended")
        for stream in [initial, resumed] {
            var events: [AgentChatEvent] = []
            for await update in stream { events.append(update.event) }
            #expect(events == [.ended(reason: "Sharing disabled")])
        }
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

    @Test("@spec AGENT-6.281: When a viewer without the midTurnSteering feature attaches to Agent Chat, the application shall omit queued messages from snapshots and skip queued-message update events.")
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

    @Test func reconnectNeverReplaysAnInFlightQueueEntry() throws {
        var feed = AgentChatBroadcaster(binding: binding)
        feed.enqueue(submissionID: "sending", text: "Sending")
        feed.enqueue(submissionID: "waiting", text: "Waiting", stagedImagePaths: ["image.png"])
        let claimed = feed.claimQueued(submissionID: "sending")
        #expect(claimed?.id == "sending")
        feed.disconnect()
        // The pending RPC unwinds before the viewer reconnects.
        feed.releaseQueued("sending", result: .uncertain)
        let delivery = try #require(feed.interruptedDelivery(submittingID: nil))
        #expect(delivery.results["sending"] == .uncertain)
        #expect(delivery.queue.map(\.id) == ["waiting"])
        #expect(delivery.queue.first?.stagedImagePaths == ["image.png"])

        var resumed = AgentChatBroadcaster(binding: binding)
        resumed.restore(delivery)
        #expect(resumed.snapshot.items.map(\.kind) == [.notice])
        var confirmed = AgentChatBroadcaster(binding: binding)
        confirmed.emit(.item(.init(id: "echo", turnID: "turn", kind: .user, text: "Sending",
                                   submissionID: "sending", isComplete: true)))
        confirmed.restore(delivery)
        #expect(confirmed.snapshot.items.map(\.kind) == [.user])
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
