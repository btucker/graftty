import Foundation

/// The whole outputs and diffs in what Claude saved.
actor ClaudeSavedDetails {
    private let transcript: @Sendable () -> URL?
    /// A long detail is asked for in parts.
    private var last: (id: String, content: Data)?

    init(transcript: @escaping @Sendable () -> URL?) { self.transcript = transcript }

    func detail(_ recordID: String, offset: Int) -> Data? {
        if offset > 0, let last, last.id == recordID { return Data(last.content.dropFirst(offset)) }
        guard let url = transcript(), let text = try? ClaudeTranscriptImport.detail(of: recordID, at: url) else { return nil }
        let content = Data(text.utf8)
        last = (recordID, content)
        return Data(content.dropFirst(offset))
    }
}
