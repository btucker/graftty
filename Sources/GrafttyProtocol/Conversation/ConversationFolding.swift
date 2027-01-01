import Foundation

public enum ConversationFolding {
    private static let maximumNoteLength = 200

    /// Whether `text` is a passing remark that folds with the steps around it.
    /// When in doubt the answer is no, so that the text stays visible.
    public static func isNote(_ text: String, followedByStep: Bool, finalAnswer: ConversationMessage.Evidence?) -> Bool {
        guard followedByStep, finalAnswer == nil else { return false }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.prefix(maximumNoteLength + 1).count <= maximumNoteLength else { return false }
        let marks = ["?", "？", "://", "www.", "](", "```", "~~~", "|"]
        guard !marks.contains(where: text.contains) else { return false }
        return text.components(separatedBy: .newlines).allSatisfy { line in
            let line = line.trimmingCharacters(in: .whitespaces)
            return !line.isEmpty && line.range(of: #"^([-*+•]\s|\d+[.)]\s|#|>)"#, options: .regularExpression) == nil
        }
    }
}
