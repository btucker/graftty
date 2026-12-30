import Foundation
import Testing
@testable import GrafttyProtocol

@Suite("@spec CONTEXT-30: When the application locates timeline messages in an agent terminal's scrollback, it shall match a whitespace-insensitive prefix of each message's first non-empty line after stripping terminal prompt and border glyphs, assign rows in chronological order using the latest consistent copy when resize redraws duplicate the transcript, require a whole-row match for messages too short to be distinctive, and leave a message without a row when it is absent.")
struct ScrollbackMapTests {
    private func input(_ id: String, _ text: String) -> ScrollbackMap.Message { .init(eventID: id, kind: .input, text: text) }
    private func peer(_ id: String, _ text: String) -> ScrollbackMap.Message { .init(eventID: id, kind: .peer, text: text) }

    @Test func locatesMessagesBehindPromptAndBorderGlyphs() {
        let rows = [
            "$ claude",
            "╭──────────────────────────╮",
            "│ >  Please   fix the sidebar layout │",
            "╰──────────────────────────╯",
            "⏺ I will look at the sidebar.",
            "› <graftty-peer-message agent=\"/repo/a#claude\">Checked the",
            "  layout and kept the full investigation.",
        ]
        let map = ScrollbackMap.locate([input("a", "Please fix the sidebar layout"),
                                        peer("b", "Checked the layout and kept the full investigation.")],
                                       rows: rows, firstRow: 100, totalRows: 140)
        #expect(map.totalRows == 140)
        #expect(map.marks == [.init(row: 102, kind: .input, eventID: "a"), .init(row: 105, kind: .peer, eventID: "b")])
        #expect(map.row(for: "b") == 105)
        #expect(map.row(for: "missing") == nil)
    }

    @Test func matchesAPrefixOfTheFirstNonEmptyLineAcrossWrappedRows() {
        let long = "Investigate why the worktree context panel duplicates rows after resizing the window and fix it"
        let rows = ["unrelated", "> Investigate why the worktree co", "ntext panel duplicates rows after", "resizing"]
        let map = ScrollbackMap.locate([input("a", "\n\n  " + long + "\nSecond line that never appears.")], rows: rows)
        #expect(map.marks.map(\.row) == [1])
        #expect(map.totalRows == rows.count)
    }

    @Test func prefersTheLatestConsistentCopyAfterResizeRedraws() {
        let rows = [
            "> Start the migration plan", "⏺ ok", "> Now verify the mobile drawer",   // copy at old width
            "> Start the migration plan", "⏺ ok", "> Now verify the mobile drawer",   // redraw at new width
            "> Ship it after the checks pass",
        ]
        let map = ScrollbackMap.locate([input("1", "Start the migration plan"), input("2", "Now verify the mobile drawer"),
                                        input("3", "Ship it after the checks pass")], rows: rows)
        #expect(map.marks.map(\.row) == [3, 5, 6])
    }

    @Test func assignsRepeatedMessagesDistinctOrderedRows() {
        let rows = ["› Short peer status update.", "⏺ noted", "› Short peer status update.", "⏺ noted"]
        let map = ScrollbackMap.locate([peer("1", "Short peer status update."), peer("2", "Short peer status update.")], rows: rows)
        #expect(map.marks.map(\.row) == [0, 2])
        #expect(map.marks.map(\.eventID) == ["1", "2"])
    }

    @Test func keepsBothRowsOfARepeatedMessageThatALaterMessageFollows() {
        let rows = ["> continue", "⏺ First.", "> continue", "⏺ Second.", "> Commit the result now please", "⏺ Done."]
        let map = ScrollbackMap.locate([input("1", "continue"), input("2", "continue"),
                                        input("3", "Commit the result now please")], rows: rows)
        #expect(map.marks.map(\.eventID) == ["1", "2", "3"])
        #expect(map.marks.map(\.row) == [0, 2, 4])
    }

    @Test func leavesAbsentAndOutOfOrderMessagesUnlocated() {
        let rows = ["> The second request is here", "> The first request comes later"]
        let map = ScrollbackMap.locate([input("1", "The first request comes later"), input("2", "The second request is here"),
                                        input("3", "Never typed into this terminal")], rows: rows)
        // Rows stay monotonic in chronological order; no row is invented for the rest.
        #expect(map.marks.count == 1)
        #expect(map.row(for: "3") == nil)
        #expect(ScrollbackMap.locate([input("1", "   \n  ")], rows: ["> "]).marks.isEmpty)
    }

    @Test func requiresAWholeRowMatchForShortMessages() {
        let rows = ["⏺ That looks ok to me, shipping.", "> ok", "⏺ Done."]
        #expect(ScrollbackMap.locate([input("1", "ok")], rows: rows).marks.map(\.row) == [1])
        #expect(ScrollbackMap.locate([input("1", "ok")], rows: ["⏺ That looks ok to me"]).marks.isEmpty)
    }

