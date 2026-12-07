import Foundation
import GrafttyProtocol

/// The host's entry point for Chat. The Mac app calls it directly for its own
/// tabs, and the paired-viewer channel calls it for everyone else, so both
/// paths bind to the same session and pass the same checks.
@MainActor
public final class AgentChatService {
    private let host: AgentChatHost
    private let storage: CodexAppServerSessionStorage
    private let state: @MainActor () -> AppState

    public init(
        host: AgentChatHost = AgentChatHost(),
        storage: CodexAppServerSessionStorage,
        state: @escaping @MainActor () -> AppState
    ) {
        self.host = host
        self.storage = storage
        self.state = state
    }

    /// Chat for one viewer of one tab.
    public func connection(worktreePath: String, agentID: String) -> AgentChatConnection {
        AgentChatConnection(
            open: { [weak self] in
                await self?.open(worktreePath: worktreePath, agentID: agentID)
                    ?? .unavailable("Chat is unavailable on this host.")
            },
            submit: { [weak self] submission in
                await self?.submit(submission, worktreePath: worktreePath) ?? .rejected(.unavailable)
            },
            answer: { [weak self] binding, requestID, decision in
                await self?.answer(binding: binding, requestID: requestID, decision: decision,
                                   worktreePath: worktreePath) ?? false
            }
        )
    }

    public func open(worktreePath: String, agentID: String) async -> AgentChatFeed {
        switch await resolve(worktreePath: worktreePath, agentID: agentID) {
        case .unavailable(let reason):
            return .unavailable(reason)
        case .endpoint(let endpoint):
            do {
                let (snapshot, updates) = try await host.open(endpoint)
                return .attached(snapshot, updates)
            } catch {
                return .unavailable("Chat could not connect to this agent. The terminal is still available.")
            }
        }
    }

    public func submit(
        _ submission: AgentChatSubmission, worktreePath: String
    ) async -> AgentChatSubmissionResult {
        let binding = await resolveBinding(worktreePath: worktreePath, agentID: submission.binding.agentID)
        // AGENT-6.205: Chat never resizes the PTY and serializes turns by
        // binding/turnState/submissionID. Pairing permissions are enforced on
        // the SSH channel before reaching this service.
        return await host.submit(submission, current: binding)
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
        let storage = storage
        let teamID = repo.path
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
}
