import Foundation
import GrafttyProtocol
import Observation

/// Mounted panes stay alive; the cache bounds recently hidden connections.
@Observable
@MainActor
final class RetainedPaneClientPool<Client: PanePreviewClienting> {
    struct Key: Hashable {
        let hostID: UUID
        let sessionName: String
    }

    private let capacity: Int
    @ObservationIgnored private var clients: [Key: Client] = [:]
    @ObservationIgnored private var recency: [Key] = []
    @ObservationIgnored private var attachments: [Key: Set<UUID>] = [:]
    @ObservationIgnored private var visibleAttachments: [Key: Set<UUID>] = [:]

    init(capacity: Int = 4) { self.capacity = max(1, capacity) }

    func cached(_ key: Key) -> Client? { clients[key] }

    func attach(_ key: Key, owner: UUID) {
        attachments[key, default: []].insert(owner)
        visibleAttachments[key, default: []].insert(owner)
        clients[key]?.setVisibility(.visible)
    }

    func detach(_ key: Key, owner: UUID) {
        attachments[key]?.remove(owner)
        if attachments[key]?.isEmpty == true { attachments[key] = nil }
        visibleAttachments[key]?.remove(owner)
        if visibleAttachments[key]?.isEmpty == true {
            visibleAttachments[key] = nil
            clients[key]?.setVisibility(.hidden)
        }
        trim()
    }

    /// A selected iPad workspace retains hidden tabs as well as mounted panes.
    /// Releasing the scope restores the ordinary recent-pane cache limit.
    /// Workspace retention keeps panes in memory without marking unmounted
    /// tabs visible so hidden tabs pause live PTY streaming on the host.
    func retainWorkspace(_ keys: Set<Key>, owner: UUID) {
        for key in Array(attachments.keys) where !keys.contains(key) {
            attachments[key]?.remove(owner)
            if attachments[key]?.isEmpty == true { attachments[key] = nil }
        }
        for key in keys {
            attachments[key, default: []].insert(owner)
            if visibleAttachments[key] == nil {
                clients[key]?.setVisibility(.hidden)
            }
        }
        trim()
    }

    func acquire(_ key: Key, makeClient: () -> Client) -> Client {
        recency.removeAll { $0 == key }
        recency.append(key)
        let visibility: TerminalVisibility = visibleAttachments[key] != nil ? .visible : .hidden
        if let client = clients[key] {
            client.setVisibility(visibility)
            client.resume()
            return client
        }
        let client = makeClient()
        clients[key] = client
        client.setVisibility(visibility)
        client.start()
        trim()
        return client
    }

    private func trim() {
        let protectedCount = clients.keys.filter { attachments[$0] != nil }.count
        while clients.count > max(capacity, protectedCount),
              let oldest = recency.first(where: { attachments[$0] == nil }) {
            remove(oldest)
        }
    }

    func remove(_ key: Key) {
        clients.removeValue(forKey: key)?.stop()
        recency.removeAll { $0 == key }
        attachments[key] = nil
        visibleAttachments[key] = nil
    }

    func stopAll() {
        for client in clients.values { client.stop() }
        clients.removeAll()
        recency.removeAll()
        attachments.removeAll()
        visibleAttachments.removeAll()
    }

    func suspendAll() {
        for client in clients.values { client.suspend() }
    }
}
