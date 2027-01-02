import Foundation
import GrafttyProtocol

/// The user's words and attachments, as Graftty gives them to an agent and reads them back.
struct ConversationUserMessage: Codable, Equatable, Sendable {
    typealias JSON = [String: Any]

    private static let filesHeading = "Attached documents:\n"

    let id: String
    var text: String
    /// The paths of files that the agent reads by itself.
    var files: [String] = []
    var images: [String] = []

    var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && files.isEmpty && images.isEmpty }

    var attachments: [String] { files.map { URL(fileURLWithPath: $0).lastPathComponent } + images.map { _ in "Image" } }

    func input(skills: [CodexChatDecoder.Skill]) -> [JSON] {
        words(skills: skills) + images.map { ["type": "localImage", "path": $0] }
    }

    /// With everything from `old` but its words.
    func input(skills: [CodexChatDecoder.Skill], keeping old: [JSON]) -> [JSON] {
        let words = words(skills: skills), named = Set(words.compactMap { $0["name"] as? String })
        return words + old.filter { part in
            switch part["type"] as? String {
            case "text": false
            case "skill", "mention": (part["name"] as? String).map { text.contains("$\($0)") && !named.contains($0) } ?? false
            default: true
            }
        }
    }

    private func words(skills: [CodexChatDecoder.Skill]) -> [JSON] {
        let parts = [text, files.isEmpty ? "" : Self.filesHeading + files.joined(separator: "\n")].filter { !$0.isEmpty }
        return parts.isEmpty ? [] : CodexChatDecoder.input(text: parts.joined(separator: "\n\n"), skills: skills)
    }

    init(id: String, text: String, files: [String] = [], images: [String] = []) {
        self.id = id
        self.text = text
        self.files = files
        self.images = images
    }

    init(id: String, input: [JSON]) {
        self.id = id
        text = input.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined(separator: "\n")
        images = input.filter { ["image", "localImage"].contains($0["type"] as? String) }.map { ($0["path"] ?? $0["url"]) as? String ?? "" }
        for name in input.filter({ ["skill", "mention"].contains($0["type"] as? String) }).compactMap({ $0["name"] as? String })
        where !text.contains("$\(name)") { text += (text.isEmpty ? "" : " ") + "$\(name)" }
        guard let heading = text.range(of: Self.filesHeading, options: .backwards),
              heading.lowerBound == text.startIndex || text[..<heading.lowerBound].hasSuffix("\n\n") else { return }
        let paths = text[heading.upperBound...].components(separatedBy: "\n")
        guard paths.allSatisfy({ $0.hasPrefix("/") }) else { return }
        files = paths
        text = String(text[..<heading.lowerBound].dropLast(heading.lowerBound == text.startIndex ? 0 : 2))
    }

    func record(_ delivery: ConversationMessage.Delivery, turnID: String? = nil, at: Date? = nil, startsNextTurn: Bool = false) -> ConversationRecord {
        .init(id: id, turnID: turnID, actor: .user, at: at, body: .message(.init(
            text: text, submissionID: id, delivery: delivery, startsNextTurn: startsNextTurn, attachments: attachments)))
    }
}
