import CoreGraphics
import Foundation
import GrafttyProtocol

/// One milestone in an agent card's stepper (LAYOUT-2.300).
public struct AgentMilestone: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// A milestone with recorded line additions or deletions.
        case code
        /// An explicit milestone, decision, or turn with no code diff.
        case research
        /// A fallback milestone synthesized from the user's prompt.
        case prompt
        /// A pull request landmark (opened, pushed, merged, or closed).
        case forge(failed: Bool, pending: Bool)
        /// The agent's active in-progress step while working.
        case liveWorking
        /// The agent's active step while waiting on user input.
        case liveAsking
        /// A calm completed live summary while the agent is idle between turns.
        case idleComplete
    }

    public let id: String
    public let kind: Kind
    public let title: String
    public let detail: String?
    public let timestamp: Double?
    public let insertions: Int?
    public let deletions: Int?
    public let filesChanged: Int?
    public let forgeLabel: String?
    /// Direct scrollback anchor when synthesized from a timeline message.
    public let eventID: String?
    /// True when the diff counts represent live uncommitted working-tree changes.
    public let isLiveDiff: Bool

    public init(id: String, kind: Kind, title: String, detail: String? = nil, timestamp: Double? = nil,
                insertions: Int? = nil, deletions: Int? = nil, filesChanged: Int? = nil,
                forgeLabel: String? = nil, eventID: String? = nil, isLiveDiff: Bool = false) {
        self.id = id; self.kind = kind; self.title = title; self.detail = detail
        self.timestamp = timestamp; self.insertions = insertions; self.deletions = deletions
        self.filesChanged = filesChanged; self.forgeLabel = forgeLabel; self.eventID = eventID
        self.isLiveDiff = isLiveDiff
    }

    public var totalChurn: Int { max(0, insertions ?? 0) + max(0, deletions ?? 0) }
    public var hasDiff: Bool { totalChurn > 0 }
}

/// Logarithmic scaling for a milestone's proportional green/red diff meter (LAYOUT-2.300).
public enum AgentMilestoneDiffBar {
    public static func fractions(insertions: Int, deletions: Int, maxChurn: Int) -> (fill: CGFloat, greenRatio: CGFloat)? {
        let ins = max(0, insertions)
        let del = max(0, deletions)
        let total = ins + del
        guard total > 0 else { return nil }
        let ceiling = max(Double(total), Double(max(maxChurn, 10)))
        let raw = log1p(Double(total)) / log1p(ceiling)
        let fill = CGFloat(min(1.0, max(0.14, raw)))
        let greenRatio = CGFloat(Double(ins) / Double(total))
        return (fill, greenRatio)
    }

    public static func formatted(insertions: Int, deletions: Int) -> String? {
        let ins = max(0, insertions), del = max(0, deletions)
        guard ins > 0 || del > 0 else { return nil }
        return "+\(compact(ins)) -\(compact(del))"
    }

    public static func compact(_ count: Int) -> String {
        guard count >= 1_000 else { return "\(count)" }
        let tenths = (Double(count) / 100.0).rounded() / 10.0
        return tenths.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(tenths))k" : "\(tenths)k"
    }
}

/// Windows a card's milestones to the newest three unless expanded inline (LAYOUT-2.300).
public enum AgentMilestoneWindow {
    public static let defaultVisibleCount = 3

    public static func visible(_ milestones: [AgentMilestone], expanded: Bool) -> (hidden: Int, shown: [AgentMilestone]) {
        guard !expanded, milestones.count > defaultVisibleCount else { return (0, milestones) }
        return (milestones.count - defaultVisibleCount, Array(milestones.suffix(defaultVisibleCount)))
    }
}

/// @spec LAYOUT-2.300
/// While an active agent is shown as a card in the sidebar, the application shall build a chronological milestone stepper of up to three visible steps with an inline count for earlier milestones, encode code-change magnitude logarithmically on milestones with line diffs, weave pull request landmarks without duplicating nearby checkpoints, fall back to prompt and response gists when no explicit milestones exist, and append the agent's live working, asking, or idle state.
public enum AgentMilestoneBuilder {
    /// A forge push within this window of a checkpoint enriches that checkpoint instead of duplicating it.
    static let forgeMergeWindow: TimeInterval = 90

