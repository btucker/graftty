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

    public init(
        text: String,
        timestamp: Date,
        clearAfter: TimeInterval? = nil,
        source: AttentionSource = .userNotify,
        providerSessionKey: String? = nil
    ) {
        self.text = text
        self.timestamp = timestamp
        self.clearAfter = clearAfter
        self.source = source
        self.providerSessionKey = providerSessionKey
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
        var remaining = openItems.filter { !isRemoved($0) }
        guard !remaining.isEmpty else { return nil }
        if isRemoved(self) {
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
        return Self.showing(items)
    }

    /// Shows this item over `existing`, keeping the prompts it does not answer:
    /// all of them behind a notification (AGENT-3.62), otherwise any subagent's,
    /// and the parent's own when one of its subagents asks too.
    func covering(_ existing: Attention?) -> Attention {
        // The shell reports a finished command once the agent itself has exited,
        // so nobody can answer its prompts anymore.
        guard source != .commandFinished else { return self }
        if isSubagentPrompt, let existing, existing.timestamp > timestamp {
            // A queued hook can predate a notification or another request.
            var items = existing.openItems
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
        case text, timestamp, clearAfter, source, providerSessionKey, covered, displayedAt, waitForBatch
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
