public enum PaneSendPromptGuard {
    /// Set by a caller that checked the agent's question after reading the prompts. Reading
    /// them again suspends the main actor, and the question can change before the text is typed.
    @TaskLocal public static var promptsAreRead = false

    private static let problem = "Could not check whether the agent in this pane is waiting for an answer"

    /// The response when the agent's provider could not be asked for its prompts.
    public static let unreadProvider = ResponseMessage.error(
        "Codex did not respond, so Graftty could not check whether it is waiting for an answer. Nothing was typed. Try again.")

    /// The response when the waiting agent events could not be applied.
    public static func drainFailure(in handoff: AttentionFileHandoff) async -> ResponseMessage {
        await OffMainIO.run { () -> ResponseMessage in
            guard handoff.hasUsableFolder else {
                return .error("\(problem), because Graftty cannot use the folder \(handoff.rootDirectory.path). Make it a folder that only you can open, then try again.")
            }
            guard let file = handoff.unreadableEventFile() else { return .error("\(problem). Try again.") }
            return .error("\(problem), because Graftty cannot read \(file.path). Make that file readable or remove it, then try again.")
        }
    }

    /// The response to return instead of typing, or nil when the pane may receive text.
    public static func refusal(in worktree: WorktreeEntry, pane: PaneSlotID) -> ResponseMessage? {
        guard worktree.promptOwnsInput(in: pane) else { return nil }
        return .error("The agent in this pane is waiting for an answer. Answer it in Graftty.")
    }
}
