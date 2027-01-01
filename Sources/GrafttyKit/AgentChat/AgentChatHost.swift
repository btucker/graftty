import Foundation
import GrafttyProtocol

/// Where a tab's live conversation can be reached.
public struct AgentChatEndpoint: Sendable, Equatable {
    public enum Target: Sendable, Equatable {
        /// A Codex app-server reached through its Unix socket.
        case codex(socketPath: String)
        /// The loopback language server of an Antigravity CLI session.
        case antigravity(port: Int, conversationID: String, tokenPath: String, pid: Int32, processStart: Int64)
        /// A Claude Code terminal session, followed through its files and pane.
        case claude(ClaudeChatTarget)
    }

    public let binding: AgentChatBinding
    public let target: Target

    public init(binding: AgentChatBinding, target: Target) {
        self.binding = binding
        self.target = target
    }

    public init(binding: AgentChatBinding, socketPath: String) {
        self.init(binding: binding, target: .codex(socketPath: socketPath))
    }
}

public enum AgentChatResolution: Sendable, Equatable {
    case endpoint(AgentChatEndpoint)
    /// The reason is shown to the user in place of Chat.
    case unavailable(String)
}

public enum AgentChatHostError: Error, Equatable {
    case sessionReplaced
    case unsupportedPlatform
    /// The provider's local server credential could not be read.
    case missingCredential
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

    /// The agents that the new Chat can connect to. Today's viewers of these agents get the same records.
    nonisolated let conversations: ConversationHost
    private let makeBackend: MakeBackend
    private let startTimeout: Duration
    private var sessions: [String: (endpoint: AgentChatEndpoint, session: any AgentChatBackend)] = [:]

    /// `claudePermissions` is the registry the control socket fills from
    /// Claude's permission hook; `zmx` reaches Claude tabs' terminals.
    public init(claudePermissions: ClaudeChatPermissionRegistry = ClaudeChatPermissionRegistry(), zmx: ZmxLauncher? = nil,
                conversations: ConversationHost = ConversationHost()) {
        self.init(makeBackend: { endpoint in
            try await Self.makeDefaultBackend(endpoint, claudePermissions: claudePermissions, zmx: zmx)
        }, conversations: conversations)
    }

    /// Chat is served only by the Mac app; other platforms have no backends.
    private static func makeDefaultBackend(
        _ endpoint: AgentChatEndpoint, claudePermissions: ClaudeChatPermissionRegistry, zmx: ZmxLauncher?
    ) async throws -> any AgentChatBackend {
        #if os(macOS)
        switch endpoint.target {
        case .codex(let socketPath):
            let transport = try await offActor {
                try CodexAppServerSocketTransport(socketPath: socketPath)
            }
            return CodexChatSession(binding: endpoint.binding, transport: transport)
        case .antigravity(let port, let conversationID, let tokenPath, let pid, let processStart):
            guard (tokenPath as NSString).lastPathComponent == "\(pid).token",
                  let token = try await offActor({ AntigravityServerBinder.readToken(atPath: tokenPath) }) else {
                throw AgentChatHostError.missingCredential
            }
            return AntigravityChatSession(
                binding: endpoint.binding, conversationID: conversationID,
                rpc: AntigravityHTTPRPC(port: port, token: token, pid: pid, processStart: processStart)
            )
        case .claude(let target):
            guard let zmx else { throw AgentChatHostError.unsupportedPlatform }
            return ClaudeChatSession(
                binding: endpoint.binding, target: target,
                pane: .zmx(launcher: zmx, sessionName: target.paneSessionName), registry: claudePermissions
            )
        }
        #else
        throw AgentChatHostError.unsupportedPlatform
        #endif
    }

    init(makeBackend: @escaping MakeBackend, startTimeout: Duration = AgentChatHost.defaultStartTimeout,
         conversations: ConversationHost = ConversationHost()) {
        self.conversations = conversations
        self.makeBackend = { endpoint in
            if let session = try await conversations.session(for: endpoint) { return LegacyConversationBackend(session: session) }
            return try await makeBackend(endpoint)
        }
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
        [.codex, .antigravity, .claude].contains(agent.provider) && (agent.status == .running || agent.status == .waiting)
            && agent.providerSessionID?.isEmpty == false
    }

