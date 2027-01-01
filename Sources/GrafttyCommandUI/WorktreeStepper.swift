import Foundation
import GrafttyProtocol

public struct WorktreeStepRow: Equatable {
    public let projectID: String
    public let row: MergedWorktreeRow

    /// False while the worktree is being created or deleted, or its host is not connected.
    public var canOpen: Bool { Self.canOpen(row) }
    static func canOpen(_ row: MergedWorktreeRow) -> Bool {
        !row.row.state.isInFlight && row.availability == .reachable
    }
}

extension WorktreeActivitySections {
    /// Displayed order: pinned as the shelf draws it, needsYou, working, recent, blocked, archived.
    /// A collapsed pile gives one stop or none, never a host listed in Needs you.
    /// The selected row is listed even if it cannot open, because the next press
    /// starts there. First occurrence of an id wins.
    public func stepRows(projectID: String, disclosure: WorktreeQueueDisclosure, expandedPileID: String?,
                         selectedRowID: String?, localDeviceID: RemoteDeviceID?,
                         dirty: (MergedWorktreeRow) -> Bool) -> [WorktreeStepRow] {
        let asking = Set(needsYou.map(\.id))
        var rows = PinnedTilePile.items(from: pinned, localDeviceID: localDeviceID).flatMap { item in
            switch item {
            case .single(let row): return [row]
            case .pile(let pile):
                if pile.id == expandedPileID { return pile.rows }
                // Waiting hosts have their own rows in Needs you. Stopping on one here
                // would move the pile's stop as it was selected, looping or skipping.
                let hosts = pile.rows.filter { !asking.contains($0.id) }
                let selected = hosts.filter { $0.id == selectedRowID }
                if selected.contains(where: WorktreeStepRow.canOpen) { return selected }
                return selected + hosts.filter(WorktreeStepRow.canOpen).prefix(1)
            }
        }
        rows += needsYou + working + recent
        if !disclosure.blockedClosed { rows += blocked }
        if !disclosure.archiveClosed {
            rows += archived.filter { disclosure.filter.includes($0.row, dirty: dirty($0)) }
        }
        var seen: Set<String> = []
        return rows
            .filter { (WorktreeStepRow.canOpen($0) || $0.id == selectedRowID) && seen.insert($0.id).inserted }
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

    /// `isRepeat` marks a press that a held key made. The first of those comes
    /// later than a quick press would, after a delay the user sets.
    public mutating func press(forward: Bool, isRepeat: Bool = false, ids: [String], selectedID: String?,
                               at now: ContinuousClock.Instant) -> Outcome {
        let isQuick = isRepeat || lastPress.map { $0.duration(to: now) < Self.settleDelay } ?? false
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
