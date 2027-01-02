import Foundation
import GrafttyProtocol

/// One item in a pinned tile shelf: either a single pinned worktree or a pile
/// stacking matching pinned worktrees across multiple hosts (LAYOUT-2.318).
public enum PinnedTileItem: Identifiable, Equatable, Sendable {
    case single(MergedWorktreeRow)
    case pile(PinnedTilePile)

    public var id: String {
        switch self {
        case .single(let row): return "single:\(row.id)"
        case .pile(let pile): return "pile:\(pile.id)"
        }
    }

    public var rows: [MergedWorktreeRow] {
        switch self {
        case .single(let row): return [row]
        case .pile(let pile): return pile.rows
        }
    }
}

/// Identifies one expanded pile scoped to its project, avoiding stringly-typed
/// delimiter encoding when project IDs themselves contain colons.
public struct PinnedPileSelection: Equatable, Hashable, Sendable {
    public let projectID: String
    public let pileID: String

    public init(projectID: String, pileID: String) {
        self.projectID = projectID
        self.pileID = pileID
    }

    public func expandedPileID(for projectID: String) -> String? {
        self.projectID == projectID ? pileID : nil
    }
}

/// Fixed 3-slot decomposition of a pinned shelf around its currently expanded
/// pile so SwiftUI keeps stable structural identities for surrounding grids
/// when items reorder or the first tile changes.
public struct PinnedTileShelfSplit: Equatable, Sendable {
    public let before: [PinnedTileItem]
    public let expanded: PinnedTilePile?
    public let after: [PinnedTileItem]

    public init(before: [PinnedTileItem], expanded: PinnedTilePile?, after: [PinnedTileItem]) {
        self.before = before
        self.expanded = expanded
        self.after = after
    }
}

/// @spec LAYOUT-2.318
/// While the same pinned worktree exists on multiple hosts, the application shall stack its hosts into one pinned pile tile showing the selected or local host on top, the host count, and the highest-priority status across its hosts, and shall fan the pile out inline inside the pinned shelf when opened so each host can be selected or collapsed back.
public struct PinnedTilePile: Identifiable, Equatable, Sendable {
    public let id: String
    /// Member rows in display order: local host first, then reachable over sleeping.
    public let rows: [MergedWorktreeRow]
    /// Earliest member in the shelf's original ranked order, which determines
    /// this pile's slot and serves as the drop target when reordering onto the pile.
    public let slotAnchor: MergedWorktreeRow
    public let isMainCheckout: Bool

    public init(id: String, rows: [MergedWorktreeRow], slotAnchor: MergedWorktreeRow? = nil, isMainCheckout: Bool) {
        precondition(!rows.isEmpty, "PinnedTilePile requires at least one row")
        self.id = id
        self.rows = rows
        self.slotAnchor = slotAnchor ?? rows[0]
        self.isMainCheckout = isMainCheckout
    }

    /// Computes captions and clashing-host badges for the non-piled `.single`
    /// items on a shelf, counting collapsed pile captions too so a single tile
    /// whose caption matches a pile still names its host (LAYOUT-2.242).
    public static func singleTileLabels(
        for items: [PinnedTileItem],
        selectedRowID: String? = nil
    ) -> (words: [String: String], badges: [String: String?]) {
        var singleRows: [MergedWorktreeRow] = []
        var allWords: [String] = []
        var allHosts: [String?] = []

        for item in items {
            switch item {
            case .single(let row):
                singleRows.append(row)
                allWords.append(PinnedTile.word(for: row.row))
                allHosts.append(row.hostLabel.isEmpty ? nil : row.hostLabel)
            case .pile(let pile):
                allWords.append(pile.word(selectedRowID: selectedRowID))
                allHosts.append(nil)
            }
        }

        let allBadges = PinnedTile.hostBadges(words: allWords, hosts: allHosts)
        var words: [String: String] = [:]
        var badges: [String: String?] = [:]
        words.reserveCapacity(singleRows.count)
        badges.reserveCapacity(singleRows.count)

        var idx = 0
        for item in items {
            if case .single(let row) = item {
                words[row.id] = allWords[idx]
                badges[row.id] = allBadges[idx]
            }
            idx += 1
        }
        return (words, badges)
    }

