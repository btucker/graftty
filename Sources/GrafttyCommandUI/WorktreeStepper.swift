import Foundation
import GrafttyProtocol

public struct WorktreeStepRow: Equatable {
    public let projectID: String
    public let row: MergedWorktreeRow
}

extension WorktreeActivitySections {
    /// Displayed order: pinned, needsYou, working, recent, blocked, archived. First occurrence of an id wins.
    public func stepRows(projectID: String, disclosure: WorktreeQueueDisclosure,
                         dirty: (MergedWorktreeRow) -> Bool) -> [WorktreeStepRow] {
        var rows = pinned + needsYou + working + recent
        if !disclosure.blockedClosed { rows += blocked }
        if !disclosure.archiveClosed {
            rows += archived.filter { disclosure.filter.includes($0.row, dirty: dirty($0)) }
        }
        var seen: Set<String> = []
        return rows
            .filter { !$0.row.state.isInFlight && $0.availability == .reachable && seen.insert($0.id).inserted }
            .map { WorktreeStepRow(projectID: projectID, row: $0) }
    }
}

/// Decides whether a Command+Up or Command+Down press opens a row or only
/// highlights it. The caller waits `settleDelay` after a highlight, then
/// opens whatever `settle()` returns.
public struct WorktreeStepper {
    public enum Outcome: Equatable { case open(String), highlight(String), stay }
    public static let settleDelay: Duration = .milliseconds(300)
    public static let holdDelay: Duration = .seconds(2)
    public private(set) var pendingID: String?
    private var lastPress: ContinuousClock.Instant?

    public init() {}

    public mutating func press(forward: Bool, ids: [String], selectedID: String?,
                               at now: ContinuousClock.Instant) -> Outcome {
        let isQuick = lastPress.map { $0.duration(to: now) < Self.settleDelay } ?? false
        lastPress = now
        let next: Int
        if let current = (pendingID ?? selectedID).flatMap(ids.firstIndex(of:)) {
            next = current + (forward ? 1 : -1)
        } else {
            next = forward ? 0 : ids.count - 1
        }
        guard ids.indices.contains(next) else { return .stay }
        pendingID = isQuick ? ids[next] : nil
        return isQuick ? .highlight(ids[next]) : .open(ids[next])
    }

    public mutating func settle() -> String? {
        defer { pendingID = nil }
        return pendingID
    }

    public mutating func cancel() {
        pendingID = nil
        lastPress = nil
    }
}
