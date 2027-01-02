import Foundation

public enum SidebarLayoutPolicy {
    public static let projectRailSettingKey = "showProjectRail"

    public static func projectFilter(selectedID: String?, showsProjectRail: Bool) -> String? {
        showsProjectRail ? selectedID : nil
    }

    public static func clampedRailWidth(_ width: Double) -> Double {
        width.isFinite ? min(280, max(128, width)) : 196
    }

    public static func railWidth(collapsed: Bool, expandedWidth: Double, isMobile: Bool = false) -> Double {
        collapsed ? (isMobile ? 48 : 64) : clampedRailWidth(expandedWidth)
    }

    public static func resizedRail(proposedWidth: Double, expandedWidth: Double) -> (collapsed: Bool, expandedWidth: Double) {
        let collapsed = proposedWidth < 112
        return (collapsed, clampedRailWidth(collapsed ? expandedWidth : proposedWidth))
    }

    public static func railCollapsed(preference: Bool, isMobile: Bool, windowWidth: Double) -> Bool {
        preference || (isMobile && windowWidth < 1100)
    }
}

/// @spec LAYOUT-2.95: While the sidebar displays a repository, the application shall continuously order its temporary worktrees by their latest creation, attention, agent progress, or stop time with the newest first, keep stale temporary worktrees last, place the default-branch checkout first among Pinned Agents above them, and preserve manual pinned order.
public enum WorktreeOrderMode: String, Codable, Sendable, Equatable {
    case manual
    case recentActivity
}

/// Stable presentation identity is separate from the live, opaque management route.
public struct SidebarProject: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var repositoryID: String
    public var name: String
    public var owner: WorktreeOrigin?
    public var iconRevision: String?
    public var accentHex: String?
    public var initials: String?
    public var isAvailable: Bool
    public var supportsWorktreeEditing: Bool?
    /// A missing mode means the host does not support changing worktree order.
    public var worktreeOrderMode: WorktreeOrderMode?
    /// Normalized git origin; equal keys on different hosts are one project.
    /// Nil for no origin and for hosts that predate merging.
    public var originKey: String?
    /// Fractional order shared across devices. Nil on older hosts.
    public var rank: String?
    /// When a drag last set `rank`. Nil for a rank seeded from host order.
    public var rankChangedAt: Double?
    /// Client-side availability text shown instead of Offline, never sent by hosts.
    public var statusLabel: String?

    public init(id: String, repositoryID: String, name: String, owner: WorktreeOrigin? = nil,
                iconRevision: String? = nil, initials: String? = nil, accentHex: String? = nil, isAvailable: Bool = true, supportsWorktreeEditing: Bool? = nil, worktreeOrderMode: WorktreeOrderMode? = nil,
                originKey: String? = nil, rank: String? = nil, rankChangedAt: Double? = nil) {
        self.id = id; self.repositoryID = repositoryID; self.name = name; self.owner = owner
        self.iconRevision = iconRevision; self.initials = initials; self.accentHex = accentHex; self.isAvailable = isAvailable; self.supportsWorktreeEditing = supportsWorktreeEditing; self.worktreeOrderMode = worktreeOrderMode
        self.originKey = originKey; self.rank = rank; self.rankChangedAt = rankChangedAt
    }

    public var displayInitials: String {
        if let initials, !initials.isEmpty { return String(initials.prefix(3)) }
        let words = name.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        return words.count > 1 ? String(words.prefix(2).compactMap(\.first)).uppercased()
            : String(name.prefix(2)).uppercased()
    }

    public func ownerSubtitle(localDeviceID: RemoteDeviceID?) -> String? {
        let host = owner.flatMap { $0.deviceID == localDeviceID ? nil : $0.deviceLabel }
        let parts = [host, statusLabel ?? (isAvailable ? nil : "Offline")].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// FNV-1a, rather than Swift's process-randomized Hasher, keeps colors stable.
    public var colorIndex: Int {
        Int(id.utf8.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 } % 8)
    }
}

public struct SidebarSnapshot: Codable, Sendable, Equatable {
    public var projects: [SidebarProject]
    public var supportsNavigationEditing: Bool
    public var hostResources: HostResourceSnapshot?
    /// Changes whenever this host's open approval cards do, and is nil while there are none.
    /// It reaches devices that cannot approve, so it never describes a card.
    public var approvalRevision: UUID?
    public init(projects: [SidebarProject], supportsNavigationEditing: Bool = true, hostResources: HostResourceSnapshot? = nil,
                approvalRevision: UUID? = nil) {
        self.approvalRevision = approvalRevision
        self.projects = projects; self.supportsNavigationEditing = supportsNavigationEditing
        self.hostResources = hostResources?.isValid == true ? hostResources : nil
    }
    private enum CodingKeys: String, CodingKey { case projects, supportsNavigationEditing, hostResources, approvalRevision }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        projects = try c.decode([SidebarProject].self, forKey: .projects)
        supportsNavigationEditing = try c.decode(Bool.self, forKey: .supportsNavigationEditing)
        // Bad optional telemetry must not discard an otherwise valid pane snapshot.
        let resources = try? c.decode(HostResourceSnapshot.self, forKey: .hostResources)
        hostResources = resources?.isValid == true ? resources : nil
        approvalRevision = try? c.decode(UUID.self, forKey: .approvalRevision)
    }
}