    @Test func normalizationPreservesUnicodeGraphemesAndAbsoluteRows() {
        let snapshot = ScrollbackRows(rows: ["", "│ >\tgo\u{0B}\u{0C}now\r\n┃", "┃", "›\u{a0} café",
                                             "  👩🏽‍💻\u{2003}next", "⊕ >\u{301}"], firstRow: 17, totalRows: 23)
        let messages = [input("ascii", "go now"), input("unicode", "café 👩🏽‍💻 next"), peer("literal", "⊕ >\u{301}")]
        #expect(ScrollbackMap.locate(messages, in: snapshot).marks.map(\.row) == [18, 20, 22])
        #expect(ScrollbackMap.codexInputMarks(messages, in: snapshot).map(\.row) == [20])
        #expect(ScrollbackMap.canonicalize(">\u{301}keep │\u{301}") == ">\u{301}keep│\u{301}")
    }

    @Test func codexPromptsKeepTheirRowsAcrossWrappingQuotesAndRepeatedSubmissions() {
        let messages = [input("a", "ok"), input("b", "Look at the migration error in staging"),
                        peer("reply", "ok"), input("c", "ok")]
        let rows = ["› ok", "› Look at the migra", "tion error in staging",
                    "• Look at the migration error in staging", "› ok", "• ok"]
        let found = ScrollbackMap.codexInputMarks(messages, in: ScrollbackRows(rows: rows, firstRow: 20, totalRows: 26))
        #expect(found.map(\.row) == [20, 21, 24])
        #expect(found.map(\.eventID) == ["a", "b", "c"])
    }

    @Test func findsTheNearestMarkToARow() {
        let map = ScrollbackMap(totalRows: 100, marks: [.init(row: 10, kind: .input, eventID: "a"),
                                                       .init(row: 40, kind: .peer, eventID: "b")])
        #expect(map.nearestMark(toRow: 0)?.eventID == "a")
        #expect(map.nearestMark(toRow: 24)?.eventID == "a")
        #expect(map.nearestMark(toRow: 26)?.eventID == "b")
        #expect(map.nearestMark(toRow: 99)?.eventID == "b")
        #expect(ScrollbackMap(totalRows: 5, marks: []).nearestMark(toRow: 2) == nil)
    }

    @Test func extractsHumanInputAndPeerMessagesFromTheTimeline() {
        var history = WorktreeHistory(origin: .init(date: Date(timeIntervalSince1970: 50), source: .user))
        history.record(.init(text: "Fix the layout.", at: Date(timeIntervalSince1970: 100)))
        history.record(.init(text: "<graftty-peer-message agent=\"/repo/a#claude\">Checked.</graftty-peer-message>",
                             at: Date(timeIntervalSince1970: 200)))
        let timeline = WorktreeTimeline(history: history, brief: nil)
        let messages = ScrollbackMap.messages(in: timeline)
        #expect(messages.map(\.kind) == [.input, .peer])
        #expect(messages.map(\.text) == ["Fix the layout.", "Checked."])
        #expect(messages.map(\.eventID) == timeline.events.filter { $0.kind == .user || $0.kind == .agentMessage }.map(\.id))
    }

    @Test func splitsPlainHistoryChunksAndRestoresTrailingBlankRows() {
        #expect(ScrollbackRows.splitPlainRows(Data("a\nb\nc".utf8), count: 3) == ["a", "b", "c"])
        #expect(ScrollbackRows.splitPlainRows(Data("\nafter".utf8), count: 2) == ["", "after"])
        #expect(ScrollbackRows.splitPlainRows(Data("first".utf8), count: 4) == ["first", "", "", ""])
        #expect(ScrollbackRows.splitPlainRows(Data(), count: 3) == ["", "", ""])
        #expect(ScrollbackRows.splitPlainRows(Data("café 👩🏽‍💻\nnext".utf8), count: 2) == ["café 👩🏽‍💻", "next"])
        #expect(ScrollbackRows.splitPlainRows(Data("extra".utf8), count: 0) == [])
        #expect(ScrollbackRows.clampedFirstRow(fromRow: 0, limit: 20, totalRows: 100) == 80)
        #expect(ScrollbackRows.clampedFirstRow(fromRow: 90, limit: 20, totalRows: 100) == 90)
        #expect(ScrollbackRows.clampedFirstRow(fromRow: 120, limit: 20, totalRows: 100) == 100)
        let decoded = ScrollbackRows.decodePlainChunks(
            [
                .init(bytes: Data("r3\nr4".utf8), rows: 2),
                .init(bytes: Data("r1\nr2".utf8), rows: 2),
            ],
            missing: 1,
            firstRow: 10,
            totalRows: 15
        )
        #expect(decoded == ScrollbackRows(rows: ["", "r1", "r2", "r3", "r4"], firstRow: 10, totalRows: 15))
    }
}

