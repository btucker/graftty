import Foundation
import GrafttyProtocol

public enum AgentControlError: String, Error, LocalizedError {
    case unavailable, unknownAgent, owningSessionRequired, parentRequired, activeChildren, invalidRequest
    public var errorDescription: String? {
        switch self {
        case .unavailable: "Agent management is unavailable on this host."
        case .unknownAgent: "No matching managed agent in this project. Run graftty agent list --json."
        case .owningSessionRequired: "Finish must be called from the agent's own terminal session."
        case .parentRequired: "Only the creating parent or the user can clean up this agent."
        case .activeChildren: "This agent has children that still require completion or cleanup."
        case .invalidRequest: "The agent request is missing a required value."
        }
    }
}

@MainActor
public enum AgentControl {
    // Persisted `closing` remains retryable after restart; only this process's
    // active effects suppress overlapping teardown of the same stable agent.
    private static var closingAgents: Set<String> = []
    public static func isClosing(_ agent: ManagedAgent) -> Bool { closingAgents.contains(agent.id) }
    private static var outboxDrains: Set<String> = []
    /// Agent terminals this process has listed as live. One that ends later ended on this
    /// host's watch, not with an earlier host stop. Bounded by the agent sessions it observes.
    private static var sessionsSeenLive: Set<String> = []
    private struct DetailSnapshot {
        let repo: String
        let agentID: String
        let file: URL
        let byteCount: Int
        var accessed: Date
    }
    private static var detailSnapshots: [UUID: DetailSnapshot] = [:]
    private static var lastDetailCleanupByRoot: [String: ContinuousClock.Instant] = [:]
    private static let detailCleanupInterval: Duration = .seconds(30)

    /// Paired-viewer operations always resolve the exact agent within the supplied worktree.
    public static func conversation(path: String, agentID: String, action: AgentConversationAction,
                                    platform: any ControlPlatform, codexHome: URL = CodexHomeMirror.defaultSourceDirectory()) async -> WorktreeManagementResponse {
        guard let tree = platform.state.worktree(forPath: path), let current = tree.agents.first(where: { $0.id == agentID }) else {
            return .error(code: "agent-unavailable", message: "This agent is no longer available in this worktree. Refresh before trying again.", forceAllowed: false, shortStatus: nil)
        }
        let mutation: AgentControlRequest?
        switch action {
        case .makeLead(let assignmentID):
            do {
                try makeLead(path: path, agentID: agentID, assignmentID: assignmentID, platform: platform)
                return .agentConversation(.init(agentID: agentID, assignmentID: assignmentID.uuidString,
                    result: nil, transcript: nil, failure: nil, canResume: false))
            } catch {
                return .error(code: "make-lead-failed", message: error.localizedDescription, forceAllowed: false, shortStatus: nil)
            }
        case .terminate(let assignmentID, _):
            guard current.assignmentID == assignmentID, tree.sidebarAction(for: current) == action,
                  let slot = current.paneSlotID, closingAgents.insert(agentID).inserted else {
                return .error(code: "stale-assignment", message: "This agent has changed. Refresh before trying again.", forceAllowed: false, shortStatus: nil)
            }
            defer { closingAgents.remove(agentID) }
            do {
                guard let repo = platform.state.repo(forWorktreePath: path), !hasOpenChildren(of: current, in: repo) else {
                    throw AgentControlError.activeChildren
                }
                // Commit the interruption with confirmed pane removal. A failed kill leaves a live, retryable card.
                try tree.validateTermination(current)
                try await platform.closeAgentSession(worktree: path, slot: slot, terminating: current)
                guard let ended = platform.state.worktree(forPath: path)?.agents.first(where: { $0.id == agentID }),
                      ended.assignmentID == assignmentID, ended.processObservation == .exited,
                      ended.completion?.outcome == .interrupted else { throw ManagedAgent.LifecycleError.staleAssignment }
                dispatchTransition(from: current, to: ended, path: path, platform: platform)
                if ended.isBoundedAssignment, let index = platform.state.indices(forWorktreePath: path) {
                    try? await reconcileCompletions(repoIndex: index.repo, agentID: agentID, platform: platform)
                }
                return .agentConversation(.init(agentID: agentID, assignmentID: assignmentID.uuidString,
                    result: ended.completion?.result, transcript: nil, failure: nil, canResume: ended.canResumeConversation))
            } catch {
                return .error(code: "terminate-failed", message: error.localizedDescription, forceAllowed: false, shortStatus: nil)
            }
        case .recover(let completionID, let operation):
            let recovery = tree.exitRecovery(for: current)
            guard current.completion?.id == completionID,
                  (recovery != nil && (operation == .close || recovery != .closeOnly))
                    || (current.isClosedInterruption && tree.sidebarAction(for: current) == action) else {
                return .error(code: "stale-completion", message: "The agent changed. Refresh before trying again.", forceAllowed: false, shortStatus: nil)
            }
            mutation = .init(action: operation == .close ? .close : .resume, callerWorktree: path,
                             agentID: agentID, completionID: completionID, selectTab: false)
        case .resume:
            guard current.canResumeConversation else {
                return .error(code: "resume-unavailable", message: "This conversation cannot resume right now. Refresh to review recovery options.", forceAllowed: false, shortStatus: nil)
            }
            mutation = .init(action: .resume, callerWorktree: path, agentID: agentID)
        case .read, .messages: mutation = nil
        }
        if let mutation {
            let response = await handle(mutation, platform: platform)
            if case .error(let message) = response {
                return .error(code: mutation.action == .close ? "close-failed" : "resume-failed", message: message, forceAllowed: false, shortStatus: nil)
            }
        }
        guard let agent = platform.state.worktree(forPath: path)?.agents.first(where: { $0.id == agentID }) else {
            return .error(code: "agent-unavailable", message: "This agent is no longer available.", forceAllowed: false, shortStatus: nil)
        }
        if case .recover(_, let operation) = action {
            var detail = AgentConversationDetail(agentID: agent.id, assignmentID: agent.assignmentID.uuidString,
                result: nil, transcript: nil, failure: nil, canResume: false)
            if operation == .restart { detail.restartedSession = agent.paneSessionID.map(ZmxLauncher.sessionName(for:)) }
            return .agentConversation(detail)
        }
        if case .messages(let offset) = action {
            guard agent.provider == .codex, let session = agent.providerSessionID,
                  let page = await OffMainIO.run({ CodexScrollbackTranscript.messages(
                    sessionID: session, worktree: path, codexHome: codexHome, from: offset) }),
                  let current = platform.state.worktree(forPath: path)?.agents.first(where: { $0.id == agentID }),
                  current.assignmentID == agent.assignmentID, current.providerSessionID == session else {
                return .error(code: "history-unavailable", message: "This session’s saved messages are unavailable.", forceAllowed: false, shortStatus: nil)
            }
            return .agentConversation(.init(agentID: agent.id, assignmentID: agent.assignmentID.uuidString,
                result: nil, transcript: nil, failure: nil, canResume: false, messages: page))
        }
        let archives = platform.agentArchives
        do {
            var transcript = try await OffMainIO.run { try archives.preview(agent) }
            if transcript == nil, agent.exitRecovery != nil, let session = agent.paneSessionID,
               let slot = agent.paneSlotID, platform.state.worktree(forPath: path)?.paneSessions[slot] == session,
               let output = await platform.recentAgentOutput(session: session) {
                transcript = AgentTextPreview.prefix(output, bytes: 256 * 1024)
            }
            let result = agent.completion.map { AgentTextPreview.prefix($0.result, bytes: 128 * 1024) }
            return .agentConversation(.init(agentID: agent.id, assignmentID: agent.assignmentID.uuidString,
                result: result, transcript: transcript, failure: agent.failure,
                canResume: agent.canResumeConversation))
        } catch {
            return .error(code: "archive-unavailable", message: error.localizedDescription, forceAllowed: false, shortStatus: nil)
        }
    }