/// Short agent-authored context for the next stopped-turn card.
/// @spec AGENT-3.9: When an agent reports a recap with a task-specific emoji, the application shall retain it for the current turn and attach it to completion attention once without requesting another turn.
/// @spec AGENT-3.17: When an agent reports task context, the application shall validate and retain it while decoding older recaps without a context field.
/// @spec AGENT-3.18: When an agent reports an emoji for its worktree, the application shall accept one emoji and up to three distinct alternatives while decoding older recaps without emoji fields.
/// @spec AGENT-3.39: When an agent reports a need with a catch-up, the application shall retain the catch-up, limited to 600 characters and allowing line breaks, while decoding older recaps without one.
public struct AttentionRecap: Codable, Sendable, Hashable {
    /// A change worth remembering, authored separately from the current status.
    /// @spec CONTEXT-23: When a report includes an explicit history entry, the application shall retain its headline and optional detail independently of the current brief, suppress consecutive identical entries without moving their timestamps, and preserve distinct entries and entries separated by user input.
    public struct HistoryEntry: Codable, Sendable, Hashable {
        public var headline: String
        public var detail: String?

        public init(headline: String, detail: String? = nil) {
            self.headline = headline
            self.detail = detail
        }
    }

    /// One answer the user can pick for `need` (AGENT-3.49).
    public struct Option: Codable, Sendable, Hashable {
        public var label: String
        /// What choosing it costs, in a few words.
        public var cost: String?
        public var suggested: Bool?

        public init(label: String, cost: String? = nil, suggested: Bool? = nil) {
            self.label = label
            self.cost = cost
            self.suggested = suggested
        }
    }
    public static let optionCount = 2...4
    public static let maxOptionLabelLength = 40
    public static let maxOptionCostLength = 80

    public var title: String
    public var context: String?
    public var completed: String
    public var next: String
    public var need: String?
    /// What someone who has forgotten this worktree needs to answer `need`:
    /// the situation, the choices, and the agent's recommendation.
    public var catchUp: String?
    public static let maxCatchUpLength = 600
    /// Choices the user can pick to answer `need`; only valid with it.
    public var options: [Option]?
    /// Files `need` is about; only valid with it (CONTEXT-109).
    public var files: [String]?
    /// @spec CONTEXT-120
    /// When an agent illustrates a question, the application shall carry its validated drawing and text alternative with the live ask only.
    public struct Illustration: Codable, Hashable, Sendable {
        public let svg: String
        public let description: String

        public init(svg: String, description: String) {
            self.svg = svg
            self.description = description
        }

        public var isValid: Bool {
            AttentionRecap.validText(description, limit: 300)
                && (try? WorktreeDrawingSVG.validate(svg)) != nil
                && WorktreeDrawingSVG.canvas(of: svg) == .wide
        }
    }

    public var illustration: Illustration?
    public static let maxFileCount = 4
    public static let maxFilePathLength = 200
    /// Present only on sparse authoring receipts, never on composed UI snapshots.
    public var contextUpdate: WorktreeContextUpdate?
    /// A result to acknowledge, without answer controls.
    public var notice: String?
    public var emoji: String?
    public var emojiAlternatives: [String]?
    /// Rename the worktree's purpose only when the task itself changes.
    public var purposeChanged: Bool?
    /// Legacy checkpoint heading. New agents should provide historyEntry instead.
    public var checkpoint: String?
    /// Omit for routine updates; takes precedence over a legacy checkpoint.
    public var historyEntry: HistoryEntry?
    /// The current accumulated decisions; nil preserves previously reported decisions.
    public var decisions: [String]?
    /// An optional SVG drawing of the worktree. The host adopts and removes it
    /// before the recap is stored or broadcast.
    public var icon: String?
    public static let maxIconBytes = 16_384
    /// A few words naming the drawing's subject, stored with an adopted drawing
    /// so later drawings in the project can pick something different.
    public var iconDescription: String?
    public static let maxIconDescriptionLength = 120

    public init(title: String, context: String? = nil, completed: String, next: String, need: String? = nil,
                emoji: String? = nil, emojiAlternatives: [String]? = nil,
                purposeChanged: Bool? = nil, checkpoint: String? = nil, decisions: [String]? = nil,
                historyEntry: HistoryEntry? = nil) {
        self.title = title
        self.context = context
        self.completed = completed
        self.next = next
        self.need = need
        self.emoji = emoji
        self.emojiAlternatives = emojiAlternatives
        self.purposeChanged = purposeChanged
        self.checkpoint = checkpoint
        self.decisions = decisions
        self.historyEntry = historyEntry
    }

    public static func isSingleEmoji(_ value: String) -> Bool {
        guard value.count == 1, value.unicodeScalars.contains(where: { $0.properties.isEmoji }) else { return false }
        return value.unicodeScalars.contains(where: { $0.properties.isEmojiPresentation })
            || value.unicodeScalars.contains(where: { $0.value == 0xFE0F || $0.value == 0x20E3 })
    }

