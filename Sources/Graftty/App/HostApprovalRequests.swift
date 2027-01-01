import Foundation
import GrafttyKit
import GrafttyProtocol
import Observation

/// Requests waiting for a person on this Mac or on a paired phone. Nothing here survives a restart.
@MainActor @Observable
final class HostApprovalRequests {
    typealias Decision = SocketApprovalPrompt.Decision

    /// What makes a later command the same request.
    struct Key: Equatable {
        let worktree: UUID
        let request: NotificationMessage
        /// The pane, agent or project behind a path or index that could come to mean something else.
        let target: String?
    }

    struct Requester {
        let key: Key
        let source: String
        /// What remembering the approval would allow.
        var grant: RemoteSocketApprovals.Grant?
    }

    private enum Phase {
        case waiting(AsyncStream<Void>.Continuation)
        case answered(Decision)
        case unattended
        case approvedLate(Decision)
    }

    private struct Entry {
        let id = UUID()
        var key: Key?
        let source: String?
        let grant: RemoteSocketApprovals.Grant?
        let prompt: SocketApprovalPrompt
        let expires: ContinuousClock.Instant
        var phase: Phase

        var isOpen: Bool {
            switch phase {
            case .waiting, .unattended: true
            case .answered, .approvedLate: false
            }
        }

        var hasCommand: Bool {
            switch phase {
            case .waiting, .answered: true
            case .unattended, .approvedLate: false
            }
        }
    }

    static let lifetime = Duration.seconds(15 * 60)
    static let limit = 10
    /// Keeps a full list within the channel's 8 MiB reply limit.
    static let maximumReasonBytes = 256 * 1_024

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
        let (untilSettled, wait) = AsyncStream.makeStream(of: Void.self)
        setPhase(.waiting(wait), of: id)
        let here = Task {
            let decision = await askHere()
            if decision != .unanswered { _ = answer(id, with: decision) }
        }
        let expiry = Task {
            try await Task.sleep(for: timeout)
            stopWaiting(id)
        }
        for await _ in untilSettled {}
        expiry.cancel()
        here.cancel()
        await here.value
        return settle(id, commandIsWaiting: isActive())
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
        case .waiting(let wait):
            entries[index].phase = .answered(decision)
            wait.finish()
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
        removeLeftovers { _ in true }
        for index in entries.indices { entries[index].key = nil }
    }

    func close(coveredBy grant: RemoteSocketApprovals.Grant) {
        removeLeftovers { $0.grant == grant }
    }

    func respond(to request: HostApprovalRequest) -> WorktreeManagementResponse {
        removeExpired()
        if case .answer(let id, let choice) = request {
            guard let entry = entries.first(where: { $0.id == id }),
                  answer(id, with: Decision(choice, offersRemember: entry.prompt.offersRemember)) else {
                return .error(code: HostApprovalRequest.goneCode, message: HostApprovalRequest.goneMessage,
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
        let entry = Entry(key: requester?.key, source: requester?.source, grant: requester?.grant, prompt: prompt,
                          expires: now() + Self.lifetime, phase: .unattended)
        entries.append(entry)
        cardsChanged()
        announce(card(entry, reason: prompt.reason.brief))
        Task { [weak self] in
            try? await Task.sleep(for: Self.lifetime)
            self?.removeExpired()
        }
        return entry.id
    }

    private func stopWaiting(_ id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }), case .waiting(let wait) = entries[index].phase else { return }
        keepForRetry(index, as: .unattended)
        cardsChanged()
        wait.finish()
    }

    private func settle(_ id: UUID, commandIsWaiting: Bool) -> Decision {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return .unanswered }
        defer {
            removeExpired()
            cardsChanged()
        }
        switch entries[index].phase {
        case .answered(let decision), .approvedLate(let decision):
            guard decision.isApproval, !commandIsWaiting else {
                entries.remove(at: index)
                return decision
            }
            keepForRetry(index, as: .approvedLate(decision))
        case .waiting, .unattended:
            keepForRetry(index, as: .unattended)
        }
        return .unanswered
    }

    /// Without a key, no later command can be recognized as the same request.
    private func keepForRetry(_ index: Int, as phase: Phase) {
        if entries[index].key == nil { entries.remove(at: index) } else { entries[index].phase = phase }
    }

    private func setPhase(_ phase: Phase, of id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].phase = phase
        cardsChanged()
    }

    private func removeExpired() {
        removeLeftovers { $0.expires <= now() }
    }

    private func removeLeftovers(where isDone: (Entry) -> Bool) {
        let count = entries.count
        entries.removeAll { !$0.hasCommand && isDone($0) }
        if entries.count != count { cardsChanged() }
    }

    private func cardsChanged() {
        revision = entries.contains(where: \.isOpen) ? UUID() : nil
    }

    private func card(_ entry: Entry) -> HostApprovalCard {
        let reason = entry.prompt.reason
        return card(entry, reason: reason.whole.utf8.count <= Self.maximumReasonBytes ? reason.whole : reason.brief)
    }

    private func card(_ entry: Entry, reason: String) -> HostApprovalCard {
        let isWaiting = if case .waiting = entry.phase { true } else { false }
        return HostApprovalCard(id: entry.id, title: entry.prompt.computeTitle ?? entry.prompt.title, reason: reason,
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
