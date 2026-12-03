import Foundation
import GrafttyProtocol

@MainActor
enum ConversationHandoff {
    private struct Writer: Hashable {
        let worktree: UUID
        let sessionKey: String
    }
    private static var transfers: Set<Writer> = []

    /// The delivery socket can disappear while the provider still writes its native log.
    private static func liveRecords(for row: NativeConversation, platform: any ControlPlatform,
                                    requiringProcessIdentity: Bool) async throws -> [TeamPresenceRecord] {
        let presence = platform.teamPresence
        return try await OffMainIO.run {
            try presence.listAll(strict: true).filter { record in
                guard record.runtime == row.provider, record.runtimeSessionID?.lowercased() == row.sessionID?.lowercased(),
                      record.pid > 0, TeamPresenceMonitor.kernelIsAlive(record.pid) else { return false }
                guard let recordedStart = record.processStartTimeMicroseconds,
                      let actualStart = ProcessIdentityReader.startTimeMicroseconds(ofPID: record.pid) else {
                    return !requiringProcessIdentity
                }
                return recordedStart == actualStart
            }
        }
    }

    /// Nil means the host cannot establish whether a native-only process is writing this copy.
    static func writerActivity(_ row: NativeConversation, tree: WorktreeEntry, platform: (any ControlPlatform)?,
                               container: PreparedDevContainer?) async -> Bool? {
        guard let session = row.sessionID?.lowercased() else { return nil }
        let managed = tree.agents.filter {
            $0.provider == row.provider && ($0.launchTargetWorktree == nil || $0.launchTargetWorktree == tree.path)
                && $0.providerSessionID?.lowercased() == session
        }
        if managed.contains(where: { [.running, .starting, .waiting, .closing].contains($0.status) }) { return true }
        guard let platform, let records = try? await liveRecords(for: row, platform: platform, requiringProcessIdentity: false) else { return nil }
        if !records.isEmpty { return true }
        return container == nil && !managed.isEmpty ? false : nil
    }

    private static func startedForThisLaunch(_ record: TeamPresenceRecord, since launch: Date) -> Bool {
        guard let micros = record.processStartTimeMicroseconds else { return false }
        let birth = Date(timeIntervalSince1970: Double(micros) / 1_000_000)
        if birth >= launch { return true }
        #if os(Linux)
        // /proc/stat records boot time to whole seconds, so a fresh registration resolves that rounding window.
        return launch.timeIntervalSince(birth) < 1 && record.registeredAt >= launch
        #else
        return false
        #endif
    }

