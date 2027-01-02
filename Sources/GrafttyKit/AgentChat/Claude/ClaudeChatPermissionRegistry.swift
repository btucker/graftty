import Foundation
import GrafttyProtocol

/// A Claude tool call waiting on permission, registered by the
/// `PermissionRequest` hook so Chat can answer it.
public struct ChatPermissionRequest: Codable, Sendable, Equatable {
    public let requestID: String
    /// Known only to the hook process and the host, so no other process can
    /// collect or withdraw the decision.
    public let secret: String
    public let sessionID: String
    public let paneSessionName: String?
    public let toolName: String
    /// The tool input's top-level string values, each cut to 4 KB.
    public let toolInput: [String: String]
    public let questions: [AgentChatQuestion]?
    public let hookPID: Int32
    /// Identifies the tool call, which Claude does not name in the request.
    public var toolCallKey: String?
    /// Set when a subagent asks. Its calls are not in the session's transcript.
    public var subagentID: String?
    /// The whole tool input as JSON. Nil from an older hook, and when it is too long.
    public var wholeInput: Data?

    public init(requestID: String, secret: String, sessionID: String, paneSessionName: String?,
                toolName: String, toolInput: [String: String], hookPID: Int32, questions: [AgentChatQuestion]? = nil) {
        self.requestID = requestID
        self.secret = secret
        self.sessionID = sessionID
        self.paneSessionName = paneSessionName
        self.toolName = toolName
        self.toolInput = toolInput
        self.hookPID = hookPID
        self.questions = questions
    }
}

/// The host's answer to a registration or poll.
public enum ChatPermissionState: Codable, Sendable, Equatable {
    /// This host has no Chat; the terminal keeps the prompt.
    case unsupported
    case pending
    case allow
    case answers([String: String])
    case deny(message: String)
    /// Unknown, withdrawn, already collected, or a wrong secret.
    case gone
}

/// Pending Claude permission requests, shared by every Claude Chat session
/// on the host. Only the host decides: a decision lives here and is released
/// to the hook that registered it, never through a file another process
/// could write.
public actor ClaudeChatPermissionRegistry {
    static let declineMessage = "Declined from Graftty Chat."

    private struct Entry {
        let request: ChatPermissionRequest
        var decision: ChatPermissionState?
    }

    private let isAlive: @Sendable (Int32) -> Bool
    private var entries: [String: Entry] = [:]
    private var order: [String] = []

    public init(isAlive: @escaping @Sendable (Int32) -> Bool = { TeamPresenceMonitor.kernelIsAlive($0) }) {
        self.isAlive = isAlive
    }

    public func register(_ request: ChatPermissionRequest) -> ChatPermissionState {
        if let existing = entries[request.requestID] {
            return existing.request.secret == request.secret ? existing.decision ?? .pending : .gone
        }
        entries[request.requestID] = Entry(request: request)
        order.append(request.requestID)
        return .pending
    }

    /// Releases a decision once, to the matching secret.
    public func poll(requestID: String, secret: String) -> ChatPermissionState {
        prune()
        guard let entry = entries[requestID], entry.request.secret == secret else { return .gone }
        guard let decision = entry.decision else { return .pending }
        remove(requestID)
        return decision
    }

    public func withdraw(requestID: String, secret: String) {
        guard entries[requestID]?.request.secret == secret else { return }
        remove(requestID)
    }

    /// Undecided requests for one Claude session, oldest first.
    public func pending(sessionID: String) -> [ChatPermissionRequest] {
        prune()
        return order.compactMap { entries[$0] }
            .filter { $0.decision == nil && $0.request.sessionID == sessionID }
            .map(\.request)
    }

    /// Requests for one Claude session that Chat answered and whose hooks
    /// have not collected the answer yet.
    public func answered(sessionID: String) -> [ChatPermissionRequest] {
        prune()
        return order.compactMap { entries[$0] }
            .filter { $0.decision != nil && $0.request.sessionID == sessionID }
            .map(\.request)
    }

    /// Records Chat's answer. Fails when the request is gone or already decided.
    public func decide(requestID: String, decision: AgentChatDecision, note: String? = nil) -> Bool {
        prune()
        guard let entry = entries[requestID], entry.decision == nil else { return false }
        let question = entry.request.toolName == "AskUserQuestion"
        switch decision {
        case .answers(let answers):
            guard question, let questions = entry.request.questions,
                  AgentChatQuestion.accepts(answers, for: questions) || note != nil && answers.isEmpty else { return false }
            entries[requestID]?.decision = .answers(Self.text(of: answers, note: note, for: questions))
        case .accept, .acceptForSession:
            guard !question else { return false }
            entries[requestID]?.decision = .allow
        case .decline, .cancel:
            guard !question else { return false }
            entries[requestID]?.decision = .deny(message: note.map { "The user said no. They said: \($0)" } ?? Self.declineMessage)
        }
        return true
    }

    /// The hook gives Claude only answers, so a note goes with the first one.
    static func text(of answers: [String: [String]], note: String?, for questions: [AgentChatQuestion]) -> [String: String] {
        var text = answers.mapValues { $0.joined(separator: ", ") }
        if let note, let first = questions.first?.id { text[first] = text[first].map { "\($0) (\(note))" } ?? note }
        return text
    }

    private func prune() {
        order.filter { entries[$0].map { !isAlive($0.request.hookPID) } ?? true }.forEach(remove)
    }

    private func remove(_ requestID: String) {
        entries[requestID] = nil
        order.removeAll { $0 == requestID }
    }
}