@Suite("@spec CONTEXT-87: When a message's text occurs in an agent terminal's scrollback only out of chronological order, as another agent's message does when its words appear once near the top, the application shall leave that message without a row and still locate the messages recorded before it.")
struct ScrollbackMapOutOfOrderTests {
    private func input(_ id: String, _ text: String) -> ScrollbackMap.Message { .init(eventID: id, kind: .input, text: text) }

    @Test func aStrayEarlyMatchDoesNotHideOlderMessages() {
        let rows = [
            "❯ This session was launched without a user task",
            "⏺ Ready.",
            "❯ Please design the agent gallery",
            "⏺ Here are three directions.",
            "❯ Build the second direction now",
            "⏺ Done.",
            "❯ Install the build on the phone",
            "⏺ Installed.",
        ]
        // The second launch belongs to another agent: its words are in this terminal only at the top.
        let map = ScrollbackMap.locate([
            input("launch", "This session was launched without a user task"),
            input("design", "Please design the agent gallery"),
            input("build", "Build the second direction now"),
            input("relaunch", "This session was launched without a user task"),
            input("install", "Install the build on the phone"),
        ], rows: rows)
        #expect(map.marks.map(\.eventID) == ["launch", "design", "build", "install"])
        #expect(map.marks.map(\.row) == [0, 2, 4, 6])
    }

    @Test func aRepeatedMessageKeepsBothOfItsRows() {
        let rows = ["❯ yes", "⏺ First.", "❯ Add the tile rails to the gallery", "⏺ Added.", "❯ yes", "⏺ Second."]
        let map = ScrollbackMap.locate([input("a", "yes"), input("b", "Add the tile rails to the gallery"), input("c", "yes")], rows: rows)
        #expect(map.marks.map(\.eventID) == ["a", "b", "c"])
        #expect(map.marks.map(\.row) == [0, 2, 4])
    }
}

@Suite("@spec CONTEXT-133: When an agent terminal collapses an incoming agent message to a row that names its sender without the message's words, the application shall locate the message, and any other message delivered with it, at that row by its sender and its chronological place between the messages located by their text, and leave a message without a row when no collapsed row from its sender lies there or when the message went to another agent in the worktree.")
struct CollapsedPeerMessageTests {
    /// Claude Code cuts the envelope after about 85 characters and wraps what is left.
    private static let lead = [
        "› Message from @project-l…: <graftty-peer-message agent=\"/repo/.worktrees/lead-worktree#claude-5b9e5… (ctrl+o to",
        "  expand)",
    ]
    private static let sales = [
        "› Message from @project-s…: <graftty-peer-message",
        "  agent=\"/repo/.worktrees/sales#codex-a38a3da60a47\" fal… (ctrl+o to expand)",
    ]
    private static let subagent = ["› Message from @general-purpose (ctrl+o to expand)"]

    private enum Step {
        case user(String), reply(String), peer(String, String, to: String? = nil), batch(String, [String])
    }

    private func messages(_ steps: [Step]) -> [ScrollbackMap.Message] {
        var history = WorktreeHistory(origin: nil)
        for (index, step) in steps.enumerated() {
            let date = Date(timeIntervalSince1970: 100 + Double(index))
            switch step {
            case .user(let text): history.record(.init(text: text, at: date, runtime: "claude"))
            case .reply(let text): history.record(.init(id: "reply-\(index)", text: text, at: date, runtime: "claude"))
            case .peer(let sender, let text, let recipient):
                history.record(.init(text: WorktreePromptContent.peerMessage(from: sender, text: text), at: date, runtime: "claude")
                    .attributed(agentID: recipient, sessionID: nil))
            case .batch(let sender, let texts):
                let prompt = texts.map { WorktreePromptContent.peerMessage(from: sender, text: $0) }.joined(separator: "\n\n")
                history.record(.init(text: prompt, at: date, runtime: "claude"))
            }
        }
        var timeline = WorktreeTimeline(history: history, brief: nil)
        timeline.terminalAgentID = "claude-here"
        return ScrollbackMap.messages(in: timeline)
    }

    private func rows(_ steps: [Step], _ terminal: [String]) -> [Int?] {
        let messages = messages(steps)
        let map = ScrollbackMap.locate(messages, rows: terminal, firstRow: 10)
        return messages.map { map.row(for: $0.eventID) }
    }

    private let leadAddress = "/repo/.worktrees/lead-worktree#claude-5b9e5c4a65bb"
    private let salesAddress = "/repo/.worktrees/sales#codex-a38a3da60a47"

