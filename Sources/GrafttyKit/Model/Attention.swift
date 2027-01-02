import Foundation
import GrafttyProtocol

// `AttentionSource` now lives in GrafttyProtocol so the PaneLayoutNode wire
// model can reference it too (the iPad/web surface needs the source to pick
// icon-vs-text). Provider progress (AGENT-3.4) clears only `.agentStop`
// attention owned by that same provider session.

public struct Attention: Codable, Sendable, Equatable {
    public private(set) var text: String
    public let timestamp: Date
    public let clearAfter: TimeInterval?
    public let source: AttentionSource
    public let providerSessionKey: String?
    /// Prompts still open behind this one, newest first. A pane shows one item,
    /// but a subagent's prompt stays open while others come and go (AGENT-3.61).
    private var covered: [Attention]?
    /// Display order only. The original timestamp identifies the request across devices.
    private(set) var displayedAt: Double?
    /// Identical concurrent calls have no distinct PermissionRequest IDs.
    var waitForBatch: Bool?

    struct PromptCall: Codable, Sendable, Equatable {
        var toolCall: String?
        var promptID: UUID?
        var reason: AgentHookAttentionReason?
        var text: String
        var askedAt: Date
        var waitForBatch: Bool?
    }
    /// The agent's own tool calls that wait for an answer, oldest first. Nil for one unknown call.
    private var promptCalls: [PromptCall]?
    /// Stands for the calls that Codex's app server reports without naming them.
    static let codexServerCall = "codex-app-server"

    private static let chatCallPrefix = "chat:"
    /// Stands for a request that a Claude in Chat made to its helper.
    static func chatCall(_ requestID: String) -> String { chatCallPrefix + requestID }

    static func isChatCall(_ toolCall: String?) -> Bool { toolCall?.hasPrefix(chatCallPrefix) == true }

    var chatCalls: [String] { openCalls.compactMap(\.toolCall).filter(Self.isChatCall) }
    var waitsOutsideChat: Bool { openCalls.contains { !Self.isChatCall($0.toolCall) } }

    func waits(forCall toolCall: String) -> Bool { openCalls.contains { $0.toolCall == toolCall } }

    private var openCalls: [PromptCall] {
        promptCalls ?? [PromptCall(toolCall: nil, text: text, askedAt: timestamp)]
    }

    public init(
        text: String,
        timestamp: Date,
        clearAfter: TimeInterval? = nil,
        source: AttentionSource = .userNotify,
        providerSessionKey: String? = nil,
        toolCall: String? = nil,
        promptID: UUID? = nil,
        reason: AgentHookAttentionReason? = nil
    ) {
        self.text = text
        self.timestamp = timestamp
        self.clearAfter = clearAfter
        self.source = source
        self.providerSessionKey = providerSessionKey
        if toolCall != nil {
            promptCalls = [PromptCall(toolCall: toolCall, promptID: promptID, reason: reason, text: text, askedAt: timestamp)]
        }
    }

    /// AGENT-3.61: an open prompt inside a Claude subagent.
    var isSubagentPrompt: Bool {
        source == .agentStop && providerSessionKey.map(AgentHookAttentionIdentity.isSubagentKey) == true
    }

    /// This item and every prompt open behind it, each on its own.
    public var openItems: [Attention] {
        var front = self
        front.covered = nil
        return [front] + (covered ?? [])
    }

    /// Whether an agent's prompt owns the pane's input, even behind a notification.
    public var awaitsAnswer: Bool { source == .agentStop || covered?.isEmpty == false }

    /// A snapshot may skip any number of intermediate fronts. Each reveal
    /// must sort after the one it replaces, even when a hook removed it.
    func removing(where isRemoved: (Attention) -> Bool) -> Attention? {
        updatingItems { isRemoved($0) ? nil : $0 }
    }

    /// What is left of this session's prompts once `end` is over (AGENT-3.68).
    func ending(_ end: AgentPromptEnd, of isOwned: (Attention) -> Bool, at date: Date) -> Attention? {
        updatingItems { item in
            guard item.source == .agentStop, isOwned(item) else { return item }
            let calls = item.openCalls
            let remaining = calls.filter { call in
                guard call.askedAt <= date else { return true }
                switch end {
                case .processEnded: return false
                case .all: return Self.isChatCall(call.toolCall)
                case .toolCall(let toolCall): return call.toolCall != toolCall || call.waitForBatch == true
                }
            }
            guard remaining != calls else { return item }
            guard let latest = remaining.last else { return nil }
            var kept = item
            kept.promptCalls = remaining
            kept.text = latest.text
            return kept
        }
    }

