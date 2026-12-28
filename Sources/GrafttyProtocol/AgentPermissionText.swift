/// The text of an open permission request. The app shows the requested action.
/// A notification does not: a lock screen can show it, and a command can hold a secret.
public enum AgentPermissionText {
    private static let separator = " wants to "

    public static func text(agent: String, action: String?) -> String {
        action.map { agent + separator + $0 } ?? "\(agent) needs permission"
    }

    /// The same request without its action. Other text is returned as it is.
    public static func withoutAction(_ text: String) -> String {
        guard let range = text.firstRange(of: separator) else { return text }
        return self.text(agent: String(text[..<range.lowerBound]), action: nil)
    }
}
