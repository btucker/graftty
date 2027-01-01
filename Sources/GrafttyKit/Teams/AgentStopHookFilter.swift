#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// @spec TEAM-9.1
/// Claude Code's `Stop` hook fires for both top-level agent completions
/// *and* every subagent (Task tool) completion. The two are
/// distinguishable only by the presence of `agent_id` in the JSON the
/// runtime writes to the hook's stdin — present means subagent context,
/// absent means top-level agent. Graftty registers `SubagentStop` with the
/// same command, so the same handler receives both and needs to disambiguate
/// from the payload. The Stop-event CLI command (`team hook`) calls this to
/// skip per-Stop lifecycle work that should only run for a top-level agent;
/// a subagent's end only clears its own prompts (AGENT-3.61). So does
/// `PostToolBatch`, registered with the PostToolUse command: the top-level
/// agent's own batch ends its prompts (AGENT-3.69) but must not repeat that hook's work.
public enum AgentStopHookFilter {
    public static func isSubagentStop(stdinJSON: [String: Any]) -> Bool {
        stdinJSON["agent_id"] is String
            || ["SubagentStop", "PostToolBatch"].contains(stdinJSON["hook_event_name"] as? String)
    }

    public static func endsOwnBatch(stdinJSON: [String: Any]) -> Bool {
        !(stdinJSON["agent_id"] is String) && stdinJSON["hook_event_name"] as? String == "PostToolBatch"
    }

    /// The subagent whose own attention this hook raises or clears, or nil when
    /// the host has no use for the hook.
    public static func attentionSubagentID(
        runtime: TeamHookRuntime, event: TeamHookEvent,
        reason: AgentHookAttentionReason?, stdinJSON: [String: Any]
    ) -> String? {
        guard runtime == .claude, let subagentID = stdinJSON["agent_id"] as? String, !subagentID.isEmpty else { return nil }
        switch event {
        case .postToolUse, .postToolUseFailure, .stop: return subagentID
        case .permissionRequest: return reason == nil ? nil : subagentID
        // Claude asks through PermissionRequest too when a question or plan reaches the user.
        // PreToolUse alone can be a teammate's plan, which the lead agent reviews instead.
        case .preToolUse, .sessionStart, .userPromptSubmit: return nil
        }
    }

    /// Pairs a PermissionRequest with the PostToolUse of the same call. Claude
    /// sends `tool_use_id` with PostToolUse but not with PermissionRequest, so
    /// the tool name and input identify the call. Approval can change the input:
    /// answers are added to a question's, so a question matches by name, and the
    /// user can edit a proposed diff, so an edit matches by file.
    /// https://code.claude.com/docs/en/hooks#permissionrequest-input
    public static func toolCallKey(stdinJSON: [String: Any]) -> String? {
        guard let toolName = stdinJSON["tool_name"] as? String
            ?? (stdinJSON["toolCall"] as? [String: Any])?["name"] as? String else { return nil }
        let isQuestion = AgentHookAttentionClassifier.reason(
            runtime: .claude, event: .preToolUse, stdinJSON: stdinJSON) != nil
        var input = isQuestion ? [:] : stdinJSON["tool_input"] as? [String: Any] ?? [:]
        if let target = approvalStableInput[toolName], let value = input[target] { input = [target: value] }
        guard let call = try? JSONSerialization.data(
            withJSONObject: ["tool_name": toolName, "tool_input": input], options: .sortedKeys) else { return nil }
        return SHA256.hash(data: call).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// What approval leaves alone. Claude runs calls that change files one at a
    /// time, so two open prompts of one subagent do not share a key.
    /// https://code.claude.com/docs/en/agent-sdk/agent-loop#parallel-tool-execution
    private static let approvalStableInput = [
        "Bash": "command", "Edit": "file_path", "Write": "file_path", "NotebookEdit": "notebook_path",
    ]

    /// A top-level Claude Stop can end the main thread's turn while Agent-tool
    /// subagents keep working in the background. Claude lists in-flight work
    /// in `background_tasks`; only `subagent` entries count, because shells
    /// and monitors can outlive the work indefinitely (a dev server).
    /// https://code.claude.com/docs/en/hooks#stop-input
    public static func hasRunningSubagent(stdinJSON: [String: Any]) -> Bool {
        hasBackgroundTask(ofType: ["subagent"], stdinJSON: stdinJSON)
    }

    /// Whether a prompt raised under this session can still be open after its
    /// Stop (AGENT-3.61). In-process teammates and workflow agents also prompt
    /// under the parent's session, though only subagents keep a pane busy.
    /// Nil means Claude could not read the task registry. Only an explicit
    /// false is evidence that no child still owns an open prompt.
    public static func hasAgentInFlight(stdinJSON: [String: Any]) -> Bool? {
        if hasBackgroundTask(ofType: ["subagent", "teammate", "workflow"], stdinJSON: stdinJSON) { return true }
        guard let tasks = stdinJSON["background_tasks"] as? [[String: Any]],
              tasks.allSatisfy({ $0["type"] is String }) else { return nil }
        return false
    }

    private static func hasBackgroundTask(ofType types: Set<String>, stdinJSON: [String: Any]) -> Bool {
        (stdinJSON["background_tasks"] as? [Any] ?? [])
            .contains { (($0 as? [String: Any])?["type"] as? String).map(types.contains) == true }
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
