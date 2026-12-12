import Foundation

/// Wire-shape envelope for events written to the team inbox. Kept around
/// after the channel-router teardown because the inbox dispatcher and
/// per-recipient renderer still need to round-trip `(type, attrs, body)`
/// payloads through JSON.
public enum ChannelServerMessage: Codable, Equatable, Sendable {
    case event(type: String, attrs: [String: String], body: String)

    private enum CodingKeys: String, CodingKey {
        case type, attrs, body
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .event(type, attrs, body):
            try c.encode(type, forKey: .type)
            try c.encode(attrs, forKey: .attrs)
            try c.encode(body, forKey: .body)
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        let attrs = try c.decodeIfPresent([String: String].self, forKey: .attrs) ?? [:]
        let body = try c.decode(String.self, forKey: .body)
        self = .event(type: type, attrs: attrs, body: body)
    }
}

/// Builders for the `team_*` event types described in TEAM-5.* of SPECS.md.
///
/// These are thin constructors over `ChannelServerMessage.event(...)` so callers don't
/// duplicate the `type` string and attribute-key conventions.
public enum TeamChannelEvents {

    /// Wire-format type names for the `team_*` events (TEAM-5.*).
    public enum EventType {
        public static let message       = "team_message"
        public static let memberJoined  = "team_member_joined"
        public static let memberLeft    = "team_member_left"
        public static let autoTrackHandoff = "auto_track_handoff"
    }

    /// Wire-format event-type strings used in inbox `kind` fields and as
    /// `ChannelServerMessage.event(type:)` discriminators for the routable
    /// PR/CI/merge events. Constants rather than an enum so the codebase
    /// can round-trip unknown types (e.g., a future event added by a
    /// downstream tool).
    public enum WireType {
        public static let prStateChanged       = "pr_state_changed"
        public static let ciConclusionChanged  = "ci_conclusion_changed"
        public static let mergeStateChanged    = "merge_state_changed"
    }

    // MARK: - team_message (TEAM-5.1)

    public static func teamMessage(
        team: String,
        from sender: String,
        text: String
    ) -> ChannelServerMessage {
        .event(
            type: EventType.message,
            attrs: ["team": team, "from": sender],
            body: text
        )
    }

    // MARK: - team_member_joined (TEAM-5.2)

    public static func memberJoined(
        team: String,
        member: String,
        branch: String,
        worktree: String
    ) -> ChannelServerMessage {
        .event(
            type: EventType.memberJoined,
            attrs: [
                "team": team,
                "member": member,
                "branch": branch,
                "worktree": worktree,
            ],
            body: "Worktree \"\(member)\" joined."
        )
    }

    // MARK: - team_member_left (TEAM-5.3)

    public enum LeaveReason: String, Sendable, Equatable {
        case removed
        case exited
    }

    public static func memberLeft(
        team: String,
        member: String,
        reason: LeaveReason
    ) -> ChannelServerMessage {
        .event(
            type: EventType.memberLeft,
            attrs: [
                "team": team,
                "member": member,
                "reason": reason.rawValue,
            ],
            body: "Worktree \"\(member)\" left (\(reason.rawValue))."
        )
    }

    // MARK: - auto_track_handoff (GIT-6.11)

    /// Tells the main checkout's agent how to finish an automatic pull, or a
    /// linked worktree's agent what an automatic merge left. The stash stack
    /// is shared by every worktree, so pull instructions name the entry by
    /// commit ID and never use `git stash pop`.
    public static func autoTrackHandoff(_ handoff: GitAutoTracking.PullHandoff) -> ChannelServerMessage {
        let branch = handoff.branch
        let check = "Before you push, run `git diff --stat \(branch)` and confirm every difference is this branch's own work."
        switch handoff.kind {
        case .pull:
            break
        case .mergeConflict:
            return .event(
                type: EventType.autoTrackHandoff,
                attrs: ["worktree": handoff.path, "branch": branch],
                body: """
                Auto-Track Default Branch stopped merging \(branch) into this branch on a conflict and aborted the merge, so the branch is unchanged. \
                Merge \(branch) yourself and resolve each conflict so that both sides' changes survive; do not take one side wholesale. \(check)

                Git reported:
                \(handoff.detail)
                """
            )
        case .mergeDrift(let files):
            return .event(
                type: EventType.autoTrackHandoff,
                attrs: ["worktree": handoff.path, "branch": branch],
                body: """
                Auto-Track Default Branch merged \(branch) into this branch, but the branch still differs from \(branch) in \(files.count) \(files.count == 1 ? "file" : "files") that no commit of its own changed. \
                An earlier merge probably kept this branch's old side of them, so pushing would revert that work on \(branch). \
                Unless a difference is intended, restore each file with `git checkout \(branch) -- <file>` and commit. \(check)

                Files:
                \(handoff.detail)
                """
            )
        }
        let drop = "then drop only that entry: find its index with `git stash list --format='%H %gs'` and run `git stash drop stash@{<index>}`. Do not use `git stash pop`; the stash stack is shared with other worktrees."
        let steps: String
        switch handoff.stash {
        case .unapplied(let commit):
            steps = "Your uncommitted changes are saved in stash commit \(commit). Finish or abort the merge in progress, run `git stash apply \(commit)`, resolve any conflicts, \(drop)"
        case .conflicted(let commit):
            // A failed apply may have restored only part of the entry, so the
            // agent checks it before dropping.
            steps = "Your uncommitted changes from stash commit \(commit) did not reapply cleanly, so that entry still holds them. Resolve any conflict markers, compare the working tree with `git stash show --include-untracked -p \(commit)` and restore anything missing, \(drop)"
        case nil:
            steps = "Resolve what Git reported below. If it left a merge in progress, finish or abort it; otherwise pull again with `git pull --no-rebase origin \(handoff.branch)`."
        }
        var attrs = ["worktree": handoff.path, "branch": handoff.branch]
        if let commit = handoff.stashCommit { attrs["stash"] = commit }
        return .event(
            type: EventType.autoTrackHandoff,
            attrs: attrs,
            body: """
            Auto-Track Remote could not finish pulling origin/\(handoff.branch) into this checkout. \(steps)

            Git reported:
            \(handoff.detail)
            """
        )
    }
}
