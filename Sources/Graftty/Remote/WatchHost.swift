import Combine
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
    typealias Identity = (WorktreePanes) -> (project: SidebarProject?, imageData: Data?)
    private let identity: Identity
    private let perform: (WorktreeManagementRequest) async -> WorktreeManagementResponse
    private let deduplicator: AttentionAnswerDeduplicator?

    init(rows: @escaping () -> [WorktreePanes],
         identity: @escaping Identity = { _ in (nil, nil) },
         deduplicator: AttentionAnswerDeduplicator? = AttentionAnswerDeduplicator(),
         perform: @escaping (WorktreeManagementRequest) async -> WorktreeManagementResponse) {
        self.rows = rows
        self.identity = identity
        self.deduplicator = deduplicator
        self.perform = perform
    }

    /// Also used by the phone channel while the direct service is enabled.
    /// A retry can have a different transport or request UUID. Only an exact
    /// repeat may receive an earlier acknowledgement.
    func answer(_ request: WorktreeManagementRequest) async -> WorktreeManagementResponse {
        guard case let .answerRequest(path, pane, occurrence, text, _) = request else {
            return .error(code: "invalid-request", message: "Expected an answer.", forceAllowed: false, shortStatus: nil)
        }
        guard let deduplicator else {
            return await perform(request)
        }
        return await deduplicator.run(
            worktreeID: path,
            paneID: pane,
            occurrence: occurrence,
            payload: text,
            allowIdempotentRepeat: true,
            activeOccurrences: { Set(self.rows().compactMap { $0.sidebar?.unseenAgentStop?.occurrence }) },
            deliver: { await self.perform(request) }
        )
    }

    func handle(_ request: WatchRequest, hostID: UUID) async -> WatchResponse {
        let host = Route(id: hostID)
        let current = rows()
        do {
            switch request {
            case .refresh:
                let cards = current.compactMap { row -> WatchAttentionCard? in
                    guard var card = WatchAttentionProjection.card(row, host: host) else { return nil }
                    let source = identity(row)
                    card.artwork = WatchAttentionProjection.artwork(for: row, project: source.project, imageData: source.imageData)
                    return card
                }.sorted { ($0.timestamp ?? .distantPast) > ($1.timestamp ?? .distantPast) }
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
    private final class Lease {
        let listener: Task<Void, Never>?
        let expiry: Task<Void, Never>

        init(listener: Task<Void, Never>?, expiry: Task<Void, Never>) {
            self.listener = listener
            self.expiry = expiry
        }

        deinit {
            listener?.cancel()
            expiry.cancel()
        }
    }

    private struct Enrollment {
        let grant: WatchGrant
        let phone: RemoteMacConnectionSummary.ID
        let pairedAt: Date
        let lease: Lease
        var calls: [UUID: Date] = [:]
    }

    private let endpoint: URL?
    private let relay: () -> WatchRelay?
    private var signIn: AnyCancellable?
    private var removal: AnyCancellable?
    private var pending: [RemoteMacConnectionSummary.ID: UUID] = [:]
    private let peers: TrustedPeerStore
    let host: WatchHost
    private var active: [UUID: Enrollment] = [:]
    private var listener: WatchLoopbackServer?

    init(endpoint: URL? = nil, peers: TrustedPeerStore, host: WatchHost,
         relay: @escaping () -> WatchRelay? = { nil }) {
        self.relay = relay
        self.endpoint = endpoint
        self.peers = peers
        self.host = host
        removal = NotificationCenter.default.publisher(for: TrustedPeerStore.didRemovePeer, object: peers)
            .sink { @Sendable [weak self] _ in
                Task { @MainActor in self?.discardUnauthorized() }
            }
    }

    private func discardUnauthorized() {
        pending = pending.filter { authorized($0.key) != nil }
        active = active.filter { authorized($0.value.phone)?.pairedAt == $0.value.pairedAt }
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

    func revokeAll() {
        pending.removeAll()
        active.removeAll()
    }

    func access(hostID: UUID?, identity: RemoteMacConnectionSummary.ID?) async -> WorktreeManagementResponse {
        guard let identity, let phone = authorized(identity) else {
            return .error(code: "forbidden", message: "A trusted iPhone is required.", forceAllowed: false, shortStatus: nil)
        }
        pending[identity] = nil
        guard let hostID else {
            active = active.filter { $0.value.phone != identity }
            return .ok
        }
        let gateway = endpoint == nil ? relay() : nil
        guard let url = endpoint ?? gateway?.endpoint, WatchGrant.validEndpoint(url) else {
            return .error(code: "unavailable", message: "Sign in to a Watch-enabled relay on the Mac or configure an HTTPS endpoint.", forceAllowed: false, shortStatus: nil)
        }
        let grant = WatchGrant(hostID: hostID, endpoint: url, relayed: gateway != nil)
        pending[identity] = grant.id
        defer { if pending[identity] == grant.id { pending[identity] = nil } }
        var task: Task<Void, Never>?
        do {
            if let gateway, let route = grant.route {
                let expected = grant.id
                task = try await gateway.connect(expected, route, grant.expires) { [weak self] id, body in
                    guard id == expected else { return nil }
                    return await self?.respond(id, body: body)
                }
            }
            try Task.checkCancellation()
            guard pending[identity] == grant.id, authorized(identity)?.pairedAt == phone.pairedAt,
                  grant.usable else { throw CancellationError() }
            let bytes = try JSONEncoder().encode(grant)
            let expiry = Task { [weak self, id = grant.id, expires = grant.expires] in
                do { try await Task.sleep(for: .seconds(expires.timeIntervalSinceNow)) } catch { return }
                self?.active[id] = nil
            }
            // A failed renewal must leave the previous working grant intact.
            active = active.filter { $0.value.phone != identity && $0.value.grant.usable }
            active[grant.id] = Enrollment(grant: grant, phone: identity, pairedAt: phone.pairedAt,
                                          lease: Lease(listener: task, expiry: expiry))
            return .watchAccess(bytes)
        } catch {
            task?.cancel()
            return .error(code: "unavailable", message: "Watch registration failed. Check pairing and relay availability.", forceAllowed: false, shortStatus: nil)
        }
    }

    private func current(_ id: UUID) -> Enrollment? {
        guard let entry = active[id], entry.grant.usable, authorized(entry.phone)?.pairedAt == entry.pairedAt else {
            active[id] = nil
            return nil
        }
        return entry
    }

    func respond(_ id: UUID, body: Data) async -> Data? {
        guard !Task.isCancelled, var entry = current(id), let call = try? entry.grant.open(body) else { return nil }
        entry.calls = entry.calls.filter { $0.value > .now }
        guard entry.calls.count < 512, entry.calls[call.id] == nil else { return nil }
        entry.calls[call.id] = Date.now.addingTimeInterval(121)
        active[id] = entry
        let result = await host.handle(call.request, hostID: entry.grant.hostID)
        guard !Task.isCancelled, current(id) != nil else { return nil }
        return try? entry.grant.reply(result, to: call.id)
    }
}

extension WatchService {
    static func configured(address: String?, peers: TrustedPeerStore, rows: @escaping () -> [WorktreePanes],
                           identity: @escaping WatchHost.Identity, platform: any ControlPlatform) async -> WatchService? {
        // Deduplication is owned by `platform.attentionAnswerDeduplicator` inside
        // `AttentionAnswerDelivery.deliver`, so Watch, iPhone, WebRTC, and local CLI
        // answers share one destination guard without re-entering the same lock.
        let host = WatchHost(rows: rows, identity: identity, deduplicator: nil) { request in
            switch request {
            case let .answerRequest(path, pane, occurrence, text, sender):
                let idempotent = sender == nil && !AttentionAnswerDelivery.isPeerEnvelope(text)
                return await AttentionAnswerDelivery.deliver(
                    worktreeID: path,
                    paneID: pane,
                    occurrence: occurrence,
                    text: text,
                    sender: sender,
                    allowIdempotentRepeat: idempotent,
                    platform: platform
                )
            case let .terminalText(path, pane, lines):
                return await TerminalTextDelivery.read(worktreeID: path, paneID: pane, lines: lines, platform: platform)
            default:
                return .error(code: "unsupported", message: "Unsupported Watch operation.", forceAllowed: false, shortStatus: nil)
            }
        }
        guard let address else {
            let service = WatchService(peers: peers, host: host, relay: { WatchRelay.signedIn() })
            service.signIn = MacPushNotifications.service.$isSignedIn.sink { [weak service] signedIn in
                if !signedIn { service?.revokeAll() }
            }
            return service
        }
        guard let endpoint = URL(string: address), WatchGrant.validEndpoint(endpoint),
              let port = Int(ProcessInfo.processInfo.environment["GRAFTTY_WATCH_PORT"] ?? "8769"),
              (1024...65535).contains(port) else {
            NSLog("[Graftty] Invalid Watch HTTPS endpoint or loopback port")
            return nil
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
