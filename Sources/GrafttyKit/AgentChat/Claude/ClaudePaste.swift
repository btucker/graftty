import Foundation

/// Types text into Claude's input box so that it reads as the user's own words.
///
/// Claude 2.1.358 wraps one paste of more than 800 UTF-16 units, or of four or
/// more lines, in `<pasted_content>`, which tells the model that the user did
/// not write it. Shorter consecutive pastes arrive as typed text.
///
/// It also looks for an image when a paste, or a path inside it, ends in an
/// image extension: it swaps the path for an image token and ignores the Return
/// that arrives meanwhile. A break inside the extension keeps the path as text.
enum ClaudePaste {
    static let maximumUnits = 500
    static let maximumNewlines = 2
    private static let imageExtensions = [".png", ".jpg", ".jpeg", ".gif", ".webp"]

    static func framed(_ text: String) -> String {
        pieces(text).map { "\u{1B}[200~\($0)\u{1B}[201~" }.joined()
    }

    private static func pieces(_ text: String) -> [String] {
        var pieces = [""]
        var units = 0
        var newlines = 0
        for character in text {
            let width = character.utf16.count
            let tail = (pieces[pieces.count - 1].suffix(4) + String(character)).lowercased()
            if units > 0, units + width > maximumUnits || (character.isNewline && newlines == maximumNewlines)
                || imageExtensions.contains(where: tail.hasSuffix) {
                pieces.append("")
                units = 0
                newlines = 0
            }
            pieces[pieces.count - 1].append(character)
            units += width
            if character.isNewline { newlines += 1 }
        }
        return pieces
    }

    /// A prompt without the `<pasted_content>` lines Claude records around a
    /// long paste. Its opening and closing tags carry the same ID.
    static func unwrapped(_ prompt: String) -> String {
        guard prompt.contains("<pasted_content id=") else { return prompt }
        return prompt.replacingOccurrences(
            of: #"<pasted_content id="([^"\n]+)">\n([\s\S]*?)\n</pasted_content id="\1">"#, with: "$2", options: .regularExpression
        ).trimmingCharacters(in: .newlines)
    }
}
