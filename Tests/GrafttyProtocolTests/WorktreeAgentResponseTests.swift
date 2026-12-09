import Foundation
import Testing
@testable import GrafttyProtocol

@Suite("@spec CONTEXT-40: When a provider emits a visible agent response, the application shall retain it once in worktree history independently of attention, order it between human inputs and other events by its original time, and include it in one expandable turn summary with the captured text available on Mac and mobile.")
struct WorktreeAgentResponseTests {
    @Test("@spec CONTEXT-42: When worktree history shows agent responses on Mac or mobile, the application shall show one stable row per agent turn across intervening recaps, summarize only its first and last visible messages, retain all captured messages for expansion, and separate turns at provider completion or a new input.")
    func repliesShareOneTurnAcrossRecapsAndSeparateAtInput() throws {
        let start = Date(timeIntervalSince1970: 100)
        var history = WorktreeHistory()
        history.record(.init(text: "Fix the timeline.", at: start))
        for (offset, text) in ["I will inspect it.", "I found the cause.", "Fixed and verified."].enumerated() {
            history.record(WorktreeHistory.AgentResponse(id: "reply-\(offset)", text: text,
                at: start.addingTimeInterval(Double(offset + 1)), runtime: "codex"))
        }
        let brief = WorktreeBrief(recap: .init(title: "Timeline", completed: "Investigating.", next: "Fix.",
            historyEntry: .init(headline: "Found a layout shift.")), at: start.addingTimeInterval(2.5))
        history.record(.init(text: "Also check mobile.", at: start.addingTimeInterval(4)))
        history.record(WorktreeHistory.AgentResponse(id: "next", text: "Mobile verified.",
            at: start.addingTimeInterval(5), runtime: "codex"))
        let timeline = WorktreeTimeline(history: history, brief: brief)
        for showAll in [false, true] {
            let rows = timeline.rows(showAll: showAll)
            let turns = rows.filter { $0.events.first?.kind == .agentResponse }
            #expect(turns.count == 2)
            #expect(turns.first?.id == "reply-0", "The turn keeps its first message's identity as replies arrive")
            #expect(turns.first?.events.map(\.completed) == ["I will inspect it.", "I found the cause.", "Fixed and verified."])
            #expect(turns.first?.summaryInput == "First agent message:\nI will inspect it.\n\nLast agent message:\nFixed and verified.")
            #expect(rows.map(\.events.count) == [1, 3, 1, 1, 1])
        }
        #expect(timeline.events.count == 7, "Original messages remain available to terminal navigation")
    }

    @Test func providerCompletionAndSessionsSeparateTurnsWithoutNewInputs() throws {
        let start = Date(timeIntervalSince1970: 100)
        var history = WorktreeHistory()
        func response(_ id: String, _ session: String, final: Bool) -> WorktreeHistory.AgentResponse {
            .init(id: id, text: id, at: start.addingTimeInterval(Double(history.responses.count)),
                  runtime: "codex", sessionID: session, isFinal: final)
        }
        history.record(response("start-a", "a", final: false))
        history.record(response("start-b", "b", final: false))
        history.record(response("end-a", "a", final: true))
        history.record(response("next-a", "a", final: false))
        var rows = WorktreeTimeline(history: history, brief: nil).rows(showAll: false)
        #expect(rows.map(\.id) == ["start-a", "start-b", "next-a"])
        #expect(rows.map(\.isComplete) == [true, false, false])
        #expect(rows[0].summaryInput == "First agent message:\nstart-a\n\nLast agent message:\nend-a")
        history.record(.init(text: "Interrupt.", at: start.addingTimeInterval(10)))
        rows = WorktreeTimeline(history: history, brief: nil).rows(showAll: false)
        #expect(rows.allSatisfy { $0.isComplete }, "The next input closes interrupted turns")
        let restored = try JSONDecoder().decode(WorktreeHistory.self, from: JSONEncoder().encode(history))
        #expect(restored.responses == history.responses)
    }

    @Test func responsesStayBetweenTheRequestsTheyAnswerAndSurviveReplay() throws {
        let start = Date(timeIntervalSince1970: 100)
        var history = WorktreeHistory()
        history.record(.init(text: "I like B.", at: start))
        let response = WorktreeHistory.AgentResponse(id: "codex:session:message", text: "I will implement B on both platforms.",
            at: start.addingTimeInterval(1), runtime: "codex")
        history.record(response)
        history.record(response)
        history.record(.init(text: "Include agent responses too.", at: start.addingTimeInterval(2)))
        let restored = try JSONDecoder().decode(WorktreeHistory.self, from: JSONEncoder().encode(history))
        #expect(restored.responses == [response])
        let timeline = WorktreeTimeline(history: restored, brief: nil)
        #expect(timeline.events.map(\.completed) == ["I like B.", response.text, "Include agent responses too."])
        #expect(timeline.rows(showAll: false).count == 3, "A response prevents merging the surrounding human inputs")
        #expect(timeline.events[1].title == "Codex")
        #expect(timeline.events[1].sourceWorktreePath == nil, "A local response is not a peer worktree link")
    }