    public static func build(
        agentID: String?,
        isPrimary: Bool,
        status: AgentTileStatus,
        nowSummary: String?,
        nowUpdatedAt: Double? = nil,
        briefCompleted: String? = nil,
        agentMilestones: [WorktreeBrief.Checkpoint] = [],
        briefHistory: [WorktreeBrief.Checkpoint] = [],
        forge: [ForgeEvent] = [],
        timeline: WorktreeTimeline? = nil,
        uncommittedChurn: WorktreeBrief.CodeChurn? = nil
    ) -> [AgentMilestone] {
        guard !status.isFinished else { return [] }

        // 1. Collect explicit checkpoints for this agent without duplicates.
        var checkpoints: [WorktreeBrief.Checkpoint] = agentMilestones
        if isPrimary {
            for cp in briefHistory where cp.agentID == nil || cp.agentID == agentID {
                let duplicate = checkpoints.contains {
                    $0.id == cp.id || ($0.title == cp.title && abs($0.timestamp - cp.timestamp) < 2)
                }
                if !duplicate, !cp.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    checkpoints.append(cp)
                }
            }
        }
        checkpoints.sort { $0.timestamp < $1.timestamp }

        var steps: [AgentMilestone] = checkpoints.map { cp in
            let ins = cp.insertions
            let del = cp.deletions
            let hasDiff = (ins ?? 0) + (del ?? 0) > 0
            return AgentMilestone(
                id: "cp:\(cp.id.uuidString)",
                kind: hasDiff ? .code : .research,
                title: cp.title,
                detail: cp.completed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : cp.completed,
                timestamp: cp.timestamp,
                insertions: ins,
                deletions: del,
                filesChanged: cp.filesChanged
            )
        }

        // 2. Weave pull request landmarks onto the primary/implementing agent's arc.
        if isPrimary, !forge.isEmpty {
            for event in forge {
                let badge = forgeShortLabel(event)
                if let matchIndex = steps.indices.min(by: {
                    abs((steps[$0].timestamp ?? -.infinity) - event.timestamp) < abs((steps[$1].timestamp ?? -.infinity) - event.timestamp)
                }), let ts = steps[matchIndex].timestamp, abs(ts - event.timestamp) <= forgeMergeWindow {
                    let existing = steps[matchIndex]
                    // The newest event decides: a later passing push clears an earlier failure.
                    let settled: AgentMilestone.Kind = existing.hasDiff ? .code : .research
                    let kind: AgentMilestone.Kind = event.checksFailed
                        ? .forge(failed: true, pending: false)
                        : (event.checks == "pending" ? .forge(failed: false, pending: true) : settled)
                    let mergedDetail = [existing.detail, ConversationMapPreview.forgeHeading(event)].compactMap { $0 }.joined(separator: "\n")
                    steps[matchIndex] = AgentMilestone(
                        id: existing.id, kind: kind, title: existing.title,
                        detail: mergedDetail.isEmpty ? nil : mergedDetail,
                        timestamp: existing.timestamp, insertions: existing.insertions,
                        deletions: existing.deletions, filesChanged: existing.filesChanged,
                        forgeLabel: badge, eventID: existing.eventID
                    )
                } else {
                    steps.append(AgentMilestone(
                        id: "forge:\(event.id.uuidString)",
                        kind: .forge(failed: event.checksFailed, pending: event.checks == "pending"),
                        title: ConversationMapPreview.forgeHeading(event),
                        detail: event.title.isEmpty ? nil : event.title,
                        timestamp: event.timestamp,
                        forgeLabel: badge
                    ))
                }
            }
        }

