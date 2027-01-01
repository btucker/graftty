#if os(macOS)
import Foundation
import GrafttyProtocol
import Testing
import os
@testable import GrafttyKit

private let start = Date(timeIntervalSince1970: 1_760_000_000)

/// Runs and their events, as a provider would report them.
private final class FakeRuns: @unchecked Sendable {
    private struct State {
        var runs: [CloudAgentSession] = []
        var events: [String: [[String: Any]]] = [:]
        var failing: Set<String> = []
        var sent: [(type: String, run: String)] = []
        var reads: [String] = []
    }
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    var sent: [(type: String, run: String)] { state.withLockUnchecked { $0.sent } }
    var reads: [String] { state.withLockUnchecked { $0.reads } }
    func clearReads() { state.withLockUnchecked { $0.reads = [] } }
    func fail(_ run: String, _ fails: Bool = true) {
        state.withLockUnchecked { if fails { $0.failing.insert(run) } else { $0.failing.remove(run) } }
    }

    /// Adds a run newer than the ones before it.
    func add(_ id: String, _ events: [[String: Any]]) {
        state.withLockUnchecked {
            $0.runs.insert(.fixture(id, created: start.addingTimeInterval(Double($0.runs.count) * 3600), deployment: "depl_1"), at: 0)
            $0.events[id] = events
        }
    }
    func remove(_ id: String) { state.withLockUnchecked { $0.runs.removeAll { $0.id == id } } }
    func append(_ events: [[String: Any]], to run: String) { state.withLockUnchecked { $0.events[run, default: []] += events } }

    var timeline: CloudAgentTimeline {
        CloudAgentTimeline(
            runs: { self.state.withLockUnchecked { $0.runs } },
            firstRun: { start },
            read: { run, after in
                try self.state.withLockUnchecked { state in
                    state.reads.append(run)
                    if state.failing.contains(run) { throw ProviderError("Offline") }
                    let events = state.events[run] ?? []
                    guard let after, let index = events.firstIndex(where: { $0["id"] as? String == after }) else { return events }
                    return Array(events[(index + 1)...])
                }
            },
            send: { event, run in self.state.withLockUnchecked { $0.sent.append((event["type"] as? String ?? "", run)) } })
    }
}

@Suite(.timeLimit(.minutes(1)))
struct CloudAgentTimelineTests {
    private let item = CloudSession(connectionID: UUID(), sessionID: "depl_1", path: "/demo", name: "Nightly")

    private func said(_ id: String, _ text: String) -> [String: Any] {
        ["id": id, "type": "agent.message", "content": [["type": "text", "text": text]]]
    }
    private func idle(_ id: String) -> [String: Any] { ["id": id, "type": "session.status_idle", "stop_reason": ["type": "end_turn"]] }
    private func ask(_ id: String) -> [String: Any] {
        ["id": id, "type": "agent.tool_use", "name": "edit", "evaluated_permission": "ask"]
    }
    private func ids(_ events: [[String: Any]]) -> [String] { events.compactMap { $0["id"] as? String } }

    private func chat(_ timeline: CloudAgentTimeline) -> CloudChat {
        CloudChat(session: item, aws: false, read: { _ in try await timeline.events() }, send: { try await timeline.send($0) })
    }
    private func snapshot(_ chat: CloudChat) async throws -> AgentChatSnapshot {
        guard case .attached(let snapshot, _) = await chat.connection.open() else { throw ProviderError("Not attached") }
        return snapshot
    }

    @Test("@spec CLOUD-1.29: When opening a schedule's chat, the Mac shall show its runs as one conversation, oldest first, with a divider at each run.")
    func joinsRuns() async throws {
        let runs = FakeRuns()
        runs.add("sesn_a", [said("a1", "First"), idle("a2")])
        runs.add("sesn_b", [said("b1", "Second"), idle("b2")])
        #expect(ids(try await runs.timeline.events()) == ["run-sesn_a", "a1", "a2", "run-sesn_b", "b1", "b2"])
        let chat = chat(runs.timeline)
        let snapshot = try await snapshot(chat)
        #expect(snapshot.items.map(\.kind) == [.notice, .agent, .notice, .agent])
        #expect(snapshot.items.first?.text == "Run started " + start.formatted(date: .abbreviated, time: .shortened))
        #expect(snapshot.turnState == .idle && snapshot.endedReason == nil)
        await chat.stop()
    }