    /// Binds an Antigravity tab to the agent server serving its conversation.
    /// `transport` comes from the agent's presence record, and
    /// `serverIsRunning` says whether that record's process is still alive.
    public static func resolveAntigravity(
        agent: ManagedAgent, record: TeamPresenceRecord?, serverIsRunning: Bool
    ) -> AgentChatResolution {
        guard offers(agent), agent.provider == .antigravity, let conversation = agent.providerSessionID else {
            return .unavailable("This agent has no running conversation.")
        }
        guard serverIsRunning, let record, let processStart = record.processStartTimeMicroseconds,
              case .antigravity(let port, let conversationID, let tokenPath) = record.transport else {
            return .unavailable("This Antigravity session is not connected to Graftty, so Chat cannot attach to it.")
        }
        guard conversationID == conversation else {
            return .unavailable("The agent switched conversations. Reopen Chat once it settles.")
        }
        return .endpoint(AgentChatEndpoint(
            binding: binding(agent, conversation),
            target: .antigravity(port: port, conversationID: conversationID, tokenPath: tokenPath,
                                 pid: record.pid, processStart: processStart)
        ))
    }

    /// Binds a Claude tab to its live process: the session file names the
    /// tab's conversation and its pid is alive, and the transcript exists.
    static func resolveClaude(
        agent: ManagedAgent, transcript: URL?, status: ClaudeSessionStatus?, sessionsDirectory: URL,
        paneSessionName: String?
    ) -> AgentChatResolution {
        guard offers(agent), agent.provider == .claude, let conversation = agent.providerSessionID else {
            return .unavailable("This agent has no running conversation.")
        }
        guard let transcript, let status, status.sessionID == conversation, let paneSessionName else {
            return .unavailable("This Claude session is not connected to Graftty, so Chat cannot attach to it.")
        }
        return .endpoint(AgentChatEndpoint(
            binding: binding(agent, conversation),
            target: .claude(ClaudeChatTarget(
                sessionID: conversation, transcriptURL: transcript, sessionsDirectory: sessionsDirectory,
                paneSessionName: paneSessionName, pid: status.pid
            ))
        ))
    }

