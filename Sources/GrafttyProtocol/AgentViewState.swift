import Foundation

/// Whether agents on this device show as Chat or as their terminals.
public enum AgentViewMode: String, Codable, Sendable { case terminal, chat }

/// One agent's tab on this device. `host` is nil on the Mac that runs it.
public struct AgentTabKey: Hashable, Sendable {
    public let host: String?
    public let worktreePath: String
    public let session: String

    public init(host: String?, worktreePath: String, session: String) {
        self.host = host
        self.worktreePath = worktreePath
        self.session = session
    }
}

/// One agent showing its terminal while the mode stays Chat.
public struct AgentTerminalVisit: Equatable, Sendable {
    public enum Reason: Equatable, Sendable { case prompt, chosen, typing }

    /// A prompt visit moves from `beforePrompt` through `asking` and `cleared`,
    /// and only `cleared` ends by itself. Every other visit is `staying`.
    public enum Phase: Equatable, Sendable {
        case beforePrompt
        case asking
        case cleared(since: Date)
        case staying
    }

    /// How long a prompt stays cleared before its visit ends.
    public static let clearedLifetime: TimeInterval = 2

    public private(set) var reason: Reason
    public private(set) var phase: Phase

    fileprivate init(reason: Reason) {
        self.reason = reason
        phase = reason == .prompt ? .beforePrompt : .staying
    }

    fileprivate mutating func typed() {
        if case .cleared = phase { phase = .staying }
    }

    fileprivate mutating func needsInput(_ value: Bool, now: Date) {
        switch (phase, value) {
        case (.beforePrompt, true), (.cleared, true): phase = .asking
        case (.asking, false): phase = .cleared(since: now)
        default: break
        }
    }

    fileprivate func hasEnded(now: Date) -> Bool {
        guard case .cleared(let since) = phase else { return false }
        return now >= since.addingTimeInterval(Self.clearedLifetime)
    }
}

/// The app-wide Chat or Terminal mode, and the terminal visits made within it.
public struct AgentViewState: Equatable, Sendable {
    public private(set) var mode: AgentViewMode
    public private(set) var visits: [AgentTabKey: AgentTerminalVisit] = [:]

    public init(mode: AgentViewMode = .terminal) {
        self.mode = mode
    }

    public func showsChat(_ tab: AgentTabKey, chatAvailable: Bool) -> Bool {
        mode == .chat && chatAvailable && visits[tab] == nil
    }

    /// The visit whose strip is on screen: Chat mode, Chat available, visiting.
    public func shownVisit(_ tab: AgentTabKey, chatAvailable: Bool) -> AgentTerminalVisit? {
        mode == .chat && chatAvailable ? visits[tab] : nil
    }

    /// Whether each of these agents whose terminal is being visited waits for input.
    public func visitorsNeedingInput<Tab>(
        among tabs: [Tab], key: (Tab) -> AgentTabKey, needsInput: (Tab) -> Bool
    ) -> [AgentTabKey: Bool] {
        guard !visits.isEmpty else { return [:] }
        return tabs.reduce(into: [:]) { waiting, tab in
            let key = key(tab)
            if visits[key] != nil { waiting[key] = needsInput(tab) }
        }
    }

    public mutating func setMode(_ mode: AgentViewMode) {
        self.mode = mode
        visits = [:]
    }

    public mutating func visit(_ tab: AgentTabKey, reason: AgentTerminalVisit.Reason) {
        guard mode == .chat else { return }
        visits[tab] = AgentTerminalVisit(reason: reason)
    }

    public mutating func endVisit(_ tab: AgentTabKey) {
        visits[tab] = nil
    }

    /// Typing with no visit starts one even though Chat may be on screen for
    /// no one yet: it shows only once Chat becomes available, so nothing has
    /// to detect that moment.
    public mutating func typed(in tab: AgentTabKey) {
        if visits[tab] == nil {
            visit(tab, reason: .typing)
        } else {
            visits[tab]?.typed()
        }
    }

    public mutating func needsInput(_ value: Bool, in tab: AgentTabKey, now: Date) {
        visits[tab]?.needsInput(value, now: now)
    }

    public mutating func endClearedVisits(now: Date) {
        visits = visits.filter { !$0.value.hasEnded(now: now) }
    }

    public mutating func keepVisits(onStage: Set<AgentTabKey>) {
        visits = visits.filter { onStage.contains($0.key) }
    }
}