        // 3. Fallback when the primary agent has fewer than 2 explicit milestones yet. The
        // timeline is the worktree's conversation, so it never stands in for another agent's.
        if steps.count < 2, let timeline, isPrimary {
            let existingTimestamps = steps.compactMap(\.timestamp)
            let fallbackEvents = timeline.events.filter { event in
                guard event.kind == .user || event.kind == .agentResponse else { return false }
                let text = event.completed.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return false }
                if let ts = event.timestamp, existingTimestamps.contains(where: { abs($0 - ts) < 5 }) { return false }
                return true
            }.suffix(2)
            for event in fallbackEvents {
                let isUser = event.kind == .user
                let snippet = isUser
                    ? "You: \(PeerMessageGist.immediate(event.completed).text)"
                    : PeerMessageGist.immediate(event.completed).text
                steps.append(AgentMilestone(
                    id: "tl:\(event.id)",
                    kind: isUser ? .prompt : .research,
                    title: snippet,
                    detail: event.completed,
                    timestamp: event.timestamp,
                    eventID: event.id
                ))
            }
        }

        steps.sort { ($0.timestamp ?? 0) < ($1.timestamp ?? 0) }

        // 4. Append the live bottom step for working, asking, or idle agents.
        let liveText = trimmed(nowSummary) ?? (isPrimary ? trimmed(briefCompleted) : nil)
        let isEditingAgent = isPrimary || steps.contains { $0.hasDiff }
        let liveChurn = isEditingAgent ? uncommittedChurn : nil

        switch status.dot {
        case .asking:
            let askText = liveText ?? trimmed(status.caption) ?? "Waiting for your answer"
            if let last = steps.last, last.title == askText {
                // The card must still read as asking when its last milestone already says so.
                steps[steps.count - 1] = AgentMilestone(
                    id: last.id, kind: .liveAsking, title: last.title, detail: last.detail,
                    timestamp: nowUpdatedAt ?? last.timestamp, forgeLabel: last.forgeLabel, eventID: last.eventID)
            } else {
                steps.append(AgentMilestone(
                    id: "live:asking", kind: .liveAsking, title: askText,
                    detail: trimmed(status.caption) != askText ? trimmed(status.caption) : nil,
                    timestamp: nowUpdatedAt
                ))
            }
        case .working:
            let workingText = liveText ?? "Working…"
            if let last = steps.last, last.title == workingText {
                steps[steps.count - 1] = AgentMilestone(
                    id: last.id, kind: .liveWorking, title: last.title, detail: last.detail,
                    timestamp: nowUpdatedAt ?? last.timestamp,
                    insertions: liveChurn?.insertions ?? last.insertions,
                    deletions: liveChurn?.deletions ?? last.deletions,
                    filesChanged: liveChurn?.filesChanged ?? last.filesChanged,
                    forgeLabel: last.forgeLabel, eventID: last.eventID,
                    isLiveDiff: liveChurn != nil
                )
            } else {
                steps.append(AgentMilestone(
                    id: "live:working", kind: .liveWorking, title: workingText,
                    timestamp: nowUpdatedAt,
                    insertions: liveChurn?.insertions, deletions: liveChurn?.deletions,
                    filesChanged: liveChurn?.filesChanged, isLiveDiff: liveChurn != nil
                ))
            }
        case nil:
            if let liveText, steps.last?.title != liveText {
                steps.append(AgentMilestone(
                    id: "live:idle", kind: .idleComplete, title: liveText,
                    timestamp: nowUpdatedAt,
                    insertions: liveChurn?.insertions, deletions: liveChurn?.deletions,
                    filesChanged: liveChurn?.filesChanged, isLiveDiff: liveChurn != nil
                ))
            } else if let last = steps.last, last.kind == .code || last.kind == .research {
                steps[steps.count - 1] = AgentMilestone(
                    id: last.id, kind: .idleComplete, title: last.title, detail: last.detail,
                    timestamp: last.timestamp, insertions: last.insertions, deletions: last.deletions,
                    filesChanged: last.filesChanged, forgeLabel: last.forgeLabel, eventID: last.eventID
                )
            }
        }

        return steps
    }

    private static func trimmed(_ text: String?) -> String? {
        guard let value = text?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    static func forgeShortLabel(_ event: ForgeEvent) -> String {
        switch event.kind {
        case .opened: return "Opened #\(event.number)"
        case .pushed: return event.shortCommit.map { "↑ \($0)" } ?? "Pushed #\(event.number)"
        case .merged: return "Merged #\(event.number)"
        case .closed: return "Closed #\(event.number)"
        }
    }
}

/// Clean card identity that avoids noisy bootstrap terminal titles (LAYOUT-2.301).
public enum AgentCardIdentity {
    public static func providerDisplayName(_ provider: String?) -> String? {
        guard let raw = provider?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else { return nil }
        switch raw {
        case "claude": return "Claude"
        case "codex": return "Codex"
        case "antigravity": return "Antigravity"
        default: return raw.prefix(1).uppercased() + raw.dropFirst()
        }
    }

