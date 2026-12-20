import Foundation
import Observation

public struct WatchActivity: Equatable, Sendable {
    public let allowsUpdates: Bool

    /// Include the transport in SwiftUI task identity so reconnecting the
    /// phone restarts its adaptive loop after a one-shot direct read.
    public let pollsTerminal: Bool

    public init(active: Bool, dimmed: Bool, reachable: Bool, direct: Bool = false) {
        allowsUpdates = active && !dimmed && (reachable || direct)
        pollsTerminal = allowsUpdates && reachable
    }
}

@Observable @MainActor
public final class WatchInboxModel {
    public enum ReplyState: Equatable { case idle, sending, sent, failed(String) }
    public typealias Send = @MainActor (WatchRequest) async throws -> WatchResponse

    public private(set) var snapshot: WatchAttentionSnapshot
    public private(set) var isRefreshing = false
    public private(set) var error: String?
    private var replies: [String: ReplyState] = [:]
    private let now: () -> ContinuousClock.Instant
    @ObservationIgnored private var lastRefresh: ContinuousClock.Instant?
    @ObservationIgnored private var waitingRefresh: CheckedContinuation<Void, Never>?

    public init(snapshot: WatchAttentionSnapshot = .init(), now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.snapshot = snapshot
        self.now = now
    }

    @discardableResult
    public func receive(_ snapshot: WatchAttentionSnapshot) -> Bool {
        guard snapshot.updatedAt >= self.snapshot.updatedAt, snapshot != self.snapshot else { return false }
        self.snapshot = snapshot
        // Omitted questions may return before their WCSession replies finish.
        // Keep their in-flight guard until acknowledgement arrives.
        let current = Set(snapshot.cards.map(\.questionID))
        replies = replies.filter { current.contains($0.key) || $0.value == .sending }
        return true
    }

    public func refreshIfNeeded(activity: WatchActivity, using send: Send) async {
        guard activity.allowsUpdates, !Task.isCancelled else { return }
        if isRefreshing {
            // A cancelled view task can still be waiting for WCSession. Keep
            // only the latest activation until that exchange has finished.
            await withCheckedContinuation { waiter in
                waitingRefresh?.resume()
                waitingRefresh = waiter
            }
            guard !Task.isCancelled else { return }
        }
        if let lastRefresh, now() - lastRefresh < .seconds(15) { return }
        await refresh(using: send)
    }

    public func refresh(using send: Send) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        error = nil
        defer {
            isRefreshing = false
            waitingRefresh?.resume()
            waitingRefresh = nil
        }
        do {
            switch try await send(.refresh) {
            case .snapshot(let snapshot):
                lastRefresh = now()
                receive(snapshot)
            case .failure(let message): error = message
            case .answered, .terminal: error = "The iPhone returned an unexpected response."
            }
        } catch { self.error = "Couldn't reach your iPhone. Your last update is still shown." }
    }

    public func replyState(for card: WatchAttentionCard) -> ReplyState { replies[card.questionID] ?? .idle }

    public func canAnswer(_ card: WatchAttentionCard) -> Bool {
        guard snapshot.isEnabled, card.target != nil, card.isNotice != true,
              replyState(for: card) != .sending, replyState(for: card) != .sent else { return false }
        return snapshot.cards.contains {
            $0.id == card.id && $0.target == card.target && $0.question == card.question && $0.isNotice != true
        }
    }

    public func answer(_ card: WatchAttentionCard, text: String, using send: Send) async {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, canAnswer(card) else { return }
        replies[card.questionID] = .sending
        let state: ReplyState
        do {
            var outgoing = card
            outgoing.artwork = nil
            switch try await send(.answer(id: UUID(), card: outgoing, text: text)) {
            case .answered: state = .sent
            case .failure(let message): state = .failed(message)
            case .snapshot, .terminal: state = .failed("The iPhone returned an unexpected response.")
            }
        } catch let error as WatchRequest.TransferError {
            state = .failed(error.localizedDescription)
        } catch {
            state = .failed("Delivery wasn't confirmed. Refresh before trying again.")
        }
        guard snapshot.cards.contains(where: { $0.questionID == card.questionID }) else {
            replies[card.questionID] = nil
            return
        }
        replies[card.questionID] = state
    }
}
