import Foundation
import GrafttyProtocol

/// The host's entry point for Chat. The Mac app calls it directly for its own
/// tabs, and the paired-viewer channel calls it for everyone else, so both
/// paths bind to the same session and pass the same checks.
@MainActor
public final class AgentChatService {
    private let host: AgentChatHost
    private let storage: CodexAppServerSessionStorage
    private let presence: TeamPresenceStorage?
    private let claudeDirectory: URL
    private let state: @MainActor () -> AppState

    /// `presence` holds the records that locate Antigravity agent servers;
    /// `claudeDirectory` holds Claude's `sessions` and `projects`.
    public init(
        host: AgentChatHost = AgentChatHost(),
        storage: CodexAppServerSessionStorage,
        presence: TeamPresenceStorage? = nil,
        claudeDirectory: URL = ClaudePeerSessionRegistry.defaultDirectory().deletingLastPathComponent(),
        state: @escaping @MainActor () -> AppState
    ) {
        self.host = host
        self.storage = storage
        self.presence = presence
        self.claudeDirectory = claudeDirectory
        self.state = state
    }

    /// Chat for one viewer of one tab. `features` are what that viewer can decode.
    public func connection(
        worktreePath: String, agentID: String, features: AgentChatFeatures
    ) -> AgentChatConnection {
        var connection = AgentChatConnection(
            openResuming: { [weak self] resume in
                await self?.open(worktreePath: worktreePath, agentID: agentID, features: features, resume: resume)
                    ?? .unavailable("Chat is unavailable on this host.")
            },
            submit: { [weak self] submission in
                guard submission.binding.agentID == agentID else { return .rejected(.staleBinding) }
                return await self?.submit(submission, worktreePath: worktreePath, features: features)
                    ?? .rejected(.unavailable)
            },
            answer: { [weak self] binding, requestID, decision in
                guard binding.agentID == agentID else { return false }
                return await self?.answer(binding: binding, requestID: requestID, decision: decision,
                                   worktreePath: worktreePath) ?? false
            },
            cancelQueued: { [weak self] binding, id in
                guard features.contains(.midTurnSteering), binding.agentID == agentID, let self else { return false }
                let current = await self.resolveBinding(worktreePath: worktreePath, agentID: agentID)
                return await self.host.cancelQueued(binding: binding, submissionID: id, current: current)
            },
            promoteQueued: { [weak self] binding, id in
                guard features.contains(.midTurnSteering), binding.agentID == agentID, let self else { return false }
                let current = await self.resolveBinding(worktreePath: worktreePath, agentID: agentID)
                return await self.host.promoteQueued(binding: binding, submissionID: id, current: current, features: features)
            },
            editQueued: { [weak self] binding, id, text in
                guard features.contains(.midTurnSteering), binding.agentID == agentID, let self else { return false }
                let current = await self.resolveBinding(worktreePath: worktreePath, agentID: agentID)
                return await self.host.editQueued(binding: binding, submissionID: id, text: text, current: current)
            },
            explain: { [weak self] question in
                guard let self, question.binding.agentID == agentID else { return .unavailable }
                let id = UUID()
                let result = await WhyHandoff(id: id).request(question, worktree: worktreePath) {
                    let submission = AgentChatSubmission(binding: question.binding, submissionID: id.uuidString,
                                                         text: AgentChatWhy.invocation(id))
                    return await self.submit(submission, worktreePath: worktreePath, features: features)
                }
                guard await self.resolveBinding(worktreePath: worktreePath, agentID: agentID) == question.binding
                else { return .unavailable }
                return result
            },
            interrupt: { [weak self] binding in
                guard features.contains(.midTurnSteering), binding.agentID == agentID, let self else { return false }
                let current = await self.resolveBinding(worktreePath: worktreePath, agentID: agentID)
                return await self.host.interrupt(binding: binding, current: current)
            }
        )
        if features.contains(.conversation) { connection.conversation = conversation(worktreePath: worktreePath, agentID: agentID) }
        return connection
    }

    /// The new Chat for one device.
    public func conversation(worktreePath: String, agentID: String) -> ConversationClient {
        ConversationViewer(host: host.conversations, resolve: { [weak self] in
            await self?.resolve(worktreePath: worktreePath, agentID: agentID) ?? .unavailable("Chat is unavailable on this host.")
        }).client
    }

    /// Answers a request of the new Chat, whether or not a device shows it.
    public func answer(
        worktreePath: String, agentID: String, askID: String, answerID: String, decision: AgentChatDecision,
        mode: String? = nil, note: String? = nil
    ) async -> ConversationOutcome {
        switch await resolve(worktreePath: worktreePath, agentID: agentID) {
        case .unavailable(let reason): return .refused(reason)
        case .endpoint(let endpoint):
            do {
                guard let session = try await host.conversations.session(for: endpoint) else {
                    return .refused("The new Chat is not available for this agent.")
                }
                return await session.perform(.answer(askID: askID, answerID: answerID, decision: decision, mode: mode, note: note))
            } catch {
                return .refused("Chat could not connect to this agent. The terminal is still available.")
            }
        }
    }