    @Test func legacyHistoryDecodesAndResponseRetentionIsBounded() throws {
        var history = try JSONDecoder().decode(WorktreeHistory.self, from: Data("{\"inputs\":[]}".utf8))
        #expect(history.responses.isEmpty)
        for index in 0..<140 {
            history.record(WorktreeHistory.AgentResponse(id: "\(index)", text: "Response \(index)",
                at: Date(timeIntervalSince1970: Double(index)), runtime: "claude"))
        }
        #expect(history.responses.count == 128)
        #expect(history.responses.first?.id == "12")
        let long = WorktreeHistory.AgentResponse(id: "long", text: String(repeating: "🧭", count: 5000), at: .now, runtime: "codex")
        #expect(long.wasTruncated)
        #expect(long.text.count <= 4000 && long.text.utf8.count <= 16_000)
    }

    @Test func chronologicalAndOutOfOrderResponseUpdatesPreserveTimestampOrder() {
        let base = Date(timeIntervalSince1970: 1_000)
        var history = WorktreeHistory()
        let recorded1 = history.record(.init(id: "r1", text: "first", at: base, runtime: "codex"))
        #expect(recorded1)
        let recorded3 = history.record(.init(id: "r3", text: "third", at: base.addingTimeInterval(20), runtime: "codex"))
        #expect(recorded3)
        // Out-of-order insertion lands in the middle.
        let recorded2 = history.record(.init(id: "r2", text: "second", at: base.addingTimeInterval(10), runtime: "codex"))
        #expect(recorded2)
        #expect(history.responses.map(\.id) == ["r1", "r2", "r3"])

        // Streaming update to the same timestamp updates in place without reordering.
        let updated3 = history.record(.init(id: "r3", text: "third updated", at: base.addingTimeInterval(20), runtime: "codex", isFinal: false))
        #expect(updated3)
        #expect(history.responses.map(\.id) == ["r1", "r2", "r3"])
        #expect(history.responses.last?.text == "third updated")

        // Equal timestamp chronological append preserves insertion order.
        let recorded4 = history.record(.init(id: "r4", text: "fourth", at: base.addingTimeInterval(20), runtime: "codex"))
        #expect(recorded4)
        #expect(history.responses.map(\.id) == ["r1", "r2", "r3", "r4"])

        // Updating timestamp of an existing response re-sorts it into place.
        let moved3 = history.record(.init(id: "r3", text: "moved earlier", at: base.addingTimeInterval(5), runtime: "codex", isFinal: true))
        #expect(moved3)
        #expect(history.responses.map(\.id) == ["r1", "r3", "r2", "r4"])
    }
}

@Suite("@spec CONTEXT-88: When saved worktree history holds the startup prompt Graftty generates for an agent launched without a task, with or without the agent identity appended to it, the application shall leave it out of the timeline and the scrollback map.")
struct WorktreeStartupPromptTimelineTests {
    @Test func storedStartupPromptsAreNotEvents() {
        var history = WorktreeHistory()
        history.record(.init(text: WorktreePromptContent.bootstrapPrompt + "\n\nManaged agent claude-1, assignment A.", at: Date(timeIntervalSince1970: 100)))
        history.record(.init(text: "Fix the timeline.", at: Date(timeIntervalSince1970: 200)))
        let timeline = WorktreeTimeline(history: history, brief: nil)
        #expect(timeline.events.filter { $0.kind == .user }.map(\.completed) == ["Fix the timeline."])
        #expect(ScrollbackMap.messages(in: timeline).map(\.text) == ["Fix the timeline."])
    }
}

@Suite("@spec CONTEXT-92: When a poll of a worktree's pull request shows that it was opened after the worktree had none, that its head commit changed, or that it was merged or closed, the application shall retain one event with the time, the commit and the latest check result for that commit, keep the newest 64, and record nothing when a poll shows no change or first finds a pull request that already existed.")
struct WorktreeForgeEventTests {
    private let start = Date(timeIntervalSinceReferenceDate: 500)
    private func pr(_ sha: String, _ state: ForgeObservation.State = .open, checks: String? = nil) -> ForgeObservation {
        .init(number: 905, title: "Stage and gallery", state: state, headSHA: sha, checks: checks)
    }

