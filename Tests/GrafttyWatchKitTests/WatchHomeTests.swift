import Foundation
import Testing
import GrafttyWatchKit

struct WatchHomeTests {
    private let now = Date(timeIntervalSinceReferenceDate: 100_000)
    private let hostID = UUID()

    private func card(_ name: String, project: String = "Tools", age: TimeInterval = 0,
                      reply: Bool = true, choices: Bool = true) -> WatchAttentionCard {
        .init(hostID: hostID, worktreeID: name, project: project, worktree: name, host: "Mac",
              title: name, question: "Ready?", context: nil, options: choices ? [.init(label: "Yes")] : [],
              target: reply ? .init(paneID: name, occurrence: Data(name.utf8)) : nil,
              timestamp: now.addingTimeInterval(-age))
    }

    @Test("@spec WATCH-1.14: While Watch Home lists decisions, the application shall list all current answerable questions by host and project with choices first and place terminal prompts in a separate section.")
    func groupedDecisions() throws {
        let prompt = card("permission", reply: false)
        let text = card("docs", choices: false)
        let quick = card("tests")
        let second = card("ci", project: "Server")
        var remote = card("remote")
        remote.hostID = UUID()
        remote.host = "Laptop"
        let older = card("release", age: 30)
        let extra = card("extra")
        let home = WatchHome(cards: [prompt, text, second, quick, older, remote, extra], now: now)
        #expect(home.projects.count == 3)
        let first = try #require(home.projects.first)
        #expect(first.visible == [quick, older, extra, text])
        #expect(home.terminal == [prompt])
        #expect(first.liveCount == 4)
        #expect(home.projects.map(\.visible) == [[quick, older, extra, text], [second], [remote]])
    }

    @Test func sameNameProjectsRetainSeparateCountsAfterTransfer() throws {
        var a = card("first")
        var b = card("second")
        a.projectID = "a"
        b.projectID = "b"
        let encoded = try WatchAttentionSnapshot(cards: [a, b]).encodedForTransfer()
        let snapshot = try JSONDecoder().decode(WatchAttentionSnapshot.self, from: encoded)
        let home = WatchHome(cards: snapshot.cards, now: now)
        #expect(home.projects.map(\.visible) == [[a], [b]])
    }

    @Test("@spec WATCH-1.15: When Watch Home receives notices or questions at least six hours old, the application shall collect older answerable questions under Older and show notices separately, excluding both from the inbox count.")
    func foldedItems() throws {
        var notice = card("notice", project: "Docs", age: 30_000, reply: false)
        notice.isNotice = true
        let stale = card("stale", age: 21_600)
        let fresh = card("fresh", age: 21_599)
        var undated = card("undated")
        undated.timestamp = nil
        let home = WatchHome(cards: [notice, fresh, stale, undated], now: now)
        #expect(home.count(for: .all) == 2)
        #expect(home.count(for: .quick) == 2)
        #expect(home.projects.count == 1)
        #expect(home.projects.first?.visible == [fresh, undated])
        #expect(home.older == [stale])
        #expect(home.notices == [notice])
    }

    @Test("@spec WATCH-1.16: When a Watch Home filter is selected, the application shall show matching current requests and retain the counts for answerable questions and terminal prompts.")
    func filters() {
        let quick = (0..<4).map { card("choice-\($0)") }
        let text = card("text", choices: false)
        let prompt = card("prompt", project: "Other", reply: false)
        let cards = quick + [text, prompt, card("stale", age: 86_400)]
        let home = WatchHome(cards: cards, filter: .quick, now: now)
        #expect(home.projects.map(\.visible) == [quick])
        #expect(home.older.isEmpty == true)
        #expect(home.count(for: .all) == 5)
        #expect(home.count(for: .quick) == 4)
        #expect(home.count(for: .reply) == 1)
        #expect(home.count(for: .terminal) == 1)
        #expect(WatchHome(cards: cards, filter: .reply, now: now).projects.map(\.visible) == [[text]])
        #expect(WatchHome(cards: cards, filter: .terminal, now: now).terminal == [prompt])
        #expect(WatchHome(cards: [prompt], filter: .quick, now: now).projects.isEmpty)
    }

