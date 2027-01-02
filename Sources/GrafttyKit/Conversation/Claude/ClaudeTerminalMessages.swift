import Foundation
import GrafttyProtocol

/// The messages that Chat types for the user into Claude's terminal, and what has to outlive a connection.
struct ClaudeTerminalMessages {
    struct Saved: Codable {
        /// The IDs of typed messages, by the IDs that Claude gave them.
        var names: [String: String] = [:]
        /// Claude may have these, so they are never typed again.
        var typed: [String] = []
    }

    private static let documents = "Attached documents:\n"
    private static let images = AgentChatSubmission.imageReferences([])
    private static let keptIDs = 200

    private let store: JSONFileStore<Saved>
    private var saved: Saved
    private(set) var held: ConversationHeldMessages

    init(directory: URL) throws {
        store = JSONFileStore(fileURL: directory.appendingPathComponent("typed.json"), ownsDirectory: true, posixPermissions: 0o600,
                              readData: { try PrivateFile.read(from: $0) })
        saved = try store.loadMovingAsideCorruptFile() ?? .init()
        held = try ConversationHeldMessages(directory: directory)
    }

    var names: [String: String] { saved.names }
    func wasTyped(_ id: String) -> Bool { saved.typed.contains(id) }

    mutating func willType(_ id: String) throws {
        guard !wasTyped(id) else { return }
        let before = saved
        do { try change { $0.typed = ($0.typed + [id]).suffix(Self.keptIDs) } } catch {
            saved = before
            throw error
        }
    }

    mutating func wasNotTyped(_ id: String) throws { try change { $0.typed.removeAll { $0 == id } } }

    mutating func name(_ claudeID: String, _ id: String) { try? change { $0.names[claudeID] = id } }

    mutating func hold(_ message: ConversationUserMessage) throws { try held.hold([message]) }
    mutating func forget(_ id: String) { try? held.forget(id) }

    private mutating func change(_ edit: (inout Saved) -> Void) throws {
        var changed = saved
        edit(&changed)
        saved = changed
        try store.save(changed)
    }

    /// What goes into Claude's input box.
    static func text(of message: ConversationUserMessage) -> String {
        [message.text, message.files.isEmpty ? "" : documents + message.files.joined(separator: "\n"),
         message.images.isEmpty ? "" : AgentChatSubmission.imageReferences(message.images)].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    /// The user's own words in `text`, and the names of what they attached.
    static func parts(of text: String) -> (text: String, attachments: [String]) {
        var text = text, names: [String] = []
        for (heading, name) in [(images, { _ in "Image" }), (documents, { URL(fileURLWithPath: $0).lastPathComponent })] as [(String, (String) -> String)] {
            guard let start = text.range(of: heading, options: .backwards),
                  start.lowerBound == text.startIndex || text[..<start.lowerBound].hasSuffix("\n\n") else { continue }
            let paths = text[start.upperBound...].components(separatedBy: "\n")
            guard paths.allSatisfy({ $0.hasPrefix("/") }) else { continue }
            names = paths.map(name) + names
            text = String(text[..<start.lowerBound].dropLast(start.lowerBound == text.startIndex ? 0 : 2))
        }
        return (text, names)
    }
}