    /// Older live providers may not send SessionStart again after an app update.
    /// Recover their identity once, using hooks rather than guessing from titles.
    public static func recoverObservedSession(path: String, agentID: String?, paneSessionName: String?,
                                               provider: TeamHookRuntime, providerSessionID: String? = nil, platform: any ControlPlatform) async throws {
        guard let agentID, let session = paneSessionName else { return }
        func needsObservation() -> Bool {
            guard let worktree = platform.state.worktree(forPath: path),
                  let slot = worktree.paneSlot(forSessionName: session) else { return false }
            guard let agent = worktree.agents.first(where: { $0.paneSlotID == slot && $0.status != .closed }) else {
                return true
            }
            guard agent.provider == provider, let providerSessionID else { return false }
            // A resumed provider may only send a hook once its first turn
            // starts, even though we already know its saved conversation ID.
            return agent.providerSessionID == nil
                || (agent.observedProviderSessionID == nil && agent.resumingSessionID?.lowercased() == providerSessionID.lowercased())
        }
        // The CLI moves a pane's presence to a new session even while the app
        // is closed, so the app can miss the SessionStart that did it. A nested
        // agent also reports another session, but registers beside the first.
        func missedSessionStart(in records: [TeamPresenceRecord]? = nil) -> Bool {
            guard let providerSessionID, let worktree = platform.state.worktree(forPath: path),
                  let slot = worktree.paneSlot(forSessionName: session),
                  let agent = worktree.agents.first(where: { $0.paneSlotID == slot && $0.status != .closed }),
                  agent.provider == provider, let recorded = agent.nativeAgentID, recorded != agentID else { return false }
            guard let records else { return true }
            let registered = records.filter { $0.worktree == path && $0.paneSessionName == session && $0.isSubagent != true }
            return !registered.contains { TeamAgentDirectory.identity(for: $0).rawValue == recorded }
                && registered.contains {
                    TeamAgentDirectory.identity(for: $0).rawValue == agentID && $0.runtimeSessionID == providerSessionID
                }
        }
        guard needsObservation() || missedSessionStart() else { return }
        let presence = platform.teamPresence
        let records = try await OffMainIO.run { try presence.listAll() }
        guard needsObservation() || missedSessionStart(in: records), !records.contains(where: {
            $0.isSubagent == true && TeamAgentDirectory.identity(for: $0).rawValue == agentID
        }) else { return }
        _ = try await sessionContext(path: path, agentID: agentID, paneSessionName: session,
            provider: provider, providerSessionID: providerSessionID, platform: platform)
    }

    public static func sessionContext(path: String, agentID: String?, paneSessionName: String?,
                                      provider: TeamHookRuntime, providerSessionID: String? = nil, isSessionStart: Bool = false,
                                      isSubagent: Bool = false, platform: any ControlPlatform) async throws -> String {
        guard !isSubagent else { return "" }
        guard let index = platform.state.indices(forWorktreePath: path) else { return "" }
        var worktree = platform.state.repos[index.repo].worktrees[index.worktree]
        // A provider started manually in an existing shell gains identity without
        // moving its saved view. Native subagents were excluded above.
        if let agentID, let session = paneSessionName, let slot = worktree.paneSlot(forSessionName: session),
           !worktree.agents.contains(where: { $0.paneSlotID == slot && $0.status != .closed }) {
            worktree.ensureWorkspaceLayout()
            var observed = ManagedAgent(name: provider.displayName, provider: provider, parent: nil, launchOrigin: .observedSession)
            observed.isPrimary = !worktree.hasCurrentAgent
            observed.nativeAgentID = agentID
            observed.paneSlotID = slot
            worktree.agents.append(observed)
            let previous = platform.state.repos[index.repo].worktrees[index.worktree]
            platform.state.repos[index.repo].worktrees[index.worktree] = worktree
            do { try platform.worktreeCreation.saveStateNow() }
            catch { platform.state.repos[index.repo].worktrees[index.worktree] = previous; throw error }
        }
        var sections: [String] = []
        if let session = paneSessionName, let slot = worktree.paneSlot(forSessionName: session),
           var agent = worktree.agents.first(where: { $0.paneSlotID == slot && $0.status != .closed }) {
            guard agent.provider == provider else { return "" }
            // A successor to an ended primary is guided as the owner, but keeps its recorded role.
            let guidedAsPrimary = worktree.isPrimaryAgent(agent)
            agent.isPrimary = worktree.isRecordedPrimaryAgent(agent)
            if isSessionStart || (providerSessionID?.isEmpty == false && providerSessionID != agent.providerSessionID) {
                agent.recoverOngoingConversation()
            }
            agent.paneSlotID = slot
            agent.paneSessionID = worktree.paneSessions[slot]
            if let providerSessionID, !providerSessionID.isEmpty {
                agent.providerSessionID = providerSessionID
                agent.observedProviderSessionID = providerSessionID
            } else if agent.nativeAgentID != agentID || isSessionStart {
                agent.observedProviderSessionID = nil
            }
            if isSessionStart || agent.nativeBindingDate == nil || agent.nativeAgentID != agentID { agent.nativeBindingDate = Date() }
            agent.nativeAgentID = agentID
            agent.observeWaiting(false)
            try save(agent, path: path, platform: platform)
            try repairParentEndpoints(repoPath: platform.state.repos[index.repo].path, platform: platform)
            if let prompt = agent.initialPrompt, !prompt.isEmpty {
                sections.append("Saved initial assignment, for recovery only. If this is already in your launch context or completed, do not repeat it:\n" + prompt)
            }
            var guidance = agent
            guidance.isPrimary = guidedAsPrimary
            sections.append(guidance.sessionInstructions)
        }
        await reconcileOutbox(platform: platform)
        if let agentID {
            let pending = (platform.state.repo(forWorktreePath: path)?.worktrees.flatMap(\.agents) ?? []).filter {
                $0.parent?.agentID == agentID && $0.requiresAcknowledgment
            }
            for child in pending {
                guard let completion = child.completion else { continue }
                sections.append("Cleanup pending for \(child.name) (\(child.id)): \(AgentTextPreview.prefix(completion.result, bytes: 4096))\nRead the full result with graftty agent show \(child.id) --json. Handle the result, then run graftty agent close \(child.id) --completion \(completion.id.uuidString).")
            }
        }
        return sections.joined(separator: "\n\n")
    }

    /// Refresh lifetime guidance for existing sessions without replaying tasks or inbox work.
    static func currentSessionInstructions(path: String, agentID: String?, paneSessionName: String?,
                                           provider: TeamHookRuntime, platform: any ControlPlatform) -> String {
        guard let worktree = platform.state.worktree(forPath: path), let paneSessionName,
              let slot = worktree.paneSlot(forSessionName: paneSessionName),
              var agent = worktree.agents.first(where: { $0.paneSlotID == slot && $0.status != .closed }),
              agent.provider == provider, agentID == nil || agent.nativeAgentID == agentID else { return "" }
        agent.isPrimary = worktree.isPrimaryAgent(agent)
        return agent.sessionInstructions
    }