    @MainActor
    @Test("@spec WATCH-1.18: When the host accepts a Watch answer, the application shall remove that question from the ledger and offer the next current unanswered question, skipping older items, notices and terminal prompts.")
    func nextQuestion() async {
        var first = card("first")
        first.artwork = .init(glyph: "🪁", primary: nil, accent: nil)
        let second = card("second", choices: false)
        let model = WatchInboxModel(snapshot: .init(cards: [
            first, card("older", age: 21600), card("prompt", reply: false), second
        ]))
        await model.answer(first, text: "Yes") { request in
            guard case .answer(_, let sent, _) = request else { return .failure("No answer") }
            #expect(sent.artwork == nil)
            return .answered
        }
        let home = model.home(now: now)
        #expect(home.count(for: .all) == 1)
        #expect(home.projects.first?.visible == [second])
        #expect(home.nextQuestion == second)
        await model.answer(second, text: "Okay") { _ in .answered }
        #expect(model.home(now: now).nextQuestion == nil)
    }

    @MainActor
    @Test func replacementPaneDoesNotInheritASentAnswer() async {
        let original = card("first")
        var replacement = original
        replacement.target?.paneID = "different"
        let model = WatchInboxModel(snapshot: .init(cards: [original]))
        await model.answer(original, text: "Yes") { _ in .answered }
        model.receive(.init(cards: [replacement], updatedAt: now))
        #expect(original.questionID != replacement.questionID)
        #expect(model.canAnswer(replacement))
        #expect(model.home(now: now).nextQuestion == replacement)
    }

    @MainActor
    @Test func nextSkipsPendingReplies() async {
        let first = card("first")
        let second = card("second")
        let model = WatchInboxModel(snapshot: .init(cards: [first, second]))
        let date = now
        await model.answer(first, text: "Yes") { _ in
            #expect(model.home(now: date).nextQuestion == second)
            return .answered
        }
    }

    @Test("@spec WATCH-1.19: If worktree artwork exceeds the Watch transfer budget, then the application shall retain requests and terminals before thumbnails and keep the fallback glyph and wash when space permits.")
    func artworkBudget() throws {
        var first = card("first")
        let terminal = WatchTerminalTarget(hostID: hostID, worktreeID: "first", paneID: "test",
            project: "Tools", worktree: "first", host: "Mac", title: "Terminal")
        let original = WatchAttentionSnapshot(cards: [first, card("second")], terminals: [terminal])
        first.artwork = .init(glyph: "🪁", primary: 0x53acbd, accent: 0x3498ab, png: Data(repeating: 42, count: 4000))
        var decorated = original
        decorated.cards[0] = first
        let data = try decorated.encodedForTransfer(maximumBytes: 2000)
        #expect(data.count <= 2000)
        let result = try JSONDecoder().decode(WatchAttentionSnapshot.self, from: data)
        #expect(result.cards.map(\.questionID) == original.cards.map(\.questionID))
        #expect(result.terminals == [terminal])
        #expect(result.cards.first?.artwork?.png == nil)
        #expect(result.cards.first?.artwork?.glyph == "🪁")
        #expect(result.cards.first?.artwork?.primary == 0x53acbd)
        let bareBytes = try original.encodedForTransfer()
        let tight = try decorated.encodedForTransfer(maximumBytes: bareBytes.count)
        #expect(try JSONDecoder().decode(WatchAttentionSnapshot.self, from: tight) == original)
        let full = try decorated.encodedForTransfer()
        #expect(try JSONDecoder().decode(WatchAttentionSnapshot.self, from: full) == decorated)
        decorated.cards[0].artwork?.png = Data(repeating: 0, count: 48000)
        #expect(try !decorated.needsPush(over: decorated.encodedForTransfer()))
    }
}
