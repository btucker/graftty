import Foundation
import GrafttyProtocol

/// Where a tab's live conversation can be reached.
public struct AgentChatEndpoint: Sendable, Equatable {
    public enum Target: Sendable, Equatable {
        /// A Codex app-server, joined through `codex app-server proxy`.
        case codex(socketPath: String, binaryPath: String)
        /// The loopback language server of an Antigravity CLI session.
        case antigravity(port: Int, conversationID: String, tokenPath: String)
        /// A Claude Code terminal session, followed through its files and pane.
        case claude(ClaudeChatTarget)
    }

    public let binding: AgentChatBinding
    public let target: Target

    public init(binding: AgentChatBinding, target: Target) {
        self.binding = binding
        self.target = target
    }

    public init(binding: AgentChatBinding, socketPath: String, binaryPath: String) {
        self.init(binding: binding, target: .codex(socketPath: socketPath, binaryPath: binaryPath))
    }
}

/// How Chat reaches a Claude Code session. Filled in by the Claude backend.
public struct ClaudeChatTarget: Sendable, Equatable {}

public enum AgentChatResolution: Sendable, Equatable {
    case endpoint(AgentChatEndpoint)
    /// The reason is shown to the user in place of Chat.
    case unavailable(String)
}

public enum AgentChatHostError: Error, Equatable {
    case unsupportedPlatform
}

/// Owns one chat session per agent tab on this host. Every viewer of a tab
/// shares that session, so they see the same rows and one viewer's accepted
/// submission makes the next one busy.
public actor AgentChatHost {
    /// Makes the backend for an endpoint. It is started by the host.
    typealias MakeBackend = @Sendable (AgentChatEndpoint) async throws -> any AgentChatBackend
    typealias CodexConnect = @Sendable (AgentChatEndpoint) throws -> any CodexChatTransport

    /// How long a tab's app-server has to answer the join.
    static let defaultStartTimeout: Duration = .seconds(15)

    private let makeBackend: MakeBackend
    private let startTimeout: Duration
    private var sessions: [String: (endpoint: AgentChatEndpoint, session: any AgentChatBackend)] = [:]

    public init() {
        self.init(connect: { endpoint in
            #if os(macOS)
            guard case .codex(let socketPath, let binaryPath) = endpoint.target else {
                throw AgentChatHostError.unsupportedPlatform
            }
            return try CodexAppServerProxyTransport(binaryPath: binaryPath, socketPath: socketPath)
            #else
            throw AgentChatHostError.unsupportedPlatform
            #endif
        })
    }

    init(makeBackend: @escaping MakeBackend, startTimeout: Duration = AgentChatHost.defaultStartTimeout) {
        self.makeBackend = makeBackend
        self.startTimeout = startTimeout
    }

    /// Codex tabs only: each session talks to the transport `connect` makes.
    init(connect: @escaping CodexConnect, startTimeout: Duration = AgentChatHost.defaultStartTimeout) {
        self.init(makeBackend: { endpoint in
            CodexChatSession(binding: endpoint.binding, transport: try await Self.offActor { try connect(endpoint) })
        }, startTimeout: startTimeout)
    }

    /// Whether a tab may show the Chat / Terminal switch, judged from the
    /// agent alone. `resolve` still decides whether Chat can attach.
    public static func offers(_ agent: ManagedAgent) -> Bool {
        agent.provider == .codex && (agent.status == .running || agent.status == .waiting)
            && agent.providerSessionID?.isEmpty == false
    }

    /// Binds a tab's agent to its running conversation. It matches the exact
    /// agent, terminal session, live app-server process, and thread; a provider
    /// name and worktree path can describe two different tabs.
    public static func resolve(
        agent: ManagedAgent?,
        record: CodexAppServerSessionRecord?,
        appServerIsRunning: Bool
    ) -> AgentChatResolution {
        guard let agent else { return .unavailable("This agent is no longer available.") }
        guard agent.provider == .codex else {
            return .unavailable("Chat is not available for this agent yet. Use Terminal.")
        }
        guard offers(agent), let conversation = agent.providerSessionID else {
            return .unavailable("This agent has no running conversation.")
        }
        guard let record, appServerIsRunning else {
            return .unavailable("This Codex session is not connected to Graftty, so Chat cannot attach to it.")
        }
        guard record.threadID == conversation else {
            return .unavailable("The agent switched conversations. Reopen Chat once it settles.")
        }
        return .endpoint(AgentChatEndpoint(
            binding: AgentChatBinding(
                agentID: agent.id, assignmentID: agent.assignmentID.uuidString, conversationID: conversation
            ),
            socketPath: record.socketPath,
            binaryPath: record.realBinaryPath
        ))
    }

    /// Attaches a viewer. A tab whose conversation changed gets a new session;
    /// the old one ends for the viewers still holding it.
    public func open(
        _ endpoint: AgentChatEndpoint, features: AgentChatFeatures = []
    ) async throws -> (AgentChatSnapshot, AsyncStream<AgentChatUpdate>) {
        let agentID = endpoint.binding.agentID
        if let existing = sessions[agentID] {
            if existing.endpoint == endpoint, await existing.session.snapshot.endedReason == nil {
                return await existing.session.subscribe(features: features)
            }
            sessions[agentID] = nil
            // The agent is still running when only its conversation changed.
            await existing.session.stop(reason: existing.endpoint.binding == endpoint.binding
                ? AgentChatBackendReason.agentExited : AgentChatBackendReason.conversationChanged)
        }
        let session = try await makeBackend(endpoint)
        // A server that takes the connection and then never answers must not
        // leave the viewer loading. Stopping the session fails the join.
        let deadline = Task { [startTimeout] in
            guard (try? await Task.sleep(for: startTimeout)) != nil else { return }
            await session.stop(reason: AgentChatBackendReason.agentExited)
        }
        do {
            try await session.start()
            deadline.cancel()
        } catch {
            deadline.cancel()
            await session.stop(reason: AgentChatBackendReason.agentExited)
            throw error
        }
        if let raced = sessions[agentID], raced.endpoint == endpoint {
            // Another viewer attached while this one was connecting.
            await session.stop(reason: AgentChatBackendReason.agentExited)
            return await raced.session.subscribe(features: features)
        }
        sessions[agentID] = (endpoint, session)
        return await session.subscribe(features: features)
    }

    /// `current` is the tab's binding as resolved now.
    public func submit(
        _ submission: AgentChatSubmission, current: AgentChatBinding?, features: AgentChatFeatures = []
    ) async -> AgentChatSubmissionResult {
        guard let session = session(for: submission.binding, current: current) else {
            return .rejected(current == submission.binding ? .unavailable : .staleBinding)
        }
        return await session.submit(submission, features: features)
    }

    public func answer(
        binding: AgentChatBinding, requestID: String, decision: AgentChatDecision,
        current: AgentChatBinding?
    ) async -> Bool {
        guard let session = session(for: binding, current: current) else { return false }
        return await session.answer(requestID: requestID, decision: decision)
    }

    /// Launching a provider's client and its handshake can block. They run
    /// off the host actor, as team delivery does, so other tabs are not held up.
    static func offActor<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try work() })
            }
        }
    }

    private func session(for binding: AgentChatBinding, current: AgentChatBinding?) -> (any AgentChatBackend)? {
        guard binding == current, let existing = sessions[binding.agentID],
              existing.endpoint.binding == binding else { return nil }
        return existing.session
    }
}
