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

    public var isValid: Bool { validationError == nil }

    fileprivate var validationError: String? {
        if let error = AttentionRecap.textError(subject, "subject", Self.maximumSubjectLength)
            ?? AttentionRecap.textError(now, "now", Self.maximumValueLength) { return error }
        switch kind {
        case .revise:
            guard let was else { return "was is required for revise" }
            return AttentionRecap.textError(was, "was", Self.maximumValueLength)
        case .extend:
            return was == nil ? nil : "was must be omitted for extend"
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

    public var isValid: Bool { validationError == nil }

    /// Use the same checks at the command boundary and when validating a received update.
    public var validationError: String? {
        if unchanged == true { return hasChanges ? "send unchanged: true by itself or omit unchanged" : nil }
        guard hasChanges else { return "supply a changed context group, attention, or unchanged: true by itself" }
        if let next = now?.next, next.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "omit now.next to clear it or supply a nonblank next step"
        }
        if let request = attention {
            switch request.kind {
            case .ask:
                guard request.question != nil else { return "an ask requires attention.question" }
                guard request.message == nil else { return "omit attention.message for an ask" }
            case .notice:
                guard request.message != nil else { return "a notice requires attention.message" }
                guard request.question == nil, request.options == nil, request.background == nil,
                      request.files == nil, request.illustration == nil else {
                    return "a notice accepts only attention.kind and attention.message"
                }
            }
        }
        if iconDescription != nil && icon == nil { return "iconDescription requires icon" }
        if worktreeName != nil && icon == nil { return "worktreeName requires icon" }
        if let worktreeName, worktreeName.utf8.count > Self.maximumNameBytes {
            return "worktreeName must fit in \(Self.maximumNameBytes) bytes"
        }
        if let role, AgentRole.valid(role) == nil {
            return "role must be one nonblank line of at most \(AgentRole.maximumLength) characters without control characters"
        }
        if let revisions {
            guard (1...ContextRevision.maximumPerUpdate).contains(revisions.count) else {
                return "revisions must contain 1 to \(ContextRevision.maximumPerUpdate) entries"
            }
            for (index, revision) in revisions.enumerated() {
                if let error = revision.validationError { return "revisions[\(index)].\(error)" }
            }
        }
        return AttentionRecap(update: self).fieldsError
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