    @Test("@spec CLOUD-1.30: When a new run starts while its chat is open, the conversation shall continue with that run.")
    func continuesWithTheNextRun() async throws {
        let runs = FakeRuns(), timeline: CloudAgentTimeline
        runs.add("sesn_a", [said("a1", "First")])
        timeline = runs.timeline
        var log = CloudHistory()
        for event in try await timeline.events() { _ = log.apply(event) }
        runs.append([["id": "a2", "type": "session.status_terminated"]], to: "sesn_a")
        runs.add("sesn_b", [["id": "b1", "type": "session.status_running"]])
        let next = try await timeline.events()
        #expect(ids(next) == ["a2", "run-sesn_b", "b1"])
        let updates = next.flatMap { log.apply($0) }
        #expect(!updates.contains { if case .ended = $0 { true } else { false } })
        #expect(!log.ended && log.running)
        // The finished run is not read again.
        runs.clearReads()
        #expect(try await timeline.events().isEmpty)
        #expect(runs.reads == ["sesn_b"])
    }

    @Test("@spec CLOUD-1.31: When the user answers an approval, the Mac shall send the answer to the run that asked.")
    func answersTheRunThatAsked() async throws {
        let runs = FakeRuns()
        runs.add("sesn_a", [ask("a1"), ["id": "a2", "type": "session.status_idle",
                                        "stop_reason": ["type": "requires_action", "event_ids": ["a1"]]]])
        runs.add("sesn_b", [said("b1", "Done"), idle("b2")])
        let chat = chat(runs.timeline)
        // The newer run going idle leaves the older one's request open.
        #expect(try await snapshot(chat).requests.map(\.id) == ["a1"])
        #expect(await chat.connection.answer(item.binding, "a1", .accept))
        #expect(runs.sent.map(\.run) == ["sesn_a"] && runs.sent.first?.type == "user.tool_confirmation")
        await chat.stop()
    }

    @Test("@spec CLOUD-1.32: When the user messages a schedule, the Mac shall send it to the newest run and never start a run.")
    func messagesTheNewestRun() async throws {
        let runs = FakeRuns()
        runs.add("sesn_a", [idle("a1")])
        runs.add("sesn_b", [idle("b1")])
        let chat = chat(runs.timeline)
        _ = try await snapshot(chat)
        #expect(await chat.submit(.init(binding: item.binding, submissionID: "1", text: "Continue")) == .accepted)
        #expect(runs.sent.map(\.run) == ["sesn_b"] && runs.sent.first?.type == "user.message")
        await chat.stop()
    }

    @Test("@spec CLOUD-1.33: If a schedule has not run yet, then its chat shall say when it first runs and refuse messages.")
    func beforeTheFirstRun() async throws {
        let runs = FakeRuns(), chat = chat(runs.timeline)
        let snapshot = try await snapshot(chat)
        #expect(snapshot.items.map(\.text) == ["This schedule first runs " + start.formatted(date: .abbreviated, time: .shortened) + "."])
        #expect(await chat.submit(.init(binding: item.binding, submissionID: "1", text: "Hi")) == .rejected(.unavailable))
        #expect(runs.sent.isEmpty)
        await chat.stop()
    }

    @Test func anUnreadableOldRunLeavesTheOthersReadable() async throws {
        let runs = FakeRuns()
        runs.add("sesn_a", [said("a1", "First")])
        runs.add("sesn_b", [said("b1", "Second")])
        runs.fail("sesn_a")
        #expect(ids(try await runs.timeline.events()) == ["run-sesn_a", "unread-sesn_a", "run-sesn_b", "b1"])
    }

    @Test("@spec CLOUD-1.45: If an older run of a schedule cannot be loaded, then its chat shall show the other runs and try that run again.")
    func anUnreadableOldRunIsTriedAgain() async throws {
        let runs = FakeRuns()
        runs.add("sesn_a", [ask("a1")])
        runs.add("sesn_b", [said("b1", "Second")])
        runs.fail("sesn_a")
        let timeline = runs.timeline
        _ = try await timeline.events()
        #expect(try await timeline.events().isEmpty)
        runs.fail("sesn_a", false)
        // Its approval would otherwise never reach the chat.
        #expect(ids(try await timeline.events()) == ["a1"])
        try await timeline.send(["type": "user.tool_confirmation", "tool_use_id": "a1"])
        #expect(runs.sent.map(\.run) == ["sesn_a"])
        // A deleted run is not tried forever.
        runs.fail("sesn_a")
        runs.add("sesn_c", [])
        runs.remove("sesn_a")
        #expect(ids(try await timeline.events()) == ["gone-sesn_a", "run-sesn_c"])
        runs.clearReads()
        #expect(try await timeline.events().isEmpty)
        #expect(runs.reads == ["sesn_c"])
    }