    /// Puts the helper's name for a request in place of the hook's. Nil when no hook raised it.
    func naming(_ chatCall: String, reason: AgentHookAttentionReason, where isOwned: (Attention) -> Bool) -> Attention? {
        var items = openItems
        for index in items.indices where items[index].source == .agentStop && isOwned(items[index]) {
            var calls = items[index].openCalls
            guard let call = calls.lastIndex(where: { !Self.isChatCall($0.toolCall) && ($0.reason ?? reason) == reason }) else { continue }
            calls[call].toolCall = chatCall
            calls[call].waitForBatch = nil
            items[index].promptCalls = calls
            return Self.showing(items)
        }
        return nil
    }

    private func updatingItems(_ update: (Attention) -> Attention?) -> Attention? {
        let items = openItems.map(update)
        var remaining = items.compactMap { $0 }
        guard !remaining.isEmpty else { return nil }
        if items[0] == nil {
            remaining[0].displayedAt = (displayedAt ?? timestamp.timeIntervalSinceReferenceDate).nextUp
        }
        return Self.showing(remaining)
    }

    func dismissingShown() -> Attention? {
        removing { $0.providerSessionKey == providerSessionKey && $0.source == source }
    }

    /// A session that asks again has usually had its last request declined, which
    /// no hook reports. The item keeps its time, so it is not a new notification,
    /// and names the newer request (AGENT-3.7).
    /// A repeated hook for the same event is a replay. Distinct raises with
    /// the same tool input cannot be paired safely until PostToolBatch.
    func recordingOverlap(with request: Attention) -> Attention? {
        var items = openItems
        guard let index = items.firstIndex(where: {
            $0.source == .agentStop && $0.providerSessionKey == request.providerSessionKey
        }) else { return nil }
        if request.isSubagentPrompt, request.timestamp > items[index].timestamp {
            items[index].waitForBatch = true
        }
        if request.timestamp >= items[index].timestamp { items[index].text = request.text }
        if !request.isSubagentPrompt { items[index].addCalls(of: request) }
        return Self.showing(items)
    }

    private mutating func addCalls(of request: Attention) {
        var calls = openCalls
        for asked in request.openCalls {
            if let index = calls.firstIndex(where: {
                $0.toolCall == asked.toolCall || (asked.promptID != nil && $0.promptID == asked.promptID)
            }) {
                if Self.repeats(asked, calls[index]) { calls[index].waitForBatch = true }
                if asked.askedAt >= calls[index].askedAt {
                    calls[index].text = asked.text
                    calls[index].askedAt = asked.askedAt
                }
            } else {
                calls.append(asked)
            }
        }
        if promptCalls != nil || request.promptCalls != nil { promptCalls = calls }
    }

    /// Claude reports a question through two hooks, but a permission only through one.
    private static func repeats(_ asked: PromptCall, _ open: PromptCall) -> Bool {
        asked.waitForBatch == true || (asked.toolCall != nil && asked.reason == .permission
            && (asked.promptID == nil || asked.promptID != open.promptID))
    }

    func isSecondDelivery(_ request: Attention) -> Bool {
        let delivered = Set(openItems.flatMap(\.openCalls).compactMap(\.promptID))
        return request.openCalls.contains { $0.promptID.map(delivered.contains) == true }
    }

    /// A dismissed prompt is still open, so the same call asking again is a second one.
    mutating func waitForBatchIfRepeating(_ dismissed: Attention) {
        guard let dismissed = dismissed.openItems.first(where: { $0.providerSessionKey == providerSessionKey }) else { return }
        promptCalls = promptCalls?.map { call in
            var call = call
            if dismissed.openCalls.contains(where: { $0.toolCall == call.toolCall && Self.repeats(call, $0) }) {
                call.waitForBatch = true
            }
            return call
        }
    }

    /// Shows this item over `existing`, keeping the prompts it does not answer:
    /// all of them behind a notification (AGENT-3.62), otherwise any subagent's,
    /// and the parent's own when one of its subagents asks too.
    func covering(_ existing: Attention?) -> Attention {
        // The shell reports a finished command once the agent itself has exited,
        // so nobody can answer its prompts anymore.
        guard source != .commandFinished else { return self }
        if source == .agentStop, let existing, existing.timestamp > timestamp {
            // A queued hook can predate a notification or another request.
            var items = existing.openItems
            // One pane or worktree shows only the newest prompt of its top-level agents.
            if !isSubagentPrompt {
                let isTopLevelPrompt = { (item: Attention) in item.source == .agentStop && !item.isSubagentPrompt }
                if items.contains(where: { isTopLevelPrompt($0) && $0.timestamp > timestamp }) { return existing }
                items.removeAll(where: isTopLevelPrompt)
            }
            items.insert(self, at: items.firstIndex { $0.timestamp < timestamp } ?? items.endIndex)
            return Self.showing(items) ?? existing
        }
        let kept = existing?.openItems.filter { item in
            guard item.source == .agentStop else { return false }
            if source == .userNotify { return true }
            guard let owner = item.providerSessionKey, owner != providerSessionKey else { return false }
            return item.isSubagentPrompt || (isSubagentPrompt
                && providerSessionKey.map { AgentHookAttentionIdentity.isOwned($0, bySession: owner) } == true)
        }
        var front = self
        if let previous = existing?.displayedAt, previous >= timestamp.timeIntervalSinceReferenceDate {
            front.displayedAt = previous.nextUp
        }
        return Self.showing(front.openItems + (kept ?? [])) ?? self
    }

