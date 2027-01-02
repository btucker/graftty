import Foundation
import GrafttyProtocol

/// The messages for one Claude, and what became of each. Other programs can change the file, so nothing in it is ever
/// ready to send.
struct ChatHelperQueue {
    enum Author: Codable, Sendable, Equatable { case user, graftty, agent(String) }

    enum State: String, Codable {
        case waiting, given, seen, takenBack, held, uncertain

        init(from decoder: Decoder) throws {
            self = try Self(rawValue: decoder.singleValueContainer().decode(String.self)) ?? .uncertain
        }

        var isFinal: Bool { self == .seen || self == .takenBack }
    }

    struct Message: Codable, Equatable {
        let id: String
        var text: String
        var attachments: [String] = []
        var startsNextTurn = false
        var author = Author.user
        var state = State.waiting
        /// Claude ignores an ID that it had before, even of a message that it dropped. So a message that it gets again has a new one.
        var claudeID: String?

        /// Why the user can't send it once it is held and its files are gone.
        var blocked: String? { othersWords ?? lostFiles }

        /// Why the user can't send it even with its files.
        var othersWords: String? {
            switch author {
            case .agent: return "This came from another agent, so it can't be sent as yours."
            case .graftty: return "Graftty wrote this, so it can't be sent as yours."
            case .user: return nil
            }
        }

        private var lostFiles: String? {
            switch attachments {
            case []: return nil
            case ["Image"]: return "It had a screenshot that Graftty no longer has. Send it again with the screenshot."
            case let names where names.count == 1: return "It had a file that Graftty no longer has. Send it again with the file."
            default: return "It had files that Graftty no longer has. Send it again with the files."
            }
        }
    }

    private(set) var messages: [Message] = []
    private let store: JSONFileStore<[Message]>

    init(file: URL) {
        store = JSONFileStore(fileURL: file)
        do {
            messages = try store.decode(PrivateFile.read(from: file))
        } catch CocoaError.fileReadNoSuchFile {
            return
        } catch {
            _ = try? store.moveAsideCorruptFile()
        }
        for index in messages.indices {
            switch messages[index].state {
            case .waiting: messages[index].state = .held
            case .given: messages[index].state = .uncertain
            case .seen, .takenBack, .held, .uncertain: break
            }
        }
    }

    subscript(id: String) -> Message? { messages.first { $0.id == id } }

    /// The IDs of its messages, by the ones that Claude has.
    var names: [String: String] { messages.reduce(into: [:]) { if let claudeID = $1.claudeID { $0[claudeID] = $1.id } } }

    /// Takes the place of a message with its ID.
    mutating func add(_ message: Message) throws { try save(messages.filter { $0.id != message.id } + [message]) }

    mutating func change(_ id: String, _ edit: (inout Message) -> Void) throws {
        guard let index = messages.firstIndex(where: { $0.id == id }) else { return }
        var changed = messages
        edit(&changed[index])
        if changed[index].state.isFinal { changed[index].text = "" }
        try save(changed)
    }

    private mutating func save(_ messages: [Message]) throws {
        try store.save(messages)
        self.messages = messages
    }
}
