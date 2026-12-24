import Foundation

public struct CodexHookSessionBinding: Equatable, Sendable {
    public let agentID: String
    public let threadID: String
    public let socketPath: String
}

public enum CodexHookSessionBinder {
    /// How much a hook may change an established, different binding.
    public enum Trigger: Sendable {
        /// Binds any conversation.
        case sessionStart
        /// Returns to a conversation this process already started.
        case userPromptSubmit
        /// Only fills an empty binding or confirms the current one, because it
        /// can straggle in from a superseded conversation.
        case other
    }

    /// Joins the two facts established at different points in wrapper startup:
    /// the transport socket registered before the TUI launches and the exact
    /// thread ID reported later by Codex's SessionStart hook.
    ///
    /// The thread, not the process, owns the public agent ID, so a resumed
    /// conversation keeps its address and a new one never inherits another's.
    /// `launchAgentID` is the wrapper's `GRAFTTY_AGENT_ID`, which stays the
    /// same in the process environment across threads.
    ///
    /// `trigger` decides whether the hook may replace an established binding.
    @discardableResult
    public static func bind(
        threadID: String,
        teamID: String,
        worktree: String,
        paneSessionName: String,
        launchAgentID: String,
        trigger: Trigger,
        presenceStorage: TeamPresenceStorage,
        sessionStorage: CodexAppServerSessionStorage
    ) throws -> CodexHookSessionBinding? {
        guard !threadID.isEmpty,
              let session = try sessionStorage.read(
                  teamID: teamID,
                  worktree: worktree,
                  paneSessionName: paneSessionName
              ) else {
            return nil
        }
        // Hooks fire on every tool call, so try the file the app-server record
        // names before listing the team's presence.
        func isOwned(_ record: TeamPresenceRecord) -> Bool {
            record.paneSessionName == paneSessionName && record.isNamed(byInheritedID: launchAgentID)
        }
        func ownedRecords() throws -> [TeamPresenceRecord] {
            try presenceStorage.list(teamID: teamID, worktree: worktree, runtime: .codex).filter(isOwned)
        }
        let recorded = try session.agentID.flatMap {
            try presenceStorage.read(
                teamID: teamID,
                worktree: worktree,
                runtime: .codex,
                paneSessionName: paneSessionName,
                agentID: $0
            )
        }
        guard let presence = try recorded.flatMap({ isOwned($0) ? $0 : nil }) ?? ownedRecords().first else {
            return nil
        }

        // A straggling post-tool-use hook can still carry the thread ID of a
        // session that a re-host/resume has already superseded; rewriting the
        // records would steer native delivery into the dead thread. A prompt
        // starts a turn, so it cannot straggle, but Codex's internal sessions
        // submit prompts too and never report a session start.
        let earlierThreadIDs = session.earlierThreadIDs ?? []
        let boundThreadID = session.threadID.flatMap { $0.isEmpty ? nil : $0 }
        let mayReplace = trigger == .sessionStart
            || (trigger == .userPromptSubmit && earlierThreadIDs.contains(threadID))
        if trigger == .userPromptSubmit, boundThreadID == nil { return nil }
        if let boundThreadID, boundThreadID != threadID, !mayReplace {
            return CodexHookSessionBinding(
                agentID: session.agentID ?? TeamAgentDirectory.identity(for: presence).rawValue,
                threadID: boundThreadID,
                socketPath: session.socketPath
            )
        }

        // A conversation keeps the address it is bound under until its next
        // session start, which also updates the app's record of the agent
        // (`AgentControl.sessionContext`). Otherwise one bound by an earlier
        // Graftty would lose its recaps.
        let keptAgentID = trigger != .sessionStart && (presence.runtimeSessionID ?? threadID) == threadID
            ? presence.agentID : nil
        let agentID = keptAgentID ?? TeamAgentIdentity(runtime: .codex, nativeSessionID: threadID).rawValue
        let startedThreadIDs = Array(
            (earlierThreadIDs + [boundThreadID].compactMap { $0 }).filter { $0 != threadID }.suffix(16)
        )
        let boundSession = CodexAppServerSessionRecord(
            teamID: session.teamID,
            worktree: session.worktree,
            paneSessionName: session.paneSessionName,
            socketPath: session.socketPath,
            realBinaryPath: session.realBinaryPath,
            appServerPID: session.appServerPID,
            appServerProcessStartTimeMicroseconds: session.appServerProcessStartTimeMicroseconds,
            ownerPID: session.ownerPID ?? presence.pid,
            ownerProcessStartTimeMicroseconds: session.ownerPID == nil
                ? presence.processStartTimeMicroseconds
                : session.ownerProcessStartTimeMicroseconds,
            registeredAt: session.registeredAt,
            agentID: agentID,
            threadID: threadID,
            activeTurnID: nil,
            earlierThreadIDs: startedThreadIDs.isEmpty ? nil : startedThreadIDs
        )
        let boundPresence = TeamPresenceRecord(
            teamID: presence.teamID,
            worktree: presence.worktree,
            runtime: presence.runtime,
            paneSessionName: presence.paneSessionName,
            pid: presence.pid,
            processStartTimeMicroseconds: presence.processStartTimeMicroseconds,
            registeredAt: presence.registeredAt,
            runtimeSessionID: threadID,
            nativeDisplayName: presence.nativeDisplayName,
            agentID: agentID,
            launchAgentID: launchAgentID,
            transport: .codex(
                binaryPath: session.realBinaryPath,
                socketPath: session.socketPath,
                threadID: threadID,
                activeTurnID: nil
            ),
            isSubagent: presence.isSubagent == true
        )
        // Hooks fire on every tool call; skip the two file writes when the
        // binding is already exactly what we would write.
        if boundSession != session {
            guard try sessionStorage.writeIfMatching(boundSession, expected: session) else {
                return nil
            }
        }
        if boundPresence != presence {
            try presenceStorage.write(boundPresence)
        }
        // Write the new address before retiring the old one, so an
        // interruption cannot leave the live process without a record. The
        // next session start retires what an interruption left behind.
        if trigger == .sessionStart || boundPresence != presence {
            for superseded in try ownedRecords() where superseded.agentID != agentID {
                try presenceStorage.deleteIfMatching(superseded)
            }
        }
        return CodexHookSessionBinding(
            agentID: agentID,
            threadID: threadID,
            socketPath: session.socketPath
        )
    }
}
