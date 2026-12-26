import Foundation
import GrafttyProtocol

/// Provider prompt hooks also fire for Graftty's generated turns.
public enum WorktreeUserPrompt {
    public static func text(from payload: [String: Any], runtime: String? = nil) -> String? {
        guard let prompt = (payload["prompt"] as? String).map(ClaudePaste.unwrapped) else { return nil }
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        // Launch appends the agent's identity after the startup prompt.
        guard !trimmed.isEmpty, !trimmed.hasPrefix(WorktreeAgentLaunchCommand.bootstrapPrompt) else { return nil }
        guard !WorktreePromptContent.parts(in: prompt, runtime: runtime).isEmpty else { return nil }
        return prompt
    }
}