    public var proposedEmojis: [String] { [emoji].compactMap { $0 } + (emojiAlternatives ?? []) }

    private static func validText(_ text: String, limit: Int) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && text.count <= limit
            && !text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    /// True when `options` is absent, or holds 2 to 4 distinct, brief choices
    /// with at most one suggested, for a report that asks a question.
    public var hasValidOptions: Bool { optionsError == nil }

    private var optionsError: String? {
        guard let options else { return nil }
        guard need.map({ Self.validText($0, limit: 300) }) == true else {
            return "attention.options requires a valid attention.question"
        }
        guard Self.optionCount.contains(options.count) else {
            return "attention.options must contain \(Self.optionCount.lowerBound) to \(Self.optionCount.upperBound) choices"
        }
        var labels = Set<String>()
        var hasSuggestion = false
        for (index, option) in options.enumerated() {
            let field = "attention.options[\(index)]"
            let label = option.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            // A picked label is typed into the agent's input, where a leading ! or / runs a command.
            if label.hasPrefix("!") || label.hasPrefix("/") { return "\(field).label cannot start with ! or /" }
            if !labels.insert(label).inserted { return "\(field).label must be distinct from earlier choices" }
            if option.suggested == true {
                if hasSuggestion { return "only one attention.options entry can be suggested" }
                hasSuggestion = true
            }
            if let error = Self.textError(option.label, "\(field).label", Self.maxOptionLabelLength)
                ?? Self.textError(option.cost, "\(field).cost", Self.maxOptionCostLength) { return error }
        }
        return nil
    }

    public var hasValidFiles: Bool { filesError == nil }

    private var filesError: String? {
        guard let files else { return nil }
        guard need != nil else { return "attention.files requires attention.question" }
        guard (1...Self.maxFileCount).contains(files.count) else {
            return "attention.files must contain 1 to \(Self.maxFileCount) paths"
        }
        for (index, path) in files.enumerated() {
            if let error = Self.textError(path, "attention.files[\(index)]", Self.maxFilePathLength) { return error }
        }
        return nil
    }

    private var emojiError: String? {
        guard emoji != nil else { return emojiAlternatives == nil ? nil : "emojiAlternatives requires emoji" }
        guard (emojiAlternatives?.count ?? 0) <= 3 else { return "emojiAlternatives allows at most 3 alternatives" }
        var seen = Set<String>()
        for (index, value) in proposedEmojis.enumerated() {
            let field = index == 0 ? "emoji" : "emojiAlternatives[\(index - 1)]"
            guard Self.isSingleEmoji(value) else {
                if value.unicodeScalars.count == 1, let scalar = value.unicodeScalars.first,
                   scalar.properties.isEmoji, !scalar.isASCII {
                    return "\(field) defaults to text. Append the emoji presentation selector U+FE0F or choose another emoji."
                }
                return "\(field) must be a single emoji glyph"
            }
            guard seen.insert(value).inserted else { return "\(field) must be distinct from emoji and earlier alternatives" }
        }
        return nil
    }

    static func textError(_ text: String?, _ field: @autoclosure () -> String, _ limit: Int) -> String? {
        guard let text, !validText(text, limit: limit) else { return nil }
        if text.count > limit { return "\(field()) has \(text.count) characters. Shorten it to at most \(limit)." }
        return "\(field()) must contain nonblank text without control characters"
    }

    public var isValid: Bool {
        (contextUpdate?.isValid ?? true) && fieldsError == nil
    }

    /// Validate the shared fields without recursing into the nested update.
    var fieldsError: String? {
        if let illustration, need == nil || !illustration.isValid {
            return "attention.illustration needs an ask, a valid 96 by 64 SVG and a one-line description of up to 300 characters"
        }
        if notice != nil && (need != nil || options != nil || files != nil) {
            return "attention.message cannot be combined with a question, options or files"
        }
        // A catch-up lays out choices, so a line break must not reject the whole report.
        let background = catchUp?.replacingOccurrences(of: "\n", with: " ")
        if let error = Self.textError(title, "purpose.title", 100)
            ?? Self.textError(context, "purpose.context", 200)
            ?? Self.textError(completed, "now.summary", 300)
            ?? Self.textError(next.isEmpty ? nil : next, "now.next", 300)
            ?? Self.textError(need, "attention.question", 300)
            ?? Self.textError(notice, "attention.message", 300)
            ?? Self.textError(background, "attention.background", Self.maxCatchUpLength) { return error }
        if let decisions {
            guard decisions.count <= 8 else { return "decisions allows at most 8 entries" }
            for (index, decision) in decisions.enumerated() {
                if let error = Self.textError(decision, "decisions[\(index)]", 200) { return error }
            }
        }
        if let icon, icon.utf8.count > Self.maxIconBytes { return "icon exceeds \(Self.maxIconBytes) bytes" }
        return Self.textError(checkpoint, "checkpoint", 100)
            ?? Self.textError(historyEntry?.headline, "historyEntry.headline", 160)
            ?? Self.textError(historyEntry?.detail, "historyEntry.detail", 300)
            ?? Self.textError(iconDescription, "iconDescription", Self.maxIconDescriptionLength)
            ?? emojiError ?? optionsError ?? filesError
    }
}