    static func relinquish(_ row: NativeConversation, path: String, destination: UUID, platform: any ControlPlatform,
                           destinationKey: RemoteIdentityPublicKey, container: PreparedDevContainer? = nil, devContainers: DevContainerPreparer = DevContainerPreparer()) async throws {
        guard let session = row.sessionID?.lowercased(), let tree = platform.state.worktree(forPath: path), destination != tree.id else {
            throw LinuxHostSetupError.invalidPlan("Choose a different destination worktree.")
        }
        let key = row.provider.rawValue + ":" + session
        let destinationHost = RemoteIdentityFingerprint(of: destinationKey)
        let writer = Writer(worktree: tree.id, sessionKey: key)
        guard transfers.insert(writer).inserted else { throw LinuxHostSetupError.invalidPlan("A handoff is in progress. Retry this conversation.") }
        defer { transfers.remove(writer) }

        func matches(_ agent: ManagedAgent) -> Bool {
            agent.provider == row.provider && agent.providerSessionID?.lowercased() == session
                && (agent.launchTargetWorktree == nil || agent.launchTargetWorktree == path)
        }
        if let owner = tree.conversationDestinations?[key], owner != destination || tree.conversationWriterHosts?[key] != destinationHost {
            throw LinuxHostSetupError.invalidPlan("A different destination already received the writer.")
        }
        let agents = tree.agents.filter(matches)
        let retained = tree.agents.contains { agent in
            agent.provider == row.provider && (agent.launchTargetWorktree == nil || agent.launchTargetWorktree == path)
                && agent.retainedProviderSessions?.values.contains(where: { $0.contains { $0.lowercased() == session } }) == true
        }
        func requireStoppedContainer() async throws {
            guard let container else { return }
            guard container.workspace == path, try await !devContainers.containerIsRunning(container.containerID) else {
                throw LinuxHostSetupError.invalidPlan("The host cannot verify provider processes inside this running Dev Container. Stop the source container and retry; its pane and history were retained.")
            }
        }
        try await requireStoppedContainer()
        guard !agents.isEmpty || retained || container != nil || tree.conversationDestinations?[key] == destination else {
            throw LinuxHostSetupError.invalidPlan("History copied. The source has no managed writer record for this session and cannot verify an exclusive handoff.")
        }
        try await AgentControl.withHandoffLocks(Set(agents.map(\.id))) {
            @MainActor func checkChildren(_ agent: ManagedAgent) throws {
                guard let repo = platform.state.repo(forWorktreePath: path),
                      !AgentControl.hasOpenChildren(of: agent, in: repo, movingFrom: path, to: destination) else {
                    throw LinuxHostSetupError.invalidPlan("This agent has open child assignments. Hand off or close its children first, then retry.")
                }
            }
            let registered = try await liveRecords(for: row, platform: platform, requiringProcessIdentity: false)
            func owned(_ record: TeamPresenceRecord, by agent: ManagedAgent) -> Bool {
                guard record.worktree == path, record.isSubagent != true, let pane = agent.paneSessionID,
                      record.paneSessionName == ZmxLauncher.sessionName(for: pane) else { return false }
                return TeamAgentDirectory.identity(for: record).rawValue == agent.nativeAgentID
            }
            guard registered.allSatisfy({ record in agents.contains { owned(record, by: $0) } }) else {
                throw LinuxHostSetupError.invalidPlan("A provider outside this managed terminal still owns the session. Close it and retry.")
            }
            var endedSlots: [(agent: ManagedAgent, slot: PaneSlotID)] = []
            for agent in agents {
                guard let slot = agent.paneSlotID else { continue }
                guard try await platform.agentSessionIsAlive(worktree: path, slot: slot) else {
                    if [.running, .waiting].contains(agent.status) || (container != nil && agent.status == .starting) {
                        endedSlots.append((agent, slot))
                    }
                    continue
                }
                guard let currentTree = platform.state.worktree(forPath: path), currentTree.id == tree.id,
                      let current = currentTree.agents.first(where: { $0.id == agent.id }),
                      current.assignmentID == agent.assignmentID, current.paneSlotID == slot, matches(current),
                      let nativePane = current.paneSessionID, nativePane == currentTree.paneSessions[slot] else {
                    throw LinuxHostSetupError.invalidPlan("The source agent changed during handoff. Retry the migration.")
                }
                try checkChildren(current)
                if !registered.contains(where: { owned($0, by: current) }) {
                    if current.processObservation == .exited || current.status == .closed { continue }
                    if container != nil {
                        // Docker confirmed the provider is stopped. Its host-side shell can remain open.
                        try AgentControl.sessionEnded(path: path, slot: slot, reason: "Source container stopped", preserveView: true, platform: platform)
                        continue
                    }
                    throw LinuxHostSetupError.invalidPlan("The source pane is open, but its provider process could not be verified. Close that source tab and retry.")
                }
                try await platform.closeAgentSession(worktree: path, slot: slot)
                try AgentControl.sessionEnded(path: path, slot: slot, reason: "Moved to a paired host", platform: platform)
            }
            guard try await liveRecords(for: row, platform: platform, requiringProcessIdentity: false).isEmpty else {
                throw LinuxHostSetupError.invalidPlan("A source provider process still owns this session. Close it and retry.")
            }
            for (agent, slot) in endedSlots {
                guard !(try await platform.agentSessionIsAlive(worktree: path, slot: slot)),
                      let currentTree = platform.state.worktree(forPath: path), currentTree.id == tree.id,
                      let current = currentTree.agents.first(where: { $0.id == agent.id }),
                      current.assignmentID == agent.assignmentID, current.paneSlotID == slot, matches(current) else {
                    throw LinuxHostSetupError.invalidPlan("The source terminal changed during handoff. Retry the migration.")
                }
                try checkChildren(current)
                try AgentControl.sessionEnded(path: path, slot: slot, reason: "Source provider stopped before handoff", platform: platform)
            }
            try await requireStoppedContainer()
            guard let index = platform.state.indices(forWorktreePath: path) else { throw AgentControlError.unknownAgent }
            let current = platform.state.repos[index.repo].worktrees[index.worktree]
            guard current.id == tree.id,
                  current.conversationDestinations?[key].map({ $0 == destination && current.conversationWriterHosts?[key] == destinationHost }) ?? true else {
                throw LinuxHostSetupError.invalidPlan("The source worktree or writer ownership changed during handoff.")
            }
            let matchesNow = current.agents.filter(matches)
            guard !matchesNow.contains(where: { [.starting, .waiting, .running, .closing].contains($0.status) }) else {
                throw LinuxHostSetupError.invalidPlan("The source writer has not finished its handoff.")
            }
            for agent in matchesNow { try checkChildren(agent) }
            if current.conversationDestinations?[key] == destination, current.conversationEpochs?[key] != nil { return }
            let (epoch, overflow) = (current.conversationEpochs?[key] ?? 0).addingReportingOverflow(1)
            guard !overflow else { throw LinuxHostSetupError.invalidPlan("Writer ownership cannot advance its handoff version.") }
            var hosts = current.conversationWriterHosts ?? [:]
            hosts[key] = destinationHost
            platform.state.repos[index.repo].worktrees[index.worktree].conversationWriterHosts = hosts
            var epochs = current.conversationEpochs ?? [:]
            epochs[key] = epoch
            platform.state.repos[index.repo].worktrees[index.worktree].conversationEpochs = epochs
            var owners = current.conversationDestinations ?? [:]
            owners[key] = destination
            platform.state.repos[index.repo].worktrees[index.worktree].conversationDestinations = owners
            do { try platform.worktreeCreation.saveStateNow() }
            catch {
                platform.state.repos[index.repo].worktrees[index.worktree] = current
                throw error
            }
        }
    }

