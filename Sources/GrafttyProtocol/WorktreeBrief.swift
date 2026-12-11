import Foundation

/// A current explanation of the work, independent of unread attention.
public struct WorktreeBrief: Codable, Sendable, Hashable {
    /// Cumulative line counts observed on a worktree, used to stamp incremental
    /// code-change deltas onto checkpoints (CONTEXT-102).
    public struct CodeChurn: Codable, Sendable, Hashable {
        public let insertions: Int
        public let deletions: Int
        public let filesChanged: Int?

        public init(insertions: Int, deletions: Int, filesChanged: Int? = nil) {
            self.insertions = max(0, insertions)
            self.deletions = max(0, deletions)
            self.filesChanged = filesChanged.map { max(0, $0) }
        }

        /// Incremental change from `previous` to `self`. Shrinking cumulative additions
        /// (e.g. removing lines added earlier on the branch) counts as deletions rather than
        /// re-reporting the entire branch total; resetting to zero reports zero.
        public func delta(from previous: CodeChurn?) -> CodeChurn {
            guard let previous else { return self }
            guard insertions > 0 || deletions > 0 else {
                return CodeChurn(insertions: 0, deletions: 0, filesChanged: filesChanged)
            }
            let ins = max(0, insertions - previous.insertions)
            let del = max(0, deletions - previous.deletions) + max(0, previous.insertions - insertions)
            return CodeChurn(insertions: ins, deletions: del, filesChanged: filesChanged)
        }
    }

    public struct Checkpoint: Codable, Sendable, Hashable, Identifiable {
        public let id: UUID
        public var timestamp: Double
        public var title: String
        public var completed: String
        public var decisions: [String]
        /// Absent in saved legacy snapshots. Explicit entries remain visible and are never rewritten by status updates.
        public var isExplicitEntry: Bool?
        /// The managed or native agent ID that reported this milestone (CONTEXT-102).
        public var agentID: String?
        /// Incremental lines added / removed since the previous recorded snapshot.
        public var insertions: Int?
        public var deletions: Int?
        public var filesChanged: Int?

        public init(id: UUID, timestamp: Double, title: String, completed: String, decisions: [String],
                    isExplicitEntry: Bool? = nil, agentID: String? = nil,
                    insertions: Int? = nil, deletions: Int? = nil, filesChanged: Int? = nil) {
            self.id = id; self.timestamp = timestamp; self.title = title; self.completed = completed
            self.decisions = decisions; self.isExplicitEntry = isExplicitEntry; self.agentID = agentID
            self.insertions = insertions; self.deletions = deletions; self.filesChanged = filesChanged
        }
    }

    /// A purpose title with the time it took effect (CONTEXT-90).
    public struct PurposeChange: Codable, Sendable, Hashable, Identifiable {
        public let title: String
        public let timestamp: Double
        /// Two briefs built from the same reports must compare equal, so there is no random id.
        public var id: Double { timestamp }
    }

    public private(set) var title: String
    public private(set) var context: String?
    public private(set) var completed: String
    public private(set) var next: String
    public private(set) var decisions: [String]
    public private(set) var updatedAt: Double
    public private(set) var history: [Checkpoint]
    /// Absent in briefs saved before purpose changes were retained.
    public private(set) var purposeChanges: [PurposeChange]?
    /// Optional for saved briefs from before sparse updates.
    private var groupUpdatedAt: [String: Double]?
    private var historyReceipts: [UUID]?
    /// Last observed worktree code churn used to compute per-checkpoint deltas.
    private var lastCodeChurn: CodeChurn?

    public init(recap: AttentionRecap, at date: Date, agentID: String? = nil, codeChurn: CodeChurn? = nil) {
        title = recap.title
        context = recap.context
        completed = recap.completed
        next = recap.next
        decisions = recap.decisions ?? []
        updatedAt = date.timeIntervalSinceReferenceDate
        history = []
        groupUpdatedAt = ["purpose": updatedAt, "now": updatedAt, "decisions": updatedAt, "history": updatedAt]
        purposeChanges = [.init(title: title, timestamp: updatedAt)]
        recordHistory(recap, at: updatedAt, purposeChanged: recap.contextUpdate == nil && recap.purposeChanged == true,
                      boundary: nil, receiptID: recap.contextUpdate?.receiptID, agentID: agentID, codeChurn: codeChurn)
    }

    public mutating func update(_ recap: AttentionRecap, at date: Date, preservingCheckpointBefore boundary: Date? = nil,
                                agentID: String? = nil, codeChurn: CodeChurn? = nil) {
        if let update = recap.contextUpdate {
            apply(update, at: date, boundary: boundary, agentID: agentID, codeChurn: codeChurn)
            return
        }
        let timestamp = date.timeIntervalSinceReferenceDate
        guard timestamp >= updatedAt else { return }
        let newTitle = recap.purposeChanged == true ? recap.title : title
        let newContext = recap.context ?? (recap.purposeChanged == true ? nil : context)
        let newDecisions = recap.decisions ?? (recap.purposeChanged == true ? [] : decisions)
        let purposeChanged = recap.purposeChanged == true && (newTitle != title || newContext != context)
        recordPurposeChange(to: newTitle, at: timestamp, previousAt: groupUpdatedAt?["purpose"] ?? updatedAt)
        title = newTitle
        context = newContext
        completed = recap.completed
        next = recap.next
        decisions = newDecisions
        updatedAt = timestamp
        groupUpdatedAt = ["purpose": timestamp, "now": timestamp, "decisions": timestamp, "history": timestamp]
        recordHistory(recap, at: timestamp, purposeChanged: purposeChanged, boundary: boundary,
                      agentID: agentID, codeChurn: codeChurn)
    }