/// The latest completed agent turn not yet viewed in its worktree.
/// The numeric timestamp retains precision across JSON date strategies.
public struct SidebarAgentStop: Codable, Sendable, Hashable {
    public var agentName: String
    public var timestamp: Double
    public var recap: AttentionRecap?
    public var paneTitle: String?
    /// Stable layout slot of the agent that stopped, independent of its terminal session or title.
    public var paneSlotID: String?
    public var providerSessionKey: String?
    /// The preview collection to read beside `question`. Published after the stop, and absent
    /// from older hosts. Not part of `occurrence`, so linking it cannot make an answer stale.
    public var questionPreviewID: UUID?
    public init(agentName: String, stoppedAt: Date, recap: AttentionRecap? = nil,
                paneTitle: String? = nil, paneSlotID: String? = nil, providerSessionKey: String? = nil) {
        self.agentName = agentName
        self.timestamp = stoppedAt.timeIntervalSinceReferenceDate
        self.recap = recap
        self.paneTitle = paneTitle
        self.paneSlotID = paneSlotID
        self.providerSessionKey = providerSessionKey
    }
    public var stoppedAt: Date { Date(timeIntervalSinceReferenceDate: timestamp) }
    public var title: String { "\(agentName) stopped" }
    public var question: String? {
        guard let need = recap?.need, !need.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return need
    }
    public var notice: String? { recap?.notice }
    public var requestsAttention: Bool { question != nil || notice != nil }
    public var occurrence: SidebarAttentionOccurrence {
        .init(timestamp: stoppedAt, text: title, source: .agentStop)
    }
    public func elapsedDescription(at now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(stoppedAt))
        guard seconds.isFinite, seconds >= 60 else { return "just now" }
        let (duration, unit): (Double, String) = seconds >= 86400 ? (86400, "day")
            : seconds >= 3600 ? (3600, "hour") : (60, "minute")
        let count = Int(min(seconds / duration, Double(Int.max / 2)))
        return "\(count) \(unit)\(count == 1 ? "" : "s") ago"
    }
    /// The latest provider progress attributable to the agent that stopped. A stop recorded
    /// without a session key cannot name its agent, so any agent's progress counts.
    public func resumedAt(in progress: [String: Double]?) -> Double? {
        guard let providerSessionKey else { return progress?.values.max() }
        return progress?[providerSessionKey]
    }
    /// Whether provider progress at or after this stop shows the agent is working again.
    public func hasResumed(in progress: [String: Double]?) -> Bool {
        resumedAt(in: progress).map { $0 >= timestamp } ?? false
    }
}

public struct SidebarWorktreeMetadata: Codable, Sendable, Hashable {
    public var id: String
    public var projectID: String
    public var folders: [String]
    public var folderIDs: [String]?
    public var paneIDs: [String: String]?
    /// Saved layout slots survive stopping a worktree and replacing its sessions.
    public var paneSlotIDs: [String]?
    public var attentionTimestamps: [String: Double]?
    /// Optional additions for hosts that retain covered requests. Keys are stable slot IDs.
    public var attentionDisplayTimes: [String: Double]?
    public var waitingBehindNotification: [String]?

    public func hasCoveredPrompt(session: String) -> Bool {
        guard let slot = paneIDs?[session] else { return false }
        return waitingBehindNotification?.contains(slot) == true
    }
    public var unseenAgentStop: SidebarAgentStop?
    public var unreadAgentNotices: [SidebarAgentStop]?
    /// Latest recap remains available to clients after acknowledgement.
    public var lastAgentStop: SidebarAgentStop?
    public var brief: WorktreeBrief?
    public var history: WorktreeHistory?
    /// Latest progress from each provider session, used to retire viewed
    /// stopped cards after their agent resumes.
    public var agentProgressTimes: [String: Double]?
    public var emoji: String?
    /// Changes whenever the worktree's rendered drawing changes; nil without one.
    public var drawingRevision: String?
    /// True when the user picked the emoji, which then outranks a drawing.
    public var emojiChosenByUser: Bool?
    /// Only current host-issued IDs can guard a mutation against path reuse.
    public var entryID: UUID? {
        guard id.hasPrefix(projectID + ":") else { return nil }
        return UUID(uuidString: String(id.dropFirst(projectID.count + 1)))
    }
    public var queue: WorktreeQueue?
    /// The main checkout carries deletion records for its own repository.
    public var deletedWorktrees: [DeletedWorktree]?
    /// Nil for hosts that predate the temporary / pinned distinction.
    public var isPinned: Bool?
    /// Nil when this worktree can't be auto-tracked, and on hosts that don't
    /// accept `setWorktreeAutoTrack`.
    public var isAutoTracked: Bool?
    /// Latest activity, seconds since the reference date, so clients can merge
    /// recency across hosts. Nil when idle since creation or on older hosts.
    public var activityTime: Double?
    /// Fractional order among pinned rows on every device. Nil on older hosts.
    public var pinnedRank: String?
    /// The default label of a renamed worktree, used to preserve cross-host grouping.
    public var originalDisplayName: String?
    /// Revision of cold worktree detail (history, brief checkpoints, full agent
    /// milestones/results/launchSource, creation output) omitted from hot
    /// `panes-state-v3` frames. Nil on v1/v2/v2z frames or when no cold detail exists.
    public var detailRevision: String?
    public init(id: String, projectID: String, folders: [String] = [], folderIDs: [String]? = nil, paneIDs: [String: String]? = nil, paneSlotIDs: [String]? = nil, attentionTimestamps: [String: Double]? = nil, unseenAgentStop: SidebarAgentStop? = nil, lastAgentStop: SidebarAgentStop? = nil, brief: WorktreeBrief? = nil, history: WorktreeHistory? = nil, agentProgressTimes: [String: Double]? = nil, emoji: String? = nil, isPinned: Bool? = nil, activityTime: Double? = nil, pinnedRank: String? = nil) {
        self.activityTime = activityTime; self.pinnedRank = pinnedRank
        self.id = id; self.projectID = projectID; self.folders = folders; self.folderIDs = folderIDs; self.paneIDs = paneIDs; self.paneSlotIDs = paneSlotIDs; self.attentionTimestamps = attentionTimestamps; self.unseenAgentStop = unseenAgentStop; self.lastAgentStop = lastAgentStop; self.brief = brief; self.history = history; self.agentProgressTimes = agentProgressTimes; self.emoji = emoji
        self.isPinned = isPinned
    }

