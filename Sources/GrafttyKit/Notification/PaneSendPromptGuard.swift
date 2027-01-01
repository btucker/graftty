public enum PaneSendPromptGuard {
    /// The response to return instead of typing, or nil when the pane may receive text.
    public static func refusal(in worktree: WorktreeEntry, pane: PaneSlotID) -> ResponseMessage? {
        guard worktree.promptOwnsInput(in: pane) else { return nil }
        return .error("The agent in this pane is waiting for an answer. Answer it in Graftty.")
    }
}
