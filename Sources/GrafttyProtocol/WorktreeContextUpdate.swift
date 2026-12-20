import Foundation

/// A fact the user may know that an agent changed: a revision replaces it (with the old value), an extension adds to it (CONTEXT-110).
public struct ContextRevision: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable { case revise, extend }
    public var kind: Kind
    public var subject: String
    public var now: String
    public var was: String?

    public init(kind: Kind, subject: String, now: String, was: String? = nil) {
        self.kind = kind; self.subject = subject; self.now = now; self.was = was
    }

    public static let maximumPerUpdate = 3
    public static let maximumSubjectLength = 60
    public static let maximumValueLength = 200

    public var isValid: Bool {
        func fits(_ text: String, _ limit: Int) -> Bool {
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.count <= limit
                && !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        }
        guard fits(subject, Self.maximumSubjectLength), fits(now, Self.maximumValueLength) else { return false }
        switch kind {
        case .revise: return was.map { fits($0, Self.maximumValueLength) } ?? false
        case .extend: return was == nil
        }
    }
}

/// A revision as the host retained it on the reporting agent (CONTEXT-111).
public struct ReportedRevision: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    public let receiptID: UUID?
    /// timeIntervalSinceReferenceDate of the report.
    public let timestamp: Double
    public let kind: ContextRevision.Kind
    public let subject: String
    public let now: String
    public let was: String?

    public init(id: UUID = UUID(), receiptID: UUID?, timestamp: Double, revision: ContextRevision) {
        self.id = id; self.receiptID = receiptID; self.timestamp = timestamp
        self.kind = revision.kind; self.subject = revision.subject; self.now = revision.now; self.was = revision.was
    }
}

/// Agent-authored changes. Omitted retained groups survive; attention is turn-local.
public struct WorktreeContextUpdate: Codable, Sendable, Hashable {
    public struct Purpose: Codable, Sendable, Hashable {
        public var title: String
        public var context: String
        public init(title: String, context: String) { self.title = title; self.context = context }
    }

    public struct Now: Codable, Sendable, Hashable {
        public var summary: String
        public var next: String?
        public init(summary: String, next: String? = nil) { self.summary = summary; self.next = next }
    }

    public struct Request: Codable, Sendable, Hashable {
        public enum Kind: String, Codable, Sendable { case ask, notice }
        public var kind: Kind
        public var question: String?
        public var message: String?
        public var background: String?
        public var options: [AttentionRecap.Option]?
        /// Files the question is about, shown beside it (CONTEXT-109).
        public var files: [String]?
        public var illustration: AttentionRecap.Illustration?

        public init(kind: Kind, question: String? = nil, message: String? = nil,
                    background: String? = nil, options: [AttentionRecap.Option]? = nil,
                    files: [String]? = nil, illustration: AttentionRecap.Illustration? = nil) {
            self.kind = kind; self.question = question; self.message = message
            self.background = background; self.options = options; self.files = files
            self.illustration = illustration
        }
    }

    public var purpose: Purpose?
    public var now: Now?
    public var decisions: [String]?
    public var historyEntry: AttentionRecap.HistoryEntry?
    public var attention: Request?
    public var unchanged: Bool?
    public var emoji: String?
    public var emojiAlternatives: [String]?
    public var icon: String?
    public var iconDescription: String?
    /// Optional display name proposed with the first drawing. The host decides whether to adopt it.
    public var worktreeName: String?
    public static let maximumNameBytes = 40
    /// One line on what the reporting agent is here to do (CONTEXT-89).
    public var role: String?
    /// Facts the user may know that this update revised or extended (CONTEXT-110).
    public var revisions: [ContextRevision]?
    /// Assigned by the CLI, preserved by transport retries, never authored in command input.
    public var receiptID: UUID?

    public init(purpose: Purpose? = nil, now: Now? = nil, decisions: [String]? = nil,
                historyEntry: AttentionRecap.HistoryEntry? = nil, attention: Request? = nil,
                unchanged: Bool? = nil) {
        self.purpose = purpose; self.now = now; self.decisions = decisions
        self.historyEntry = historyEntry; self.attention = attention; self.unchanged = unchanged
        self.receiptID = UUID()
    }

    public var hasChanges: Bool {
        purpose != nil || now != nil || decisions != nil || historyEntry != nil
            || attention != nil || emoji != nil || emojiAlternatives != nil || icon != nil || iconDescription != nil
            || worktreeName != nil || role != nil || revisions != nil
    }

    public var isValid: Bool {
        if unchanged == true { return !hasChanges }
        guard hasChanges else { return false }
        if let next = now?.next, next.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
        if let request = attention {
            switch request.kind {
            case .ask:
                guard request.question != nil, request.message == nil else { return false }
            case .notice:
                guard let message = request.message, request.question == nil,
                      request.options == nil, request.background == nil, request.files == nil, request.illustration == nil,
                      !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      message.count <= 300,
                      !message.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return false }
            }
        }
        if (iconDescription != nil || worktreeName != nil) && icon == nil { return false }
        if let worktreeName, worktreeName.utf8.count > Self.maximumNameBytes { return false }
        if let role, AgentRole.valid(role) == nil { return false }
        if let revisions {
            guard (1...ContextRevision.maximumPerUpdate).contains(revisions.count),
                  revisions.allSatisfy(\.isValid) else { return false }
        }
        // Reuse the established text, option, emoji, and drawing size limits.
        var validation = AttentionRecap(title: purpose?.title ?? "Context", context: purpose?.context,
            completed: now?.summary ?? "Context updated.", next: now?.next ?? "None.",
            need: attention?.question, emoji: emoji, emojiAlternatives: emojiAlternatives,
            decisions: decisions, historyEntry: historyEntry)
        validation.catchUp = attention?.background
        validation.options = attention?.options
        validation.files = attention?.files
        validation.illustration = attention?.illustration
        validation.icon = icon
        validation.iconDescription = iconDescription
        return validation.isValid
    }
}

public extension AttentionRecap {
    /// The existing handoff transports updates as well as legacy full recaps.
    /// These fallback strings never replace retained groups on the host.
    init(update: WorktreeContextUpdate) {
        self.init(title: update.purpose?.title ?? "Context", context: update.purpose?.context,
                  completed: update.now?.summary ?? "Context updated.", next: update.now?.next ?? "",
                  need: update.attention?.question, emoji: update.emoji, emojiAlternatives: update.emojiAlternatives,
                  purposeChanged: update.purpose == nil ? nil : true, decisions: update.decisions,
                  historyEntry: update.historyEntry)
        contextUpdate = update
        notice = update.attention?.kind == .notice ? update.attention?.message : nil
        catchUp = update.attention?.background
        options = update.attention?.options
        files = update.attention?.files
        illustration = update.attention?.illustration
        icon = update.icon
        iconDescription = update.iconDescription
    }
}