    public func folderID(at depth: Int) -> String? {
        guard folders.indices.contains(depth) else { return nil }
        if let folderIDs, folderIDs.indices.contains(depth) { return folderIDs[depth] }
        return folders.prefix(depth + 1).joined(separator: "/")
    }
}

public struct SidebarProjectOrder: Codable, Sendable, Equatable {
    public var ids: [String]
    public init(ids: [String] = []) { self.ids = ids }
    public mutating func discover(_ discovered: [String]) {
        var known = Set(ids)
        for id in discovered where known.insert(id).inserted { ids.append(id) }
    }
    @discardableResult public mutating func move(_ id: String, relativeTo target: String, after: Bool) -> Bool {
        guard id != target, ids.contains(id), ids.contains(target) else { return false }
        let old = ids
        ids.removeAll { $0 == id }
        guard let index = ids.firstIndex(of: target) else { return false }
        ids.insert(id, at: index + (after ? 1 : 0))
        return ids != old
    }
    public func sorted(_ projects: [SidebarProject]) -> [SidebarProject] {
        var order = self; order.discover(projects.map(\.id))
        let indices = Dictionary(order.ids.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
        return projects.sorted { indices[$0.id, default: .max] < indices[$1.id, default: .max] }
    }
}

public struct SidebarAttentionOccurrence: Codable, Sendable, Hashable {
    public var timestamp: Date?
    public var text: String
    public var source: AttentionSource?
    public init(timestamp: Date?, text: String, source: AttentionSource?) {
        self.timestamp = timestamp; self.text = text; self.source = source
    }
    /// Only for comparing successive snapshots. Acknowledgements and alerts use timestamp.
    public var displayedAt: Double?
    var displayTime: Date? { displayedAt.map(Date.init(timeIntervalSinceReferenceDate:)) ?? timestamp }
    private enum CodingKeys: String, CodingKey { case timestamp, timestampExact, text, source, displayedAt }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        displayedAt = try c.decodeIfPresent(Double.self, forKey: .displayedAt)
        timestamp = try c.decodeIfPresent(Double.self, forKey: .timestampExact).map(Date.init(timeIntervalSinceReferenceDate:))
            ?? c.decodeIfPresent(Date.self, forKey: .timestamp)
        text = try c.decode(String.self, forKey: .text)
        source = try c.decodeIfPresent(AttentionSource.self, forKey: .source)
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(timestamp, forKey: .timestamp)
        try c.encodeIfPresent(timestamp?.timeIntervalSinceReferenceDate, forKey: .timestampExact)
        try c.encodeIfPresent(displayedAt, forKey: .displayedAt)
        try c.encode(text, forKey: .text)
        try c.encodeIfPresent(source, forKey: .source)
    }
    public func matches(timestamp: Date?, text: String?, source: AttentionSource?) -> Bool {
        self.timestamp == timestamp && self.text == text && self.source == source
    }
}

/// @spec LAYOUT-2.124: While a repository's home checkout identity is displayed or serialized, the application shall use its current project icon and project fallback instead of any stored worktree emoji, including after restoration, while retaining linked worktree identities.
/// A home checkout inherits the current project icon; linked worktrees own their emoji.
/// @spec LAYOUT-2.200
/// A drawing keeps its emoji as the fallback for surfaces that cannot show it.
public enum WorktreeIconIdentity: Equatable, Sendable {
    case project, emoji(String), drawing(revision: String, emoji: String?), none

