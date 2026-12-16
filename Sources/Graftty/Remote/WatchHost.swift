import Foundation
import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol
import GrafttyWatchKit

/// Only the three Watch operations reach this adapter. The Watch never supplies
/// a management request, a terminal input operation or an arbitrary line count.
@MainActor
final class WatchHost {
    private struct Route: WatchProjectionHost {
        let id: UUID
        var label: String { "Mac" }
        var remoteDeviceID: RemoteDeviceID? { nil }
    }

    private let rows: () -> [WorktreePanes]
    private let perform: (WorktreeManagementRequest) async -> WorktreeManagementResponse
    private struct Question: Hashable {
        let path: String
        let pane: String
        let occurrence: SidebarAttentionOccurrence
    }
    private var sending: Set<Question> = []
    private var accepted: [Question: String] = [:]

    init(rows: @escaping () -> [WorktreePanes],
         perform: @escaping (WorktreeManagementRequest) async -> WorktreeManagementResponse) {
        self.rows = rows
        self.perform = perform
    }

    /// Also used by the phone channel while the direct service is enabled.
    /// A retry can have a different transport or request UUID. Only an exact
    /// repeat may receive an earlier acknowledgement.
    func answer(_ request: WorktreeManagementRequest) async -> WorktreeManagementResponse {
        guard case let .answerRequest(path, pane, occurrence, text) = request else {
            return .error(code: "invalid-request", message: "Expected an answer.", forceAllowed: false, shortStatus: nil)
        }
        let key = Question(path: path, pane: pane, occurrence: occurrence)
        if accepted[key] == text { return .ok }
        guard accepted[key] == nil, sending.insert(key).inserted else {
            return .error(code: "already-answered", message: "An answer was already submitted. Refresh the inbox.", forceAllowed: false, shortStatus: nil)
        }
        defer { sending.remove(key) }
        let result = await perform(request)
        if result == .ok {
            if accepted.count >= 100 {
                let active = Set(rows().compactMap { $0.sidebar?.unseenAgentStop?.occurrence })
                accepted = accepted.filter { active.contains($0.key.occurrence) }
            }
            accepted[key] = text
        }
        return result
    }

    func handle(_ request: WatchRequest, hostID: UUID) async -> WatchResponse {
        let host = Route(id: hostID)
        let current = rows()
        do {
            switch request {
            case .refresh:
                let cards = current.compactMap { WatchAttentionProjection.card($0, host: host) }
                    .sorted { ($0.timestamp ?? .distantPast) > ($1.timestamp ?? .distantPast) }
                let panes = current.flatMap { WatchAttentionProjection.terminalTargets($0, host: host) }
                let snapshot = WatchAttentionSnapshot(cards: cards, updatedAt: .now, terminals: panes)
                return .snapshot(try JSONDecoder().decode(WatchAttentionSnapshot.self, from: snapshot.encodedForTransfer()))
            case .answer(_, let card, let text):
                let operation = try WatchAttentionProjection.answer(card, text: text, rows: current, host: host)
                if let message = AttentionAnswer.failureMessage(for: await answer(operation)) { return .failure(message) }
                return .answered
            case .terminal(let target):
                let operation = try WatchAttentionProjection.terminalRequest(target, rows: current, host: host)
                guard case .terminalText(let text) = await perform(operation) else {
                    return .failure("The Mac couldn't read this terminal.")
                }
                return .terminal(.init(targetID: target.id, text: text))
            }
        } catch { return .failure(error.localizedDescription) }
    }
}

@MainActor
final class WatchService {
    private struct Enrollment {
        let grant: WatchGrant
        let phone: RemoteMacConnectionSummary.ID
        let pairedAt: Date
        var calls: [UUID: Date] = [:]
    }

    private let endpoint: URL
    private let peers: TrustedPeerStore
    let host: WatchHost
    private var active: [UUID: Enrollment] = [:]
    private var listener: WatchLoopbackServer?

    init(endpoint: URL, peers: TrustedPeerStore, host: WatchHost) {
        self.endpoint = endpoint
        self.peers = peers
        self.host = host
    }

    func start(port: Int) async throws {
        listener = try await WatchLoopbackServer.listen(port: port) { [weak self] id, body in
            await self?.respond(id, body: body)
        }
    }

    private func authorized(_ identity: RemoteMacConnectionSummary.ID) -> TrustedPeer? {
        guard let phone = try? peers.get(id: identity.deviceID), phone.kind == .iphone,
              phone.fingerprint == identity.fingerprint, phone.capabilities.terminalControl == .allowed,
              phone.capabilities.worktreeManagement == .allowed else { return nil }
        return phone
    }

    func access(hostID: UUID?, identity: RemoteMacConnectionSummary.ID?) -> WorktreeManagementResponse {
        guard let identity, let phone = authorized(identity) else {
            return .error(code: "forbidden", message: "A trusted iPhone is required.", forceAllowed: false, shortStatus: nil)
        }
        active = active.filter { $0.value.phone != identity && $0.value.grant.usable }
        guard let hostID else { return .ok }
        let grant = WatchGrant(hostID: hostID, endpoint: endpoint)
        guard grant.usable, let bytes = try? JSONEncoder().encode(grant) else {
            return .error(code: "unavailable", message: "Check the Watch endpoint.", forceAllowed: false, shortStatus: nil)
        }
        active[grant.id] = Enrollment(grant: grant, phone: identity, pairedAt: phone.pairedAt)
        return .watchAccess(bytes)
    }

    private func current(_ id: UUID) -> Enrollment? {
        guard let entry = active[id], entry.grant.usable, authorized(entry.phone)?.pairedAt == entry.pairedAt else {
            active[id] = nil
            return nil
        }
        return entry
    }

    func respond(_ id: UUID, body: Data) async -> Data? {
        guard var entry = current(id), let call = try? entry.grant.open(body) else { return nil }
        entry.calls = entry.calls.filter { $0.value > .now }
        guard entry.calls.count < 512, entry.calls[call.id] == nil else { return nil }
        entry.calls[call.id] = Date.now.addingTimeInterval(121)
        active[id] = entry
        let result = await host.handle(call.request, hostID: entry.grant.hostID)
        guard current(id) != nil else { return nil }
        return try? entry.grant.reply(result, to: call.id)
    }
}

extension WatchService {
    static func configured(address: String, peers: TrustedPeerStore, rows: @escaping () -> [WorktreePanes],
                           platform: any ControlPlatform) async -> WatchService? {
        guard let endpoint = URL(string: address), WatchGrant.validEndpoint(endpoint),
              let port = Int(ProcessInfo.processInfo.environment["GRAFTTY_WATCH_PORT"] ?? "8769"),
              (1024...65535).contains(port) else {
            NSLog("[Graftty] Invalid Watch HTTPS endpoint or loopback port")
            return nil
        }
        let host = WatchHost(rows: rows) { request in
            switch request {
            case let .answerRequest(path, pane, occurrence, text):
                return await AttentionAnswerDelivery.deliver(worktreeID: path, paneID: pane, occurrence: occurrence,
                                                             text: text, platform: platform)
            case let .terminalText(path, pane, lines):
                return await TerminalTextDelivery.read(worktreeID: path, paneID: pane, lines: lines, platform: platform)
            default:
                return .error(code: "unsupported", message: "Unsupported Watch operation.", forceAllowed: false, shortStatus: nil)
            }
        }
        let service = WatchService(endpoint: endpoint, peers: peers, host: host)
        do {
            try await service.start(port: port)
            return service
        } catch {
            NSLog("[Graftty] Cannot start Watch loopback service on port %d", port)
            return nil
        }
    }
}