    static func isBootstrapOrGenericTitle(_ text: String, provider: String?) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("graftty agent") || lower.hasPrefix("this graftty agent")
            || lower == "terminal" || lower == "shell" { return true }
        if let provider = provider?.lowercased(), lower == provider { return true }
        // A shell's own title, such as "graftty — zsh" or "-bash", says nothing about an agent.
        // A title that only ends in a shell's name, such as "Fix scripts/bundle.sh", does.
        let shells = ["zsh", "bash", "fish", "sh"]
        if shells.contains(lower.hasPrefix("-") ? String(lower.dropFirst()) : lower) { return true }
        return shells.contains { shell in [" — ", " – ", " - "].contains { lower.hasSuffix($0 + shell) } }
    }

    static func isGeneratedAgentHandle(_ name: String, provider: String?) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.isEmpty { return true }
        if let provider = provider?.lowercased() {
            if lower == provider || lower.hasPrefix("\(provider)-") { return true }
        }
        // "Agent 4" is the name an added agent starts with.
        if lower == "agent" { return true }
        if lower.hasPrefix("agent "), lower.dropFirst(6).allSatisfy(\.isNumber) { return true }
        return false
    }

    /// A terminal title without the status glyphs a provider leads it with, as Claude's does.
    static func cleanedTitle(_ title: String) -> String {
        String(title.drop { !$0.isLetter && !$0.isNumber }).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Produces a crisp Row 1 identity `(primary, secondary)` so cards never lead with
    /// middle-truncated bootstrap terminal titles like `"Graftty ag…ssion ready"`.
    public static func heading(title: String, agentName: String?, provider: String?, isPrimary: Bool) -> (primary: String, secondary: String?) {
        let providerLabel = providerDisplayName(provider)
        let given = agentName?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let given, !isGeneratedAgentHandle(given, provider: provider),
           !isBootstrapOrGenericTitle(given, provider: provider) {
            let sub = providerLabel.flatMap { $0.caseInsensitiveCompare(given) == .orderedSame ? nil : $0 }
            return (given, sub)
        }
        // An agent that was never named takes its terminal title once that says what it is doing.
        let cleanedTitle = Self.cleanedTitle(title)
        if !isBootstrapOrGenericTitle(cleanedTitle, provider: provider), cleanedTitle != given {
            let sub = providerLabel.flatMap { $0.caseInsensitiveCompare(cleanedTitle) == .orderedSame ? nil : $0 }
            return (cleanedTitle, sub)
        }
        if isPrimary {
            return ("Lead", providerLabel)
        }
        if let given, !given.isEmpty { return (given, providerLabel) }
        return (providerLabel ?? (cleanedTitle.isEmpty ? "Terminal" : cleanedTitle), nil)
    }
}

/// Resolves a clicked milestone to a scrollback anchor (LAYOUT-2.301).
public enum AgentMilestoneJump {
    public static func anchor(for milestone: AgentMilestone, map: ScrollbackMap?,
                              entries: [String: ScrollbackMapEntry]) -> ConversationMapBlock.Anchor? {
        guard let map, !map.marks.isEmpty else { return nil }
        if let eventID = milestone.eventID, map.row(for: eventID) != nil {
            return .init(eventID: eventID, offset: 0)
        }
        guard let timestamp = milestone.timestamp else { return nil }
        let timed = map.marks.compactMap { mark in
            entries[mark.eventID]?.timestamp.map { (mark: mark, timestamp: $0) }
        }.sorted { $0.timestamp < $1.timestamp }
        guard !timed.isEmpty else { return nil }
        if let before = timed.last(where: { $0.timestamp <= timestamp }) {
            if let after = timed.first(where: { $0.timestamp > timestamp }), after.timestamp > before.timestamp {
                let fraction = (timestamp - before.timestamp) / (after.timestamp - before.timestamp)
                let offset = Int((Double(after.mark.row - before.mark.row) * fraction).rounded())
                return .init(eventID: before.mark.eventID, offset: offset)
            }
            return .init(eventID: before.mark.eventID, offset: 0)
        }
        return .init(eventID: timed[0].mark.eventID, offset: 0)
    }
}