    public static func resolve(isMainCheckout: Bool, emoji: String?, drawingRevision: String? = nil,
                               emojiChosenByUser: Bool = false) -> Self {
        if isMainCheckout { return .project }
        if emojiChosenByUser, let emoji { return .emoji(emoji) }
        if let drawingRevision { return .drawing(revision: drawingRevision, emoji: emoji) }
        return emoji.map(Self.emoji) ?? .none
    }

    /// The emoji to show where an image cannot appear, such as notification text.
    public var fallbackEmoji: String? {
        switch self {
        case .emoji(let emoji): emoji
        case .drawing(_, let emoji): emoji
        case .project, .none: nil
        }
    }
}

extension WorktreePanes {
    public var iconIdentity: WorktreeIconIdentity {
        .resolve(isMainCheckout: isMainCheckout, emoji: sidebar?.emoji, drawingRevision: sidebar?.drawingRevision,
                 emojiChosenByUser: sidebar?.emojiChosenByUser ?? false)
    }
    public var effectiveEmoji: String? { iconIdentity.fallbackEmoji }
}

public struct SidebarActivityItem: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var projectID: String
    public var worktreeID: String
    public var paneID: String?
    public var projectName: String
    public var worktreeName: String
    public var branchName: String?
    public var worktreeEmoji: String?
    public var isMainCheckout: Bool?
    public var title: String
    public var occurrence: SidebarAttentionOccurrence?
    public var isBusy: Bool
    public var runningSince: Date?
    public var agentStop: SidebarAgentStop?
    public var prBadge: PRBadge?
    public init(id: String, projectID: String, worktreeID: String, paneID: String?,
                projectName: String, worktreeName: String, title: String,
                occurrence: SidebarAttentionOccurrence?, isBusy: Bool, agentStop: SidebarAgentStop? = nil, prBadge: PRBadge? = nil, worktreeEmoji: String? = nil, branchName: String? = nil, isMainCheckout: Bool? = nil) {
        self.id = id; self.projectID = projectID; self.worktreeID = worktreeID; self.paneID = paneID
        self.projectName = projectName; self.worktreeName = worktreeName; self.title = title
        self.branchName = branchName
        self.isMainCheckout = isMainCheckout
        self.occurrence = occurrence; self.isBusy = isBusy; self.agentStop = agentStop; self.prBadge = prBadge; self.worktreeEmoji = worktreeEmoji
    }
    public var iconIdentity: WorktreeIconIdentity {
        .resolve(isMainCheckout: isMainCheckout == true, emoji: worktreeEmoji)
    }
    public var needsAttention: Bool {
        guard occurrence != nil, occurrence?.source != .commandFinished else { return false }
        if let agentStop { return agentStop.requestsAttention }
        return true
    }

    public struct WorktreeIdentity: Hashable, Sendable, Identifiable {
        public let projectID: String
        public let worktreeID: String
        public var id: String { "\(projectID.utf8.count):\(projectID)\(worktreeID)" }
    }
    public var worktreeIdentity: WorktreeIdentity {
        .init(projectID: projectID, worktreeID: worktreeID)
    }

    public func runningDuration(at now: Date) -> String? {
        guard isBusy, let runningSince else { return nil }
        let seconds = max(0, now.timeIntervalSince(runningSince))
        guard seconds.isFinite else { return nil }
        let (duration, unit): (Double, String) = seconds >= 86400 ? (86400, "d")
            : seconds >= 3600 ? (3600, "h") : (60, "m")
        let count = Int(min(seconds / duration, Double(Int.max / 2)))
        return "\(count)\(unit)"
    }
}

public enum SidebarActivityFilter: String, CaseIterable, Codable, Sendable {
    case needsYou, running, all
    public var title: String {
        switch self { case .needsYou: return "Needs you"; case .running: return "Running"; case .all: return "All activity" }
    }
    public func apply(to items: [SidebarActivityItem], query: String = "") -> [SidebarActivityItem] {
        items.filter { item in
            let matches: Bool
            switch self { case .needsYou: matches = item.needsAttention
            case .running: matches = item.isBusy
            case .all: matches = true }
            let recap = item.agentStop?.recap
            let searchable = [item.projectName, item.worktreeName, item.branchName, item.title,
                              item.agentStop?.paneTitle, recap?.title, recap?.context, recap?.completed,
                              recap?.next, recap?.need]
                .compactMap { $0 }.joined(separator: " ")
            return matches && (query.isEmpty || searchable.localizedCaseInsensitiveContains(query))
        }.sorted {
            let lhs = $0.occurrence?.timestamp ?? .distantPast
            let rhs = $1.occurrence?.timestamp ?? .distantPast
            return lhs == rhs ? $0.id < $1.id : lhs > rhs
        }
    }
}

/// @spec LAYOUT-2.58: While projects and worktrees are displayed, the application shall show working-agent counts in green for each project and show pending user requests as counts in the attention color, excluding routine recaps and command-finished markers.
public struct SidebarActivityCounts: Sendable {
    public private(set) var workingByProject: [String: Int] = [:]
    public private(set) var attentionByProject: [String: Int] = [:]
    public private(set) var attentionByWorktree: [String: Int] = [:]
    public private(set) var attentionByPane: [String: Int] = [:]
    public private(set) var unassignedAttentionByWorktree: [String: Int] = [:]

