import Foundation

/// What Claude Code's input box holds.
enum ClaudeInputBox: Equatable, Sendable {
    case empty
    case draft(String)
    /// No input box on screen, for example while a dialog is open.
    case unreadable
    /// The box holds content Chat cannot reproduce, such as a pasted-text
    /// token. The value is the box's text as drawn.
    case opaque(String)
}

/// Reads the input box from a screen dump. The box is the region between two
/// full-width `─` rules: a `❯` line, then continuation lines indented by two
/// columns. Claude wraps at word boundaries, so a break is a soft wrap when
/// the next line's first word could not have fit on the line before it.
enum ClaudeInputBoxParser {
    static func parse(vt: String) -> ClaudeInputBox {
        parse(TerminalScreenRows(vt: vt))
    }

    static func parse(_ screen: TerminalScreenRows) -> ClaudeInputBox {
        let texts = screen.rows.indices.map(screen.text)
        let rules = texts.indices.filter { isRule(texts[$0]) }
        guard let bottom = rules.last,
              let top = rules.last(where: { $0 < bottom - 1 }), rules.allSatisfy({ $0 <= top || $0 == bottom }),
              texts[top + 1].hasPrefix("❯") else { return .unreadable }
        let width = texts[top].count - 2
        let lines = (top + 1..<bottom).map { index -> (text: String, cells: ArraySlice<TerminalScreenRows.Cell>) in
            let cells = screen.rows[index].dropFirst(2)
            var text = String(texts[index].dropFirst(2))
            if index == top + 1 { text = text.trimmingPrefix(while: { $0 == "\u{00A0}" }) }
            return (text, cells)
        }
        let visible = lines.flatMap(\.cells).filter { !$0.char.isWhitespace }
        // The placeholder is the only faint text the box shows.
        if visible.isEmpty || visible.allSatisfy(\.faint) { return .empty }

        var draft = lines[0].text
        for (previous, line) in zip(lines, lines.dropFirst()) {
            let firstWord = line.text.prefix { $0 != " " }
            let wrapped = previous.text.count + 1 + firstWord.count > width
            draft += (wrapped ? " " : "\n") + line.text
        }
        if lines.contains(where: { $0.text.range(of: pastedToken, options: .regularExpression) != nil }) {
            return .opaque(draft)
        }
        return .draft(draft)
    }

    /// Whether `text` is nothing but the token Claude draws for one long
    /// pasted text.
    static func isPastedTextToken(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .range(of: #"^\[Pasted text #\d+[^\]]*\]$"#, options: .regularExpression) != nil
    }

    private static let pastedToken = #"\[(Pasted text|Image) #\d+[^\]]*\]"#

    private static func isRule(_ text: String) -> Bool {
        text.count >= 20 && text.allSatisfy { $0 == "─" }
    }
}

private extension String {
    func trimmingPrefix(while predicate: (Character) -> Bool) -> String {
        String(drop(while: predicate))
    }
}
