import Foundation
import GrafttyProtocol

/// What the app asks a helper, next to `HelperCoreRequest`, which never changes. One without a known part came from a
/// newer app.
struct ChatHelperRequest: Codable, Sendable, Equatable {
    struct Follow: Codable, Sendable, Equatable {
        /// The log and number of the last event that the app has.
        var log: String?
        var after: Int?
    }

    struct Perform: Codable, Sendable, Equatable {
        let id: UUID
        let command: ConversationCommand
        /// Who wrote the text of the command.
        var author = ChatHelperQueue.Author.user
    }

    var follow: Follow?
    var perform: Perform?
}

/// What a helper sends, except for `HelperCoreState`.
struct ChatHelperReply: Codable, Sendable, Equatable {
    struct Following: Codable, Sendable, Equatable {
        let log: String
        /// The app keeps what it has. Otherwise the whole history follows.
        let isResumed: Bool
        /// The IDs of the messages that Claude saved under another, by that one.
        var names: [String: String]?
    }

    struct Performed: Codable, Sendable, Equatable {
        let id: UUID
        let outcome: ConversationOutcome
    }

    var following: Following?
    var event: ChatHelperLog.Entry?
    /// Everything that the app missed has been sent.
    var isCaughtUp: Bool?
    var performed: Performed?
    var isUnsupported: Bool?
}