    public init(items: [SidebarActivityItem]) {
        var seen: Set<String> = []
        for item in items where seen.insert(item.id).inserted {
            if item.isBusy { workingByProject[item.projectID, default: 0] += 1 }
            if item.needsAttention {
                attentionByProject[item.projectID, default: 0] += 1
                attentionByWorktree[item.worktreeID, default: 0] += 1
                if let pane = item.paneID { attentionByPane[pane, default: 0] += 1 }
                else { unassignedAttentionByWorktree[item.worktreeID, default: 0] += 1 }
            }
        }
    }
}

/// @spec LAYOUT-2.39: When an attention target is opened, the application shall retain the last 20 distinct recently viewed targets locally across relaunches, newest first, without counting them as pending requests.
public struct SidebarRecentHistory: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable, Identifiable {
        public var item: SidebarActivityItem
        public var viewedAt: Date
        public var id: String { item.id }
    }
    public private(set) var entries: [Entry] = []
    public init() {}
    public mutating func open(_ item: SidebarActivityItem, at date: Date = Date()) {
        entries.removeAll { $0.id == item.id }
        entries.insert(Entry(item: item, viewedAt: date), at: 0)
        entries = Array(entries.prefix(20))
    }
    public mutating func reconcile(worktrees: [WorktreePanes], availableProjectIDs: Set<String>) {
        guard !entries.isEmpty else { return }
        var current: [String: (index: Int, pane: String?)] = [:]
        current.reserveCapacity(worktrees.count * 3)
        for (index, wt) in worktrees.enumerated() {
            let stable = wt.sidebar?.id ?? "\(SidebarProjection.projectID(wt)):\(wt.path)"
            if current[stable] == nil { current[stable] = (index, nil) }
            let stopKey = stable + ":stop"
            if current[stopKey] == nil { current[stopKey] = (index, nil) }
            if wt.state == .closed, let metadata = wt.sidebar {
                let routes = Dictionary((metadata.paneIDs ?? [:]).map { ($0.value, $0.key) }, uniquingKeysWith: { first, _ in first })
                for slot in metadata.paneSlotIDs ?? Array(routes.keys) {
                    let key = "\(stable):\(slot)"
                    if current[key] == nil { current[key] = (index, routes[slot]) }
                }
            } else if let leaves = wt.layout?.leaves {
                for leaf in leaves {
                    let key = "\(stable):\(wt.sidebar?.paneIDs?[leaf.sessionName] ?? leaf.sessionName)"
                    if current[key] == nil { current[key] = (index, leaf.sessionName) }
                }
            }
        }
        entries = entries.compactMap { entry in
            guard let (wtIndex, pane) = current[entry.id] else {
                return availableProjectIDs.contains(entry.item.projectID) ? nil : entry
            }
            let worktree = worktrees[wtIndex]
            if let stop = entry.item.agentStop {
                if stop.hasResumed(in: worktree.sidebar?.agentProgressTimes) { return nil }
            }
            var updated = entry
            updated.item.worktreeID = worktree.path
            updated.item.paneID = pane ?? (worktree.state == .closed ? entry.item.paneID : nil)
            updated.item.projectName = worktree.repoDisplayName
            updated.item.worktreeName = worktree.displayName
            updated.item.branchName = worktree.displayBranch
            updated.item.worktreeEmoji = worktree.effectiveEmoji
            updated.item.isMainCheckout = worktree.isMainCheckout ? true : nil
            updated.item.prBadge = worktree.prBadge
            return updated
        }
    }
    public mutating func remove(_ id: String) { entries.removeAll { $0.id == id } }
}

public enum SidebarProjection {
    public static func paneSlotID(for item: SidebarActivityItem, in metadata: SidebarWorktreeMetadata) -> String? {
        guard item.paneID != nil else { return nil }
        let slots = metadata.paneSlotIDs ?? Array((metadata.paneIDs ?? [:]).values)
        return slots.first { item.id == metadata.id + ":" + $0 }
    }

    /// Resolve a viewed pane after reopening, when its old session no longer exists.
    public static func paneRoute(for item: SidebarActivityItem, in worktree: WorktreePanes) -> String? {
        guard let previousRoute = item.paneID else { return nil }
        let leaves = worktree.layout?.leaves ?? []
        if let metadata = worktree.sidebar, metadata.paneIDs != nil || metadata.paneSlotIDs != nil {
            guard let slot = paneSlotID(for: item, in: metadata) else { return nil }
            return leaves.first { metadata.paneIDs?[$0.sessionName] == slot }?.sessionName
        }
        return leaves.first { $0.sessionName == previousRoute }?.sessionName
    }

