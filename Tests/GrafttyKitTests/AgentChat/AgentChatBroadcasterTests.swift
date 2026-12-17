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

    @Test("@spec AGENT-6.258: While a Needs Attention card follows provider requests, the host shall send request changes and the end of the session without sending transcript rows or terminal drafts.")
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
        broadcaster.finish(reason: "done")
        var events: [AgentChatEvent] = []
        for await update in updates { events.append(update.event) }
        #expect(events == [.requestResolved(id: "r"), .ended(reason: "done")])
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
