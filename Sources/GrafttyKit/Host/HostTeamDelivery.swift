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

protocol HostTeamDeliveryService: Sendable {
    func onMessageArrival(team: String, worktree: String) async
    func cancelCoalesceIfImmediateWakePending(team: String, worktree: String) async
}

extension CodexAppServerDeliveryService: HostTeamDeliveryService {}
extension ClaudePeerDeliveryService: HostTeamDeliveryService {}
extension AntigravityDeliveryService: HostTeamDeliveryService {}

struct HostTeamDeliveryTarget: Hashable, Sendable {
    let team: String
    let worktree: String
}

/// Dispatches native delivery passes independently per worktree without
/// blocking the headless polling loop or serializing other worktrees behind
/// a slow delivery or 2-second system-event coalesce wait. Within a single
/// worktree, services still run sequentially so untargeted head rows cannot
/// race across providers, and subsequent poll ticks nudge any in-flight
/// coalesce wait when an immediate wake arrives.
actor HostTeamDeliveryDispatcher {
    private let deliveries: [any HostTeamDeliveryService]
    private var inFlight: [HostTeamDeliveryTarget: (id: UUID, task: Task<Void, Never>)] = [:]

    init(deliveries: [any HostTeamDeliveryService]) {
        self.deliveries = deliveries
    }

    func dispatch(targets: [HostTeamDeliveryTarget]) {
        for target in targets {
            if inFlight[target] != nil {
                let deliveries = self.deliveries
                Task.detached(priority: .utility) {
                    for delivery in deliveries {
                        await delivery.cancelCoalesceIfImmediateWakePending(
                            team: target.team,
                            worktree: target.worktree
                        )
                    }
                }
                continue
            }
            let runID = UUID()
            let deliveries = self.deliveries
            let task = Task.detached(priority: .utility) { [weak self] in
                for delivery in deliveries {
                    guard !Task.isCancelled else { break }
                    await delivery.onMessageArrival(team: target.team, worktree: target.worktree)
                }
                await self?.finish(target: target, id: runID)
            }
            inFlight[target] = (runID, task)
        }
    }

    private func finish(target: HostTeamDeliveryTarget, id: UUID) {
        if inFlight[target]?.id == id {
            inFlight.removeValue(forKey: target)
        }
    }

    func cancelAll() {
        let tasks = inFlight.values.map(\.task)
        inFlight.removeAll()
        for task in tasks {
            task.cancel()
        }
    }

    func waitForInFlight() async {
        let tasks = inFlight.values.map(\.task)
        for task in tasks {
            await task.value
        }
    }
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
            liveness: liveness, client: CodexAppServerClient(),
            attentionHandoff: AttentionFileHandoff(), eventLog: nil)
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
        let worktreeDeliveryDispatcher = HostTeamDeliveryDispatcher(
            deliveries: [codex, claude, antigravity]
        )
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
        let unreadMessageReturner = UnreadMessageReturner()
        deliveryTask = Task { [weak self] in
            defer {
                Task {
                    await worktreeDeliveryDispatcher.cancelAll()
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
                let dueAsks = askPendingTracker.poll(repos: repos)
                if !dueAsks.isEmpty {
                    let dispatcher = self.controlPlatform.teamEventDispatcher
                    await OffMainIO.run {
                        for due in dueAsks {
                            try? dispatcher.dispatchWorktreeAskPending(due, repos: repos)
                        }
                    }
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
                unreadMessageReturner.pollInBackground(platform: self.controlPlatform)
                let targets = Dictionary(grouping: topLevel, by: \.worktree).compactMap { path, records -> HostTeamDeliveryTarget? in
                    guard let team = records.first?.teamID else { return nil }
                    return HostTeamDeliveryTarget(team: team, worktree: path)
                }
                await worktreeDeliveryDispatcher.dispatch(targets: targets)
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