    /// Groups pinned rows that represent the same pinned worktree on distinct
    /// hosts into a pile at the slot of its earliest member. Default checkouts
    /// (`isMainCheckout`) always group together even if one host temporarily
    /// checked out another branch; non-main pinned worktrees group by exact name.
    /// Non-piled rows remain in their original ranked positions (LAYOUT-2.103).
    public static func items(from rows: [MergedWorktreeRow], localDeviceID: RemoteDeviceID?) -> [PinnedTileItem] {
        var groupedByKey: [String: [MergedWorktreeRow]] = [:]
        for row in rows {
            groupedByKey[groupKey(for: row), default: []].append(row)
        }

        // Only form a pile when every member comes from a distinct host (at least 2).
        var pilesByKey: [String: PinnedTilePile] = [:]
        for (key, group) in groupedByKey where group.count > 1 {
            let distinctHosts = Set(group.map(hostIdentityKey))
            if distinctHosts.count == group.count {
                let ordered = orderHosts(group, localDeviceID: localDeviceID)
                pilesByKey[key] = PinnedTilePile(
                    id: key,
                    rows: ordered,
                    slotAnchor: group[0],
                    isMainCheckout: group[0].row.isMainCheckout
                )
            }
        }

        var items: [PinnedTileItem] = []
        items.reserveCapacity(rows.count)
        var emittedPiles: Set<String> = []

        for row in rows {
            let key = groupKey(for: row)
            if let pile = pilesByKey[key] {
                if emittedPiles.insert(key).inserted {
                    items.append(.pile(pile))
                }
            } else {
                items.append(.single(row))
            }
        }
        return items
    }

    /// Splits shelf items around the expanded pile (if present) so the expanded
    /// pile renders full-width inline between surrounding adaptive tile grids.
    public static func shelfSplit(items: [PinnedTileItem], expandedPileID: String?) -> PinnedTileShelfSplit {
        guard let expandedPileID,
              let splitIndex = items.firstIndex(where: {
                  if case .pile(let pile) = $0 { return pile.id == expandedPileID }
                  return false
              }),
              case .pile(let expandedPile) = items[splitIndex] else {
            return PinnedTileShelfSplit(before: items, expanded: nil, after: [])
        }
        return PinnedTileShelfSplit(
            before: Array(items[..<splitIndex]),
            expanded: expandedPile,
            after: Array(items[(splitIndex + 1)...])
        )
    }

    /// The top card shown when the pile is collapsed: the selected host if one
    /// is active, otherwise the first host in pile order (local > reachable > rest).
    public func representative(selectedRowID: String?) -> MergedWorktreeRow {
        if let selectedRowID, let selected = rows.first(where: { $0.id == selectedRowID }) {
            return selected
        }
        return rows[0]
    }

    /// The host to select as the pile fans out. Nil leaves the selection alone:
    /// a host is already open, or none can open the worktree without being woken.
    public func rowToOpen(openRowID: String?, recentRowIDs: [String],
                          hasRoute: (MergedWorktreeRow) -> Bool = { _ in true }) -> MergedWorktreeRow? {
        guard !containsSelection(selectedRowID: openRowID) else { return nil }
        let openable = rows.filter { WorktreeStepRow.canOpen($0) && $0.row.state.hasOnDiskWorktree && hasRoute($0) }
        return recentRowIDs.lazy.compactMap { id in openable.first { $0.id == id } }.first ?? openable.first
    }

    public func containsSelection(selectedRowID: String?) -> Bool {
        guard let selectedRowID else { return false }
        return rows.contains { $0.id == selectedRowID }
    }

    /// Caption shown on the collapsed pile tile.
    public func word(selectedRowID: String?) -> String {
        let rep = representative(selectedRowID: selectedRowID)
        return PinnedTile.word(for: rep.row)
    }

    /// Base caption for the pile header when fanned out (the default top host's word).
    public var baseWord: String {
        let first = rows[0]
        return PinnedTile.word(for: first.row)
    }

    /// Host subtitle shown beneath the collapsed pile's caption only while one
    /// of its hosts is currently selected.
    public func selectedHostBadge(selectedRowID: String?, localDeviceID: RemoteDeviceID?) -> String? {
        guard let selectedRowID, let selected = rows.first(where: { $0.id == selectedRowID }) else { return nil }
        return hostDisplayName(for: selected, localDeviceID: localDeviceID)
    }