    public static func handle(_ request: AgentControlRequest, promptImages: [Data] = [], promptFiles: [WorktreePromptFile] = [],
                              automaticWorktreeName: Bool = false, platform: any ControlPlatform) async -> ResponseMessage {
        do {
            if request.action == .capability {
                return platform.controlCapabilities.contains(.managedAgents) ? .ok : .error("operation is unavailable on this host")
            }
            guard let repoIndex = platform.state.repos.firstIndex(where: { $0.worktrees.contains { $0.path == request.callerWorktree } }) else {
                throw AgentControlError.unknownAgent
            }
            if request.action == .add {
                return try await add(request, repoIndex: repoIndex, promptImages: promptImages, promptFiles: promptFiles,
                                     automaticWorktreeName: automaticWorktreeName, platform: platform)
            }
            let repoPath = platform.state.repos[repoIndex].path
            try? repairParentEndpoints(repoPath: repoPath, platform: platform)
            Task { [owner = platform.backgroundOwner] in
                await reconcileOutbox(platform: platform)
                withExtendedLifetime(owner) {}
            }
            guard let repo = platform.state.repos.first(where: { $0.path == repoPath }) else { throw AgentControlError.unknownAgent }
            if request.action == .list {
                let all = repo.worktrees.flatMap { worktree in
                    worktree.agents.filter { agent in
                        (request.parent == nil || agent.parent?.agentID == request.parent || agent.parentManagedAgentID == request.parent)
                            && (request.status == nil || agent.status == request.status)
                            && (request.agentID == nil || agent.id == request.agentID)
                    }.map { (worktree, $0) }
                }
                let offset = max(0, request.offset ?? 0)
                let limit = min(200, max(1, request.limit ?? 100))
                var rows = all.dropFirst(offset).prefix(limit).map { worktree, agent in
                    AgentControlRecord(worktree: worktree.path, agent: agent.summary(), operationID: agent.launchOperationID,
                        paneNumber: boundPaneNumber(for: agent, in: worktree))
                }
                if offset + rows.count < all.count, !rows.isEmpty { rows[rows.count - 1].nextOffset = offset + rows.count }
                return .agents(rows)
            }
            guard let worktreeIndex = repo.worktrees.firstIndex(where: { worktree in
                worktree.agents.contains { $0.id == request.agentID }
            }), let agentIndex = repo.worktrees[worktreeIndex].agents.firstIndex(where: { $0.id == request.agentID }) else {
                throw AgentControlError.unknownAgent
            }
            let path = repo.worktrees[worktreeIndex].path
            var agent = repo.worktrees[worktreeIndex].agents[agentIndex]
            if [.close, .resume].contains(request.action), let caller = request.callerAgentID,
               agent.parent?.agentID != caller || agent.parent?.worktree != request.callerWorktree {
                throw AgentControlError.parentRequired
            }
            if [.close, .resume].contains(request.action), request.callerAgentID != nil, !agent.isBoundedAssignment {
                throw ManagedAgent.LifecycleError.ongoingSession
            }
            switch request.action {
            case .show:
                expireDetailSnapshots()
                let token: UUID
                let snapshot: DetailSnapshot
                if let retained = request.detailToken {
                    guard let saved = detailSnapshots[retained], saved.repo == repo.path,
                          saved.agentID == agent.id else { return .error("Detail snapshot expired. Rerun the same command.") }
                    token = retained
                    snapshot = saved
                    detailSnapshots[retained]?.accessed = Date()
                } else {
                    guard (request.offset ?? 0) == 0 else { throw AgentControlError.invalidRequest }
                    if detailSnapshots.count >= 4, let oldest = detailSnapshots.min(by: { $0.value.accessed < $1.value.accessed })?.key {
                        removeDetailSnapshot(oldest)
                    }
                    token = UUID()
                    let archives = platform.agentArchives
                    let retainedAgent = agent
                    let file = archives.directory.appendingPathComponent("details", isDirectory: true)
                        .appendingPathComponent(token.uuidString + ".json")
                    let count = try await OffMainIO.run {
                        var full = retainedAgent
                        if full.transcript == nil, let reference = full.transcriptArchive {
                            full.transcript = try archives.read(reference)
                        }
                        let encoder = JSONEncoder()
                        encoder.outputFormatting = [.sortedKeys]
                        let data = try encoder.encode(full)
                        try AttentionFileHandoff(rootDirectory: file.deletingLastPathComponent()).ensureDirectory()
                        try data.write(to: file, options: .atomic)
                        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                        return data.count
                    }
                    snapshot = .init(repo: repo.path, agentID: agent.id, file: file, byteCount: count, accessed: Date())
                    if detailSnapshots.count >= 4, let oldest = detailSnapshots.min(by: { $0.value.accessed < $1.value.accessed })?.key {
                        removeDetailSnapshot(oldest)
                    }
                    detailSnapshots[token] = snapshot
                }
                let offset = min(snapshot.byteCount, max(0, request.offset ?? 0))
                let end = offset + min(64 * 1024, snapshot.byteCount - offset)
                let chunk = try await OffMainIO.run {
                    let handle = try FileHandle(forReadingFrom: snapshot.file)
                    defer { try? handle.close() }
                    try handle.seek(toOffset: UInt64(offset))
                    return try handle.read(upToCount: end - offset) ?? Data()
                }
                guard chunk.count == end - offset else { throw CocoaError(.fileReadCorruptFile) }
                if end == snapshot.byteCount { removeDetailSnapshot(token) }
                return .agents([.init(worktree: path, agent: agent.summary(), operationID: agent.launchOperationID,
                    detail: chunk, nextOffset: end < snapshot.byteCount ? end : nil, detailToken: token)])
            case .lead:
                try makeLead(path: path, agentID: agent.id, assignmentID: request.assignmentID ?? agent.assignmentID,
                             platform: platform)
            case .finish:
                guard path == request.callerWorktree, let session = request.paneSessionName,
                      let slot = repo.worktrees[worktreeIndex].paneSlot(forSessionName: session),
                      slot == agent.paneSlotID else { throw AgentControlError.owningSessionRequired }
                guard let assignment = request.assignmentID, let result = request.result else { throw AgentControlError.invalidRequest }
                try agent.finish(assignment: assignment, result: result)
                try save(agent, path: path, platform: platform)
                if let index = platform.state.repos.firstIndex(where: { $0.path == repoPath }) {
                    try? await reconcileCompletions(repoIndex: index, agentID: agent.id, platform: platform)
                }
            case .close:
                guard closingAgents.insert(agent.id).inserted else {
                    return .error("Cleanup is already in progress. Retry with the same completion ID.")
                }
                defer { closingAgents.remove(agent.id) }
                guard !hasOpenChildren(of: agent, in: repo) else { throw AgentControlError.activeChildren }
                guard let completion = request.completionID else { throw AgentControlError.invalidRequest }
                agent = try await validatedBinding(agent, path: path, completion: completion, platform: platform)
                try agent.beginClose(completion: completion)
                if agent.status != .closed {
                    try save(agent, path: path, platform: platform)
                    do {
                        if let slot = agent.paneSlotID { try await platform.closeAgentSession(worktree: path, slot: slot) }
                        agent = platform.state.worktree(forPath: path)?.agents.first(where: { $0.id == agent.id }) ?? agent
                        agent.didClose()
                    } catch {
                        agent = platform.state.worktree(forPath: path)?.agents.first(where: { $0.id == agent.id }) ?? agent
                        agent.closeFailed(reason: error.localizedDescription)
                        try save(agent, path: path, platform: platform)
                        throw error
                    }
                    try save(agent, path: path, platform: platform)
                }
            case .resume:
                if let refusal = try await restartConversation(agentID: agent.id, path: path,
                    detachParent: request.callerAgentID == nil, hostRecovery: false, expectedCompletion: request.completionID, selectTab: request.selectTab,
                    platform: platform) {
                    return .error(refusal)
                }
            case .add, .list, .capability: break
            }
            guard let current = platform.state.worktree(forPath: path)?.agents.first(where: { $0.id == agent.id }) else {
                throw AgentControlError.unknownAgent
            }
            return .agents([AgentControlRecord(worktree: path, agent: current.summary())])
        } catch { return .error(error.localizedDescription) }
    }

    private static func boundPaneNumber(for agent: ManagedAgent, in worktree: WorktreeEntry) -> Int? {
        guard worktree.state == .running, agent.status != .closed,
              let slot = agent.paneSlotID, let session = agent.paneSessionID,
              worktree.paneSessions[slot] == session else { return nil }
        return worktree.splitTree.allLeaves.firstIndex(of: slot).map { $0 + 1 }
    }

