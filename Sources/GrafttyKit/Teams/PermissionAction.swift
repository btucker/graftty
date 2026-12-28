import Foundation

/// What a permission prompt asks for, as the rest of "Claude wants to …".
/// Uses the words Chat uses for a step that waits for permission.
public enum PermissionAction {
    /// The sidebar row and the banner show one line of this.
    static let maxLength = 120

    /// From a Claude hook payload. Nil when it names no tool.
    public static func phrase(stdinJSON: [String: Any]) -> String? {
        guard let name = stdinJSON["tool_name"] as? String, !name.isEmpty else { return nil }
        let input = stdinJSON["tool_input"] as? [String: Any] ?? [:]
        let (kind, text) = ClaudeTranscriptDecoder.describe(name: name, input: input)
        switch kind {
        case .command: return text.isEmpty ? nil : line("run \(text)")
        case .fileChange: return line("edit \(fileName(text))")
        default:
            if name == "Read", let path = input["file_path"] as? String { return line("read \(fileName(path))") }
            return line("use \(text)")
        }
    }

    /// One line, without characters that attention text refuses, shortened to fit.
    /// Nil when nothing is left. The host applies it again to what a hook sends.
    static func line(_ text: String) -> String? {
        let visible = BidiOverrides.stripping(text).unicodeScalars.map { scalar in
            scalar.properties.generalCategory == .control || scalar.properties.isWhitespace ? " " : Character(scalar)
        }
        let words = String(visible).split(separator: " ").joined(separator: " ")
        guard Attention.isValidText(String(words.prefix(maxLength))) else { return nil }
        return words.count > maxLength ? words.prefix(maxLength - 1) + "…" : words
    }

    static func fileName(_ path: String) -> String {
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? path : name
    }
}