    @Test("@spec CLOUD-1.46: If the newest run of a schedule is deleted, then its chat shall stay open and message the newest remaining run.")
    func deletingTheNewestRunKeepsTheChat() async throws {
        let runs = FakeRuns(), timeline = runs.timeline
        runs.add("sesn_a", [idle("a1")])
        runs.add("sesn_b", [ask("b1"), ["id": "b2", "type": "session.status_idle",
                                        "stop_reason": ["type": "requires_action", "event_ids": ["b1"]]]])
        var log = CloudHistory()
        for event in try await timeline.events() { _ = log.apply(event) }
        #expect(log.pending == ["b1"])
        runs.fail("sesn_b")
        runs.remove("sesn_b")
        runs.append([["id": "a2", "type": "session.status_running"]], to: "sesn_a")
        for event in try await timeline.events() { _ = log.apply(event) }
        // Nobody can answer the deleted run, and the remaining one's status is the conversation's again.
        #expect(log.pending.isEmpty && log.running)
        try await timeline.send(["type": "user.message"])
        #expect(runs.sent.map(\.run) == ["sesn_a"])
        // Without any run left there is nothing to read or message.
        runs.fail("sesn_a")
        runs.remove("sesn_a")
        #expect(ids(try await timeline.events()) == ["gone-sesn_a"])
        #expect(try await timeline.events().isEmpty)
        await #expect(throws: (any Error).self) { try await timeline.send(["type": "user.message"]) }
    }

    @Test func eventsReadAsTheViewerLeavesAreNotLost() async throws {
        // A timeline hands over each event once, so a poll that was cancelled meanwhile must keep them.
        let reads = OSAllocatedUnfairLock(initialState: 0), handedOver = OSAllocatedUnfairLock(initialState: false)
        let chat = CloudChat(session: item, aws: false, read: { _ in
            switch reads.withLock({ $0 += 1; return $0 }) {
            case 1: return [["id": "a1", "type": "session.status_running"]]
            case 2:
                while !Task.isCancelled { await Task.yield() }
                handedOver.withLock { $0 = true }
                return [["id": "a2", "type": "agent.message", "content": [["type": "text", "text": "Done"]]]]
            default: return []
            }
        }, send: { _ in })
        var feed: AgentChatFeed? = await chat.connection.open()
        guard case .attached = feed else { throw ProviderError("Not attached") }
        while reads.withLock({ $0 }) < 2 { try await Task.sleep(for: .milliseconds(20)) }
        feed = nil
        while !handedOver.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(20)) }
        // The new viewer can open before the chat has taken in the events, and gets them a moment later.
        while try await snapshot(chat).items.map(\.text) != ["Done"] { try await Task.sleep(for: .milliseconds(20)) }
        await chat.stop()
    }

    @Test func aNewRunRestartsTheReplyDeadline() {
        var log = CloudHistory()
        let key = CloudAgentTimeline.runKey
        _ = log.apply(["id": "run-a", "type": CloudAgentTimeline.runStarted, key: "a", "created_at": "2026-01-01T00:00:00Z"])
        _ = log.apply(["id": "a1", "type": "user.message", key: "a", "processed_at": "2026-01-01T01:00:00Z"])
        _ = log.apply(["id": "run-b", "type": CloudAgentTimeline.runStarted, key: "b", "created_at": "2026-01-02T00:00:00Z"])
        // A message the provider hasn't processed yet carries no time.
        _ = log.apply(["id": "b1", "type": "user.message", key: "b", "processed_at": NSNull()])
        #expect(log.lastInput == CloudHistory.date("2026-01-02T00:00:00Z"))
    }

    @Test func aFailedReadIsRetriedFromTheSamePlace() async throws {
        let runs = FakeRuns()
        runs.add("sesn_a", [said("a1", "First")])
        let timeline = runs.timeline
        runs.fail("sesn_a")
        await #expect(throws: (any Error).self) { try await timeline.events() }
        runs.fail("sesn_a", false)
        #expect(ids(try await timeline.events()) == ["run-sesn_a", "a1"])
    }

    @Test func anOlderRunDoesNotSetTheTurnState() {
        var log = CloudHistory()
        let key = CloudAgentTimeline.runKey
        for run in ["a", "b"] { _ = log.apply(["id": "run-" + run, "type": CloudAgentTimeline.runStarted, key: run, "created_at": "2026-01-01T00:00:00Z"]) }
        _ = log.apply(["id": "b1", "type": "session.status_running", key: "b"])
        #expect(log.apply(["id": "a1", "type": "session.status_idle", key: "a"]).isEmpty)
        #expect(log.running)
        #expect(log.apply(["id": "b2", "type": "session.status_terminated", key: "b"]) == [.turnState(.idle)])
        #expect(!log.running && !log.ended)
    }
}
#endif