    static func resume(_ snapshot: ConversationSnapshot, path: String, platform: any ControlPlatform,
                       store: NativeConversationStore, nativePath: String, destinationKey: RemoteIdentityPublicKey,
                       commit: String, pollAttempts: Int = 40) async throws -> ConversationTransferReply {
        let row = snapshot.conversation
        guard let session = row.sessionID?.lowercased(), let tree = platform.state.worktree(forPath: path),
              tree.id == snapshot.destinationID else {
            throw LinuxHostSetupError.invalidPlan("This copy has no writer handoff for the selected destination.")
        }
        if let issue = snapshot.resumeIssue { return .pending(issue) }
        guard let incomingEpoch = snapshot.handoffEpoch, incomingEpoch > 0 else {
            return .pending("This copy has no versioned writer handoff. Retry from the source.")
        }
        guard let sourceHost = snapshot.writerGrant(to: destinationKey, worktree: tree.id, commit: commit) else {
            return .pending("This copy has no authenticated writer handoff for the destination host and Git commit. Retry from the source.")
        }
        let key = row.provider.rawValue + ":" + session
        let writer = Writer(worktree: tree.id, sessionKey: key)
        guard transfers.insert(writer).inserted else { return .pending("Another handoff is in progress for this conversation. Retry to see its result.") }
        defer { transfers.remove(writer) }

        func currentTree() throws -> WorktreeEntry {
            guard let current = platform.state.worktree(forPath: path), current.id == tree.id else {
                throw LinuxHostSetupError.invalidPlan("The destination worktree changed during handoff.")
            }
            let localEpoch = current.conversationEpochs?[key] ?? 0
            guard incomingEpoch >= localEpoch else {
                throw LinuxHostSetupError.invalidPlan("A newer writer handoff superseded this copy. Retry from the current owner.")
            }
            if let owner = current.conversationDestinations?[key] {
                guard owner == snapshot.sourceWorktreeID, current.conversationWriterHosts?[key] == sourceHost, incomingEpoch > localEpoch else {
                    throw LinuxHostSetupError.invalidPlan("Another host or worktree owns this conversation. Its signed return handoff is required.")
                }
            } else if localEpoch > 0 {
                guard localEpoch == incomingEpoch, current.conversationGrantSigners?[key] == sourceHost else {
                    throw LinuxHostSetupError.invalidPlan("This handoff does not match the host and version already accepted here.")
                }
            }
            return current
        }
        func agents(in current: WorktreeEntry) -> [ManagedAgent] {
            current.agents.filter {
                $0.provider == row.provider && ($0.launchTargetWorktree == nil || $0.launchTargetWorktree == path)
                    && ($0.providerSessionID?.lowercased() == session || ($0.acceptedConversationSHA256 == snapshot.sha256 && $0.resumingSessionID?.lowercased() == session))
            }
        }
        func active(_ agent: ManagedAgent) -> Bool { [.starting, .waiting, .running, .closing].contains(agent.status) }
        let current = try currentTree()
        let candidates = agents(in: current)
        if current.conversationEpochs?[key] == incomingEpoch,
           !candidates.contains(where: { $0.acceptedConversationSHA256 == snapshot.sha256 }) {
            return .pending("The destination already accepted a different snapshot for this handoff. Its history was preserved.")
        }
        let running = candidates.filter(active)
        guard running.count <= 1 else { return .pending("Multiple destination agents claim this session. Close the duplicate writers and retry.") }
        let candidate = running.first ?? candidates.first { $0.acceptedConversationSHA256 == snapshot.sha256 } ?? candidates.first
        let agentID: String
        if let candidate, active(candidate) {
            guard current.conversationDestinations?[key] == nil, current.conversationEpochs?[key] == incomingEpoch,
                  candidate.acceptedConversationSHA256 == snapshot.sha256 else {
                return .pending("A destination provider already owns a different or unverified copy. Its history was preserved.")
            }
            agentID = candidate.id
        } else {
            guard try await liveRecords(for: row, platform: platform, requiringProcessIdentity: false).isEmpty else {
                return .pending("A destination provider already has this session open. Close it before retrying.")
            }
            let returning = current.conversationDestinations?[key] != nil
            let previouslyAccepted = !returning && current.conversationEpochs?[key] == incomingEpoch
                && candidate?.acceptedConversationSHA256 == snapshot.sha256
            try await OffMainIO.run {
                try store.install(snapshot, at: path, nativePath: nativePath, returning: returning, previouslyAccepted: previouslyAccepted)
            }
            guard let index = platform.state.indices(forWorktreePath: path) else { throw AgentControlError.unknownAgent }
            let before = try currentTree()
            let available = agents(in: before)
            guard !available.contains(where: active) else { return .pending("A destination provider started during handoff. Retry this session.") }
            var after = before
            let received: ManagedAgent
            if let existing = available.first(where: { $0.id == candidate?.id }), let idx = after.agents.firstIndex(where: { $0.id == existing.id }) {
                after.agents[idx].acceptedConversationSHA256 = snapshot.sha256
                received = after.agents[idx]
            } else {
                let primary = row.primary && !after.agents.contains(where: after.isRecordedPrimaryAgent)
                var imported = ManagedAgent(name: row.name, provider: row.provider, parent: nil, status: .closed,
                                            launchOrigin: .resumedSession, isPrimary: primary)
                imported.providerSessionID = row.sessionID
                imported.acceptedConversationSHA256 = snapshot.sha256
                after.agents.append(imported)
                received = imported
            }
            // Returning the writer to its former host requires the old owner and a compatible native file.
            after.conversationDestinations?[key] = nil
            after.conversationWriterHosts?[key] = nil
            var signers = after.conversationGrantSigners ?? [:]
            signers[key] = sourceHost
            after.conversationGrantSigners = signers
            var parents = after.conversationParents ?? [:]
            parents[key] = snapshot.backupClientKey.map(RemoteIdentityFingerprint.init(of:))
            after.conversationParents = parents
            var epochs = after.conversationEpochs ?? [:]
            epochs[key] = incomingEpoch
            after.conversationEpochs = epochs
            platform.state.repos[index.repo].worktrees[index.worktree] = after
            do { try platform.worktreeCreation.saveStateNow() }
            catch {
                platform.state.repos[index.repo].worktrees[index.worktree] = before
                throw error
            }
            agentID = received.id
            let reply = await AgentControl.conversation(path: path, agentID: agentID, action: .resume, platform: platform)
            if case .error(_, let message, _, _) = reply { return .pending(message) }
        }
        for attempt in 0..<pollAttempts {
            let current = try currentTree()
            guard let agent = current.agents.first(where: { $0.id == agentID }) else { throw AgentControlError.unknownAgent }
            if let observed = agent.observedProviderSessionID, observed.lowercased() != session {
                return .pending("The provider opened a different session. Check its runtime version.")
            }
            if let failure = agent.failure { return .pending(failure) }
            if [.running, .waiting].contains(agent.status),
               agent.observedProviderSessionID?.lowercased() == session, agent.acceptedConversationSHA256 == snapshot.sha256,
               let started = agent.resumeLaunchStartedAt, let routingID = agent.nativeAgentID,
               let slot = agent.paneSlotID, let pane = agent.paneSessionID,
               current.paneSessions[slot] == pane, try await platform.agentSessionIsAlive(worktree: path, slot: slot) {
                let live = try await liveRecords(for: row, platform: platform, requiringProcessIdentity: true)
                if live.contains(where: { startedForThisLaunch($0, since: started) && $0.worktree == path && $0.paneSessionName == ZmxLauncher.sessionName(for: pane)
                    && $0.isSubagent != true && TeamAgentDirectory.identity(for: $0).rawValue == routingID }),
                   let latest = try currentTree().agents.first(where: { $0.id == agentID }),
                   latest.assignmentID == agent.assignmentID, latest.paneSessionID == pane, latest.nativeAgentID == routingID,
                   latest.observedProviderSessionID?.lowercased() == session, [.running, .waiting].contains(latest.status) {
                    return .resumed
                }
            }
            if attempt + 1 < pollAttempts { try await Task.sleep(for: .milliseconds(200)) }
        }
        return .pending("Waiting for the native session to register. Check sign-in and the destination agent terminal, then retry.")
    }
}