    public func open(
        worktreePath: String,
        agentID: String,
        features: AgentChatFeatures = [],
        resume: AgentChatResumeCursor? = nil
    ) async -> AgentChatFeed {
        switch await resolve(worktreePath: worktreePath, agentID: agentID) {
        case .unavailable(let reason):
            return .unavailable(reason)
        case .endpoint(let endpoint):
            do {
                return try await host.openFeed(endpoint, features: features, resume: resume)
            } catch {
                return .unavailable("Chat could not connect to this agent. The terminal is still available.")
            }
        }
    }

    public func submit(
        _ submission: AgentChatSubmission, worktreePath: String, features: AgentChatFeatures = []
    ) async -> AgentChatSubmissionResult {
        let binding = await resolveBinding(worktreePath: worktreePath, agentID: submission.binding.agentID)
        // AGENT-6.205: Chat never resizes the PTY and serializes turns by
        // binding/turnState/submissionID. Pairing permissions are enforced on
        // the SSH channel before reaching this service.
        return await host.submit(submission, current: binding, features: features)
    }

    public func answer(
        binding: AgentChatBinding, requestID: String, decision: AgentChatDecision,
        worktreePath: String
    ) async -> Bool {
        let current = await resolveBinding(worktreePath: worktreePath, agentID: binding.agentID)
        return await host.answer(
            binding: binding, requestID: requestID, decision: decision, current: current
        )
    }

    private func resolveBinding(worktreePath: String, agentID: String) async -> AgentChatBinding? {
        if case .endpoint(let endpoint) = await resolve(worktreePath: worktreePath, agentID: agentID) {
            return endpoint.binding
        }
        return nil
    }

    private func resolve(worktreePath: String, agentID: String) async -> AgentChatResolution {
        let state = state()
        guard let repo = state.repo(forWorktreePath: worktreePath),
              let worktree = state.worktree(forPath: worktreePath),
              let agent = worktree.agents.first(where: { $0.id == agentID }) else {
            return AgentChatHost.resolve(agent: nil, record: nil, appServerIsRunning: false)
        }
        let sessionName = agent.paneSlotID.flatMap { worktree.paneSessions[$0] }.map(ZmxLauncher.sessionName(for:))
        // A tab that cannot offer Chat needs no record: skip the disk read.
        guard AgentChatHost.offers(agent) else {
            return AgentChatHost.resolve(agent: agent, record: nil, appServerIsRunning: false)
        }
        let teamID = repo.path
        if agent.provider == .antigravity {
            return await resolveAntigravity(agent, teamID: teamID, worktreePath: worktreePath, sessionName: sessionName)
        }
        if agent.provider == .claude {
            return await resolveClaude(agent, worktreePath: worktreePath, sessionName: sessionName)
        }
        let storage = storage
        let record: CodexAppServerSessionRecord? = await OffMainIO.run {
            guard let sessionName else { return nil }
            return try? storage.read(teamID: teamID, worktree: worktreePath, paneSessionName: sessionName)
        }
        // A reused PID is another process. Match the recorded start time.
        let running = record.map { record in
            record.appServerProcessStartTimeMicroseconds.map {
                ProcessIdentityReader.startTimeMicroseconds(ofPID: record.appServerPID) == $0
            } ?? false
        } ?? false
        return AgentChatHost.resolve(agent: agent, record: record, appServerIsRunning: running)
    }

    /// Claude's session file for the conversation names a live pid, and the
    /// conversation's transcript exists.
    private func resolveClaude(_ agent: ManagedAgent, worktreePath: String, sessionName: String?) async -> AgentChatResolution {
        let sessions = claudeDirectory.appendingPathComponent("sessions")
        let projects = claudeDirectory.appendingPathComponent("projects")
        let sessionID = agent.providerSessionID ?? ""
        let (transcript, status) = await OffMainIO.run {
            (ClaudeTranscriptLocator.transcript(sessionID: sessionID, worktreePath: worktreePath, projectsDirectory: projects),
             ClaudeSessionStatus.find(sessionID: sessionID, in: sessions, isAlive: TeamPresenceMonitor.kernelIsAlive))
        }
        return AgentChatHost.resolveClaude(agent: agent, transcript: transcript, status: status,
                                           sessionsDirectory: sessions, paneSessionName: sessionName)
    }

    /// The tab's own pane registered the `agy` process, and that process is
    /// still the one that registered.
    private func resolveAntigravity(
        _ agent: ManagedAgent, teamID: String, worktreePath: String, sessionName: String?
    ) async -> AgentChatResolution {
        let presence = presence
        let record: TeamPresenceRecord? = await OffMainIO.run {
            guard let presence, let sessionName else { return nil }
            let records = (try? presence.list(teamID: teamID, worktree: worktreePath, runtime: .antigravity)) ?? []
            return records.filter { $0.paneSessionName == sessionName && $0.isSubagent != true }
                .max { $0.registeredAt < $1.registeredAt }
        }
        let running = record.map { record in
            record.processStartTimeMicroseconds.map {
                ProcessIdentityReader.startTimeMicroseconds(ofPID: record.pid) == $0
            } ?? false
        } ?? false
        return AgentChatHost.resolveAntigravity(agent: agent, record: record, serverIsRunning: running)
    }
}
