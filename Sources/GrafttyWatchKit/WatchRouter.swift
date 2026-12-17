#if canImport(CryptoKit)
import Foundation

@MainActor
public final class WatchRouter {
    public typealias Direct = @MainActor (WatchGrant, WatchRequest) async throws -> WatchResponse
    public private(set) var grants: [WatchGrant]
    private let direct: Direct
    private var revision = 0
    private let denied = "Direct access ended. Set it up again in Hosts on iPhone."

    public init(grants: [WatchGrant], direct: @escaping Direct = { try await $0.send($1) }) {
        self.grants = grants
        self.direct = direct
    }

    public func replace(_ grants: [WatchGrant]) {
        revision += 1
        self.grants = grants
    }

    /// Application context may predate the interactive enrollment. A later
    /// phone policy always wins, including after a more recent direct read.
    public func reconcile(_ phone: WatchAttentionSnapshot) {
        let retained = grants.filter {
            phone.updatedAt < $0.enrolledAt || (phone.isEnabled && phone.directGrants?[$0.hostID.uuidString] == $0.id)
        }
        if retained != grants { replace(retained) }
    }

    public func send(_ request: WatchRequest, previous: WatchAttentionSnapshot, reachable: Bool,
                     phone: WatchInboxModel.Send) async throws -> WatchResponse {
        try Task.checkCancellation()
        let start = revision
        guard previous.isEnabled, !grants.isEmpty else { return try await phone(request) }
        if reachable {
            do { return try await phone(request) }
            catch {
                // Automatic phone terminal refreshes must never become HTTPS
                // polling. Only inbox reads fall back after a failed exchange.
                guard case .refresh = request else { throw error }
                try Task.checkCancellation()
                guard revision == start else { return .failure(denied) }
            }
        }
        let hostID: UUID
        switch request {
        case .refresh:
            return await refresh(previous, start: start)
        case .terminal(let target): hostID = target.hostID
        case .answer(_, let card, _): hostID = card.hostID
        }
        guard let grant = grants.first(where: { $0.hostID == hostID }) else {
            return .failure("Connect to iPhone to reach this Mac.")
        }
        guard grant.usable else { return .failure(denied) }
        do {
            let response = try await direct(grant, request)
            guard revision == start, !Task.isCancelled else { return .failure(denied) }
            return response
        } catch URLError.userAuthenticationRequired {
            return .failure(denied)
        } catch {
            if case .answer = request { throw error }
            return .failure("Couldn't reach the Mac. Last output is still shown.")
        }
    }

    private func refresh(_ previous: WatchAttentionSnapshot, start: Int) async -> WatchResponse {
        let started = Date.now
        var live = Set<UUID>()
        var cards = [WatchAttentionCard]()
        var terminals = [WatchTerminalTarget]()
        var unavailable = Set<String>()
        var omitted = 0
        var omittedPanes = 0
        var needsSetup = false
        for grant in grants {
            guard revision == start, !Task.isCancelled else { return .failure(denied) }
            do {
                guard grant.usable else { throw URLError(.userAuthenticationRequired) }
                guard case .snapshot(let snapshot) = try await direct(grant, .refresh),
                      snapshot.cards.allSatisfy({ $0.hostID == grant.hostID }),
                      (snapshot.terminals ?? []).allSatisfy({ $0.hostID == grant.hostID })
                else { throw URLError(.badServerResponse) }
                live.insert(grant.hostID)
                cards += snapshot.cards
                terminals += snapshot.terminals ?? []
                omitted += snapshot.omittedCount
                omittedPanes += snapshot.omittedTerminalCount ?? 0
            } catch {
                if (error as? URLError)?.code == .userAuthenticationRequired { needsSetup = true }
                unavailable.insert(grant.label)
            }
        }
        guard revision == start, !Task.isCancelled else { return .failure(denied) }
        guard !live.isEmpty else {
            return .failure(needsSetup ? denied : "Couldn't reach your Macs. Your last update is still shown.")
        }
        let current = Set(cards.map(\.id))
        for card in previous.cards where !live.contains(card.hostID) && !current.contains(card.id) {
            cards.append(card)
            unavailable.insert(card.host)
        }
        let panes = Set(terminals.map(\.id))
        for pane in previous.terminals ?? [] where !live.contains(pane.hostID) && !panes.contains(pane.id) {
            terminals.append(pane)
            unavailable.insert(pane.host)
        }
        cards.sort { ($0.timestamp ?? .distantPast) > ($1.timestamp ?? .distantPast) }
        let snapshot = WatchAttentionSnapshot(cards: cards, updatedAt: started, unavailableHosts: unavailable.sorted(),
            omittedCount: omitted, terminals: terminals, omittedTerminalCount: omittedPanes)
        guard let data = try? snapshot.encodedForTransfer(),
              let bounded = try? JSONDecoder().decode(WatchAttentionSnapshot.self, from: data) else {
            return .failure("The inbox was too large. Open Graftty on iPhone.")
        }
        return .snapshot(bounded)
    }
}
#endif
