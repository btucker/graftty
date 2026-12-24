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
    private var codexChats: [String:CodexCloudChat] = [:]
    /// Chats opened from a cloud agent's row, by record ID.
    private var agentChats: [String: OpenAgentChat] = [:]
    private var viewerGenerations: [String: UUID] = [:]

    private struct OpenAgentChat {
        let connectionID: UUID
        let chat: CloudChat
        /// Nil for a single session.
        let timeline: CloudAgentTimeline?
    }

    let teamStore: CloudTeamStore
    private let defaults: UserDefaults
    private static let profilesKey = "claudePlatformConnections.v1"
    private static let sessionsKey = "claudePlatformSessions.v1"

    init(defaults: UserDefaults = .standard, inboxRoot: URL = AppState.defaultDirectory.appendingPathComponent("cloud-inboxes")) {
        teamStore = CloudTeamStore(root: inboxRoot)
        self.defaults = defaults
        connections = defaults.data(forKey: Self.profilesKey).flatMap { try? JSONDecoder().decode([CloudConnection].self, from: $0) } ?? []
        sessions = defaults.data(forKey: Self.sessionsKey).flatMap { try? JSONDecoder().decode([CloudSession].self, from: $0) } ?? []
    }

    public func save(_ config: CloudConnection, key: String, replacing original: CloudConnection?) throws {
        var updated = connections
        if config.isCodex {
            guard key.isEmpty, CodexCloudCommand.validEnvironment(config.environment) else {
                throw ProviderError("Check the Codex Cloud environment ID.")
            }
        }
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
            if !config.allowPaired && prior.allowPaired {
                for item in sessions where item.connectionID == config.id {
                    viewerGenerations[item.id] = UUID()
                    if let chat = codexChats[item.id] { chat.revokeViewers() }
                    else { stop(item) }
                }
            }
        } else {
            if config.usesKeychain {
                guard !key.isEmpty else { throw ProviderError("Add a new connection with an API key.") }
                try CloudKeychain.add(key, id: config.id)
            }
            updated.append(config)
        }
        defaults.set(try JSONEncoder().encode(updated), forKey: Self.profilesKey)
        connections = updated
    }

    public func remove(_ config: CloudConnection) async throws {
        if config.usesKeychain { try CloudKeychain.delete(config.id) }
        for session in sessions where session.connectionID == config.id { stop(session) }
        for (id, open) in agentChats where open.connectionID == config.id {
            agentChats[id] = nil
            Task { await open.chat.stop() }
        }
        let cleanup = try saveSessions(sessions.filter { $0.connectionID != config.id })
        let remaining = connections.filter { $0.id != config.id }
        defaults.set(try JSONEncoder().encode(remaining), forKey: Self.profilesKey)
        connections = remaining
        try await cleanup?.value
    }

    private func stop(_ item: CloudSession) {
        viewerGenerations.removeValue(forKey: item.id)
        codexChats.removeValue(forKey: item.id)?.stop()
        if let chat = chats.removeValue(forKey: item.id) {
            Task { await chat.stop() }
        }
    }

    @discardableResult
    func saveSessions(_ items: [CloudSession]) throws -> Task<Void, Error>? {
        let active = Set(items.compactMap(\.teamInboxID))
        let retired = sessions.compactMap(\.teamInboxID).filter { !active.contains($0) }
        defaults.set(try JSONEncoder().encode(items), forKey: Self.sessionsKey)
        sessions = items
        guard !retired.isEmpty else { return nil }
        return Task { [teamStore] in
            var failed = false
            for id in retired {
                do { try await teamStore.erase(id) }
                catch { failed = true }
            }
            if failed { throw ProviderError("The Mac retired the inboxes but couldn’t delete all pending messages.") }
        }
    }

    public func forget(_ item: CloudSession) async throws {
        guard sessions.contains(where: { $0.id == item.id && $0.teamInboxID == item.teamInboxID }) else {
            throw ProviderError("The session’s team inbox changed. Review the link again.")
        }
        stop(item)
        let cleanup = try saveSessions(sessions.filter { $0.id != item.id })
        try await cleanup?.value
    }

    public func launch(_ input: CloudLaunch, config: CloudConnection, path: String, name: String,
                       stores: [CloudResource]) async throws -> CloudSession {
        if config.isCodex { try await CodexCloudCLI.check(environment: config.environment) }
        else { try await AnthropicCLI.shared.ensureInstalled() }
        guard connections.contains(config) else { throw ProviderError("The connection changed. Reopen the launch sheet.") }
        if config.isCodex {
            let command = try CodexCloudCommand(config: config, input: input, path: path)
            let chat = try await CodexCloudChat.launch(command, config: config, name: String(name.prefix(80)),
                                                       memory: [input.excerpts.isEmpty ? "No local excerpts" : "Local excerpts included"])
            guard connections.contains(where: { $0.id == config.id }) else {
                chat.stop()
                throw ProviderError("Connection removed. Check thread \(chat.session.sessionID) in Codex Cloud.")
            }
            try saveSessions([chat.session] + sessions)
            codexChats[chat.session.id] = chat
            return chat.session
        }
        let id = try await CloudClient(config).launch(input)
        let session = CloudSession(connectionID: config.id, sessionID: id, path: path, name: String(name.prefix(80)),
                                   memory: input.memorySummary(stores: stores))
        guard connections.contains(where: { $0.id == config.id }) else {
            throw ProviderError("The connection was removed. Open session \(id) in Claude Console.")
        }
        try saveSessions([session] + sessions)
        return session
    }

    public func linkCodexThread(_ thread: String, config: CloudConnection, path: String, name: String) throws -> CloudSession {
        guard config.isCodex, connections.contains(config), let uuid = UUID(uuidString: thread) else {
            throw ProviderError("Check the connection and enter a Codex Cloud thread UUID.")
        }
        let id = uuid.uuidString.lowercased()
        if let existing = sessions.first(where: { $0.sessionID == id }) {
            guard existing.connectionID == config.id, existing.path == path else {
                throw ProviderError("This thread is already linked to another worktree or connection.")
            }
            return existing
        }
        let item = CloudSession(connectionID: config.id, sessionID: id, path: path, name: String(name.prefix(80)))
        try saveSessions([item] + sessions)
        return item
    }

    public func setPreviewProfile(_ profile: String, for session: CloudSession) throws {
        let name = profile.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.isEmpty || CloudPreview.validProfile(name),
              let index = sessions.firstIndex(where: { $0.id == session.id && $0.path == session.path }),
              connections.contains(where: { $0.id == session.connectionID && $0.isCodex }) else {
            throw ProviderError("Enter the Codex SSH profile name using letters, numbers, hyphens or underscores.")
        }
        var revised = sessions
        revised[index].previewSSHProfile = name.isEmpty ? nil : name
        try saveSessions(revised)
    }

    public func sharedSessions(path: String) -> [CloudSessionInfo]? {
        let matches = sessions.compactMap { session -> CloudSessionInfo? in
            guard session.path == path, let config = connections.first(where: { $0.id == session.connectionID }),
                  session.isShared(on: config, path: path) else { return nil }
            var info = CloudSessionInfo(id: session.id, name: session.name, connection: config.name,
                                        memory: session.memory, allowsSteering: config.isCodex ? false : nil)
            info.teamInboxCount = session.teamInboxCount
            return info
        }
        return matches.isEmpty ? nil : matches
    }

    /// The conversation behind a cloud agent's row. A schedule's runs read as one.
    public func chat(rowID: String, agents: CloudAgentStore) -> AgentChatConnection {
        let unavailable = "This cloud agent is no longer available."
        guard let id = agents.record(forRow: rowID)?.id else { return .unavailable(unavailable) }
        // Opening can move the chat to another connection, so each request looks it up again.
        let current: @MainActor @Sendable () -> OpenAgentChat? = { [weak self] in self?.agentChats[id] }
        let transfer = CloudPreviewTransfer()
        return AgentChatConnection(
            preview: { @MainActor [weak self] request in
                guard let open = current(), let config = self?.connections.first(where: { $0.id == open.connectionID }) else { return .unavailable }
                return await transfer.respond(request, profile: nil, allowed: { current()?.chat === open.chat }) { itemID in
                    guard let references = await open.chat.previews(for: itemID) else { return [] }
                    // The files belong to the run that made them.
                    let run = await open.timeline?.run(ofEvent: itemID) ?? id
                    return try await CloudPreview.fetch(references, config: config, session: CloudSession(
                        connectionID: config.id, sessionID: run, path: rowID, name: id))
                }
            },
            openResuming: { @MainActor [weak self] cursor in
                guard let open = await self?.openChat(rowID: rowID, agents: agents) else { return .unavailable(unavailable) }
                return await open.chat.connection.openResuming(cursor)
            },
            submit: { turn in
                guard let chat = await current()?.chat else { return .rejected(.staleBinding) }
                let result = await chat.connection.submit(turn)
                if result == .accepted { await agents.adopt(id) }
                return result
            },
            answer: { binding, request, decision in
                guard let chat = await current()?.chat else { return false }
                return await chat.connection.answer(binding, request, decision)
            })
    }

    /// A chat that someone is reading keeps its connection. Otherwise it moves to one that works.
    private func openChat(rowID: String, agents: CloudAgentStore) async -> OpenAgentChat? {
        guard let id = CloudAgentRows.recordID(forRow: rowID) else { return nil }
        if let open = agentChats[id], await !open.chat.hasViewers, agentChats[id]?.chat === open.chat,
           let record = agents.record(forRow: rowID, using: open.connectionID), record.connectionID != open.connectionID {
            agentChats[id] = nil
            Task { await open.chat.stop() }
        }
        if let open = agentChats[id] { return open }
        guard let record = agents.record(forRow: rowID), let config = connections.first(where: { $0.id == record.connectionID }) else { return nil }
        let open = makeChat(for: record, rowID: rowID, client: CloudClient(config), agents: agents)
        agentChats[id] = open
        return open
    }

    private func makeChat(for record: CloudAgentRecord, rowID: String, client: CloudClient, agents: CloudAgentStore) -> OpenAgentChat {
        let id = record.id, connectionID = record.connectionID, aws = client.config.auth != .direct
        let item = CloudSession(connectionID: connectionID, sessionID: id, path: rowID, name: record.displayName)
        guard case .deployment = record.kind else {
            let chat = CloudChat(session: item, aws: aws, read: { try await client.events(id, after: $0) }, send: { try await client.send($0, to: id) })
            return OpenAgentChat(connectionID: connectionID, chat: chat, timeline: nil)
        }
        let schedule: @MainActor @Sendable () -> CloudAgentRecord? = { agents.record(forRow: rowID, using: connectionID) }
        let timeline = CloudAgentTimeline(
            runs: { await schedule()?.runs },
            // A paused schedule still lists the runs it would have had.
            firstRun: { await schedule().flatMap { $0.isPaused ? nil : $0.nextRun } },
            hasRun: { await schedule()?.lastRun != nil },
            read: { try await client.events($0, after: $1) }, send: { try await client.send($0, to: $1) })
        let chat = CloudChat(session: item, aws: aws, read: { _ in try await timeline.events() }, send: { try await timeline.send($0) })
        return OpenAgentChat(connectionID: connectionID, chat: chat, timeline: timeline)
    }

    public func chat(path: String, id: String, paired: Bool) -> AgentChatConnection {
        guard let item = sessions.first(where: { $0.path == path && $0.id == id }),
              let config = connections.first(where: { $0.id == item.connectionID }),
              !paired || item.isShared(on: config, path: path) else {
            return .unavailable("Cloud Chat is unavailable for this worktree or device.")
        }
        var connection: AgentChatConnection
        if config.isCodex {
            let chat = codexChats[id] ?? CodexCloudChat(session: item)
            codexChats[id] = chat
            connection = chat.connection(paired: paired)
        } else {
            let client = CloudClient(config)
            let chat = chats[id] ?? CloudChat(session: item, aws: config.auth != .direct, read: {
                try await client.events(item.sessionID, after: $0)
            }, send: {
                try await client.send($0, to: item.sessionID)
            })
            chats[id] = chat
            connection = chat.connection
        }
        let transfer = CloudPreviewTransfer()
        let codex = codexChats[id]
        let claude = chats[id]
        let generation = viewerGenerations[id] ?? UUID()
        viewerGenerations[id] = generation
        let active: @MainActor @Sendable () -> CloudSession? = { [weak self] in
            guard let self, self.codexChats[id] === codex, self.chats[id] === claude,
                  let session = self.sessions.first(where: { $0.id == id && $0.path == path }),
                  !paired || (self.viewerGenerations[id] == generation && self.connections.contains {
                      session.isShared(on: $0, path: path)
                  }) else { return nil }
            return session
        }
        let submit = connection.submit
        connection.teamInbox = { @MainActor [weak self] request in
            guard let self, let current = active(), let inbox = current.teamInboxID else { return .unavailable }
            return await self.review(request, inbox: inbox, binding: current.binding, submit: submit,
                                     allowed: { active()?.teamInboxID == inbox })
        }
        connection.preview = { @MainActor request in
            guard let session = active() else { return .unavailable }
            return await transfer.respond(request, profile: session.previewSSHProfile, allowed: {
                guard let current = active() else { return false }
                return current.previewSSHProfile == session.previewSSHProfile
            }) { itemID in
                let references: [CloudPreviewReference]?
                if let codex { references = codex.previews(for: itemID) }
                else { references = await claude?.previews(for: itemID) }
                guard let references else { return [] }
                return try await CloudPreview.fetch(references, config: config, session: session)
            }
        }
        return connection
    }
}
#endif
