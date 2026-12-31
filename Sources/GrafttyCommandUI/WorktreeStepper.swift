import Foundation
import GrafttyProtocol

public struct WorktreeStepRow: Equatable {
    public let projectID: String
    public let row: MergedWorktreeRow
}

extension WorktreeActivitySections {
    /// Displayed order: pinned as the shelf draws it, needsYou, working, recent, blocked, archived.
    /// A collapsed pile is one stop. First occurrence of an id wins.
    public func stepRows(projectID: String, disclosure: WorktreeQueueDisclosure, expandedPileID: String?,
                         selectedRowID: String?, localDeviceID: RemoteDeviceID?,
                         dirty: (MergedWorktreeRow) -> Bool) -> [WorktreeStepRow] {
        func canOpen(_ row: MergedWorktreeRow) -> Bool {
            !row.row.state.isInFlight && row.availability == .reachable
        }
        var rows = PinnedTilePile.items(from: pinned, localDeviceID: localDeviceID).flatMap { item in
            switch item {
            case .single(let row): return [row]
            case .pile(let pile):
                if pile.id == expandedPileID { return pile.rows }
                // The selected host is the card on top, so it is the pile's stop, unless it also
                // waits in Needs you: moving its stop there as it was selected would loop stepping.
                let preferred = needsYou.contains { $0.id == selectedRowID }
                    ? pile.rows.filter { $0.id != selectedRowID }
                    : pile.rows.filter { $0.id == selectedRowID } + pile.rows
                return preferred.first(where: canOpen).map { [$0] } ?? []
            }
        }
        rows += needsYou + working + recent
        if !disclosure.blockedClosed { rows += blocked }
        if !disclosure.archiveClosed {
            rows += archived.filter { disclosure.filter.includes($0.row, dirty: dirty($0)) }
        }
        var seen: Set<String> = []
        return rows
            .filter { canOpen($0) && seen.insert($0.id).inserted }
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
