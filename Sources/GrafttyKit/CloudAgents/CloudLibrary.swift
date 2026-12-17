#if os(macOS)
import Combine
import Foundation
import GrafttyProtocol

/// The host owns credentials and conversations. A viewer gets only a session
/// reference for its worktree, and must open the authenticated Chat channel.
@MainActor
public final class CloudLibrary: ObservableObject {
    public static let shared = CloudLibrary()
    @Published public private(set) var connections: [CloudConnection]
    @Published public private(set) var sessions: [CloudSession]
    private var chats: [String:CloudChat] = [:]
    private let defaults: UserDefaults
    private static let profilesKey = "claudePlatformConnections.v1"
    private static let sessionsKey = "claudePlatformSessions.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        connections = defaults.data(forKey: Self.profilesKey).flatMap { try? JSONDecoder().decode([CloudConnection].self, from: $0) } ?? []
        sessions = defaults.data(forKey: Self.sessionsKey).flatMap { try? JSONDecoder().decode([CloudSession].self, from: $0) } ?? []
    }

    public func save(_ config: CloudConnection, key: String, replacing original: CloudConnection?) throws {
        var updated = connections
        // Settings and Remote Hosts may edit the same connection at once.
        // A stale sheet must never re-enable sharing after a revocation.
        guard updated.first(where: { $0.id == config.id }) == original else {
            throw ProviderError("This connection changed in another window. Reopen it before saving.")
        }
        if let index = updated.firstIndex(where: { $0.id == config.id }) {
            let prior = updated[index]
            guard prior.auth == config.auth, prior.profile == config.profile, prior.workspace == config.workspace,
                  prior.region == config.region, key.isEmpty else {
                throw ProviderError("Use a new connection to switch credentials or workspaces.")
            }
            updated[index] = config
            if config.allowPaired != prior.allowPaired {
                for item in sessions where item.connectionID == config.id { stop(item) }
            }
        } else {
            if config.auth != .profile {
                guard !key.isEmpty else { throw ProviderError("Add a new connection with an API key.") }
                try CloudKeychain.add(key, id: config.id)
            }
            updated.append(config)
        }
        defaults.set(try JSONEncoder().encode(updated), forKey: Self.profilesKey)
        connections = updated
    }

    public func remove(_ config: CloudConnection) throws {
        if config.auth != .profile { try CloudKeychain.delete(config.id) }
        for session in sessions where session.connectionID == config.id { stop(session) }
        try saveSessions(sessions.filter { $0.connectionID != config.id })
        let remaining = connections.filter { $0.id != config.id }
        defaults.set(try JSONEncoder().encode(remaining), forKey: Self.profilesKey)
        connections = remaining
    }

    private func stop(_ item: CloudSession) {
        if let chat = chats.removeValue(forKey: item.id) {
            Task { await chat.stop() }
        }
    }

    private func saveSessions(_ items: [CloudSession]) throws {
        defaults.set(try JSONEncoder().encode(items), forKey: Self.sessionsKey)
        sessions = items
    }

    public func forget(_ item: CloudSession) throws {
        stop(item)
        try saveSessions(sessions.filter { $0.id != item.id })
    }

    public func launch(_ input: CloudLaunch, config: CloudConnection, path: String, name: String,
                       stores: [CloudResource]) async throws -> CloudSession {
        try await AnthropicCLI.shared.ensureInstalled()
        guard connections.contains(config) else { throw ProviderError("The connection changed. Reopen the launch sheet.") }
        let id = try await CloudClient(config).launch(input)
        let session = CloudSession(connectionID: config.id, sessionID: id, path: path, name: String(name.prefix(80)),
                                   memory: input.memorySummary(stores: stores))
        guard connections.contains(where: { $0.id == config.id }) else {
            throw ProviderError("The connection was removed. Open session \(id) in Claude Console.")
        }
        try saveSessions([session] + sessions)
        return session
    }

    public func sharedSessions(path: String) -> [CloudSessionInfo]? {
        let matches = sessions.compactMap { session -> CloudSessionInfo? in
            guard session.path == path, let config = connections.first(where: { $0.id == session.connectionID }),
                  session.isShared(on: config, path: path) else { return nil }
            return CloudSessionInfo(id: session.id, name: session.name, connection: config.name, memory: session.memory)
        }
        return matches.isEmpty ? nil : matches
    }

    public func chat(path: String, id: String, paired: Bool) -> AgentChatConnection {
        guard let item = sessions.first(where: { $0.path == path && $0.id == id }),
              let config = connections.first(where: { $0.id == item.connectionID }),
              !paired || item.isShared(on: config, path: path) else {
            return .unavailable("Cloud Chat is unavailable for this worktree or device.")
        }
        if let existing = chats[id] { return existing.connection }
        let client = CloudClient(config)
        let chat = CloudChat(session: item, aws: config.auth != .direct, read: {
            try await client.events(item.sessionID, after: $0)
        }, send: {
            try await client.send($0, to: item.sessionID)
        })
        chats[id] = chat
        return chat.connection
    }
}
#endif
