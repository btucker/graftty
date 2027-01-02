import Foundation

/// What waits for an agent's usage limit to reset. The connection that holds it sends what it releases.
public struct ConversationLimitWait: Sendable {
    public enum Release: Equatable, Sendable {
        /// In the order the user sent them.
        case messages([String])
        case continuation
    }

    private struct Pause {
        var resetsAt: Date
        var isContinuing = false
        var messages: [String] = []
    }

    private enum Phase {
        case free
        case paused(Pause)
        case ended
    }

    /// What a connection sends to go on without a message from the user.
    public static let continuation = "Continue where you stopped."

    private let now: @Sendable () -> Date
    private var phase = Phase.free

    public init(now: @escaping @Sendable () -> Date = { Date() }) { self.now = now }

    /// A message that waits goes out in place of the continuation.
    public var continuesAt: Date? {
        if case .paused(let pause) = phase, pause.isContinuing, pause.messages.isEmpty { pause.resetsAt } else { nil }
    }

    /// Nil for a message that doesn't wait.
    public func waitsUntil(_ id: String) -> Date? {
        if case .paused(let pause) = phase, pause.messages.contains(id) { pause.resetsAt } else { nil }
    }

    /// When to call `release`. Nil while nothing waits.
    public var wakesAt: Date? {
        if case .paused(let pause) = phase, pause.isContinuing || !pause.messages.isEmpty { pause.resetsAt } else { nil }
    }

    /// Without a reset time that lies ahead, an earlier one stays.
    public mutating func limitReached(resetsAt: Date?) {
        guard let resetsAt, resetsAt > now() else { return }
        switch phase {
        case .free: phase = .paused(.init(resetsAt: resetsAt))
        case .paused: change { $0.resetsAt = resetsAt }
        case .ended: break
        }
    }

    public mutating func plan(_ isPlanned: Bool) -> ConversationOutcome {
        if isPlanned {
            guard case .paused(let pause) = phase, pause.resetsAt > now() else { return .refused("It isn't known when the usage limit resets.") }
        }
        change { $0.isContinuing = isPlanned }
        return .accepted
    }

    /// Until when a new message has to wait. Nil sends it at once.
    public mutating func hold(_ id: String) -> Date? {
        guard case .paused(let pause) = phase else { return nil }
        guard pause.resetsAt > now() || !pause.messages.isEmpty else {
            phase = .free
            return nil
        }
        change { if !$0.messages.contains(id) { $0.messages.append(id) } }
        return pause.resetsAt
    }

    public mutating func takeBack(_ id: String) { change { $0.messages.removeAll { $0 == id } } }

    /// The user doesn't wait for the reset.
    public mutating func sendNow(_ id: String) {
        change {
            $0.messages.removeAll { $0 == id }
            $0.isContinuing = false
        }
    }

    /// What goes out now, because the limit has reset.
    public mutating func release() -> Release? {
        guard case .paused(let pause) = phase, pause.resetsAt <= now() else { return nil }
        return limitEnded()
    }

    /// What goes out now, because the agent reports that it can work again.
    public mutating func limitEnded() -> Release? {
        guard case .paused(let pause) = phase else { return nil }
        phase = .free
        if !pause.messages.isEmpty { return .messages(pause.messages) }
        return pause.isContinuing ? .continuation : nil
    }

    /// The agent is gone.
    public mutating func end() { phase = .ended }

    private mutating func change(_ edit: (inout Pause) -> Void) {
        guard case .paused(var pause) = phase else { return }
        edit(&pause)
        phase = .paused(pause)
    }
}