    private static func add(_ request: AgentControlRequest, repoIndex: Int, promptImages: [Data], promptFiles: [WorktreePromptFile],
                            automaticWorktreeName: Bool, platform: any ControlPlatform) async throws -> ResponseMessage {
        guard let name = request.name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AgentControlError.invalidRequest
        }
        if let error = WorktreeAgentLaunchCommand.modelError(request.model) { return .error(error) }
        if let error = WorktreeAgentLaunchCommand.validationError(prompt: request.prompt) { return .error(error) }
        let repoPath = platform.state.repos[repoIndex].path
        // The caller's turn-start event may still be a pending handoff file (CONTEXT-107). Only a caller's turn is read.
        let drained = request.callerAgentID == nil ? true : await platform.drainAttentionHandoff()
        if let caller = request.callerAgentID, let provider = TeamAgentIdentity(rawValue: caller)?.runtime,
           request.paneSessionName != nil {
            _ = try await sessionContext(path: request.callerWorktree, agentID: caller,
                paneSessionName: request.paneSessionName, provider: provider, platform: platform)
        }
        // Finding an installed agent suspends, so it precedes every read of host state.
        let configured = request.provider == nil ? await platform.worktreeCreation.defaultAgentProvider : nil
        guard let repoIndex = platform.state.repos.firstIndex(where: { $0.path == repoPath }) else { throw AgentControlError.unknownAgent }
        let repo = platform.state.repos[repoIndex]
        if let operation = request.operationID {
            let uuid = UUID(uuidString: operation)
            for worktree in repo.worktrees {
                guard let agent = worktree.agents.first(where: {
                    guard let recorded = $0.launchOperationID else { return false }
                    return recorded == operation || (uuid != nil && UUID(uuidString: recorded) == uuid)
                }) else { continue }
                let target = agent.launchTargetWorktree ?? worktree.path
                if let requested = request.worktree, requested != target {
                    return .error("This launch operation ID belongs to a different worktree.")
                }
                if let provider = request.provider, provider != agent.provider {
                    return .error("This launch operation ID belongs to a different provider.")
                }
                if request.selection != agent.launchSelection {
                    return .error("This launch operation ID belongs to a different model, effort or role.")
                }
                // Resume and observed continuation can clear the original task.
                let taskRetained = agent.initialPrompt != nil
                    || (agent.launchOrigin != .resumedSession && agent.launchOrigin != .observedSession)
                if taskRetained, agent.initialPrompt != request.prompt {
                    return .error("This launch operation ID belongs to a different initial task.")
                }
                if request.worktree != nil, agent.status == .failed, let reason = agent.failure {
                    return .error(reason)
                }
                return .agents([.init(worktree: target, agent: agent.summary(), operationID: agent.launchOperationID)])
            }
        }
        let provider = try AgentPreference.resolve(explicit: request.provider, configured: configured)
        let callerTree = repo.worktrees.first { $0.path == request.callerWorktree }
        let callerSlot = request.paneSessionName.flatMap { callerTree?.paneSlot(forSessionName: $0) }
        let owner = callerTree?.agents.first {
            $0.status != .closed && $0.nativeAgentID == request.callerAgentID && request.callerAgentID != nil
                && (callerSlot == nil || $0.paneSlotID == callerSlot)
        }
        if let owner, closingAgents.contains(owner.id) || [.closing, .interrupted, .failed].contains(owner.status) {
            throw ManagedAgent.LifecycleError.invalidState
        }
        let parent = request.callerAgentID.map {
            TeamInboxEndpoint(member: repo.worktrees.first(where: { $0.path == request.callerWorktree })?.branch ?? "",
                worktree: request.callerWorktree, runtime: TeamAgentIdentity(rawValue: $0)?.runtime.rawValue, agentID: $0)
        }
        var agent = ManagedAgent(name: name, provider: provider, parent: parent, status: .starting,
            launchOrigin: request.launchOrigin)
        agent.paneSlotID = PaneSlotID()
        agent.paneSessionID = PaneSessionID()
        if let selection = request.selection { try agent.apply(selection, stateDirectory: platform.instructionsDirectory) }
        agent.initialPrompt = request.prompt
        agent.launchOperationID = request.operationID ?? UUID().uuidString.lowercased()
        agent.parentManagedAgentID = owner?.id
        if let caller = request.callerAgentID, let callerTree {
            // A failed drain may leave a stopped or replaced turn bound, so it binds no words.
            agent.bindLaunchSource(.launch(by: owner, callerAgentID: caller, in: callerTree, repo: repo,
                                           turnIsCurrent: drained))
        }
        if let target = request.worktree {
            guard let index = platform.state.indices(forWorktreePath: target), index.repo == repoIndex,
                  let state = platform.state.worktree(forPath: target)?.state, [.running, .closed].contains(state) else {
                return .error("The selected worktree is unavailable or does not belong to this project.")
            }
            guard platform.controlCapabilities.contains(.paneAgent) else { throw AgentControlError.unavailable }
            agent.isPrimary = !platform.state.repos[index.repo].worktrees[index.worktree].hasCurrentAgent
            platform.state.repos[index.repo].worktrees[index.worktree].ensureWorkspaceLayout()
            platform.state.repos[index.repo].worktrees[index.worktree].agents.append(agent)
            do { try platform.worktreeCreation.saveStateNow() }
            catch {
                platform.state.repos[index.repo].worktrees[index.worktree].agents.removeAll { $0.id == agent.id }
                throw error
            }
            let response = await platform.handlePlatformRequest(.addPane(.init(path: target, direction: .right, command: nil,
                agentRuntime: provider, agentPrompt: request.prompt, managedAgent: agent, selectTab: request.selectTab ?? false,
                sourcePaneSessionName: request.paneSessionName)))
            guard response == .ok else {
                _ = try recordLaunchFailure(response, agent: agent, path: target, platform: platform)
                return response ?? .error("Agent launch failed.")
            }
            let current = platform.state.worktree(forPath: target)?.agents.first(where: { $0.id == agent.id }) ?? agent
            return .agents([.init(worktree: target, agent: current.summary(), operationID: agent.launchOperationID)])
        }
        let names = WorktreeRequestNames.resolve(name: name, branch: request.branch, existing: request.existing ?? false)
        agent.isPrimary = true
        if let error = WorktreeCreationInput.validationError(worktreeName: names.worktree, branchName: names.branch,
            existing: request.existing ?? false, base: request.base) { return .error(error) }
        agent.launchTargetWorktree = AppState.linkedWorktreePath(repoPath: repo.path, worktreeName: names.worktree)
        // Reserve the child before ref resolution can suspend. Parent cleanup
        // must see this obligation even while the destination is being prepared.
        guard let callerIndex = platform.state.indices(forWorktreePath: request.callerWorktree) else { throw AgentControlError.unknownAgent }
        platform.state.repos[callerIndex.repo].worktrees[callerIndex.worktree].agents.append(agent)
        do { try platform.worktreeCreation.saveStateNow() }
        catch {
            platform.state.repos[callerIndex.repo].worktrees[callerIndex.worktree].agents.removeAll { $0.id == agent.id }
            throw error
        }
        let response = await CLIWorktreeCreationRequestHandler.begin(.init(callerWorktree: request.callerWorktree,
            worktreeName: names.worktree, branchName: names.branch, existing: request.existing ?? false, base: request.base, command: nil,
            agentRuntime: provider, agentPrompt: request.prompt, operationID: agent.launchOperationID,
            managedAgent: agent, selectTab: request.selectTab ?? false,
            existingBranchSource: request.existingBranchSource, sourcePaneSessionName: request.paneSessionName),
            automaticWorktreeName: automaticWorktreeName, promptImages: promptImages, promptFiles: promptFiles,
            platform: platform.worktreeCreation)
        guard case .worktreeCreate(let status) = response else {
            if let path = platform.state.repos.flatMap(\.worktrees).first(where: { $0.agents.contains { $0.id == agent.id } })?.path {
                agent.paneSlotID = nil
                agent.launchFailed(reason: { if case .error(let reason) = response { return reason }; return "Agent creation failed" }())
                try save(agent, path: path, platform: platform)
            }
            return response
        }
        guard let persisted = platform.state.repos.first(where: { $0.path == repo.path })?.worktrees
            .flatMap(\.agents).first(where: { $0.launchOperationID == status.operationID }) else {
            throw AgentControlError.unknownAgent
        }
        return .agents([.init(worktree: status.worktreePath, agent: persisted.summary(), operationID: status.operationID)])
    }

    /// Called only for confirmed session destruction, not renderer eviction or disconnect.
    /// `ending` is what the caller observed; a missing terminal is refined from the agent's own state.
    public static func sessionEnded(path: String, slot: PaneSlotID, reason: String, preserveView: Bool = false,
                                    ending: AgentSessionEnding = .stopped, platform: any ControlPlatform) throws {
        guard var agent = platform.state.worktree(forPath: path)?.agents.first(where: {
            $0.paneSlotID == slot && $0.status != .closed
        }) else { return }
        // A host stop can only have ended a terminal that this process never saw alive.
        let seenLive = platform.state.worktree(forPath: path)?.paneSessions[slot]
            .map { sessionsSeenLive.contains(ZmxLauncher.sessionName(for: $0)) } ?? false
        var ending = ending
        if ending == .hostStopped {
            if seenLive || !agent.launchedBefore(platform.hostStart) { ending = .sessionMissing }
        } else if agent.status == .starting { ending = .launchFailed }
        agent.sessionEnded(reason: reason, ending: ending)
        if !preserveView { agent.paneSlotID = nil }
        try save(agent, path: path, platform: platform)
    }

    /// A terminal closed because its process exited. The first recorded outcome is kept, so
    /// read the exit report before recording the close: it says why a launch failed.
    public static func terminalExited(path: String, slot: PaneSlotID, preserveView: Bool,
                                      platform: any ControlPlatform) async throws {
        func bound() -> ManagedAgent? {
            platform.state.worktree(forPath: path)?.agents.first { $0.paneSlotID == slot && $0.status != .closed }
        }
        guard let agent = bound() else { return }
        await consumeExitEvents(agentID: agent.id, platform: platform)
        // Reading suspends. A retry in the same slot must not inherit this exit.
        guard let current = bound(), current.id == agent.id, current.assignmentID == agent.assignmentID,
              current.paneSessionID == agent.paneSessionID else { return }
        try sessionEnded(path: path, slot: slot, reason: ManagedAgent.missingTerminalReason, preserveView: preserveView,
                         ending: .sessionMissing, platform: platform)
    }

    /// Ordinary destructive close retains an interrupted result for parent acknowledgment.
    public static func interruptSession(path: String, slot: PaneSlotID, platform: any ControlPlatform) async throws {
        guard var agent = platform.state.worktree(forPath: path)?.agents.first(where: { $0.paneSlotID == slot && $0.status != .closed }) else { return }
        guard closingAgents.insert(agent.id).inserted else { return }
        defer { closingAgents.remove(agent.id) }
        if let repo = platform.state.repo(forWorktreePath: path), hasOpenChildren(of: agent, in: repo) {
            agent.recordFailure(AgentControlError.activeChildren.localizedDescription)
            try save(agent, path: path, platform: platform)
            throw AgentControlError.activeChildren
        }
        agent.requestSessionClose(reason: "Terminal closure requested before assignment completion.")
        try save(agent, path: path, platform: platform)
        do { try await platform.closeAgentSession(worktree: path, slot: slot) }
        catch {
            agent = platform.state.worktree(forPath: path)?.agents.first(where: { $0.id == agent.id }) ?? agent
            agent.recordFailure(error.localizedDescription)
            try save(agent, path: path, platform: platform)
            throw error
        }
        try sessionEnded(path: path, slot: slot, reason: "Terminal closed", platform: platform)
        await reconcileOutbox(platform: platform)
    }

    private static func repairParentEndpoints(repoPath: String, platform: any ControlPlatform) throws {
        guard let repo = platform.state.repos.first(where: { $0.path == repoPath }) else { return }
        for worktree in repo.worktrees {
            for var child in worktree.agents {
                guard let parentID = child.parentManagedAgentID,
                      let ownerTree = repo.worktrees.first(where: { $0.agents.contains { $0.id == parentID } }),
                      let owner = ownerTree.agents.first(where: { $0.id == parentID }),
                      let native = owner.nativeAgentID, let old = child.parent else { continue }
                let endpoint = TeamInboxEndpoint(member: old.member, worktree: ownerTree.path,
                    runtime: owner.provider.rawValue, agentID: native)
                if child.parent != endpoint {
                    child.parent = endpoint
                    child.deliveredCompletionID = nil
                    try save(child, path: worktree.path, platform: platform)
                }
            }
        }
    }

    /// Hold the same lifecycle locks as local close and restart through the durable writer handoff.
    static func withHandoffLocks(_ ids: Set<String>, operation: @MainActor () async throws -> Void) async throws {
        guard closingAgents.isDisjoint(with: ids) else { throw ManagedAgent.LifecycleError.invalidState }
        closingAgents.formUnion(ids)
        defer { closingAgents.subtract(ids) }
        try await operation()
    }

    static func hasOpenChildren(of parent: ManagedAgent, in repo: RepoEntry, movingFrom path: String? = nil,
                                to destination: UUID? = nil) -> Bool {
        repo.worktrees.contains { worktree in
            worktree.agents.contains { child in
                guard child.parent != nil, child.status != .closed else { return false }
                // Only a pending worktree reservation temporarily binds an ongoing
                // agent to its creator. Failed creations cannot leave a cleanup trap.
                if !child.isBoundedAssignment,
                   child.status != .starting || child.launchTargetWorktree == nil || child.launchTargetWorktree == worktree.path { return false }
                if let destination, worktree.path == path, let session = child.providerSessionID,
                   child.processObservation == .exited,
                   worktree.conversationDestinations?[child.provider.rawValue + ":" + session.lowercased()] == destination {
                    return false
                }
                if let stableParent = child.parentManagedAgentID { return stableParent == parent.id }
                return parent.nativeAgentID != nil && child.parent?.agentID == parent.nativeAgentID
            }
        }
    }

    /// Invoked by host restore and periodic delivery maintenance, even without a CLI request.
    public static func reconcileOutbox(
        platform: any ControlPlatform,
        liveSessions: Set<String>? = nil,
        presenceRecords: [TeamPresenceRecord]? = nil
    ) async {
        let identity = platform.teamInbox.rootDirectory.path
        guard outboxDrains.insert(identity).inserted else { return }
        defer { outboxDrains.remove(identity) }
        let expiredAny = expireDetailSnapshots()
        let archives = platform.agentArchives
        let archiveRoot = archives.directory.path
        let now = ContinuousClock.now
        let shouldCleanDetails = expiredAny || lastDetailCleanupByRoot[archiveRoot].map { now - $0 >= detailCleanupInterval } ?? true
        if shouldCleanDetails {
            let activeFiles = Set(detailSnapshots.values.map(\.file))
            if (try? await OffMainIO.run { try archives.removeExpiredDetails(excluding: activeFiles) }) != nil {
                lastDetailCleanupByRoot[archiveRoot] = now
            }
        }
        try? await migrateTranscripts(platform: platform)
        for worktree in platform.state.repos.flatMap(\.worktrees) {
            for var agent in worktree.agents where agent.status == .starting && agent.resumingSessionID != nil {
                guard !closingAgents.contains(agent.id), let slot = agent.paneSlotID,
                      worktree.paneSessions[slot] == nil else { continue }
                agent.recoverUnlaunchedConversation()
                try? save(agent, path: worktree.path, platform: platform)
            }
        }
        await consumeExitEvents(platform: platform)
        for path in platform.state.repos.map(\.path) {
            do { try repairParentEndpoints(repoPath: path, platform: platform) } catch { continue }
            guard let index = platform.state.repos.firstIndex(where: { $0.path == path }) else { continue }
            try? await reconcileCompletions(repoIndex: index, platform: platform)
        }
        await refreshProcessObservations(platform: platform, liveSessions: liveSessions, presenceRecords: presenceRecords)
    }

    /// @spec AGENT-6.157
    /// When a host starts after a shutdown ended an ongoing agent's provider, the application shall restart that agent's saved conversation without user action, leaving bounded assignments and closed tabs unchanged.
    public static func resumeHostStoppedConversations(platform: any ControlPlatform) async {
        for worktree in platform.state.repos.flatMap(\.worktrees) where worktree.state != .stale {
            for candidate in worktree.agents where candidate.awaitsHostRestart && !closingAgents.contains(candidate.id) {
                // Earlier restarts suspend; the mark is cleared before this one can.
                guard var agent = platform.state.worktree(forPath: worktree.path)?.agents.first(where: { $0.id == candidate.id }),
                      agent.awaitsHostRestart else { continue }
                agent.hostRestartAttempted()
                guard (try? save(agent, path: worktree.path, platform: platform)) != nil else { continue }
                let refusal: String?
                do {
                    refusal = try await restartConversation(agentID: agent.id, path: worktree.path,
                        detachParent: false, hostRecovery: true, platform: platform)
                } catch { refusal = error.localizedDescription }
                // The agent stays resumable by hand; the log is the only record of why it did not restart.
                if let refusal { NSLog("[Graftty] Agent %@ did not restart after a host stop: %@", agent.id, refusal) }
            }
        }
    }

    /// A retained slot can now belong to another terminal. Never send
    /// teardown to that slot or reuse it for a new assignment.
    private static func validatedBinding(_ agent: ManagedAgent, path: String, completion: UUID?,
                                         platform: any ControlPlatform) async throws -> ManagedAgent {
        guard platform.state.worktree(forPath: path)?.slotWasReused(for: agent) == true else { return agent }
        guard let record = agent.completion, record.assignmentID == agent.assignmentID,
              completion == record.id || (completion == nil && agent.canResumeConversation),
              agent.processObservation != .disconnected,
              agent.exitRecovery != nil || agent.status == .closed || record.outcome == .completed,
              let session = agent.paneSessionID,
              try await !platform.agentSessionNames().contains(ZmxLauncher.sessionName(for: session)),
              let tree = platform.state.worktree(forPath: path),
              tree.agents.first(where: { $0.id == agent.id }) == agent, tree.slotWasReused(for: agent),
              let repo = platform.state.repo(forWorktreePath: path), !hasOpenChildren(of: agent, in: repo) else {
            throw ManagedAgent.LifecycleError.staleAssignment
        }
        var detached = agent
        detached.paneSlotID = nil
        detached.retainedPaneSlotID = nil
        detached.paneSessionID = nil
        return detached
    }

    /// Returns a refusal message, or nil once the provider launch was accepted.
    private static func restartConversation(agentID: String, path: String, detachParent: Bool, hostRecovery: Bool, expectedCompletion: UUID? = nil,
                                            selectTab: Bool? = nil, platform: any ControlPlatform) async throws -> String? {
        guard closingAgents.insert(agentID).inserted else { throw ManagedAgent.LifecycleError.invalidState }
        defer { closingAgents.remove(agentID) }
        await consumeExitEvents(agentID: agentID, platform: platform)
        guard var agent = platform.state.worktree(forPath: path)?.agents.first(where: { $0.id == agentID }) else {
            throw AgentControlError.unknownAgent
        }
        guard platform.controlCapabilities.contains(.paneAgent) else { throw AgentControlError.unavailable }
        guard agent.processObservation != .disconnected else { throw ManagedAgent.LifecycleError.invalidState }
        agent = try await validatedBinding(agent, path: path, completion: expectedCompletion, platform: platform)
        if let expectedCompletion, agent.completion?.id != expectedCompletion || (agent.exitRecovery == nil && !agent.isClosedInterruption) {
            throw ManagedAgent.LifecycleError.staleCompletion
        }
        if let session = agent.providerSessionID,
           platform.state.worktree(forPath: path)?.conversationDestinations?[agent.provider.rawValue + ":" + session.lowercased()] != nil {
            return "This conversation was handed to another worktree. Resume it on its destination."
        }
        if agent.canRetryLaunch { return try await retryLaunch(agent, path: path, selectTab: selectTab, platform: platform) }
        guard agent.providerSessionID?.isEmpty == false else {
            return "The provider conversation ID was not saved. This transcript cannot resume a conversation."
        }
        guard let currentRepo = platform.state.repo(forWorktreePath: path) else { throw AgentControlError.unknownAgent }
        // The stop that ended this agent ended its children too; its new session context lists their pending cleanup.
        guard hostRecovery || !hasOpenChildren(of: agent, in: currentRepo) else { throw AgentControlError.activeChildren }
        agent.isPrimary = platform.state.worktree(forPath: path)?.isRecordedPrimaryAgent(agent)
        // A fresh provider invocation receives the new assignment through its
        // environment and hook context, without a synthetic user prompt.
        if agent.status != .closed {
            guard let completion = agent.completion else { throw ManagedAgent.LifecycleError.invalidState }
            try agent.beginClose(completion: completion.id)
            try save(agent, path: path, platform: platform)
            do {
                if let slot = agent.paneSlotID { try await platform.closeAgentSession(worktree: path, slot: slot) }
                agent = platform.state.worktree(forPath: path)?.agents.first(where: { $0.id == agent.id }) ?? agent
                agent.didClose()
                try save(agent, path: path, platform: platform)
            } catch {
                agent = platform.state.worktree(forPath: path)?.agents.first(where: { $0.id == agent.id }) ?? agent
                agent.closeFailed(reason: error.localizedDescription)
                try save(agent, path: path, platform: platform)
                throw error
            }
        }
        let completed = agent
        try agent.restartConversation()
        if detachParent { agent.parent = nil; agent.parentManagedAgentID = nil }
        try save(agent, path: path, platform: platform)
        let response = await platform.handlePlatformRequest(.addPane(.init(path: path, direction: .right,
            command: nil, agentRuntime: agent.provider, agentPrompt: nil, managedAgent: agent, selectTab: selectTab)))
        guard response != .ok else { return nil }
        let reason: String
        if case .error(let message) = response { reason = message } else { reason = "Could not resume the provider conversation." }
        var restored = completed
        if let tree = platform.state.worktree(forPath: path),
           let current = tree.agents.first(where: { $0.id == agent.id }) {
            if let slot = current.paneSlotID, tree.paneSessions[slot] != nil {
                restored = current
                restored.launchFailed(reason: reason)
            } else {
                // Roll back the assignment, preserving a lead change made while the pane started.
                restored.isPrimary = current.isPrimary
                restored.wasPrimary = current.wasPrimary
            }
        }
        restored.recordFailure(reason)
        try save(restored, path: path, platform: platform)
        return reason
    }

    /// @spec AGENT-6.160
    /// When a user retries an agent launch that failed before its provider started, the application shall start that agent again in its worktree with its original task under a new assignment.
    private static func retryLaunch(_ failed: ManagedAgent, path: String, selectTab: Bool?,
                                    platform: any ControlPlatform) async throws -> String? {
        // A creation that never produced its worktree leaves this record with its creator.
        guard failed.launchTargetWorktree == nil || failed.launchTargetWorktree == path else {
            return "This agent's worktree was never created, so its launch cannot be retried. Add the agent again."
        }
        guard let tree = platform.state.worktree(forPath: path), [.running, .closed].contains(tree.state) else {
            return "This worktree is unavailable, so its agent cannot start."
        }
        let replaced = "Another agent has taken over this worktree. Check its progress before retrying the original task."
        guard !tree.hasReplacement(for: failed) else { return replaced }
        // A provider that failed to start can leave its shell open in the pane the retry reuses.
        if let slot = failed.paneSlotID { try await platform.closeAgentSession(worktree: path, slot: slot) }
        // Closing suspends and rewrites the record's terminal binding.
        guard let index = platform.state.indices(forWorktreePath: path),
              var agent = platform.state.repos[index.repo].worktrees[index.worktree].agents.first(where: { $0.id == failed.id }) else {
            throw AgentControlError.unknownAgent
        }
        guard agent.completion?.id == failed.completion?.id, agent.assignmentID == failed.assignmentID else {
            throw ManagedAgent.LifecycleError.staleCompletion
        }
        guard !platform.state.repos[index.repo].worktrees[index.worktree].hasReplacement(for: agent) else { return replaced }
        guard agent.processObservation != .disconnected else { throw ManagedAgent.LifecycleError.invalidState }
        if failed.paneSlotID == nil {
            // No teardown suspended. Keep any detached binding from validation.
            agent = failed
        } else if platform.state.repos[index.repo].worktrees[index.worktree].slotWasReused(for: agent) {
            throw ManagedAgent.LifecycleError.staleAssignment
        }
        try agent.retryLaunch()
        platform.state.repos[index.repo].worktrees[index.worktree].ensureWorkspaceLayout()
        try save(agent, path: path, platform: platform)
        let response = await platform.handlePlatformRequest(.addPane(.init(path: path, direction: .right, command: nil,
            agentRuntime: agent.provider, agentPrompt: agent.initialPrompt, managedAgent: agent, selectTab: selectTab)))
        guard response != .ok else {
            // The agent now owns this worktree's content; a stale failure would replace it again once the pane closes.
            if platform.state.worktree(forPath: path)?.creationProgress?.phase == .failed {
                platform.state.transitionCreation(at: path, to: .ready)
                try? platform.stateDidChange()
            }
            return nil
        }
        return try recordLaunchFailure(response, agent: agent, path: path, platform: platform)
    }

    /// Records a refused pane launch on the agent's current record and returns its reason.
    private static func recordLaunchFailure(_ response: ResponseMessage?, agent: ManagedAgent, path: String,
                                            platform: any ControlPlatform) throws -> String {
        let reason: String
        if case .error(let message) = response { reason = message } else { reason = "Agent launch failed." }
        var agent = platform.state.worktree(forPath: path)?.agents.first(where: { $0.id == agent.id }) ?? agent
        agent.launchFailed(reason: reason)
        agent.recordFailure(reason)
        if let slot = agent.paneSlotID, platform.state.worktree(forPath: path)?.paneSessions[slot] == nil { agent.paneSlotID = nil }
        try save(agent, path: path, platform: platform)
        return reason
    }

    private static func consumeExitEvents(agentID: String? = nil, platform: any ControlPlatform) async {
        let directory = platform.worktreeCreation.agentPromptDirectory.appendingPathComponent("lifecycle", isDirectory: true)
        let handoff = AgentLifecycleHandoff(directory: directory)
        let pending = (try? await handoff.pendingForRecovery()) ?? []
        guard !pending.isEmpty else { return }
        let candidates = agentID.map { Set([$0]) }
            ?? Set(platform.state.repos.lazy.flatMap(\.worktrees).flatMap { $0.agents.map(\.id) })
        for (file, event) in pending where candidates.contains(event.agentID) {
            if (try? apply(event, platform: platform)) == true { await handoff.retire(file) }
        }
    }

    private static func refreshProcessObservations(
        platform: any ControlPlatform,
        liveSessions: Set<String>? = nil,
        presenceRecords: [TeamPresenceRecord]? = nil
    ) async {
        let hasActiveManagedAgents = platform.state.repos.contains { repo in
            repo.worktrees.contains { worktree in
                worktree.agents.contains { agent in
                    agent.status != .closed && agent.status != .starting
                        && !closingAgents.contains(agent.id)
                        && agent.paneSlotID.flatMap { worktree.paneSessions[$0] } != nil
                }
            }
        }
        guard hasActiveManagedAgents else { return }
        let live: Set<String>
        if let liveSessions {
            live = liveSessions
        } else if let queried = try? await platform.agentSessionNames() {
            live = queried
        } else {
            return
        }
        let presence = platform.teamPresence
        let suppliedRecords = presenceRecords != nil
        let initialRecords: [TeamPresenceRecord]
        if let presenceRecords {
            initialRecords = presenceRecords
        } else {
            initialRecords = await OffMainIO.run { (try? presence.listAll()) ?? [] }
        }
        let reachableRecords = await OffMainIO.run {
            initialRecords.filter { $0.isSubagent != true && TeamAgentReachability.isReachable($0) }
        }
        var reachable = Set(reachableRecords.map { TeamAgentDirectory.identity(for: $0).rawValue })
        var refreshedFromDisk = !suppliedRecords
        for worktree in platform.state.repos.flatMap(\.worktrees) {
            for candidate in worktree.agents {
                // Earlier teardown may suspend while this assignment changes.
                guard let current = platform.state.worktree(forPath: worktree.path),
                      var agent = current.agents.first(where: { $0.id == candidate.id }),
                      agent.status != .closed, agent.status != .starting,
                      !closingAgents.contains(agent.id), let slot = agent.paneSlotID,
                      let session = current.paneSessions[slot] else { continue }
                let sessionName = ZmxLauncher.sessionName(for: session)
                if !live.contains(sessionName) {
                    if !agent.isBoundedAssignment, agent.processObservation == .exited { continue }
                    do {
                        guard try await !platform.agentSessionIsAlive(worktree: worktree.path, slot: slot),
                              !closingAgents.contains(agent.id),
                              let currentAgent = platform.state.worktree(forPath: worktree.path)?.agents.first(where: {
                                  $0.id == agent.id && $0.paneSlotID == slot && $0.status != .closed
                                      && $0.assignmentID == agent.assignmentID
                              }) else { continue }
                        agent = currentAgent
                        if agent.isBoundedAssignment {
                            try await platform.closeAgentSession(worktree: worktree.path, slot: slot)
                            try sessionEnded(path: worktree.path, slot: slot, reason: ManagedAgent.missingTerminalReason,
                                             ending: .sessionMissing, platform: platform)
                        } else if agent.processObservation != .exited {
                            // No exit report means the provider's wrapper was killed with its terminal. Only a
                            // terminal this process never saw alive can have ended with an earlier host stop.
                            try sessionEnded(path: worktree.path, slot: slot, reason: ManagedAgent.missingTerminalReason,
                                preserveView: true, ending: .hostStopped, platform: platform)
                        }
                    } catch { /* Inventory/teardown failure is retried on the next maintenance pass. */ }
                } else {
                    sessionsSeenLive.insert(sessionName)
                    if agent.canRestoreMissingSession, agent.paneSessionID == session,
                       let native = agent.nativeAgentID, reachableRecords.contains(where: {
                           $0.paneSessionName == sessionName && TeamAgentDirectory.identity(for: $0).rawValue == native
                       }) {
                        // The provider runs in the terminal that was reported missing. The list may predate
                        // a real exit, so confirm it before undoing the record.
                        guard (try? await platform.agentSessionIsAlive(worktree: worktree.path, slot: slot)) == true,
                              !closingAgents.contains(agent.id),
                              platform.state.worktree(forPath: worktree.path)?.agents.first(where: { $0.id == agent.id }) == agent
                        else { continue }
                        agent.restoreMissingSession()
                        try? save(agent, path: worktree.path, platform: platform)
                    } else if agent.processObservation != .exited, let native = agent.nativeAgentID {
                        var isReachable = reachable.contains(native)
                        if !isReachable, !refreshedFromDisk {
                            refreshedFromDisk = true
                            reachable = await OffMainIO.run {
                                let fresh = (try? presence.listAll()) ?? []
                                return Set(fresh.filter {
                                    $0.isSubagent != true && TeamAgentReachability.isReachable($0)
                                }.map { TeamAgentDirectory.identity(for: $0).rawValue })
                            }
                            guard !closingAgents.contains(agent.id),
                                  let currentAgent = platform.state.worktree(forPath: worktree.path)?.agents.first(where: {
                                      $0.id == agent.id && $0.paneSlotID == slot && $0.status != .closed
                                          && $0.assignmentID == agent.assignmentID && $0.processObservation != .exited
                                  }),
                                  let currentNative = currentAgent.nativeAgentID else { continue }
                            agent = currentAgent
                            isReachable = reachable.contains(currentNative)
                        }
                        let observation: AgentProcessObservation = isReachable ? .reachable : .disconnected
                        if agent.processObservation != observation {
                            agent.processObservation = observation
                            try? save(agent, path: worktree.path, platform: platform)
                        }
                    }
                }
            }
        }
    }

    /// Unknown agents may belong to another owner or await state recovery; retain their event files.
    private static func apply(_ event: AgentLifecycleEvent, platform: any ControlPlatform) throws -> Bool {
        guard let worktree = platform.state.repos.flatMap(\.worktrees).first(where: {
            $0.agents.contains { $0.id == event.agentID }
        }), var agent = worktree.agents.first(where: { $0.id == event.agentID }) else { return false }
        guard (agent.launchAssignmentID ?? agent.assignmentID) == event.assignmentID,
              agent.paneSessionID == event.sessionID, agent.status != .closed else { return true }
        if let exited = event.recordedAt, let replacementStarted = agent.nativeBindingDate,
           exited < replacementStarted { return true }
        // An exit that precedes a later binding returned above, so one from before this host
        // started belongs to a provider that an earlier host launched.
        var reason = "\(agent.provider.displayName) exited with status \(event.exitCode)."
        if event.exitCode == 127 { reason += " Check that \(agent.provider.executable) is on the execution host’s PATH." }
        if event.exitCode == 126 { reason += " Check execute permission for \(agent.provider.executable) on the execution host." }
        let ending: AgentSessionEnding
        if event.exitCode == 126 || event.exitCode == 127 || agent.status == .starting { ending = .launchFailed }
        else if let exited = event.recordedAt, exited < platform.hostStart { ending = .hostStopped }
        // 129, 130 and 143 are hangup, interrupt and termination signals: something asked the provider to
        // stop. An unbound pane means its worktree was stopped, whatever status that left behind.
        else if [0, 129, 130, 143].contains(event.exitCode)
            || agent.paneSlotID.flatMap({ worktree.paneSessions[$0] }) != agent.paneSessionID { ending = .exited }
        else { ending = .crashed }
        agent.sessionEnded(reason: reason, ending: ending)
        try save(agent, path: worktree.path, platform: platform)
        return true
    }

    /// Legacy inline archives migrate once; failed writes or state saves retain the original bytes.
    public static func migrateTranscripts(platform: any ControlPlatform) async throws {
        let pending = platform.state.repos.flatMap(\.worktrees).flatMap { worktree in
            worktree.agents.compactMap { agent -> (String, String, String)? in
                agent.transcript.map { (worktree.path, agent.id, $0) }
            }
        }
        guard !pending.isEmpty else { return }
        let archives = platform.agentArchives
        let archived = try await OffMainIO.run {
            try pending.map { (path, id, transcript) in
                (path, id, transcript, try archives.write(transcript))
            }
        }
        // Re-read after I/O: provider hooks and unrelated assignments may have changed meanwhile.
        let previous = platform.state
        var changed = false
        for (path, id, transcript, reference) in archived {
            guard let index = platform.state.indices(forWorktreePath: path),
                  let ai = platform.state.repos[index.repo].worktrees[index.worktree].agents.firstIndex(where: { $0.id == id }),
                  platform.state.repos[index.repo].worktrees[index.worktree].agents[ai].transcript == transcript else { continue }
            platform.state.repos[index.repo].worktrees[index.worktree].agents[ai].transcriptArchive = reference
            platform.state.repos[index.repo].worktrees[index.worktree].agents[ai].transcript = nil
            changed = true
        }
        guard changed else { return }
        do { try platform.worktreeCreation.saveStateNow() }
        catch { platform.state = previous; throw error }
    }

    public static func archiveTranscript(_ transcript: String, path: String, slot: PaneSlotID,
                                         session: PaneSessionID, platform: any ControlPlatform,
                                         terminating: ManagedAgent? = nil) async throws {
        let archives = platform.agentArchives
        let reference = try await OffMainIO.run { try archives.write(transcript) }
        guard let worktree = platform.state.worktree(forPath: path), worktree.paneSessions[slot] == session,
              var agent = worktree.agents.first(where: { $0.paneSlotID == slot }) else { return }
        if let terminating { try worktree.validateTermination(terminating) }
        agent.transcriptArchive = reference
        agent.transcript = nil
        try save(agent, path: path, platform: platform)
    }

    private static func removeDetailSnapshot(_ token: UUID) {
        guard let snapshot = detailSnapshots.removeValue(forKey: token) else { return }
        try? FileManager.default.removeItem(at: snapshot.file)
    }

    @discardableResult
    private static func expireDetailSnapshots() -> Bool {
        var expired = false
        for (token, snapshot) in detailSnapshots where Date().timeIntervalSince(snapshot.accessed) >= 60 {
            removeDetailSnapshot(token)
            expired = true
        }
        return expired
    }

    private static func makeLead(path: String, agentID: String, assignmentID: UUID,
                                 platform: any ControlPlatform) throws {
        guard let index = platform.state.indices(forWorktreePath: path), !closingAgents.contains(agentID) else {
            throw ManagedAgent.LifecycleError.staleAssignment
        }
        let previous = platform.state.repos[index.repo].worktrees[index.worktree]
        var updated = previous
        try updated.makeLead(agentID: agentID, assignmentID: assignmentID)
        platform.state.repos[index.repo].worktrees[index.worktree] = updated
        do { try platform.worktreeCreation.saveStateNow() }
        catch {
            platform.state.repos[index.repo].worktrees[index.worktree] = previous
            throw error
        }
    }

    private static func save(_ agent: ManagedAgent, path: String, platform: any ControlPlatform) throws {
        guard let index = platform.state.indices(forWorktreePath: path),
              let agentIndex = platform.state.repos[index.repo].worktrees[index.worktree].agents.firstIndex(where: { $0.id == agent.id }) else {
            throw AgentControlError.unknownAgent
        }
        let previous = platform.state.repos[index.repo].worktrees[index.worktree].agents[agentIndex]
        let attention = platform.state.repos[index.repo].worktrees[index.worktree].attention
        platform.state.repos[index.repo].worktrees[index.worktree].agents[agentIndex] = agent
        platform.state.repos[index.repo].worktrees[index.worktree].updateEndNotice(previous: previous, current: agent)
        do { try platform.worktreeCreation.saveStateNow() }
        catch {
            platform.state.repos[index.repo].worktrees[index.worktree].agents[agentIndex] = previous
            platform.state.repos[index.repo].worktrees[index.worktree].attention = attention
            throw error
        }
        if agent.processObservation == .exited, previous.processObservation != .exited, let session = agent.paneSessionID {
            platform.agentSessionEnded(paneSessionName: ZmxLauncher.sessionName(for: session))
        }
        dispatchTransition(from: previous, to: agent, path: path, platform: platform)
    }

    private static func dispatchTransition(from previous: ManagedAgent, to agent: ManagedAgent, path: String,
                                           platform: any ControlPlatform) {
        if let transition = AgentLifecycleTransition.classify(previous: previous, current: agent) {
            let dispatcher = platform.teamEventDispatcher
            let repos = platform.state.repos
            OffMainIO.enqueue {
                try? dispatcher.dispatchAgentLifecycle(
                    worktreePath: path,
                    agent: agent,
                    transition: transition,
                    repos: repos
                )
            }
        }
    }

    /// The saved completion is the outbox. Inbox delivery never clears cleanup state.
    public static func reconcileCompletions(repoIndex: Int, agentID: String? = nil, platform: any ControlPlatform) async throws {
        let repo = platform.state.repos[repoIndex]
        for worktree in repo.worktrees {
            for var agent in worktree.agents {
                guard agentID == nil || agentID == agent.id else { continue }
                guard agent.isBoundedAssignment, let completion = agent.completion, let parent = agent.parent,
                      agent.deliveredCompletionID != completion.id else { continue }
                let key = completion.id.uuidString
                let completedAgent = agent
                do {
                    try await platform.appendAgentCompletion(repo: repo, parent: parent, completionID: completion.id,
                        body: """
                        Agent \(completedAgent.name) (\(completedAgent.id)) reported \(completion.outcome?.rawValue ?? "completed") for assignment \(completion.assignmentID.uuidString).

                        \(AgentTextPreview.prefix(completion.result, bytes: 4096))
                        Full result/history: graftty agent show \(completedAgent.id) --json

                        Handle this result, then clean up its terminal with:
                        graftty agent close \(completedAgent.id) --completion \(key)
                        Reading this message does not acknowledge cleanup. Recover pending work with graftty agent list --parent \(parent.agentID ?? "") --json.
                        """)
                    guard let current = platform.state.worktree(forPath: worktree.path)?.agents.first(where: { $0.id == agent.id }),
                          current.completion?.id == completion.id, current.parent == parent else { continue }
                    agent = current
                    agent.deliveredCompletionID = completion.id
                    agent.deliveryFailure = nil
                    try save(agent, path: worktree.path, platform: platform)
                } catch {
                    if var current = platform.state.worktree(forPath: worktree.path)?.agents.first(where: { $0.id == agent.id }) {
                        current.deliveryFailure = error.localizedDescription
                        try? save(current, path: worktree.path, platform: platform)
                    }
                }
            }
        }
    }
}
