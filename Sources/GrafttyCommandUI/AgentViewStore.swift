import Accessibility
import Foundation
import GrafttyProtocol
import Observation
import SwiftUI

/// This device's `AgentViewState`, shared by every window. The mode is saved;
/// terminal visits live only in memory.
@MainActor @Observable
public final class AgentViewStore {
    public static let shared = AgentViewStore()
    public static let modeKey = "agents.viewMode"
    private static let noticeCountKey = "agents.viewModeNotices"
    private static let noticeLimit = 3
    private static let noticeLifetime: Duration = .milliseconds(2500)
    private static let arrivalLimit: Duration = .seconds(5)

    public struct Notice: Equatable, Identifiable {
        public let id: UUID
        public let text: String
    }

    public private(set) var state: AgentViewState
    public private(set) var notice: Notice?

    /// The wait that will end the most recently cleared prompt visit.
    @ObservationIgnored private(set) var visitEnd: Task<Void, Never>?
    /// The wait that will dismiss the latest notice, whichever windows show it.
    @ObservationIgnored private(set) var noticeEnd: Task<Void, Never>?
    /// The latest wait that will give up on an agent that never reaches its window's stage.
    @ObservationIgnored private(set) var arrivalEnd: Task<Void, Never>?
    @ObservationIgnored private var stages: [UUID: Set<AgentTabKey>] = [:]
    /// The agent each window is opening for a visit, until the window shows it.
    @ObservationIgnored private var arrivals: [UUID: (tab: AgentTabKey, end: Task<Void, Never>)] = [:]
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let sleep: @MainActor (Duration) async throws -> Void
    @ObservationIgnored private let announcer: @MainActor (String) -> Void

    public convenience init(defaults: UserDefaults = .standard) {
        self.init(defaults: defaults, sleep: { try await Task.sleep(for: $0) })
    }

    init(defaults: UserDefaults, sleep: @escaping @MainActor (Duration) async throws -> Void,
         announcer: @escaping @MainActor (String) -> Void = { AccessibilityNotification.Announcement($0).post() }) {
        self.defaults = defaults
        self.sleep = sleep
        self.announcer = announcer
        let saved = defaults.string(forKey: Self.modeKey).flatMap(AgentViewMode.init(rawValue:))
        state = AgentViewState(mode: saved ?? .terminal)
    }

    public func setMode(_ mode: AgentViewMode, focusedAgentHasChat: Bool) {
        let changes = mode != state.mode
        update { $0.setMode(mode) }
        guard changes else { return }
        defaults.set(mode.rawValue, forKey: Self.modeKey)
        announce(mode, focusedAgentHasChat: focusedAgentHasChat)
    }

    public func flip(focusedAgentHasChat: Bool) {
        setMode(state.mode == .terminal ? .chat : .terminal, focusedAgentHasChat: focusedAgentHasChat)
    }

    public func dismissNotice(_ id: UUID) {
        if notice?.id == id { notice = nil }
    }

    /// The agents one window has on stage, or nil once the window has closed.
    public func setStage(_ tabs: Set<AgentTabKey>?, owner: UUID) {
        stages[owner] = tabs
        // An empty stage is only the page between two agents.
        if tabs?.isEmpty != true { endArrival(in: owner) }
        keepVisits()
    }

    private func keepVisits() {
        var onStage = stages.values.reduce(into: Set<AgentTabKey>()) { $0.formUnion($1) }
        onStage.formUnion(arrivals.values.map(\.tab))
        update { $0.keepVisits(onStage: onStage) }
    }

    private func awaitArrival(of tab: AgentTabKey, in window: UUID) {
        endArrival(in: window)
        if stages[window]?.contains(tab) != true {
            let end = Task { [weak self, sleep] in
                do { try await sleep(Self.arrivalLimit) } catch { return }
                guard let self, !Task.isCancelled else { return }
                arrivals[window] = nil
                keepVisits()
            }
            arrivals[window] = (tab, end)
            arrivalEnd = end
        }
        keepVisits()
    }

    private func endArrival(in window: UUID) {
        arrivals.removeValue(forKey: window)?.end.cancel()
    }

    /// Shows this agent's terminal while the others stay in Chat. Reports
    /// `needsInput` at once, because the prompt that opened the terminal may be
    /// answered before the next render reports it. `window` is opening the agent
    /// for this visit, which waits a few seconds for it to arrive on its stage.
    public func visit(_ tab: AgentTabKey, reason: AgentTerminalVisit.Reason, needsInput: Bool, opening window: UUID? = nil) {
        update { $0.visit(tab, reason: reason) }
        self.needsInput(needsInput, in: tab)
        if let window, state.visits[tab] != nil { awaitArrival(of: tab, in: window) }
    }

    public func endVisit(_ tab: AgentTabKey) {
        update { $0.endVisit(tab) }
    }

    public func typed(in tab: AgentTabKey) {
        update { $0.typed(in: tab) }
    }

    public func needsInput(_ value: Bool, in tab: AgentTabKey) {
        let now = Date()
        update { $0.needsInput(value, in: tab, now: now) }
        guard state.visits[tab]?.phase == .cleared(since: now) else { return }
        // A later prompt leaves a newer `since`, which this deadline cannot end.
        let deadline = now.addingTimeInterval(AgentTerminalVisit.clearedLifetime)
        visitEnd = Task { [weak self, sleep] in
            do {
                try await sleep(.seconds(AgentTerminalVisit.clearedLifetime))
            } catch {
                return
            }
            self?.update { $0.endClearedVisits(now: deadline) }
        }
    }

    /// Publishes only real changes: typing reports every keystroke, and each
    /// publication redraws the views reading the state.
    private func update(_ change: (inout AgentViewState) -> Void) {
        var next = state
        change(&next)
        if next != state { state = next }
    }

    private func announce(_ mode: AgentViewMode, focusedAgentHasChat: Bool) {
        let shown = defaults.integer(forKey: Self.noticeCountKey)
        guard shown < Self.noticeLimit else {
            notice = nil
            return
        }
        defaults.set(shown + 1, forKey: Self.noticeCountKey)
        let text = switch mode {
        case .terminal: "All agents now open in Terminal"
        case .chat where focusedAgentHasChat: "All agents now open in Chat"
        case .chat: "This agent has no Chat. Others now open in Chat."
        }
        let next = Notice(id: UUID(), text: text)
        notice = next
        announcer(text)
        noticeEnd = Task { [weak self, sleep] in
            do { try await sleep(Self.noticeLifetime) } catch { return }
            // A newer notice has its own wait, which this one leaves alone.
            self?.dismissNotice(next.id)
        }
    }
}

extension View {
    /// Tells the store whenever an agent whose terminal is being visited starts
    /// or stops waiting for input, so that a visit made for a prompt can end.
    public func reportsVisitPrompts<Tab>(
        to views: AgentViewStore, among tabs: [Tab], key: (Tab) -> AgentTabKey, needsInput: (Tab) -> Bool
    ) -> some View {
        let waiting = views.state.visitorsNeedingInput(among: tabs, key: key, needsInput: needsInput)
        return onChange(of: waiting, initial: true) { _, waiting in
            for (tab, value) in waiting { views.needsInput(value, in: tab) }
        }
    }
}
