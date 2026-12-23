import Foundation

/// One of the eight event types the team-event routing matrix governs.
/// Maps wire-format `ChannelServerMessage.event(...)` payloads to matrix rows.
public enum RoutableEvent: String, CaseIterable, Sendable, Equatable {
    case prStateChanged
    case prMerged
    case ciConclusionChanged
    case mergabilityChanged
    case autoTrackFailed
    case worktreeAskPending
    case worktreeBlockerChanged
    case agentLifecycle

    /// Failable initializer: returns nil for events outside the matrix
    /// (e.g. `team_message`, `team_member_joined`). Distinguishes
    /// `pr_state_changed` with `attrs.to == "merged"` as the merged row.
    public init?(channelEventType type: String, attrs: [String: String]) {
        switch type {
        case TeamChannelEvents.WireType.prStateChanged:
            if attrs["to"] == "merged" {
                self = .prMerged
            } else {
                self = .prStateChanged
            }
        case TeamChannelEvents.WireType.ciConclusionChanged:
            self = .ciConclusionChanged
        case TeamChannelEvents.WireType.mergeStateChanged:
            self = .mergabilityChanged
        case TeamChannelEvents.WireType.autoTrackFailed:
            self = .autoTrackFailed
        case TeamChannelEvents.WireType.worktreeAskPending:
            self = .worktreeAskPending
        case TeamChannelEvents.WireType.worktreeBlockerChanged:
            self = .worktreeBlockerChanged
        case TeamChannelEvents.WireType.agentLifecycle:
            self = .agentLifecycle
        default:
            return nil
        }
    }

    /// The matrix-row `RecipientSet` field this event uses.
    public func recipientSet(in prefs: TeamEventRoutingPreferences) -> RecipientSet {
        switch self {
        case .prStateChanged:         return prefs.prStateChanged
        case .prMerged:               return prefs.prMerged
        case .ciConclusionChanged:    return prefs.ciConclusionChanged
        case .mergabilityChanged:     return prefs.mergabilityChanged
        case .autoTrackFailed:        return prefs.autoTrackFailed
        case .worktreeAskPending:     return prefs.worktreeAskPending
        case .worktreeBlockerChanged: return prefs.worktreeBlockerChanged
        case .agentLifecycle:         return prefs.agentLifecycle
        }
    }

    /// Default delivery mode when `prefs.deliveryModes` has no explicit override.
    /// Existing PR/CI/merge rows default to `.wake`; opt-in lifecycle rows
    /// default to `.quiet` to avoid token-burning wake storms.
    public var defaultDeliveryMode: TeamInboxDeliveryMode {
        switch self {
        case .prStateChanged, .prMerged, .ciConclusionChanged, .mergabilityChanged:
            return .wake
        case .autoTrackFailed, .worktreeAskPending, .worktreeBlockerChanged, .agentLifecycle:
            return .quiet
        }
    }

    /// The resolved delivery mode for this event given user preferences.
    public func deliveryMode(in prefs: TeamEventRoutingPreferences) -> TeamInboxDeliveryMode {
        prefs.deliveryMode(for: self)
    }

    /// The wire-format `TeamChannelEvents.WireType` string for this routable
    /// event. `prStateChanged` and `prMerged` collapse to the same wire type
    /// (`pr_state_changed`); the matrix distinguishes them via `attrs.to`.
    public var wireType: String {
        switch self {
        case .prStateChanged, .prMerged:
            return TeamChannelEvents.WireType.prStateChanged
        case .ciConclusionChanged:
            return TeamChannelEvents.WireType.ciConclusionChanged
        case .mergabilityChanged:
            return TeamChannelEvents.WireType.mergeStateChanged
        case .autoTrackFailed:
            return TeamChannelEvents.WireType.autoTrackFailed
        case .worktreeAskPending:
            return TeamChannelEvents.WireType.worktreeAskPending
        case .worktreeBlockerChanged:
            return TeamChannelEvents.WireType.worktreeBlockerChanged
        case .agentLifecycle:
            return TeamChannelEvents.WireType.agentLifecycle
        }
    }

    /// Default English body text for a routable event given its `attrs` map.
    public func defaultBody(attrs: [String: String]) -> String {
        let prNum = attrs["pr_number"] ?? "?"
        let from = attrs["from"] ?? "?"
        let to = attrs["to"] ?? "?"
        switch self {
        case .prStateChanged, .prMerged:
            return "PR #\(prNum) state changed: \(from) → \(to)"
        case .ciConclusionChanged:
            if from == to, let head = attrs["head_sha"] {
                return "CI on PR #\(prNum) at \(head.prefix(8)): \(to)"
            }
            return "CI on PR #\(prNum): \(from) → \(to)"
        case .mergabilityChanged:
            return "PR #\(prNum) mergeability: \(from) → \(to)"
        case .autoTrackFailed:
            let mode = attrs["mode"] ?? "sync"
            let worktree = attrs["worktree"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let worktreeName = attrs["worktree_name"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let branch = attrs["branch"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let target: String
            if !branch.isEmpty && !worktree.isEmpty {
                target = "\(branch) (\(worktree))"
            } else if !worktreeName.isEmpty && !worktree.isEmpty {
                target = "\(worktreeName) (\(worktree))"
            } else if !worktree.isEmpty {
                target = worktree
            } else if !worktreeName.isEmpty {
                target = worktreeName
            } else if !branch.isEmpty {
                target = branch
            } else {
                target = "?"
            }
            let detail = TeamChannelEvents.boundedDiagnosticSummary(attrs["detail"] ?? "")
            return detail.isEmpty
                ? "Auto-track \(mode) failed on \(target)"
                : "Auto-track \(mode) failed on \(target): \(detail)"
        case .worktreeAskPending:
            let worktree = attrs["worktree_name"] ?? attrs["branch"] ?? attrs["worktree"] ?? "?"
            let agent = attrs["agent"] ?? "Agent"
            let question = attrs["question"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return question.isEmpty
                ? "\(agent) in \(worktree) has an unanswered ask"
                : "\(agent) in \(worktree) has an unanswered ask: \(question)"
        case .worktreeBlockerChanged:
            let worktree = attrs["worktree_name"] ?? attrs["branch"] ?? attrs["worktree"] ?? "?"
            let transition = attrs["transition"] ?? "changed"
            let reason = attrs["reason"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let detail = attrs["detail"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let summary = [reason, detail].filter { !$0.isEmpty }.joined(separator: " — ")
            return summary.isEmpty
                ? "Worktree \(worktree) blocker \(transition)"
                : "Worktree \(worktree) blocker \(transition): \(summary)"
        case .agentLifecycle:
            let agent = attrs["agent_name"] ?? attrs["agent_id"] ?? "Agent"
            let worktree = attrs["worktree_name"] ?? attrs["branch"] ?? attrs["worktree"] ?? "?"
            let status = attrs["status"] ?? "changed"
            let detail = attrs["detail"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return detail.isEmpty
                ? "Agent \(agent) in \(worktree) \(status)"
                : "Agent \(agent) in \(worktree) \(status): \(detail)"
        }
    }
}
