import Foundation
import Testing
@testable import GrafttyKit

/// Screens captured with `zmx history <session> --vt --screen` from Claude
/// Code 2.1.337 in a sandbox zmx session at 120 columns. Rows above the
/// input region are blanked so cursor positions stay valid.
@Suite("@spec AGENT-6.224: When reading the Claude input box, the application shall treat faint placeholder text as empty, also with Claude's cursor on its first letter, rejoin soft-wrapped lines, keep typed newlines, and report pasted-content tokens as opaque, a draft too tall for the screen or for Claude's box as clipped, and missing boxes as unreadable.")
struct ClaudeInputBoxParserTests {
    private func box(_ name: String) throws -> ClaudeInputBox {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("ChatFixtures/claude/screens/\(name).vt")
        return ClaudeInputBoxParser.parse(vt: String(decoding: try Data(contentsOf: url), as: UTF8.self))
    }

    @Test func placeholderIsEmpty() throws {
        #expect(try box("empty-placeholder") == .empty)
    }

    @Test func singleLineDraft() throws {
        #expect(try box("single-line") == .draft("fix the login bug"))
    }

    @Test func typedNewlinesAreKept() throws {
        #expect(try box("multi-line") == .draft("first line\nsecond line"))
        #expect(try box("hard-newline-short-lines") == .draft("a\nb\nc"))
    }

