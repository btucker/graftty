import Foundation
import GrafttyProtocol
import Observation

/// Requests waiting for a person on this Mac or on a paired phone. Nothing here survives a restart.
@MainActor @Observable
final class HostApprovalRequests {
    typealias Decision = SocketApprovalPrompt.Decision

    /// What makes a later command the same request.
    struct Key: Hashable {
        let worktree: UUID
        let request: Data
        /// The pane, agent or project behind a path or index that could come to mean something else.
        let target: String?
    }

    struct Requester {
        let key: Key
        let source: String
    }

    private struct Answer {
        let decision: Decision
        let fromPhone: Bool
    }

    private enum Phase {
        case waiting(AsyncStream<Answer>.Continuation)
        case answered
        case unattended
        case approvedLate(Decision)
    }

    private struct Entry {
        let id = UUID()
        var key: Key?
        let source: String?
        let prompt: SocketApprovalPrompt
        let expires: ContinuousClock.Instant
        var phase: Phase

        var isOpen: Bool {
            switch phase {
            case .waiting, .unattended: true
            case .answered, .approvedLate: false
            }
        }
    }

    static let lifetime = Duration.seconds(15 * 60)
    static let limit = 10

    private var entries: [Entry] = []
    /// Nil while no card is open.
    private(set) var revision: UUID?
    @ObservationIgnored var hasApprovers: @MainActor () -> Bool = { false }
    @ObservationIgnored var announce: @MainActor (HostApprovalCard) -> Void = { _ in }
    @ObservationIgnored private let now: @MainActor () -> ContinuousClock.Instant

    init(now: @escaping @MainActor () -> ContinuousClock.Instant = { .now }) {
        self.now = now
    }

    var isEmpty: Bool { entries.isEmpty }

    var cards: [HostApprovalCard] {
        entries.filter(\.isOpen).map(card)
    }

    func isOpen(_ id: UUID) -> Bool {
        entries.contains { $0.id == id && $0.isOpen }
    }

    /// Takes the first answer from `askHere` or a phone. A verified request nobody answers keeps its card.
    func decision(for prompt: SocketApprovalPrompt, from requester: Requester?,
                  timeout: Duration = SocketApprovalPrompt.timeout,
                  isActive: @escaping () -> Bool,
                  askHere: @escaping @MainActor () async -> Decision) async -> Decision {
        guard hasApprovers(), let id = open(prompt, from: requester) else { return await askHere() }
        let (answers, continuation) = AsyncStream.makeStream(of: Answer.self, bufferingPolicy: .bufferingOldest(1))
        setPhase(.waiting(continuation), of: id)
        let here = Task { @MainActor in
            let decision = await askHere()
            if decision != .unanswered { continuation.yield(.init(decision: decision, fromPhone: false)) }
        }
        let expiry = Task {
            try await Task.sleep(for: timeout)
            continuation.finish()
        }
        let answer = await answers.first { _ in true }
        expiry.cancel()
        here.cancel()
        await here.value
        return settle(id, answer: answer, commandIsWaiting: isActive())
    }

    /// Gives a request that cannot be asked about on this Mac right now a card of its own.
    func park(_ prompt: SocketApprovalPrompt, from requester: Requester) {
        guard hasApprovers() else { return }
        _ = open(prompt, from: requester)
    }

    func hasOpenCard(for key: Key) -> Bool {
        removeExpired()
        return entries.contains { $0.key == key && $0.isOpen }
    }

    func takeLateApproval(for key: Key) -> Decision? {
        removeExpired()
        guard let index = entries.firstIndex(where: { $0.key == key }),
              case .approvedLate(let decision) = entries[index].phase else { return nil }
        entries.remove(at: index)
        return decision
    }

    /// False when the card expired or someone already answered it.
    func answer(_ id: UUID, with decision: Decision) -> Bool {
        removeExpired()
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return false }
        switch entries[index].phase {
        case .waiting(let continuation):
            guard case .enqueued = continuation.yield(.init(decision: decision, fromPhone: true)) else { return false }
            entries[index].phase = .answered
        case .unattended:
            if decision.isApproval { entries[index].phase = .approvedLate(decision) } else { entries.remove(at: index) }
        case .answered, .approvedLate:
            return false
        }
        cardsChanged()
        return true
    }

    /// A command still waiting can be answered, but leaves nothing behind for a retry.
    func forget() {
        entries.removeAll {
            switch $0.phase {
            case .unattended, .approvedLate: true
            case .waiting, .answered: false
            }
        }
        for index in entries.indices { entries[index].key = nil }
        cardsChanged()
    }

    func respond(to request: HostApprovalRequest) -> WorktreeManagementResponse {
        removeExpired()
        if case .answer(let id, let choice) = request {
            guard let entry = entries.first(where: { $0.id == id }),
                  answer(id, with: Decision(choice, offersRemember: entry.prompt.offersRemember)) else {
                return .error(code: HostApprovalRequest.goneCode, message: "This request expired or was already answered.",
                              forceAllowed: false, shortStatus: nil)
            }
        }
        return .hostApprovals(cards)
    }

    private func open(_ prompt: SocketApprovalPrompt, from requester: Requester?) -> UUID? {
        removeExpired()
        if let key = requester?.key, let existing = entries.first(where: { $0.key == key }) {
            guard case .unattended = existing.phase else { return nil }
            return existing.id
        }
        guard entries.count < Self.limit else { return nil }
        let entry = Entry(key: requester?.key, source: requester?.source, prompt: prompt,
                          expires: now() + Self.lifetime, phase: .unattended)
        entries.append(entry)
        cardsChanged()
        announce(card(entry))
        Task { [weak self] in
            try? await Task.sleep(for: Self.lifetime)
            self?.removeExpired()
        }
        return entry.id
    }

    private func settle(_ id: UUID, answer: Answer?, commandIsWaiting: Bool) -> Decision {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return .unanswered }
        defer {
            removeExpired()
            cardsChanged()
        }
        if let answer, !answer.decision.isApproval || commandIsWaiting {
            entries.remove(at: index)
            return answer.decision
        }
        guard entries[index].key != nil else {
            entries.remove(at: index)
            return .unanswered
        }
        if let answer, answer.fromPhone {
            entries[index].phase = .approvedLate(answer.decision)
        } else {
            entries[index].phase = .unattended
        }
        return .unanswered
    }

    private func setPhase(_ phase: Phase, of id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].phase = phase
        cardsChanged()
    }

    private func removeExpired() {
        let count = entries.count
        entries.removeAll {
            switch $0.phase {
            case .unattended, .approvedLate: $0.expires <= now()
            case .waiting, .answered: false
            }
        }
        if entries.count != count { cardsChanged() }
    }

    private func cardsChanged() {
        revision = entries.contains(where: \.isOpen) ? UUID() : nil
    }

    private func card(_ entry: Entry) -> HostApprovalCard {
        let isWaiting = if case .waiting = entry.phase { true } else { false }
        return HostApprovalCard(id: entry.id, title: entry.prompt.computeTitle ?? entry.prompt.title, reason: entry.prompt.reason,
                                scope: entry.prompt.scope, offersRemember: entry.prompt.offersRemember,
                                rememberByDefault: entry.prompt.rememberByDefault, source: entry.source,
                                commandIsWaiting: isWaiting)
    }
}

extension SocketApprovalPrompt.Decision {
    init(_ choice: HostApprovalDecision, offersRemember: Bool) {
        self = switch choice {
        case .deny: .deny
        case .once: .once
        case .remember: offersRemember ? .remember : .once
        }
    }
}
