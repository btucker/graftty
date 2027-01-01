import Foundation

public enum ConversationFolding {
    /// Whether `text` is a passing remark that folds with the steps around it.
    public static func isNote(_ text: String, followedByStep: Bool, finalAnswer: ConversationMessage.Evidence?) -> Bool {
        false
    }
}
