import Foundation

/// @spec TEAM-IDLE-2.13
/// Testable core of `team unregister`. Returns the prior record (if any)
/// so the caller can decide whether to emit an `unregistered` event.
public enum TeamUnregisterCore {
    @discardableResult
    public static func unregister(
        storage: TeamPresenceStorage,
        teamID: String,
        worktree: String,
        runtime: TeamHookRuntime,
        paneSessionName: String?,
        agentID: String? = nil
    ) throws -> TeamPresenceRecord? {
        // A Codex wrapper only knows its launch ID, while its record is filed
        // under the conversation the process moved on to. An interrupted
        // rebind can leave a second record, so remove every one it names.
        if let agentID {
            var removed: TeamPresenceRecord?
            for record in try storage.list(teamID: teamID, worktree: worktree, runtime: runtime)
            where record.paneSessionName == paneSessionName && record.isNamed(byInheritedID: agentID) {
                if try storage.deleteIfMatching(record) { removed = record }
            }
            if let removed { return removed }
        }
        let prior = try storage.read(
            teamID: teamID, worktree: worktree,
            runtime: runtime, paneSessionName: paneSessionName, agentID: agentID
        )
        try storage.delete(
            teamID: teamID, worktree: worktree,
            runtime: runtime, paneSessionName: paneSessionName, agentID: agentID
        )
        return prior
    }
}
