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
    /// The draft is too tall for the screen or the box, so only its last rows show. The value is those rows as drawn.
    case clipped(String)
}

/// Reads the input box from a screen dump. The box is the region between two
/// full-width `─` rules: a `❯` line, then continuation lines indented by two
/// columns. In a named session the upper rule contains the name. Claude wraps
/// at word boundaries, so a break is a soft wrap when the next line's first
/// word could not have fit on the line before it.
enum ClaudeInputBoxParser {
    static func parse(vt: String) -> ClaudeInputBox {
        parse(TerminalScreenRows(vt: vt))
    }

    static func parse(_ screen: TerminalScreenRows) -> ClaudeInputBox {
        read(screen).box
    }

    /// The message that Claude suggests, which its empty box shows in faint text.
    static func suggestion(vt: String) -> String? {
        guard let faint = read(TerminalScreenRows(vt: vt)).faintText, !hints.contains(where: faint.hasPrefix) else { return nil }
        let isCutToFit = faint.hasSuffix("…")
        return isCutToFit ? nil : faint
    }

    /// What Claude shows in an empty box when it has nothing to suggest.
    private static let hints = ["Try \"", "Press up to edit", "Message @", "Type /", "Taking your message back"]

    private static func read(_ screen: TerminalScreenRows) -> (box: ClaudeInputBox, faintText: String?) {
        let texts = screen.rows.indices.map(screen.text)
        let rules = texts.indices.filter { isRule(texts[$0]) }
        if let bottom = rules.first, rules.count == 1, bottom > 0, (0..<bottom).allSatisfy({ row in
            texts[row].isEmpty || texts[row].hasPrefix("  ") || (row == 0 && texts[row].hasPrefix("❯"))
        }) {
            return (.clipped(texts[..<bottom].joined(separator: "\n")), nil)
        }
        if let bottom = rules.last, let top = texts[..<bottom].lastIndex(where: isScrolledRule), top + 1 < bottom,
           texts[(top + 1)..<bottom].allSatisfy({ $0.isEmpty || $0.hasPrefix("  ") }) {
            return (.clipped(texts[(top + 1)..<bottom].joined(separator: "\n")), nil)
        }
        guard let bottom = rules.last,
              let top = texts.indices.last(where: { $0 < bottom - 1 && (isRule(texts[$0]) || isNamedRule(texts[$0])) }),
              rules.allSatisfy({ $0 <= top || $0 == bottom }),
              texts[top + 1].hasPrefix("❯") else { return (.unreadable, nil) }
        let width = texts[bottom].count - 2
        let lines = (top + 1..<bottom).map { index -> (text: String, cells: ArraySlice<TerminalScreenRows.Cell>) in
            let cells = screen.rows[index].dropFirst(2)
            var text = String(texts[index].dropFirst(2))
            if index == top + 1 { text = text.trimmingPrefix(while: { $0 == "\u{00A0}" }) }
            return (text, cells)
        }
        let visible = lines.flatMap(\.cells).filter { !$0.char.isWhitespace }
        if visible.isEmpty { return (.empty, nil) }

        var draft = lines[0].text
        for (previous, line) in zip(lines, lines.dropFirst()) {
            let firstWord = line.text.prefix { $0 != " " }
            let wrapped = previous.text.count + 1 + firstWord.count > width
            draft += (wrapped ? " " : "\n") + line.text
        }
        // Claude's cursor can cover the first letter of the placeholder, which isn't faint then. Only typed text has others.
        // A letter with marks, or an emoji, fills several cells here.
        let underCursor = lines[0].cells.prefix { $0.inverse && !$0.char.isWhitespace }
        let rest = visible.dropFirst(underCursor.count)
        if !rest.isEmpty, rest.allSatisfy(\.faint) { return (.empty, draft) }
        if lines.contains(where: { $0.text.range(of: pastedToken, options: .regularExpression) != nil }) {
            return (.opaque(draft), nil)
        }
        return (.draft(draft), nil)
    }

    /// Whether Escape would leave a vim mode instead of interrupting the turn.
    /// Claude names the mode under the input box, except in normal mode.
    static func escapeLeavesVimMode(vt: String) -> Bool {
        let screen = TerminalScreenRows(vt: vt)
        let texts = screen.rows.indices.map(screen.text)
        guard let bottom = texts.lastIndex(where: isRule) else { return false }
        return texts[(bottom + 1)...].contains {
            $0.range(of: #"^\s*-- (INSERT|VISUAL)[A-Z ]* --"#, options: .regularExpression) != nil
        }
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

    /// The box's top border while rows above it are hidden, such as `─── ↑ 26 more ───`, or `─── ↑ 26 more ── fix-login ─`
    /// in a named session. A narrow pane leaves no dashes before the name.
    private static func isScrolledRule(_ text: String) -> Bool {
        text.range(of: #"^─+ ↑ \d+ more .*─$"#, options: .regularExpression) != nil
    }

    /// The box's top border in a named session, such as `──── fix-login ─`.
    /// A name about as wide as the pane leaves no dashes before it.
    private static func isNamedRule(_ text: String) -> Bool {
        text.range(of: #"^─* \S.* ─+$"#, options: .regularExpression) != nil
    }
}

private extension String {
    func trimmingPrefix(while predicate: (Character) -> Bool) -> String {
        String(drop(while: predicate))
    }
}
