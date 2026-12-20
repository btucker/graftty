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

    @Test("@spec WATCH-1.14: While Watch Home lists decisions, the application shall group requests by host and project, show choices before free replies and terminal prompts, and show up to three live requests per project before expansion.")
    func groupedDecisions() throws {
        let prompt = card("permission", reply: false)
        let text = card("docs", choices: false)
        let quick = card("tests")
        let second = card("ci", project: "Server")
        var remote = card("remote")
        remote.hostID = UUID()
        remote.host = "Laptop"
        let older = card("release", age: 30)
        let home = WatchHome(cards: [prompt, second, text, quick, older, remote], now: now)
        #expect(home.projects.count == 3)
        let first = try #require(home.projects.first)
        #expect(first.visible == [quick, older, text])
        #expect(first.overflow == [prompt])
        #expect(first.liveCount == 4)
        #expect(home.projects.map(\.visible) == [[quick, older, text], [second], [remote]])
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

    @Test("@spec WATCH-1.15: When Watch Home receives notices or questions at least six hours old, the application shall fold them separately from live counts and keep projects with live decisions ahead of folded-only projects.")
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
        #expect(home.projects.count == 2)
        #expect(home.projects.first?.visible == [fresh, undated])
        #expect(home.projects.first?.older == [stale])
        #expect(home.projects.last?.notices == [notice])
        #expect(home.projects.last?.liveCount == 0)
    }

    @Test("@spec WATCH-1.16: When a Watch Home filter is selected, the application shall show every matching live request without a project cap and keep counts for all filters.")
    func filters() {
        let quick = (0..<4).map { card("choice-\($0)") }
        let text = card("text", choices: false)
        let prompt = card("prompt", project: "Other", reply: false)
        let cards = quick + [text, prompt, card("stale", age: 86_400)]
        let home = WatchHome(cards: cards, filter: .quick, now: now)
        #expect(home.projects.map(\.visible) == [quick])
        #expect(home.projects.first?.older.isEmpty == true)
        #expect(home.count(for: .all) == 6)
        #expect(home.count(for: .quick) == 4)
        #expect(home.count(for: .reply) == 1)
        #expect(home.count(for: .terminal) == 1)
        #expect(WatchHome(cards: cards, filter: .reply, now: now).projects.map(\.visible) == [[text]])
        #expect(WatchHome(cards: cards, filter: .terminal, now: now).projects.map(\.visible) == [[prompt]])
        #expect(WatchHome(cards: [prompt], filter: .quick, now: now).projects.isEmpty)
    }
}