    private static func showing(_ items: [Attention]) -> Attention? {
        guard var front = items.first else { return nil }
        front.covered = items.count > 1 ? Array(items.dropFirst()) : nil
        return front
    }

    private enum CodingKeys: String, CodingKey {
        case text, timestamp, clearAfter, source, providerSessionKey, covered, displayedAt, waitForBatch, promptCalls
    }

    // Custom decode so a persisted payload from before `source` existed
    // still decodes (→ `.userNotify`, the conservative default that the
    // resume rule won't auto-clear). `encode(to:)` stays synthesized.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = try c.decode(String.self, forKey: .text)
        timestamp = try c.decode(Date.self, forKey: .timestamp)
        clearAfter = try c.decodeIfPresent(TimeInterval.self, forKey: .clearAfter)
        source = try c.decodeIfPresent(AttentionSource.self, forKey: .source) ?? .userNotify
        providerSessionKey = try c.decodeIfPresent(String.self, forKey: .providerSessionKey)
        displayedAt = try c.decodeIfPresent(Double.self, forKey: .displayedAt)
        waitForBatch = try c.decodeIfPresent(Bool.self, forKey: .waitForBatch)
        promptCalls = try c.decodeIfPresent([PromptCall].self, forKey: .promptCalls)
        covered = try c.decodeIfPresent([Attention].self, forKey: .covered)
    }

    /// Upper bound for attention text, in `Character` (grapheme cluster)
    /// count. The sidebar capsule is sized for short status pings;
    /// piping `git log` etc. into `graftty notify` blows up layout and
    /// state.json. Shared with `NotifyInputValidation.textMaxLength`
    /// via proxy so CLI + server can't drift.
    public static let textMaxLength = 200

    /// Whether `text` is acceptable as the body of an attention overlay.
    /// Two failure modes (mirroring CLI-side `NotifyInputValidation`):
    ///   - empty or whitespace-only (ATTN-1.7 / ATTN-2.6)
    ///   - longer than `textMaxLength` characters (ATTN-1.10 / STATE-2.10)
    /// Used by the server to refuse ill-formed notify messages that
    /// slip past the CLI front door (raw `nc -U`, web surface, custom
    /// scripts).
    public static func isValidText(_ text: String) -> Bool {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
        if text.count > textMaxLength { return false }
        // Match CLI's ATTN-1.12: reject Cc-category scalars so a raw
        // socket client (`nc -U`, web surface) can't ship ANSI escapes,
        // tabs, or bells the sidebar would render as garbled glyphs.
        if text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) { return false }
        // ATTN-1.14 / STATE-2.13: BIDI-override scalars are Cf, not Cc
        // — the control gate above misses them. Reject so raw clients
        // can't land a Trojan-Source ping past the front door.
        if BidiOverrides.containsAny(text) { return false }
        // ATTN-1.13: text made entirely of format (Cf) + whitespace
        // renders as invisible. Swift's trim strips ZWSP but not BOM,
        // so this backstop catches the rest.
        if text.unicodeScalars.allSatisfy({
            $0.properties.isWhitespace || $0.properties.generalCategory == .format
        }) { return false }
        return true
    }

    /// Upper bound for `clearAfter` on the server side. Mirrors
    /// `NotifyInputValidation.clearAfterMaxSeconds` (Int). Expressed as
    /// `TimeInterval` for ergonomics at the DispatchQueue site.
    public static let clearAfterMaxSeconds: TimeInterval = 86_400

    /// Normalizes a requested `clearAfter` to what the server actually
    /// schedules:
    /// - nil or ≤0 → nil (STATE-2.8: no auto-clear timer)
    /// - in (0, max] → pass through unchanged
    /// - > max → clamped to `clearAfterMaxSeconds` (STATE-2.9): a
    ///   runaway value from a non-CLI socket client can't leak a
    ///   multi-year Dispatch work item into the main queue.
    public static func effectiveClearAfter(_ clearAfter: TimeInterval?) -> TimeInterval? {
        guard let c = clearAfter, c > 0 else { return nil }
        return min(c, clearAfterMaxSeconds)
    }
}
