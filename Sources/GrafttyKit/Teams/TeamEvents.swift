import Foundation
import GrafttyProtocol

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
    /// team events. Constants rather than an enum so the codebase
    /// can round-trip unknown types (e.g., a future event added by a
    /// downstream tool).
    public enum WireType {
        public static let prStateChanged         = "pr_state_changed"
        public static let ciConclusionChanged    = "ci_conclusion_changed"
        public static let mergeStateChanged      = "merge_state_changed"
        public static let autoTrackFailed        = "auto_track_failed"
        public static let worktreeAskPending     = "worktree_ask_pending"
        public static let worktreeBlockerChanged = "worktree_blocker_changed"
        public static let agentLifecycle         = "agent_lifecycle"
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

    // MARK: - auto_track_handoff (GIT-6.11, GIT-6.15)

    /// Reports a failed automatic merge or pull to the affected agent. The
    /// stash stack is shared by every worktree, so the instructions name the
    /// entry by commit ID and never use `git stash pop`.
    public static func autoTrackHandoff(_ handoff: GitAutoTracking.Handoff) -> ChannelServerMessage {
        if handoff.isMerge {
            return .event(
                type: EventType.autoTrackHandoff,
                attrs: ["worktree": handoff.path, "branch": handoff.branch],
                body: """
                Auto-Track Default Branch could not merge \(handoff.branch) into this worktree. \
                Run `git status` and verify which merge, if any, is in progress. \
                If this merge has conflicts, resolve each one while preserving both sides' intended changes. \
                If Git refused the merge, preserve local work and address the reported error before retrying.

                Git reported:
                \(handoff.detail)
                """
            )
        }

        let drop = "then drop only that entry: find its index with `git stash list --format='%H %gs'` and run `git stash drop stash@{<index>}`. Do not use `git stash pop`; the stash stack is shared with other worktrees."
        // The tree may hold only part of the entry, and an apply can succeed
        // without restoring the rest, so the agent checks before dropping.
        func compare(_ commit: String) -> String {
            "compare the working tree with `git stash show --include-untracked -p \(commit)` and restore anything missing"
        }
        let steps: String
        switch handoff.stash {
        case .unapplied(let commit):
            steps = "Your uncommitted changes are saved in stash commit \(commit). If the pull stopped mid-merge, finish or abort that merge first. Then run `git stash apply \(commit)`, resolve any conflicts, \(compare(commit)), \(drop)"
        case .conflicted(let commit):
            steps = "Your uncommitted changes from stash commit \(commit) did not reapply cleanly, so that entry still holds them. Resolve any conflict markers, \(compare(commit)), \(drop)"
        case nil:
            steps = "Resolve what Git reported below. If it left a merge in progress, finish or abort it. Otherwise, verify that the pull is still needed before retrying on `\(handoff.branch)`."
        }
        var attrs = ["worktree": handoff.path, "branch": handoff.branch]
        if let commit = handoff.stashCommit { attrs["stash"] = commit }
        return .event(
            type: EventType.autoTrackHandoff,
            attrs: attrs,
            body: """
            Auto-Track Remote could not finish pulling origin/\(handoff.branch) into this checkout. \
            Run `git status` and confirm that `\(handoff.branch)` is checked out before taking any recovery steps. \
            Stop if the branch differs or an unrelated Git operation is in progress. \(steps)

            Git reported:
            \(handoff.detail)
            """
        )
    }

    // MARK: - Opt-in lifecycle events (TEAM-1.15)

    /// Collapses raw multi-line Git output into a sanitized single-line
    /// diagnostic summary bounded to `maxBytes` UTF-8 bytes so broadcast
    /// lifecycle notifications never fan unbounded raw Git output to every
    /// team recipient.
    public static func boundedDiagnosticSummary(_ raw: String, maxBytes: Int = 200) -> String {
        guard maxBytes > 0, !raw.isEmpty else { return "" }
        var cleaned = String.UnicodeScalarView()
        cleaned.reserveCapacity(min(raw.unicodeScalars.count, maxBytes))
        var iterator = raw.unicodeScalars.makeIterator()
        var lastWasSpace = true
        while let scalar = iterator.next() {
            if scalar.value == 0x1B {
                // Skip ANSI CSI escape sequences (ESC [ ... final byte 0x40...0x7E).
                if let next = iterator.next() {
                    if next.value == 0x5B {
                        while let csi = iterator.next() {
                            if (0x40...0x7E).contains(csi.value) { break }
                        }
                    }
                }
                continue
            }
            if scalar == "\n" || scalar == "\r" || scalar == "\t" || scalar == " " {
                if !lastWasSpace {
                    cleaned.append(" ")
                    lastWasSpace = true
                }
                continue
            }
            if scalar.value < 0x20 || scalar.value == 0x7F {
                continue
            }
            cleaned.append(scalar)
            lastWasSpace = false
        }
        var summary = String(cleaned)
        while summary.hasSuffix(" ") { summary.removeLast() }
        guard summary.utf8.count > maxBytes else { return summary }
        let ellipsis = "…"
        let ellipsisBytes = ellipsis.utf8.count
        guard maxBytes > ellipsisBytes else {
            return AgentTextPreview.prefix(summary, bytes: maxBytes)
        }
        var prefix = AgentTextPreview.prefix(summary, bytes: maxBytes - ellipsisBytes)
        while prefix.hasSuffix(" ") { prefix.removeLast() }
        return prefix + ellipsis
    }

    public static func autoTrackFailed(
        _ handoff: GitAutoTracking.Handoff,
        worktreeBranch: String? = nil,
        worktreeName: String? = nil
    ) -> ChannelServerMessage {
        let mode = handoff.isMerge ? "merge" : "pull"
        // For merge handoffs, `handoff.branch` names the upstream default
        // branch being merged in — never substitute it for the affected
        // worktree's branch.
        let affectedBranch = worktreeBranch.flatMap { $0.isEmpty ? nil : $0 }
            ?? (handoff.isMerge ? nil : handoff.branch)
        let affectedName = worktreeName.flatMap { $0.isEmpty ? nil : $0 }
            ?? affectedBranch.map(WorktreeNameSanitizer.sanitize)
            ?? URL(fileURLWithPath: handoff.path).lastPathComponent
        let boundedDetail = boundedDiagnosticSummary(handoff.detail)
        var attrs: [String: String] = [
            "worktree": handoff.path,
            "worktree_name": affectedName,
            "upstream_branch": handoff.branch,
            "mode": mode,
            "detail": boundedDetail,
        ]
        if let affectedBranch { attrs["branch"] = affectedBranch }
        if let commit = handoff.stashCommit { attrs["stash"] = commit }
        return .event(
            type: WireType.autoTrackFailed,
            attrs: attrs,
            body: RoutableEvent.autoTrackFailed.defaultBody(attrs: attrs)
        )
    }

    public static func worktreeAskPending(
        worktree: String,
        worktreeName: String,
        branch: String,
        agent: String,
        question: String,
        elapsedSeconds: Int
    ) -> ChannelServerMessage {
        let attrs: [String: String] = [
            "worktree": worktree,
            "worktree_name": worktreeName,
            "branch": branch,
            "agent": agent,
            "question": question,
            "elapsed_seconds": String(elapsedSeconds),
        ]
        return .event(
            type: WireType.worktreeAskPending,
            attrs: attrs,
            body: RoutableEvent.worktreeAskPending.defaultBody(attrs: attrs)
        )
    }

    public static func worktreeBlockerChanged(
        worktree: String,
        worktreeName: String,
        branch: String,
        transition: WorktreeBlockerTransition,
        blockerID: UUID?,
        reason: String?,
        detail: String? = nil
    ) -> ChannelServerMessage {
        var attrs: [String: String] = [
            "worktree": worktree,
            "worktree_name": worktreeName,
            "branch": branch,
            "transition": transition.rawValue,
        ]
        if let blockerID { attrs["blocker_id"] = blockerID.uuidString }
        if let reason, !reason.isEmpty { attrs["reason"] = reason }
        if let detail, !detail.isEmpty { attrs["detail"] = detail }
        return .event(
            type: WireType.worktreeBlockerChanged,
            attrs: attrs,
            body: RoutableEvent.worktreeBlockerChanged.defaultBody(attrs: attrs)
        )
    }

    public static func agentLifecycle(
        worktree: String,
        worktreeName: String,
        branch: String,
        agentID: String,
        agentName: String,
        provider: TeamHookRuntime,
        transition: AgentLifecycleTransition,
        detail: String? = nil
    ) -> ChannelServerMessage {
        var attrs: [String: String] = [
            "worktree": worktree,
            "worktree_name": worktreeName,
            "branch": branch,
            "agent_id": agentID,
            "agent_name": agentName,
            "agent_provider": provider.rawValue,
            "status": transition.rawValue,
        ]
        if let detail, !detail.isEmpty { attrs["detail"] = detail }
        return .event(
            type: WireType.agentLifecycle,
            attrs: attrs,
            body: RoutableEvent.agentLifecycle.defaultBody(attrs: attrs)
        )
    }
}

public enum WorktreeBlockerTransition: String, Codable, Sendable, Equatable {
    case blocked
    case unblocked
    case checkFailed = "check_failed"
}

public enum AgentLifecycleTransition: String, Codable, Sendable, Equatable {
    case completed
    case exited
    case failed
    case closed

    /// Maps a persisted `ManagedAgent` status change to a routable lifecycle
    /// transition, ignoring routine `starting`/`running`/`waiting`/`closing`
    /// updates and `closeFailed` reversions back from `.closing`.
    public static func classify(previous: ManagedAgent, current: ManagedAgent) -> AgentLifecycleTransition? {
        guard previous.status != current.status else { return nil }
        switch current.status {
        case .awaitingCleanup:
            return previous.status == .closing ? nil : .completed
        case .interrupted:
            return previous.status == .closing ? nil : .exited
        case .failed:
            return previous.status == .closing ? nil : .failed
        case .closed:
            return .closed
        case .starting, .running, .waiting, .closing:
            return nil
        }
    }
}