    private static func binding(_ agent: ManagedAgent, _ conversation: String) -> AgentChatBinding {
        AgentChatBinding(agentID: agent.id, assignmentID: agent.assignmentID.uuidString, conversationID: conversation)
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
            binding: binding(agent, conversation),
            socketPath: record.socketPath
        ))
    }

    /// Attaches a viewer. A tab whose conversation changed gets a new session;
    /// the old one ends for the viewers still holding it.
    public func open(
        _ endpoint: AgentChatEndpoint, features: AgentChatFeatures = []
    ) async throws -> (AgentChatSnapshot, AsyncStream<AgentChatUpdate>) {
        let feed = try await openFeed(endpoint, features: features, resume: nil)
        if case .attached(let snapshot, let updates) = feed {
            return (snapshot, updates)
        }
        preconditionFailure("openFeed with resume == nil always returns .attached")
    }

    /// Attaches a viewer, attempting delta resume from `resume` only when
    /// rejoining an already-live backend session for `endpoint`.
    public func openFeed(
        _ endpoint: AgentChatEndpoint,
        features: AgentChatFeatures = [],
        resume: AgentChatResumeCursor? = nil
    ) async throws -> AgentChatFeed {
        let agentID = endpoint.binding.agentID
        // Leave a disconnected session in place until a replacement joins.
        // It still owns any queued messages if the join fails.
        var reconnecting: (any AgentChatBackend)?
        if let existing = sessions[agentID], existing.endpoint == endpoint {
            if await existing.session.canReuse {
                return await existing.session.subscribe(features: features, resume: resume)
            }
            reconnecting = existing.session
        } else if let existing = sessions[agentID] {
            sessions[agentID] = nil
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
        if let previous = reconnecting as? CodexChatSession,
           let replacement = session as? CodexChatSession {
            await replacement.prepareReconnect(from: previous)
        }
        // Only one reconnect can publish and drain the old queue. A slower
        // viewer can join the winner but cannot replace a changed conversation.
        let replaced = sessions[agentID]
        let lostRace = reconnecting.map { replaced?.session !== $0 } ?? (replaced?.endpoint == endpoint)
        if lostRace {
            await session.stop(reason: AgentChatBackendReason.agentExited)
            guard let winner = sessions[agentID], winner.endpoint == endpoint, await winner.session.canReuse
            else { throw AgentChatHostError.sessionReplaced }
            return await winner.session.subscribe(features: features, resume: nil)
        }
        sessions[agentID] = (endpoint, session)
        // A session for another endpoint registered while this one connected:
        // end it rather than leave it running with no owner.
        if let replaced {
            await replaced.session.stop(reason: replaced.endpoint.binding == endpoint.binding
                ? AgentChatBackendReason.agentExited : AgentChatBackendReason.conversationChanged)
        }
        // A freshly created backend starts at sequence 0; never delta-resume against it.
        return await session.subscribe(features: features, resume: nil)
    }

    /// `current` is the tab's binding as resolved now.
    public func submit(
        _ submission: AgentChatSubmission, current: AgentChatBinding?, features: AgentChatFeatures = []
    ) async -> AgentChatSubmissionResult {
        guard let session = session(for: submission.binding, current: current) else {
            return .rejected(current == submission.binding ? .unavailable : .staleBinding)
        }
        guard submission.mode == nil || features.contains(.midTurnSteering) else { return .rejected(.unavailable) }
        var prepared: AgentChatSubmission
        let images = submission.images ?? []
        let documents = submission.documents ?? []
        if !images.isEmpty || !documents.isEmpty {
            guard images.isEmpty || features.contains(.images),
                  documents.isEmpty || features.contains(.documents),
                  AgentChatDocument.validationError(documents, images: images) == nil,
                  WorktreePromptImageSet.validationError(images) == nil else {
                return .rejected(.unavailable)
            }
            do {
                let (imagePaths, documentPaths) = try await Self.offActor {
                    let staging = HostFileStaging()
                    let files = try documents.map { try staging.stage($0.data, named: $0.name, id: UUID()).path }
                    let pictures = try images.enumerated().map { index, image in
                        try staging.stage(image, named: "image-\(index + 1).png", id: UUID()).path
                    }
                    return (pictures, files)
                }
                guard self.session(for: submission.binding, current: current) === session else { return .rejected(.staleBinding) }
                var parts = submission.text.isEmpty ? [] : [submission.text]
                if !documentPaths.isEmpty { parts.append("Attached documents:\n" + documentPaths.joined(separator: "\n")) }
                // Codex consumes this suffix as native image inputs. Keep it last.
                if !imagePaths.isEmpty { parts.append(AgentChatSubmission.imageReferences(imagePaths)) }
                prepared = AgentChatSubmission(binding: submission.binding, submissionID: submission.submissionID,
                    text: parts.joined(separator: "\n\n"), expectedDraft: submission.expectedDraft, mode: submission.mode)
                prepared.stagedImagePaths = imagePaths
            } catch {
                return .rejected(.unavailable)
            }
        } else {
            prepared = submission
        }
        let result = await session.submit(prepared, features: features)
        // An older viewer cannot decode `draftChanged`; to it the terminal is busy.
        if result == .rejected(.draftChanged), !features.contains(.terminalDraft) { return .rejected(.busy) }
        return result
    }

    public func answer(
        binding: AgentChatBinding, requestID: String, decision: AgentChatDecision,
        current: AgentChatBinding?
    ) async -> Bool {
        guard let session = session(for: binding, current: current) else { return false }
        return await session.answer(requestID: requestID, decision: decision)
    }

    public func cancelQueued(binding: AgentChatBinding, submissionID: String, current: AgentChatBinding?) async -> Bool {
        guard let session = session(for: binding, current: current) else { return false }
        return await session.cancelQueued(submissionID: submissionID)
    }

    public func promoteQueued(
        binding: AgentChatBinding, submissionID: String, current: AgentChatBinding?, features: AgentChatFeatures
    ) async -> Bool {
        guard let session = session(for: binding, current: current) else { return false }
        return await session.promoteQueued(submissionID: submissionID, features: features)
    }

    public func editQueued(
        binding: AgentChatBinding, submissionID: String, text: String, current: AgentChatBinding?
    ) async -> Bool {
        guard let session = session(for: binding, current: current) else { return false }
        return await session.editQueued(submissionID: submissionID, text: text)
    }

    public func interrupt(binding: AgentChatBinding, current: AgentChatBinding?) async -> Bool {
        guard let session = session(for: binding, current: current) else { return false }
        return await session.interrupt()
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
