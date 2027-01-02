import Foundation
import GrafttyProtocol

/// Why Chat can't connect, in words for the user.
struct ConversationUnavailable: Error {
    let reason: String
}

/// Keeps one conversation per agent, however many devices show it.
public actor ConversationHost {
    /// Nil when the agent has only today's Chat.
    public typealias Connect = @Sendable (AgentChatEndpoint) async throws -> (any ConversationConnection)?

    private struct Entry {
        let id = UUID()
        let endpoint: AgentChatEndpoint
        let opening: Task<ConversationSession?, any Error>
    }

    private let connect: Connect
    private let reads: ConversationReadStore
    private let startTimeout: Duration
    private var entries: [String: Entry] = [:]

    public init(reads: ConversationReadStore = .init(), connect: @escaping Connect = { _ in nil }) {
        self.init(reads: reads, startTimeout: AgentChatHost.defaultStartTimeout, connect: connect)
    }

    init(reads: ConversationReadStore = .init(), startTimeout: Duration, connect: @escaping Connect) {
        self.reads = reads
        self.startTimeout = startTimeout
        self.connect = connect
    }

    /// The agent's conversation. Nil when it has only today's Chat.
    func session(for endpoint: AgentChatEndpoint) async throws -> ConversationSession? {
        let agentID = endpoint.binding.agentID
        let current = entries[agentID]
        if let current, current.endpoint == endpoint {
            guard let session = try await current.opening.value else { return nil }
            if await session.canReuse { return session }
            guard entries[agentID]?.id == current.id else { return try await self.session(for: endpoint) }
        }
        let entry = Entry(endpoint: endpoint, opening: Task { [connect, reads, startTimeout] in
            if let session = try? await current?.opening.value { await session.stop() }
            guard let connection = try await connect(endpoint) else { return nil }
            return try await Self.start(.init(binding: endpoint.binding, connection: connection, reads: reads), timeout: startTimeout)
        })
        entries[agentID] = entry
        do {
            let session = try await entry.opening.value
            if session == nil { forget(entry) }
            return session
        } catch {
            forget(entry)
            throw error
        }
    }

    private func forget(_ entry: Entry) {
        let agentID = entry.endpoint.binding.agentID
        if entries[agentID]?.id == entry.id { entries[agentID] = nil }
    }

    /// An agent that takes the connection and never answers must not leave a device waiting. Stopping fails the start.
    private static func start(_ session: ConversationSession, timeout: Duration) async throws -> ConversationSession {
        let deadline = Task {
            guard (try? await Task.sleep(for: timeout)) != nil else { return }
            await session.stop()
        }
        defer { deadline.cancel() }
        do {
            try await session.start()
            return session
        } catch {
            await session.stop()
            throw error
        }
    }
}

/// One device's way to a conversation. What it sends goes only to the conversation it opened.
actor ConversationViewer {
    typealias Resolve = @Sendable () async -> AgentChatResolution

    private let host: ConversationHost
    private let resolve: Resolve
    private var session: ConversationSession?

    init(host: ConversationHost, resolve: @escaping Resolve) {
        self.host = host
        self.resolve = resolve
    }

    nonisolated var client: ConversationClient {
        ConversationClient(
            open: { await self.open($0) }, perform: { await self.perform($0) },
            earlier: { await self.session?.earlier($0) }, detail: { await self.session?.detail($0, offset: $1) })
    }

    private func open(_ cursor: ConversationCursor?) async -> ConversationFeed {
        switch await resolve() {
        case .unavailable(let reason): return .unavailable(reason)
        case .endpoint(let endpoint):
            do {
                guard let session = try await host.session(for: endpoint) else { return .olderHost }
                self.session = session
                return await session.subscribe(cursor)
            } catch let error as ConversationUnavailable {
                return .unavailable(error.reason)
            } catch {
                return .unavailable("Chat could not connect to this agent. The terminal is still available.")
            }
        }
    }

    private func perform(_ command: ConversationCommand) async -> ConversationOutcome {
        guard let session else { return .refused("Chat is not connected to this agent.") }
        if case .read = command { return await session.perform(command) }
        guard case .endpoint(let endpoint) = await resolve(), endpoint.binding == session.binding else {
            return .refused(AgentChatBackendReason.conversationChanged)
        }
        return await session.perform(command)
    }
}
