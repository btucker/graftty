import Foundation

enum ConversationOwnText {
    private static let longest = 700
    private static let mostLines = 9
    private static let shownLines = 8
    private static let shownCharacters = 600
    private static let longestWord = 60

    /// The first lines of a long message, and nil for one that shows whole.
    static func beginning(of text: String) -> String? {
        let lines = text.split(maxSplits: mostLines, omittingEmptySubsequences: false) { $0.isNewline }
        guard lines.count > mostLines || text.utf16.count > longest else { return nil }
        let first = lines.prefix(shownLines).joined(separator: "\n")
        guard first.count > shownCharacters else { return first == text ? nil : first }
        let cut = first.prefix(shownCharacters)
        let word = cut.suffix(longestWord).lastIndex(where: \.isWhitespace).map { cut[..<$0] } ?? cut
        return word.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