    /// Resolves navigation only; stopped reports retain worktree-scoped acknowledgement.
    public static func attentionPaneRoute(for item: SidebarActivityItem, in worktree: WorktreePanes) -> String? {
        if item.paneID != nil { return paneRoute(for: item, in: worktree) }
        let leaves = worktree.layout?.leaves ?? []
        if let slot = item.agentStop?.paneSlotID {
            return leaves.first { worktree.sidebar?.paneIDs?[$0.sessionName] == slot }?.sessionName
        }
        if let title = item.agentStop?.paneTitle, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let matches = leaves.filter { $0.title == title }
            return matches.count == 1 ? matches[0].sessionName : nil
        }
        return leaves.count == 1 ? leaves[0].sessionName : nil
    }

    public static func projectID(_ worktree: WorktreePanes) -> String {
        worktree.sidebar?.projectID ?? "\(worktree.origin?.deviceID.value ?? "connected"):\(worktree.repositoryID ?? worktree.repoDisplayName)"
    }
    public static func projects(_ worktrees: [WorktreePanes]) -> [SidebarProject] {
        var seen: Set<String> = []
        return worktrees.compactMap { wt in
            let id = projectID(wt)
            guard seen.insert(id).inserted else { return nil }
            return SidebarProject(id: id, repositoryID: wt.repositoryID ?? wt.repoDisplayName,
                                  name: wt.repoDisplayName, owner: wt.origin, supportsWorktreeEditing: false)
        }
    }
    public static func activity(_ worktrees: [WorktreePanes], activeOnly: Bool = false) -> [SidebarActivityItem] {
        worktrees.flatMap { wt -> [SidebarActivityItem] in
            guard !activeOnly || wt.sidebarQueue == nil else { return [] }
            let projectID = projectID(wt)
            let stable = wt.sidebar?.id ?? "\(projectID):\(wt.path)"
            var items: [SidebarActivityItem] = []
            if let stop = wt.sidebar?.unseenAgentStop,
               !(wt.sidebar?.unreadAgentNotices ?? []).contains(where: { $0.occurrence == stop.occurrence }) {
                items.append(.init(id: stable + ":stop", projectID: projectID, worktreeID: wt.path, paneID: nil,
                    projectName: wt.repoDisplayName, worktreeName: wt.displayName, title: stop.title,
                    occurrence: stop.occurrence, isBusy: false, agentStop: stop, worktreeEmoji: wt.effectiveEmoji))
            }
            for stop in wt.sidebar?.unreadAgentNotices ?? [] {
                items.append(.init(id: stable + ":notice:\(stop.timestamp)", projectID: projectID,
                    worktreeID: wt.path, paneID: nil, projectName: wt.repoDisplayName,
                    worktreeName: wt.displayName, title: stop.notice ?? stop.title,
                    occurrence: stop.occurrence, isBusy: false, agentStop: stop, worktreeEmoji: wt.effectiveEmoji))
            }
            if var occurrence = wt.attention {
                if let exact = wt.sidebar?.attentionTimestamps?["worktree"] {
                    occurrence.timestamp = Date(timeIntervalSinceReferenceDate: exact)
                }
                occurrence.displayedAt = wt.sidebar?.attentionDisplayTimes?["worktree"]
                items.append(.init(id: stable, projectID: projectID, worktreeID: wt.path, paneID: nil,
                                   projectName: wt.repoDisplayName, worktreeName: wt.displayName, title: occurrence.text,
                                   occurrence: occurrence, isBusy: false, worktreeEmoji: wt.effectiveEmoji))
            }
            for leaf in wt.layout?.leaves ?? [] where leaf.attentionText != nil || leaf.isBusy {
                let slot = wt.sidebar?.paneIDs?[leaf.sessionName] ?? leaf.sessionName
                var occurrence = leaf.attentionText.map {
                    SidebarAttentionOccurrence(timestamp: wt.sidebar?.attentionTimestamps?[slot]
                        .map(Date.init(timeIntervalSinceReferenceDate:)) ?? leaf.attentionTimestamp,
                        text: $0, source: leaf.attentionSource)
                }
                occurrence?.displayedAt = wt.sidebar?.attentionDisplayTimes?[slot]
                items.append(.init(id: "\(stable):\(slot)", projectID: projectID, worktreeID: wt.path,
                                   paneID: leaf.sessionName, projectName: wt.repoDisplayName, worktreeName: wt.displayName,
                                   title: leaf.attentionText ?? leaf.displayTitle,
                                   occurrence: occurrence,
                                   isBusy: leaf.isBusy, worktreeEmoji: wt.effectiveEmoji))
                if leaf.isBusy, let startedAt = wt.sidebar?.agentProgressTimes?.values.max() {
                    items[items.count - 1].runningSince = Date(timeIntervalSinceReferenceDate: startedAt)
                }
            }
            return items.map { item in
                var item = item
                item.isMainCheckout = wt.isMainCheckout ? true : nil
                item.prBadge = wt.prBadge
                item.branchName = wt.displayBranch
                return item
            }
        }
    }
}

/// The message Explain more types into an agent that stopped with a question.
/// It ends by asking for the question again, so the terminal finishes where
/// the user answers.
public enum AttentionExplainPrompt {
    public static let text = "Catch me up before I answer. I've lost the context for this worktree. In under 150 words: what you're working on and why, what you've found, the choices in front of me and what each costs, and what you recommend. Then ask your question again."
}
