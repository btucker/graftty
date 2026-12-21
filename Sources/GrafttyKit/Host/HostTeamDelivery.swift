import Foundation

private final class HostDeliveryLiveness: TeamDeliveryLivenessChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var liveSessions: Set<String> = []
    func replace(_ names: Set<String>) { lock.withLock { liveSessions = names } }
    func isLivePaneSession(_ name: String) -> Bool { lock.withLock { liveSessions.contains(name) } }
    func processStartTimeMicroseconds(ofPID pid: Int32) -> Int64? { ProcessIdentityReader.startTimeMicroseconds(ofPID: pid) }
}

private final class HostPresenceSnapshot: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [TeamPresenceRecord] = []
    func replace(_ records: [TeamPresenceRecord]) { lock.withLock { self.records = records } }
    func current() -> [TeamPresenceRecord] { lock.withLock { records } }
}

public extension HeadlessHostRuntime {
    /// Retries pending native messages after provider registration and host
    /// restart. The existing services own ordering, watermarks, and retries.
    func startTeamDelivery() {
        guard deliveryTask == nil else { return }
        let storage = presence
        let liveness = HostDeliveryLiveness()
        let presenceSnapshot = HostPresenceSnapshot()
        let codex = CodexAppServerDeliveryService(inbox: inbox,
            presenceRecords: { presenceSnapshot.current() },
            sessionStorage: CodexAppServerSessionStorage(rootDirectory: storage.rootDirectory),
            liveness: liveness, client: CodexAppServerClient(), eventLog: nil)
        let bridge = ClaudePeerReplyBridge(directoryParent: configuration.runtimeDirectory) { [weak self] message, agent, reply in
            guard let self else { return .error("host stopped") }
            return await self.handle(.teamReply(callerWorktree: agent.worktreePath, callerAgentID: agent.id.rawValue,
                messageID: message.id, text: reply.body, priority: reply.priority == .now ? .urgent : .normal))
        }
        let claude = ClaudePeerDeliveryService(inbox: inbox,
            presenceRecords: { presenceSnapshot.current() },
            agentReachability: { TeamAgentReachability.isReachableForNativeDelivery($0, liveness: liveness) },
            eventLog: nil, replyBridge: bridge)
        let binder = AntigravityServerBinder(tokenDirectory: AntigravityServerBinder.defaultTokenDirectory(
            stateDirectory: configuration.stateDirectory
        ))
        let antigravity = AntigravityDeliveryService(inbox: inbox,
            presenceRecords: { presenceSnapshot.current() },
            agentReachability: { TeamAgentReachability.isReachableForNativeDelivery($0, liveness: liveness) },
            readToken: { binder.readToken($0) }, eventLog: nil)
        let antigravityAttention = AntigravityAttentionMonitor(
            readToken: { binder.readToken($0) },
            onEvent: { [weak self] event in
                guard let self else { return }
                await MainActor.run {
                    ControlRequestCore.applyAntigravityAttentionEvent(event, platform: self.controlPlatform)
                }
            }
        )
        let askPendingTracker = WorktreeAskPendingTracker()
        askPendingTracker.seed(repos: state.repos)
        deliveryTask = Task { [weak self] in
            defer {
                Task {
                    await bridge.close()
                    await antigravityAttention.stopAll()
                }
            }
            while !Task.isCancelled {
                guard let self else { return }
                let records = await Task.detached(priority: .utility) { (try? storage.listAll()) ?? [] }.value
                presenceSnapshot.replace(records)
                let topLevel = records.filter { $0.isSubagent != true }
                await antigravityAttention.reconcile(records: topLevel)
                let repos = self.state.repos
                for due in askPendingTracker.poll(repos: repos) {
                    try? self.controlPlatform.teamEventDispatcher.dispatchWorktreeAskPending(due, repos: repos)
                }
                await WorktreeCheck.deliverDue(on: self.controlPlatform, records: topLevel)
                let needsSessions = !topLevel.isEmpty || self.hasActiveManagedAgents()
                let names: Set<String>?
                if needsSessions {
                    names = try? await self.terminals.sessions()
                    if let names { liveness.replace(names) }
                } else {
                    names = nil
                }
                await AgentControl.reconcileOutbox(
                    platform: self.controlPlatform,
                    liveSessions: names,
                    presenceRecords: records
                )
                let targets = Dictionary(grouping: topLevel, by: \.worktree)
                for (path, records) in targets {
                    guard let team = records.first?.teamID else { continue }
                    await codex.onMessageArrival(team: team, worktree: path)
                    await claude.onMessageArrival(team: team, worktree: path)
                    await antigravity.onMessageArrival(team: team, worktree: path)
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    internal func hasActiveManagedAgents() -> Bool {
        state.repos.contains { repo in
            repo.worktrees.contains { worktree in
                worktree.agents.contains { agent in
                    agent.status != .closed && agent.status != .starting
                        && agent.paneSlotID.flatMap { worktree.paneSessions[$0] } != nil
                }
            }
        }
    }
}
