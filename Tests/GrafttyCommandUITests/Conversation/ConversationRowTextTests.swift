import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyCommandUI

struct ConversationStepTextTests {
    private func step(_ tool: String = "Bash", summary: String? = nil, command: String? = nil, paths: [String] = [],
                      added: Int? = nil, state: ConversationStep.State = .finished) -> ConversationStep {
        .init(tool: tool, summary: summary, command: command, paths: paths, added: added, state: state)
    }

    @Test(arguments: [
        (#"/bin/zsh -lc 'git status | head -3'"#, "git status | head -3"),
        (#"bash -c "echo \"a b\" \$HOME""#, #"echo "a b" $HOME"#),
        (#"sh -c 'printf '\''x'\'''"#, "printf 'x'"),
        ("/bin/bash -lc 'one\ntwo'", "one\ntwo"),
        ("git status", "git status"),
        (#"bash -c 'a' 'b'"#, #"bash -c 'a' 'b'"#),
        ("bash -c ls && rm x", "bash -c ls && rm x"),
        ("bash script.sh", "bash script.sh"),
    ])
    func leavesOutTheShellAroundACommand(command: String, shown: String) {
        #expect(ConversationStepText.command(command) == shown)
    }

    @Test func namesAStepInTheAgentsWordsFirst() {
        #expect(ConversationStepText.name(step(summary: "Run the tests", command: "make test")) == "Run the tests")
        #expect(ConversationStepText.name(step(command: "/bin/zsh -lc 'make test\nmake docs'")) == "make test")
        #expect(ConversationStepText.name(step("Read", paths: ["a.swift"])) == "Read: a.swift")
        #expect(ConversationStepText.name(step("Edit", paths: ["a.swift", "b.swift"])) == "Edit: a.swift and 1 more")
        #expect(ConversationStepText.name(step("WebSearch")) == "WebSearch")
    }

    @Test func countsOnlyWhatIsKnown() {
        func group(_ count: Int, changed: Int = 0, failed: Int = 0, unchanged: Bool = false) -> ConversationStepGroup {
            .init(steps: (0 ..< count).map { .init(id: "\($0)", actor: .agent, body: .step(step())) },
                  changedFiles: changed, failed: failed, provenUnchanged: unchanged)
        }
        #expect(ConversationStepText.summary(group(31, changed: 2, failed: 1)) == "31 steps · changed 2 files · 1 failed")
        #expect(ConversationStepText.summary(group(1, changed: 1)) == "1 step · changed 1 file")
        #expect(ConversationStepText.summary(group(3)) == "3 steps")
        #expect(ConversationStepText.summary(group(3, unchanged: true)) == "3 steps · nothing changed")
    }

    @Test func aFailureStartsWithTheLinesThatExplainIt() {
        let output = "building\nerror: no such module\n  at x {\nzsh: command not found: foo\n"
        #expect(ConversationStepText.reasons(in: output) == ["error: no such module", "zsh: command not found: foo"])
        #expect(ConversationStepText.reasons(in: "1 test ran") == [])
    }
}

struct ConversationTerminalTextTests {
    private func plain(_ text: String) -> [String] { ConversationTerminalText.lines(text).map(\.text) }

    @Test("""
    @spec CHAT-4.25: When the output of a command has color codes or a line that redraws itself, the application shall draw the colors and show that line's last state.
    """)
    func drawsColorsAndLastStates() {
        let lines = ConversationTerminalText.lines("\u{1B}[1;31mFailed\u{1B}[0m one\n 10%\r 50%\r100%\ndone")
        #expect(lines.map(\.text) == ["Failed one", "100%", "done"])
        #expect(lines[0].runs == [.init(text: "Failed", style: .init(color: .palette(1), isBold: true)), .init(text: " one", style: .init())])
    }

    @Test func keepsWhatAShorterRedrawLeaves() {
        #expect(plain("abcdef\rXY") == ["XYcdef"])
        #expect(plain("abcdef\r\u{1B}[KXY") == ["XY"])
        #expect(plain("one\r\ntwo\r\n") == ["one", "two"])
        #expect(plain("ab\u{8}c") == ["ac"])
    }

    @Test func redrawsLinesFurtherUp() {
        #expect(plain("a 1\nb 1\n\u{1B}[2Aa 2\u{1B}[K\nb 2\n") == ["a 2", "b 2"])
    }

    @Test func readsTheLongerColorForms() {
        let lines = ConversationTerminalText.lines("\u{1B}[38;5;196ma\u{1B}[38;2;1;2;3mb\u{1B}[92mc\u{1B}[39md")
        #expect(lines[0].runs.map(\.style.color) == [.rgb(255, 0, 0), .rgb(1, 2, 3), .palette(10), nil])
    }

    @Test func dropsEverythingElseATerminalUnderstands() {
        #expect(plain("\u{1B}]0;title\u{7}a\u{1B}]8;;https://example.com\u{1B}\\b\u{1B}(Bc\u{1B}[?25ld\u{7}") == ["abcd"])
        #expect(plain("cut \u{1B}[3") == ["cut "])
        #expect(plain("far\u{1B}[999999999Cx").first!.count < 1_000)
        #expect(plain("e\u{301}👩‍👩‍👧") == ["e\u{301}👩‍👩‍👧"])
    }

    @Test func readsLargeOutputQuickly() {
        let output = String(repeating: "\u{1B}[32mok\u{1B}[0m some words of output here\n", count: 4_000)
        let clock = ContinuousClock()
        #expect(ConversationTerminalText.lines(output).count == 4_000)
        #expect(clock.measure { _ = ConversationTerminalText.lines(output) } < .seconds(5))
    }
}

struct ConversationOwnTextTests {
    @Test("""
    @spec CHAT-4.26: If a message of the user is long, then the application shall show its first lines and offer the rest.
    """)
    func foldsLongMessages() throws {
        #expect(ConversationOwnText.beginning(of: "Short") == nil)
        #expect(ConversationOwnText.beginning(of: String(repeating: "word ", count: 120)) == nil)
        let lines = try #require(ConversationOwnText.beginning(of: (1 ... 40).map { "line \($0)" }.joined(separator: "\n")))
        #expect(lines.hasSuffix("line 8"))
        let paste = try #require(ConversationOwnText.beginning(of: String(repeating: "word ", count: 4_000)))
        #expect(paste.count <= 600 && paste.hasSuffix("word"))
        #expect(ConversationOwnText.beginning(of: String(repeating: "x", count: 4_000))?.count == 600)
        #expect(ConversationOwnText.beginning(of: "Look: " + String(repeating: "長", count: 4_000))?.count == 600, "The only space is near the start")
        #expect(ConversationOwnText.beginning(of: String(repeating: "👩‍👩‍👧", count: 100)) == nil, "Nothing would be left to show")
    }
}

struct ConversationActivityTests {
    private func message(_ actor: ConversationActor, _ id: String = "m", complete: Bool = true) -> ConversationRow {
        .init(id: id, content: .message(.init(id: id, actor: actor, body: .message(.init(text: "Text", isComplete: complete)))))
    }
    private func steps(isCurrent: Bool) -> ConversationRow {
        .init(id: "s", content: .steps(.init(steps: [.init(id: "s", actor: .agent, body: .step(.init(tool: "Bash", summary: "Build", state: .running)))],
                                             isCurrent: isCurrent)))
    }
    private func request(_ state: ConversationRequestState, _ rows: ConversationRow...) -> ConversationRequest {
        .init(id: "r", state: state, origin: .user, rows: rows)
    }

    @Test("""
    @spec CHAT-4.20: While the answer is being written, the application shall show no separate line about it.
    """)
    func saysNothingBesideAnArrivingAnswer() throws {
        #expect(ConversationActivity.row(for: request(.working, message(.user), message(.agent, "a", complete: false))) == nil)
        #expect(ConversationActivity.row(for: request(.working, message(.user), steps(isCurrent: true))) == nil, "The steps line says it")
        let waiting = try #require(ConversationActivity.row(for: request(.working, message(.user))))
        #expect(ConversationActivity.row(for: request(.working, message(.user), message(.agent, "a"))) != nil)
        guard case .steps(let group) = waiting.content else { Issue.record("Not a steps line"); return }
        #expect(ConversationActivity.text(group) == "Working")
        guard case .steps(let current) = steps(isCurrent: true).content else { return }
        #expect(ConversationActivity.text(current) == "Build")
        for state in [ConversationRequestState.done, .needsYou, .stopped, .waitingToStart] {
            #expect(ConversationActivity.row(for: request(state, message(.user))) == nil)
        }
    }

    @Test(arguments: [(0, "0:00"), (42, "0:42"), (754, "12:34"), (3_725, "1:02:05"), (-3, "0:00")])
    func showsTheTime(seconds: Int, shown: String) {
        #expect(ConversationActivity.clock(TimeInterval(seconds)) == shown)
    }
}

struct ConversationFoldHoldTests {
    private func step(_ id: String) -> ConversationRecord { .init(id: id, actor: .agent, body: .step(.init(tool: "Bash", state: .finished))) }
    private func say(_ id: String) -> ConversationRecord { .init(id: id, actor: .agent, body: .message(.init(text: id))) }
    private func message(_ id: String) -> ConversationRow { .init(id: id, content: .message(say(id))) }
    private func steps(_ ids: String..., notes: [String] = [], current: Bool = false) -> ConversationRow {
        .init(id: ids[0], content: .steps(.init(steps: ids.map(step), notes: notes.map(say), isCurrent: current)))
    }
    private func request(_ rows: ConversationRow...) -> [ConversationRequest] { [.init(id: "r", state: .working, origin: .user, rows: rows)] }

    @Test("""
    @spec CHAT-4.21: When a turn ends, the application shall fold its short remarks into the steps line only once they are off screen.
    """)
    func foldsOnlyOutOfSight() {
        var hold = ConversationFoldHold()
        let open = request(message("ask"), steps("s1", "s2"), message("remark"), steps("s3", current: true))
        #expect(hold.requests(open, isOnScreen: { _ in true }) == open)
        let folded = request(message("ask"), steps("s1", "s2", "s3", notes: ["remark"]), message("answer"))
        #expect(hold.requests(folded, isOnScreen: { $0 == "remark" })
            == request(message("ask"), steps("s1", "s2"), message("remark"), steps("s3"), message("answer")))
        #expect(hold.isHolding)
        #expect(hold.requests(folded, isOnScreen: { $0 == "answer" }) == folded)
        #expect(!hold.isHolding)
        #expect(hold.requests(folded, isOnScreen: { _ in true }) == folded, "What has folded stays folded")
    }

    @Test func aConversationThatOpensFoldedStaysFolded() {
        var hold = ConversationFoldHold()
        let folded = request(message("ask"), steps("s1", "s2", notes: ["remark"]))
        #expect(hold.requests(folded, isOnScreen: { _ in true }) == folded)
    }

    @Test func aStepThatArrivesWithTheFoldIsNotLost() {
        var hold = ConversationFoldHold()
        _ = hold.requests(request(message("remark"), steps("s1")), isOnScreen: { _ in true })
        let held = hold.requests(request(steps("s1", "s2", notes: ["remark"])), isOnScreen: { _ in true })
        #expect(held == request(message("remark"), steps("s1", "s2")))
    }
}