    private mutating func apply(_ update: WorktreeContextUpdate, at date: Date, boundary: Date?,
                                agentID: String?, codeChurn: CodeChurn?) {
        guard update.isValid, update.unchanged != true else { return }
        let timestamp = date.timeIntervalSinceReferenceDate
        var times = groupUpdatedAt ?? ["purpose": updatedAt, "now": updatedAt, "decisions": updatedAt, "history": updatedAt]
        var changed = false
        if let purpose = update.purpose, timestamp > (times["purpose"] ?? -.infinity) {
            recordPurposeChange(to: purpose.title, at: timestamp, previousAt: times["purpose"] ?? updatedAt)
            title = purpose.title; context = purpose.context
            times["purpose"] = timestamp; changed = true
        }
        if let now = update.now, timestamp > (times["now"] ?? -.infinity) {
            completed = now.summary; next = now.next ?? ""
            times["now"] = timestamp; changed = true
        }
        if let values = update.decisions, timestamp > (times["decisions"] ?? -.infinity) {
            decisions = values
            times["decisions"] = timestamp; changed = true
        }
        if let entry = update.historyEntry {
            var event = AttentionRecap(title: title, completed: completed, next: next)
            event.historyEntry = entry
            let previous = history
            recordHistory(event, at: timestamp, purposeChanged: false, boundary: boundary,
                          receiptID: update.receiptID, agentID: agentID, codeChurn: codeChurn)
            changed = changed || history != previous
        }
        if changed { groupUpdatedAt = times; updatedAt = max(updatedAt, timestamp) }
    }

    /// Call before `title` changes. A brief saved earlier first records the title it had.
    private mutating func recordPurposeChange(to newTitle: String, at timestamp: Double, previousAt: Double) {
        guard newTitle != title else { return }
        var changes = purposeChanges ?? [.init(title: title, timestamp: previousAt)]
        changes.append(.init(title: newTitle, timestamp: timestamp))
        purposeChanges = Array(changes.suffix(32))
    }

    /// Complete retained context plus this turn's attention, for every client.
    public func snapshot(attentionFrom recap: AttentionRecap) -> AttentionRecap {
        var result = recap
        result.title = title; result.context = context; result.completed = completed; result.next = next
        result.decisions = decisions.isEmpty && recap.decisions == nil ? nil : decisions
        result.contextUpdate = nil
        return result
    }

    /// Removes host-internal deduplication and diff-baseline state before wire serialization.
    public func strippingHostInternalState() -> WorktreeBrief {
        var copy = self
        copy.historyReceipts = nil
        copy.lastCodeChurn = nil
        copy.groupUpdatedAt = nil
        return copy
    }

    /// Sidebar-essential hot projection for `panes-state-v3`: retains headline,
    /// context, current status, next step, and decisions while omitting cold
    /// checkpoint history, purpose changes, and host-internal deduplication state.
    public func hotWireProjection() -> WorktreeBrief {
        var copy = strippingHostInternalState()
        copy.history = []
        copy.purposeChanges = nil
        return copy
    }

    /// Re-attaches cold checkpoint history and purpose changes fetched on demand.
    /// Replaces cold fields authoritatively so re-applying a newer detail clears removed entries.
    public func applyingColdDetail(history: [Checkpoint]?, purposeChanges: [PurposeChange]?) -> WorktreeBrief {
        var copy = self
        copy.history = history ?? []
        copy.purposeChanges = purposeChanges
        return copy
    }

    private mutating func recordHistory(_ recap: AttentionRecap, at timestamp: Double,
                                        purposeChanged: Bool, boundary: Date?, receiptID: UUID? = nil,
                                        agentID: String? = nil, codeChurn: CodeChurn? = nil) {
        let heading: String
        let detail: String
        let isExplicit: Bool
        if let entry = recap.historyEntry {
            heading = entry.headline
            detail = entry.detail ?? ""
            isExplicit = true
        } else if let checkpoint = recap.checkpoint {
            heading = checkpoint
            detail = recap.completed
            isExplicit = false
        } else if purposeChanged {
            heading = title
            detail = context ?? ""
            isExplicit = true
        } else {
            return
        }
        if let receiptID {
            guard !(historyReceipts ?? []).contains(receiptID) else { return }
            historyReceipts = Array(((historyReceipts ?? []) + [receiptID]).suffix(128))
        }
        let previousIndex = history.lastIndex { $0.timestamp <= timestamp }
        let last = previousIndex.map { history[$0] }
        let canMerge = boundary.map { (last?.timestamp ?? -.infinity) > $0.timeIntervalSinceReferenceDate } ?? true
        if !purposeChanged, canMerge, last?.title == heading,
           (last?.isExplicitEntry == true) == isExplicit {
            // Retrying a report or updating only its brief must not move history.
            if last?.completed == detail { return }
            if !isExplicit, let previousIndex {
                history[previousIndex].timestamp = timestamp
                history[previousIndex].completed = detail
                return
            }
        }
        // A brief saved before diffs were recorded has no baseline: its next milestone
        // sets one instead of being credited with the whole branch.
        let delta = lastCodeChurn == nil && !history.isEmpty ? nil : codeChurn.map { $0.delta(from: lastCodeChurn) }
        if let codeChurn { lastCodeChurn = codeChurn }
        history.append(Checkpoint(id: receiptID ?? UUID(), timestamp: timestamp, title: heading,
                                  completed: detail, decisions: [], isExplicitEntry: isExplicit ? true : nil,
                                  agentID: agentID, insertions: delta?.insertions, deletions: delta?.deletions,
                                  filesChanged: delta?.filesChanged))
        history.sort { $0.timestamp < $1.timestamp }
        if history.count > 32 { history.removeFirst(history.count - 32) }
    }
}
