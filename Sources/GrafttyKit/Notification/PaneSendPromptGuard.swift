public enum PaneSendPromptGuard {
    /// The response when the waiting agent events could not be applied.
    public static func drainFailure(in handoff: AttentionFileHandoff) -> ResponseMessage {
        let problem = "Could not check whether the agent in this pane is waiting for an answer"
        guard let file = handoff.unreadableEventFile() else { return .error("\(problem). Try again.") }
        return .error("\(problem), because Graftty cannot read \(file.path). Make that file readable or remove it, then try again.")
    }

    /// The response to return instead of typing, or nil when the pane may receive text.
    public static func refusal(in worktree: WorktreeEntry, pane: PaneSlotID) -> ResponseMessage? {
        guard worktree.promptOwnsInput(in: pane) else { return nil }
        return .error("The agent in this pane is waiting for an answer. Answer it in Graftty.")
    }
}