    @Test func anExistingPullRequestStartsSilentlyThenRecordsPushes() throws {
        var history = WorktreeHistory()
        let changed1 = history.observeForge(pr("aaaaaaa1"), at: start)
        #expect(changed1)
        #expect(history.forgeEvents == nil)
        let changed2 = history.observeForge(pr("aaaaaaa1"), at: start.addingTimeInterval(60))
        #expect(!changed2)
        let changed3 = history.observeForge(pr("bbbbbbb2", checks: "pending"), at: start.addingTimeInterval(120))
        #expect(changed3)
        let changed4 = history.observeForge(pr("bbbbbbb2", checks: "failure"), at: start.addingTimeInterval(180))
        #expect(changed4)
        let changed5 = history.observeForge(pr("bbbbbbb2", .merged, checks: "failure"), at: start.addingTimeInterval(240))
        #expect(changed5)
        history = try JSONDecoder().decode(WorktreeHistory.self, from: JSONEncoder().encode(history))
        let events = try #require(history.forgeEvents)
        #expect(events.map(\.kind) == [.pushed, .merged])
        #expect(events.map(\.timestamp) == [620, 740])
        #expect(events[0].shortCommit == "bbbbbbb" && events[0].checksFailed)
        let changed6 = history.observeForge(pr("bbbbbbb2", .merged, checks: "failure"), at: start.addingTimeInterval(300))
        #expect(!changed6)
    }

    @Test func aPullRequestOpenedLaterIsRecordedAsOpened() {
        var history = WorktreeHistory()
        let changed7 = history.observeForge(nil, at: start)
        #expect(changed7)
        let changed8 = history.observeForge(nil, at: start.addingTimeInterval(60))
        #expect(!changed8)
        let changed9 = history.observeForge(pr("ccccccc3"), at: start.addingTimeInterval(120))
        #expect(changed9)
        #expect(history.forgeEvents?.map(\.kind) == [.opened])
    }

    @Test func aCheckResultSeenWithTheMergeReachesThePushOfTheSameCommit() {
        var history = WorktreeHistory()
        history.observeForge(pr("aaaaaaa1"), at: start)
        history.observeForge(pr("bbbbbbb2", checks: "pending"), at: start.addingTimeInterval(60))
        // Checks pass and the pull request merges between two polls.
        history.observeForge(pr("bbbbbbb2", .merged, checks: "success"), at: start.addingTimeInterval(120))
        #expect(history.forgeEvents?.map(\.kind) == [.pushed, .merged])
        #expect(history.forgeEvents?.map(\.checks) == ["success", "success"])
    }

    @Test func keepsTheNewestSixtyFour() {
        var history = WorktreeHistory()
        history.observeForge(pr("0"), at: start)
        for index in 1...80 { history.observeForge(pr("\(index)"), at: start.addingTimeInterval(Double(index))) }
        #expect(history.forgeEvents?.count == 64)
        #expect(history.forgeEvents?.last?.commit == "80")
    }

    @Test("@spec CONTEXT-99: If a worktree's saved history holds a pull request landmark or state of a kind this version does not know, then the application shall still decode the history, keeping the landmarks it knows and writing them back unchanged.")
    func aLandmarkFromANewerHostDoesNotBreakTheHistory() throws {
        var history = WorktreeHistory()
        history.observeForge(pr("aaaaaaa1"), at: start)
        history.observeForge(pr("bbbbbbb2"), at: start.addingTimeInterval(60))
        let known = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(history)) as? [String: Any])
        var newer = known
        var events = try #require(known["forgeEvents"] as? [[String: Any]])
        var reopened = events[0]
        reopened["kind"] = "reopened"
        reopened["id"] = UUID().uuidString
        events.append(reopened)
        newer["forgeEvents"] = events
        var baseline = try #require(known["forgeBaseline"] as? [String: Any])
        baseline["state"] = "draft"
        newer["forgeBaseline"] = baseline

        let decoded = try JSONDecoder().decode(WorktreeHistory.self, from: JSONSerialization.data(withJSONObject: newer))
        #expect(decoded.forgeEvents == history.forgeEvents)
        // What this version understands is written back as it was.
        let roundTrip = try JSONDecoder().decode(WorktreeHistory.self,
            from: JSONSerialization.data(withJSONObject: known))
        #expect(roundTrip == history)
    }

    @Test func historySavedBeforeForgeEventsStillDecodes() throws {
        let history = try JSONDecoder().decode(WorktreeHistory.self, from: Data(#"{"inputs":[]}"#.utf8))
        #expect(history.forgeEvents == nil)
    }
}
