import Foundation

/// @spec TEAM-9.1
/// Claude Code's `Stop` hook fires for both top-level agent completions
/// *and* every subagent (Task tool) completion. The two are
/// distinguishable only by the presence of `agent_id` in the JSON the
/// runtime writes to the hook's stdin — present means subagent context,
/// absent means top-level agent. `SubagentStop` is a separate event,
/// but graftty only registers `Stop`, so the same handler receives both
/// and needs to disambiguate from the payload. The Stop-event CLI command
/// (`team hook`) calls this to skip per-Stop lifecycle work that should
/// only run for a top-level agent.
public enum AgentStopHookFilter {
    public static func isSubagentStop(stdinJSON: [String: Any]) -> Bool {
        stdinJSON["agent_id"] is String
    }

    /// The subagent whose own attention this hook raises or clears, or nil when
    /// the host has no use for the hook.
    public static func attentionSubagentID(
        runtime: TeamHookRuntime, event: TeamHookEvent,
        reason: AgentHookAttentionReason?, stdinJSON: [String: Any]
    ) -> String? {
        guard runtime == .claude, let subagentID = stdinJSON["agent_id"] as? String, !subagentID.isEmpty else { return nil }
        switch event {
        case .postToolUse, .postToolUseFailure: return subagentID
        case .permissionRequest, .preToolUse: return reason == nil ? nil : subagentID
        case .sessionStart, .userPromptSubmit, .stop: return nil
        }
    }

    /// A top-level Claude Stop can end the main thread's turn while Agent-tool
    /// subagents keep working in the background. Claude lists in-flight work
    /// in `background_tasks`; only `subagent` entries count, because shells
    /// and monitors can outlive the work indefinitely (a dev server).
    /// https://code.claude.com/docs/en/hooks#stop-input
    public static func hasRunningSubagent(stdinJSON: [String: Any]) -> Bool {
        (stdinJSON["background_tasks"] as? [Any] ?? [])
            .contains { ($0 as? [String: Any])?["type"] as? String == "subagent" }
    }

    /// Codex supplies a turn ID. Claude supplies a transcript path instead;
    /// its file position distinguishes another reply even when no user-prompt
    /// hook ran (for example, a native peer notification).
    public static func turnID(stdinJSON: [String: Any]) -> String? {
        if let turnID = stdinJSON["turn_id"] as? String, !turnID.isEmpty { return turnID }
        guard let path = stdinJSON["transcript_path"] as? String, path.hasPrefix("/"),
              let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let number = attributes[.systemFileNumber] as? NSNumber,
              let size = attributes[.size] as? NSNumber else { return nil }
        return "transcript:\(path):\(number):\(size)"
    }

}
