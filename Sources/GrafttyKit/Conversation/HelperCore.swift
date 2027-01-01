import Foundation
import GrafttyProtocol

/// The part of the helper's protocol that never changes. A running helper
/// outlives app updates, so any later app must still read and answer it.
/// Newer features use a separate message type.
public enum HelperCoreRequest: Codable, Sendable, Equatable {
    case state
    case answer(askID: String, answerID: String, decision: AgentChatDecision)
    case stop
    case move(AgentMove)
}

public struct HelperCoreState: Codable, Sendable, Equatable {
    public static let currentCore = 1

    public let core: Int
    public let sessionID: String
    public let build: String
    public let claudeVersion: String?
    public let isIdle: Bool
    public let background: [String]
    public let openAsks: [ConversationRecord]
    public let placement: String

    public init(core: Int = Self.currentCore, sessionID: String, build: String, claudeVersion: String?, isIdle: Bool,
                background: [String], openAsks: [ConversationRecord], placement: String) {
        self.core = core
        self.sessionID = sessionID
        self.build = build
        self.claudeVersion = claudeVersion
        self.isIdle = isIdle
        self.background = background
        self.openAsks = openAsks
        self.placement = placement
    }
}