    @Test func softWrappedLinesRejoin() throws {
        #expect(try box("word-wrapped") == .draft(
            "Please refactor the session restore code so that every pane remembers its scroll position "
                + "and its working directory across restarts, then add tests for both"
        ))
    }

    @Test func vimNormalModeDraftReads() throws {
        #expect(try box("vim-normal") == .draft("draft in normal mode"))
    }

    @Test func pastedContentIsOpaque() throws {
        #expect(try box("pasted-token") == .opaque("[Pasted text #1 +29 lines]"))
        #expect(ClaudeInputBoxParser.isPastedTextToken("[Pasted text #1 +29 lines]"))
        #expect(!ClaudeInputBoxParser.isPastedTextToken("xyz[Pasted text #1 +29 lines]"))
        #expect(!ClaudeInputBoxParser.isPastedTextToken("[Image #1]"))
    }

    /// Claude Code 2.1.358 draws a named session's name in the box's top border.
    @Test func aNamedSessionsBoxReads() {
        let rule = String(repeating: "─", count: 60)
        let named = String(repeating: "─", count: 36) + " add-next-low-function ─"
        func parse(_ input: String) -> ClaudeInputBox {
            ClaudeInputBoxParser.parse(vt: "⏺ A reply\r\n\r\n\(named)\r\n\(input)\r\n\(rule)\r\n  status")
        }
        #expect(parse("❯\u{A0}\u{1B}[2myes, commit src and test\u{1B}[0m") == .empty)
        #expect(parse("❯\u{A0}fix the login bug") == .draft("fix the login bug"))
    }

    private func screen(_ text: String) -> String {
        let rule = String(repeating: "─", count: 60)
        return "\(rule)\r\n❯\u{A0}\(text)\r\n\(rule)\r\n  status"
    }

    /// Claude Code 2.1.358 draws its cursor over the first letter of the placeholder when the pane has the focus or
    /// something was typed since.
    @Test func aPlaceholderUnderTheCursorIsEmpty() {
        let box = screen("\u{1B}[0m\u{1B}[7mr\u{1B}[0m\u{1B}[2mun the tests\u{1B}[0m")
        #expect(ClaudeInputBoxParser.parse(vt: box) == .empty)
        #expect(ClaudeInputBoxParser.suggestion(vt: box) == "run the tests")
    }

    /// As zmx dumps them: a letter with marks, or an emoji and the blank beside it, is several characters in one place.
    @Test(arguments: [
        ("\u{0E17}\u{0E35}\u{0E48}", "\u{0E40}\u{0E2B}\u{0E25}\u{0E37}\u{0E2D}"),
        ("\u{0939}\u{093E}\u{0901}", ", commit"),
        ("e\u{0301}", "tudie les tests"),
        ("\u{2764}\u{FE0F} ", " ship it"),
    ])
    func aPlaceholderWhoseFirstLetterHasSeveralCharactersIsEmpty(first: String, rest: String) {
        let box = screen("\u{1B}[0m\u{1B}[7m\(first)\u{1B}[0m\u{1B}[2m\(rest)\u{1B}[0m")
        #expect(ClaudeInputBoxParser.parse(vt: box) == .empty)
        #expect(ClaudeInputBoxParser.suggestion(vt: box) == first + rest)
    }

    /// Claude Code 2.1.358 in a pane of 34 columns.
    @Test(arguments: ["\u{1B}[7mc\u{1B}[0m\u{1B}[2mommit src and test, then open …\u{1B}[0m", "\u{1B}[2mcommit src and test, then open …\u{1B}[0m"])
    func aSuggestionCutToFitTheBoxIsNotOffered(text: String) {
        #expect(ClaudeInputBoxParser.parse(vt: screen(text)) == .empty)
        #expect(ClaudeInputBoxParser.suggestion(vt: screen(text)) == nil)
    }

    @Test(arguments: [
        ("one letter", "r\u{1B}[7m \u{1B}[0m", "r"),
        ("one letter, cursor on it", "\u{1B}[7mr\u{1B}[0m", "r"),
        ("one letter that Claude completes", "r\u{1B}[7mu\u{1B}[0m\u{1B}[2mn the tests\u{1B}[0m", "run the tests"),
        ("one letter that Claude completes, no cursor", "r\u{1B}[2mun the tests\u{1B}[0m", "run the tests"),
        ("one letter after a space that Claude completes", " \u{1B}[7mr\u{1B}[0m\u{1B}[2mun\u{1B}[0m", " run"),
        ("cursor at the start", "\u{1B}[7mr\u{1B}[0mun the tests", "run the tests"),
    ])
    func typedTextUnderTheCursorIsADraft(what: String, text: String, draft: String) {
        #expect(ClaudeInputBoxParser.parse(vt: screen(text)) == .draft(draft))
        #expect(ClaudeInputBoxParser.suggestion(vt: screen(text)) == nil)
    }

    /// A name about as wide as the pane leaves one dash before it, or none.
    @Test(arguments: ["─ fix-login-restore ─", " fix-login-restore ─", " this is a very long session name tha… ─"])
    func aBoxWhoseNameFillsItsBorderReads(_ named: String) {
        let rule = String(repeating: "─", count: named.count)
        #expect(ClaudeInputBoxParser.parse(vt: "\(named)\r\n❯\u{A0}fix it\r\n\(rule)") == .draft("fix it"))
        // A draft can quote such a border.
        #expect(ClaudeInputBoxParser.parse(vt: "\(named)\r\n❯\u{A0}── a ─\r\n  ── b ─\r\n  c\r\n\(rule)") == .draft("── a ─\n── b ─\nc"))
    }

    @Test func aBoxTallerThanTheScreenShowsItsEnd() {
        let rule = String(repeating: "─", count: 40)
        #expect(ClaudeInputBoxParser.parse(vt: "  second line\r\n\r\n  last line\r\n\(rule)\r\n  status") == .clipped("  second line\n\n  last line"))
        #expect(ClaudeInputBoxParser.parse(vt: "❯ first line\r\n  last line\r\n\(rule)") == .clipped("❯ first line\n  last line"))
        #expect(ClaudeInputBoxParser.parse(vt: "⏺ A reply\r\n  more\r\n\(rule)") == .unreadable)
    }

    /// Claude Code 2.1.358 shows only the last rows of a long draft, and counts the others in the top border. A named
    /// session's name follows the count, without dashes between them in a narrow pane.
    @Test(arguments: [
        "─── ↑ 26 more ──────────────────────────────────────────────",
        "─── ↑ 26 more ────────────────────────────────── fix-login ─",
        "─── ↑ 33 more  fix-lo… ─",
    ])
    func aBoxThatScrolledShowsItsEnd(scrolled: String) {
        let rule = String(repeating: "─", count: scrolled.count)
        func parse(_ rows: String) -> ClaudeInputBox { ClaudeInputBoxParser.parse(vt: "⏺ A reply\r\n\r\n\(rows)\r\n  status") }
        #expect(parse("\(scrolled)\r\n  line 38\r\n\r\n  line 39\r\n\(rule)") == .clipped("  line 38\n\n  line 39"))
        #expect(parse("\(scrolled)\r\n  line 38\r\n─── ↓ 3 more \(rule)") == .unreadable)
    }

    @Test func aPermissionDialogIsUnreadable() throws {
        #expect(try box("permission-dialog") == .unreadable)
        #expect(ClaudeInputBoxParser.parse(vt: "") == .unreadable)
    }
}

@Suite("TerminalScreenRows")
struct TerminalScreenRowsTests {
    @Test func truecolorParametersAreNotFaint() {
        let rows = TerminalScreenRows(vt: "\u{1B}[38;2;2;2;2mA\u{1B}[2mB\u{1B}[22mC\u{1B}[2;38;5;2mD\u{1B}[0mE")
        #expect(rows.text(0) == "ABCDE")
        #expect(rows.rows[0].map(\.faint) == [false, true, false, true, false])
    }

    @Test func cursorMovesAndSkippedSequences() {
        let rows = TerminalScreenRows(
            vt: "a\u{1B}[2Cb\u{1B}]0;title\u{07}\u{1B}(B\u{1B}[>4;2m\u{1B}[=5;1uc\nxy\u{1B}[1;6Hz\u{1B}[3;2Hq"
        )
        #expect(rows.text(0) == "a  bcz")
        #expect(rows.text(1) == "xy")
        #expect(rows.text(2) == " q")
    }
}