    /// Display name for a host inside the pile ("This Mac" for the local host on Mac).
    public func hostDisplayName(for row: MergedWorktreeRow, localDeviceID: RemoteDeviceID?) -> String {
        if let localDeviceID, row.hostID == localDeviceID {
            return "This Mac"
        }
        if !row.hostLabel.isEmpty {
            return row.hostLabel
        }
        return PinnedTile.word(for: row.row)
    }

    /// Shows the host's worktree caption if it differs from the pile caption.
    public func fannedSubtitle(for row: MergedWorktreeRow) -> String? {
        let caption = PinnedTile.word(for: row.row)
        return !caption.isEmpty && caption != baseWord ? caption : nil
    }

    /// Highest-priority status across all hosts in the pile:
    /// waiting > working > finished > idle, and asleep only when every host sleeps.
    public func aggregateState(stateFor: (MergedWorktreeRow) -> PinnedTileState) -> PinnedTileState {
        var hasWorking = false
        var hasFinished = false
        var allAsleep = true
        for row in rows {
            switch stateFor(row) {
            case .waiting: return .waiting
            case .working: hasWorking = true; allAsleep = false
            case .finished: hasFinished = true; allAsleep = false
            case .idle: allAsleep = false
            case .asleep: break
            }
        }
        if hasWorking { return .working }
        if hasFinished { return .finished }
        return allAsleep ? .asleep : .idle
    }

    /// Hover tooltip on Mac summarizing the pile and each host's status.
    public func hoverText(selectedRowID: String?, localDeviceID: RemoteDeviceID?, statusFor: (MergedWorktreeRow) -> SidebarRowStatus) -> String {
        hoverText(word: word(selectedRowID: selectedRowID), localDeviceID: localDeviceID, statusFor: statusFor)
    }

    public func hoverText(word: String, localDeviceID: RemoteDeviceID?, statusFor: (MergedWorktreeRow) -> SidebarRowStatus) -> String {
        let heading = "\(word) · \(rows.count) hosts"
        let hostLines = rows.map { row -> String in
            let host = hostDisplayName(for: row, localDeviceID: localDeviceID)
            if row.availability == .wakeable {
                return "\(host): Asleep"
            }
            if let summary = PinnedTile.hoverSummary(for: statusFor(row)) {
                return "\(host): \(summary)"
            }
            return host
        }
        return ([heading] + hostLines).joined(separator: "\n")
    }

    public func accessibilityLabel(selectedRowID: String?, localDeviceID: RemoteDeviceID?, state: PinnedTileState) -> String {
        accessibilityLabel(
            word: word(selectedRowID: selectedRowID),
            selectedHost: selectedHostBadge(selectedRowID: selectedRowID, localDeviceID: localDeviceID),
            state: state
        )
    }

    public func accessibilityLabel(word: String, selectedHost: String?, state: PinnedTileState) -> String {
        var parts: [String] = [word, "\(rows.count) hosts"]
        if let selectedHost { parts.append("\(selectedHost) selected") }
        if let spoken = state.spokenName { parts.append(spoken) }
        return parts.joined(separator: ", ")
    }

    private static func groupKey(for row: MergedWorktreeRow) -> String {
        // Cloud agents that share a name are still different agents.
        if row.row.cloud != nil { return "cloud:\(row.id)" }
        return row.row.isMainCheckout ? "main" : "name:\(row.row.sidebar?.originalDisplayName ?? row.relativeName)"
    }

    private static func hostIdentityKey(_ row: MergedWorktreeRow) -> String {
        if let deviceID = row.hostID { return "id:\(deviceID.value)" }
        if !row.hostLabel.isEmpty { return "label:\(row.hostLabel)" }
        return "unknown"
    }

    private static func orderHosts(_ rows: [MergedWorktreeRow], localDeviceID: RemoteDeviceID?) -> [MergedWorktreeRow] {
        rows.enumerated().sorted { left, right in
            let leftRank = hostOrderRank(left.element, localDeviceID: localDeviceID)
            let rightRank = hostOrderRank(right.element, localDeviceID: localDeviceID)
            if leftRank != rightRank { return leftRank < rightRank }
            return left.offset < right.offset
        }.map(\.element)
    }

    private static func hostOrderRank(_ row: MergedWorktreeRow, localDeviceID: RemoteDeviceID?) -> Int {
        if let localDeviceID, row.hostID == localDeviceID { return 0 }
        return row.availability == .reachable ? 1 : 2
    }
}
