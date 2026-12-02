/// Provider observation is independent of assignment completion and viewer transport.
public enum AgentProcessObservation: String, Codable, Sendable, Hashable {
    case reachable, disconnected, exited
}

public enum AgentTextPreview {
    /// Stop at a Unicode scalar boundary and keep the UTF-8 payload within budget.
    public static func prefix(_ text: String, bytes: Int) -> String {
        let limit = max(0, bytes)
        guard limit > 0 else { return "" }
        let utf8 = text.utf8
        if utf8.count <= limit { return text }
        var end = utf8.index(utf8.startIndex, offsetBy: limit)
        // Step back over UTF-8 continuation bytes (10xxxxxx) to land on a scalar start.
        while end > utf8.startIndex, (utf8[end] & 0xC0) == 0x80 {
            utf8.formIndex(before: &end)
        }
        return String(text[..<end])
    }
}