    @Test func locatesCollapsedMessagesBySenderBetweenLocatedMessages() {
        let found = rows([.user("Please rebuild the sales counts"), .peer(leadAddress, "Use the December release."),
                          .reply("Rebuilding with the December release."), .peer(salesAddress, "The records are ready."),
                          .peer(leadAddress, "Publish when the checks pass.")],
                         ["> Please rebuild the sales counts"] + Self.lead + ["⏺ Rebuilding with the December release."]
                             + Self.sales + Self.lead)
        #expect(found == [10, 11, 13, 14, 16])
    }

    @Test func aMessageWithoutARowInItsPlaceTakesNoOtherMessagesRow() {
        let found = rows([.peer(salesAddress, "The records are ready."), .user("Please rebuild the sales counts"),
                          .peer(salesAddress, "One more record arrived."), .reply("Rebuilding with the December release.")],
                         Self.sales + ["> Please rebuild the sales counts"] + Self.lead
                             + ["⏺ Rebuilding with the December release."] + Self.sales)
        #expect(found == [10, 12, nil, 15])
    }

    @Test func aNarrowTerminalSplitsTheSenderAcrossRows() {
        let found = rows([.peer(leadAddress, "Use the December release.")],
                         ["› Message from @project-l…:", "  <graftty-peer-message", "  agent=\"/repo/.worktrees/lead-wo",
                          "rktree#claude-5b9e5… (ctrl+o to", "  expand)"])
        #expect(found == [10])
    }

    @Test func locatesASubagentsHandBackWhoseRowHasNoEnvelope() {
        let found = rows([.peer("afe663029247ded6a", "The final report of a subagent."), .peer(leadAddress, "Use the December release.")],
                         Self.subagent + Self.lead + Self.subagent)
        #expect(found == [10, 11])
    }

    @Test func messagesDeliveredTogetherShareTheirOneRow() {
        let found = rows([.peer(leadAddress, "Use the December release."),
                          .batch(leadAddress, ["Publish when the checks pass.", "Then report the counts."])],
                         Self.lead + ["⏺ Rebuilding with the December release."] + Self.lead)
        #expect(found == [10, 13, 13])
    }

    @Test func aMessageToAnotherAgentInTheWorktreeTakesNoRow() {
        let found = rows([.peer(leadAddress, "Use the December release.", to: "claude-here"),
                          .peer(leadAddress, "Review the December counts.", to: "claude-reviewer"),
                          .peer("afe663029247ded6a", "The final report of a subagent.", to: "claude-here"),
                          .peer("b17c5520aa3319cde", "A report to the other agent.", to: "claude-reviewer")],
                         Self.lead + Self.subagent)
        #expect(found == [10, nil, 12, nil])
    }

    @Test func aPluginSubagentsNameCanHoldAColon() {
        let found = rows([.peer("afe663029247ded6a", "The final report of a subagent.")],
                         ["› Message from @feature-dev:code-reviewer (ctrl+o to expand)"])
        #expect(found == [10])
    }

    @Test(arguments: [
        ["⏺ Message from @general-purpose arrived (see above)."],
        ["⏺ Message from @general-purpose: the checks passed.", "⎿  … +12 lines (ctrl+o to expand)"],
    ])
    func proseAboutAMessageIsNotItsRow(_ terminal: [String]) {
        #expect(rows([.peer("afe663029247ded6a", "The final report of a subagent.")], terminal) == [nil])
    }

    @Test func anotherTerminalsRowsInToolOutputAreNotThisTerminals() {
        let found = rows([.peer(leadAddress, "Use the December release."), .peer("afe663029247ded6a", "The final report of a subagent.")],
                         Self.lead + ["⏺ Bash(graftty pane show worker)",
                                      "  ⎿  › Message from @project-l…: <graftty-peer-message agent=\"\(leadAddress)\" fal… (ctrl+o to expand)",
                                      "     › Message from @general-purpose (ctrl+o to expand)"])
        #expect(found == [10, nil])
    }

    @Test func anExpandedMessageIsNotACollapsedRow() {
        let found = rows([.peer(leadAddress, "Use the December release."), .peer(leadAddress, "Publish when the checks pass.")],
                         ["› Message from @project-l…:", "  <graftty-peer-message agent=\"\(leadAddress)\" id=\"42\">",
                          "  Publish when the checks pass.", "  </graftty-peer-message>", "⏺ Bash(make)", "  ⎿  … +12 lines (ctrl+o to expand)"])
        #expect(found == [nil, 12])
    }

    @Test func aSharedPathPrefixIsNotTheSameSender() {
        let found = rows([.peer("/repo/.worktrees/lead#claude-1", "Use the December release.")], Self.lead)
        #expect(found == [nil])
    }
}
