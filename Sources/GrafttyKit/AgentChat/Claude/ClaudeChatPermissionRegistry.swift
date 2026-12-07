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
    public let hookPID: Int32

    public init(requestID: String, secret: String, sessionID: String, paneSessionName: String?,
                toolName: String, toolInput: [String: String], hookPID: Int32) {
        self.requestID = requestID
        self.secret = secret
        self.sessionID = sessionID
        self.paneSessionName = paneSessionName
        self.toolName = toolName
        self.toolInput = toolInput
        self.hookPID = hookPID
    }
}

/// The host's answer to a registration or poll.
public enum ChatPermissionState: Codable, Sendable, Equatable {
    /// This host has no Chat; the terminal keeps the prompt.
    case unsupported
    case pending
    case allow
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
    private var observers: [UUID: AsyncStream<Void>.Continuation] = [:]

    public init(isAlive: @escaping @Sendable (Int32) -> Bool = { TeamPresenceMonitor.kernelIsAlive($0) }) {
        self.isAlive = isAlive
    }

    public func register(_ request: ChatPermissionRequest) -> ChatPermissionState {
        if let existing = entries[request.requestID] {
            return existing.request.secret == request.secret ? existing.decision ?? .pending : .gone
        }
        entries[request.requestID] = Entry(request: request)
        order.append(request.requestID)
        signal()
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
        signal()
    }

    /// Undecided requests for one Claude session, oldest first.
    public func pending(sessionID: String) -> [ChatPermissionRequest] {
        prune()
        return order.compactMap { entries[$0] }
            .filter { $0.decision == nil && $0.request.sessionID == sessionID }
            .map(\.request)
    }

    /// Records Chat's answer. Fails when the request is gone or already decided.
    public func decide(requestID: String, decision: AgentChatDecision) -> Bool {
        prune()
        guard entries[requestID]?.decision == nil, entries[requestID] != nil else { return false }
        entries[requestID]?.decision = switch decision {
        case .accept, .acceptForSession: .allow
        case .decline, .cancel: .deny(message: Self.declineMessage)
        }
        signal()
        return true
    }

    /// Yields after every registration, withdrawal, decision, or prune.
    public func changes() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        observers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(id) }
        }
        return stream
    }

    private func removeObserver(_ id: UUID) {
        observers[id] = nil
    }

    private func prune() {
        let dead = order.filter { entries[$0].map { !isAlive($0.request.hookPID) } ?? true }
        guard !dead.isEmpty else { return }
        dead.forEach(remove)
        signal()
    }

    private func remove(_ requestID: String) {
        entries[requestID] = nil
        order.removeAll { $0 == requestID }
    }

    private func signal() {
        for observer in observers.values { observer.yield() }
    }
}
