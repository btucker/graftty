import Foundation
import Testing
@testable import GrafttyKit

/// Screens captured with `zmx history <session> --vt --screen` from Claude
/// Code 2.1.337 in a sandbox zmx session at 120 columns. Rows above the
/// input region are blanked so cursor positions stay valid.
@Suite("@spec AGENT-6.224: When reading the Claude input box, the application shall treat faint placeholder text as empty, rejoin soft-wrapped lines, keep typed newlines, and report pasted-content tokens as opaque and missing boxes as unreadable.")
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
