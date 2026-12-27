import Foundation
import GrafttyProtocol

/// Browser-only SSH sessions do not replace or populate the host's normal
/// connection registry. Forgetting the origin must still close these sessions.
@MainActor
public final class AgentLinkSessions {
    private var sessions: [RemoteDeviceID: [UUID: DirectSSHHostConnection]] = [:]

    public init() {}

    public func open(_ url: URL, route: AgentLinkRoute, origin: RemoteIdentityFingerprint,
                     relay: DirectSSHHostConnection, pins: PinnedHostStore) async throws -> (AgentLink, DirectSSHHostConnection) {
        let id = route.target.device
        func pinned() -> Bool {
            guard let matches = try? pins.list().filter({ $0.id == id }), matches.count == 1,
                  let pin = matches.first, pin.kind == .mac, pin.fingerprint == origin else { return false }
            return true
        }
        guard pinned() else { throw AgentLink.Failure.unavailable }
        let (link, connection) = try await relay.openRelayedAgentLink(url, route: route, pin: origin)
        let token = UUID()
        await connection.onClose { [weak self] in await self?.remove(id, token: token) }
        guard await connection.state == .connected, pinned(), !Task.isCancelled else {
            await connection.close()
            throw AgentLink.Failure.unavailable
        }
        sessions[id, default: [:]][token] = connection
        return (link, connection)
    }

    private func remove(_ id: RemoteDeviceID, token: UUID) {
        sessions[id]?[token] = nil
        if sessions[id]?.isEmpty == true { sessions[id] = nil }
    }

    public func close(_ id: RemoteDeviceID) async {
        guard let removed = sessions.removeValue(forKey: id) else { return }
        for connection in removed.values { await connection.close() }
    }
}
