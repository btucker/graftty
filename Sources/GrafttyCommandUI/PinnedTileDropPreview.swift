import Foundation
import SwiftUI
import GrafttyProtocol

/// One cell in the pinned tile shelf during a drag: either an existing tile/pile
/// or the live placeholder opening room at the pointer's destination (LAYOUT-2.324).
public enum PinnedTileShelfSlot: Identifiable, Equatable, Sendable {
    case item(PinnedTileItem)
    case placeholder

    public var id: String {
        switch self {
        case .item(let item): item.id
        case .placeholder: "__pinned-drop-placeholder__"
        }
    }
}

/// Resolved drop target corresponding to an insertion index on the pinned shelf.
public struct PinnedShelfDropDestination: Equatable, Sendable {
    /// Row ID to place relative to, or `nil` to append at the end of the shelf.
    public let targetRowID: String?
    public let after: Bool

    public init(targetRowID: String?, after: Bool) {
        self.targetRowID = targetRowID
        self.after = after
    }
}

/// Split of shelf slots around an expanded pile, including any live drag placeholder.
public struct PinnedTileShelfSlotSplit: Equatable, Sendable {
    public let before: [PinnedTileShelfSlot]
    public let expanded: PinnedTilePile?
    public let after: [PinnedTileShelfSlot]

    public init(before: [PinnedTileShelfSlot], expanded: PinnedTilePile?, after: [PinnedTileShelfSlot]) {
        self.before = before
        self.expanded = expanded
        self.after = after
    }

    /// Index in `before` whose trailing gutter carries the anchor divider
    /// separating leading default-branch checkouts from trailing peers or a
    /// live drag placeholder (LAYOUT-2.330). Returns `nil` when there is no
    /// leading anchor, nothing follows it in `before` (sole anchor or expanded
    /// pile directly after), the grid has a single column, or the last anchor
    /// ends a row so the next slot wraps onto the following line.
    public func anchorDividerSlotIndex(columnCount: Int) -> Int? {
        guard columnCount > 1 else { return nil }
        let anchorCount = before.prefix(while: { slot in
            if case .item(let item) = slot { return item.isMainCheckout }
            return false
        }).count
        guard anchorCount > 0, anchorCount < before.count, anchorCount % columnCount != 0 else {
            return nil
        }
        return anchorCount - 1
    }

    /// Computes how many columns `LazyVGrid(columns:spacing:)` fits into `width`.
    public static func columnCount(forWidth width: CGFloat, columns: [GridItem], spacing: CGFloat) -> Int {
        guard width.isFinite, width > 0, !columns.isEmpty else { return 0 }
        if columns.count == 1, case .adaptive(let minimum, _) = columns[0].size {
            let gutter = max(0, columns[0].spacing ?? spacing)
            let stride = minimum + gutter
            guard stride > 0 else { return 1 }
            return max(1, Int(floor((width + gutter) / stride)))
        }
        return columns.count
    }

    /// Resolves the effective shelf columns and column count for `slotCount`
    /// items at `width`, keeping sparse-shelf expansion (`PinnedTile.shelfColumns`,
    /// LAYOUT-2.328) and anchor divider placement (LAYOUT-2.330) in lockstep.
    static func resolvedShelfLayout(
        columns: [GridItem],
        slotCount: Int,
        width: CGFloat,
        spacing: CGFloat
    ) -> (columns: [GridItem], columnCount: Int) {
        let layout = PinnedTile.shelfColumns(columns, count: slotCount, available: width)
        let count = columnCount(forWidth: width, columns: layout, spacing: spacing)
        return (layout, count)
    }
}

/// Live drag-preview state for the Pinned Agents shelf (LAYOUT-2.324).
/// Shared between Mac and mobile so tiles smoothly make room wherever a
/// worktree row or pinned icon is dragged.
public struct PinnedShelfDragPreview: Equatable, Sendable {
    public var projectID: String
    /// Row ID of the tile lifted out of its original shelf slot when dragging
    /// an already-pinned worktree, or `nil` when dragging a temporary row in.
    public var liftedRowID: String?
    /// Insertion index among the remaining (non-lifted) shelf items, or `nil`
    /// while a lifted pinned tile is being dragged outside the shelf (e.g. over
    /// the temporary worktree list to unpin).
    public var insertionIndex: Int?

    public init(projectID: String, liftedRowID: String?, insertionIndex: Int?) {
        self.projectID = projectID
        self.liftedRowID = liftedRowID
        self.insertionIndex = insertionIndex
    }

    /// Items remaining on the shelf after lifting any single dragged tile.
    public static func remainingItems(from items: [PinnedTileItem], liftedRowID: String?) -> [PinnedTileItem] {
        guard let liftedRowID else { return items }
        return items.filter { item in
            if case .single(let row) = item, row.id == liftedRowID { return false }
            return true
        }
    }

    /// First index where a dragged linked worktree may open room (always after
    /// any leading default-branch checkouts).
    public static func firstEligibleIndex(in items: [PinnedTileItem]) -> Int {
        items.prefix(while: { $0.isMainCheckout }).count
    }

    /// Computes the clamped insertion index when hovering `targetItemID`'s
    /// leading (`after == false`) or trailing (`after == true`) half.
    /// Accepts `PinnedTileItem.id`, a single tile's `MergedWorktreeRow.id`,
    /// or a pile's `PinnedTilePile.id` (or member row ID).
    /// Hovering a default-branch tile always opens room immediately after it.
    public static func insertionIndex(
        forTargetItemID targetItemID: String,
        after: Bool,
        in items: [PinnedTileItem],
        liftedRowID: String?
    ) -> Int {
        let remaining = remainingItems(from: items, liftedRowID: liftedRowID)
        let minIndex = firstEligibleIndex(in: remaining)
        guard let idx = remaining.firstIndex(where: { $0.matchesTargetID(targetItemID) }) else {
            return remaining.count
        }
        if remaining[idx].isMainCheckout {
            return minIndex
        }
        return min(max(minIndex, idx + (after ? 1 : 0)), remaining.count)
    }

    /// Maps an insertion index back to the concrete `(targetRowID, after)` drop
    /// destination so releasing on the placeholder lands in that exact slot.
    public static func dropDestination(
        forInsertionIndex index: Int,
        in items: [PinnedTileItem],
        liftedRowID: String?
    ) -> PinnedShelfDropDestination {
        let remaining = remainingItems(from: items, liftedRowID: liftedRowID)
        let minIndex = firstEligibleIndex(in: remaining)
        let clamped = min(max(minIndex, index), remaining.count)
        if clamped < remaining.count {
            return PinnedShelfDropDestination(targetRowID: remaining[clamped].anchorRowID, after: false)
        }
        if liftedRowID == nil {
            return PinnedShelfDropDestination(targetRowID: nil, after: true)
        }
        return PinnedShelfDropDestination(targetRowID: remaining.last?.anchorRowID, after: true)
    }

    /// Produces the shelf slots (split around any expanded pile) with any lifted
    /// tile removed and any active placeholder inserted at its clamped index.
    public static func slotSplit(
        items: [PinnedTileItem],
        expandedPileID: String?,
        preview: PinnedShelfDragPreview?
    ) -> PinnedTileShelfSlotSplit {
        let remaining = remainingItems(from: items, liftedRowID: preview?.liftedRowID)
        let split = PinnedTilePile.shelfSplit(items: remaining, expandedPileID: expandedPileID)
        var beforeSlots = split.before.map(PinnedTileShelfSlot.item)
        var afterSlots = split.after.map(PinnedTileShelfSlot.item)

        if let rawIndex = preview?.insertionIndex {
            let minIndex = firstEligibleIndex(in: remaining)
            let clamped = min(max(minIndex, rawIndex), remaining.count)
            if split.expanded == nil {
                beforeSlots.insert(.placeholder, at: min(clamped, beforeSlots.count))
            } else if clamped <= split.before.count {
                beforeSlots.insert(.placeholder, at: clamped)
            } else {
                let afterOffset = min(max(0, clamped - split.before.count - 1), afterSlots.count)
                afterSlots.insert(.placeholder, at: afterOffset)
            }
        }

        return PinnedTileShelfSlotSplit(before: beforeSlots, expanded: split.expanded, after: afterSlots)
    }
}

extension PinnedTileItem {
    var isMainCheckout: Bool {
        switch self {
        case .single(let row): row.row.isMainCheckout
        case .pile(let pile): pile.slotAnchor.row.isMainCheckout
        }
    }

    var anchorRowID: String {
        switch self {
        case .single(let row): row.id
        case .pile(let pile): pile.slotAnchor.id
        }
    }

    func matchesTargetID(_ targetID: String) -> Bool {
        if id == targetID { return true }
        switch self {
        case .single(let row):
            return row.id == targetID
        case .pile(let pile):
            return pile.id == targetID || pile.rows.contains(where: { $0.id == targetID })
        }
    }
}

/// Live drop-preview position inside a project's temporary worktree list while
/// dragging a pinned linked tile out of Pinned Agents to unpin it (LAYOUT-2.324).
public struct UnpinListDragPreview: Equatable, Sendable {
    public enum Section: Equatable, Sendable {
        case needsYou
        case working
        case recent
        case empty
    }

    public var projectID: String
    public var section: Section
    public var insertionIndex: Int

    public init(projectID: String, section: Section, insertionIndex: Int) {
        self.projectID = projectID
        self.section = section
        self.insertionIndex = insertionIndex
    }

    /// Computes a clamped insertion index before/after `rowIndex` in a section.
    public static func insertionIndex(forRowAt rowIndex: Int, after: Bool, count: Int) -> Int {
        min(max(0, rowIndex + (after ? 1 : 0)), count)
    }
}

/// Coordinates live pinned-shelf and temporary-list drag previews without
/// flickering when pointer transitions cross nested or sibling drop targets.
@MainActor
public final class SidebarDragPreviewState: ObservableObject {
    @Published public var pinned: PinnedShelfDragPreview?
    @Published public var unpin: UnpinListDragPreview?

    private var pinnedToken: UInt64 = 0
    private var unpinToken: UInt64 = 0

    public init() {}

    public func updatePinned(_ preview: PinnedShelfDragPreview) {
        pinnedToken &+= 1
        unpinToken &+= 1
        if unpin != nil { unpin = nil }
        if pinned != preview { pinned = preview }
    }

    /// Schedules clearing the pinned preview on the next main-queue turn so a
    /// sibling or child target entering in the same drag event cancels the exit.
    public func scheduleClearPinned(for projectID: String, liftedRowID: String?) {
        let token = pinnedToken
        DispatchQueue.main.async { [weak self] in
            self?.flushClearPinned(token: token, projectID: projectID, liftedRowID: liftedRowID)
        }
    }

    /// Synchronous helper exposed for deterministic unit testing of token gating.
    public func flushClearPinned(token: UInt64, projectID: String, liftedRowID: String?) {
        guard pinnedToken == token, pinned?.projectID == projectID else { return }
        if let liftedRowID, unpin?.projectID == projectID {
            pinned = PinnedShelfDragPreview(projectID: projectID, liftedRowID: liftedRowID, insertionIndex: nil)
        } else {
            pinned = nil
        }
    }

    public func updateUnpin(_ preview: UnpinListDragPreview, liftedRowID: String?) {
        unpinToken &+= 1
        pinnedToken &+= 1
        if unpin != preview { unpin = preview }
        if let liftedRowID {
            let collapsed = PinnedShelfDragPreview(projectID: preview.projectID, liftedRowID: liftedRowID, insertionIndex: nil)
            if pinned != collapsed { pinned = collapsed }
        } else if pinned != nil {
            pinned = nil
        }
    }

    public func scheduleClearUnpin(for projectID: String) {
        let token = unpinToken
        DispatchQueue.main.async { [weak self] in
            self?.flushClearUnpin(token: token, projectID: projectID)
        }
    }

    public func flushClearUnpin(token: UInt64, projectID: String) {
        guard unpinToken == token, unpin?.projectID == projectID else { return }
        unpin = nil
        if pinned?.projectID == projectID, pinned?.insertionIndex == nil {
            pinned = nil
        }
    }

    public func clearAll() {
        pinnedToken &+= 1
        unpinToken &+= 1
        if pinned != nil { pinned = nil }
        if unpin != nil { unpin = nil }
    }

    var currentPinnedToken: UInt64 { pinnedToken }
    var currentUnpinToken: UInt64 { unpinToken }
}

/// Tile-sized dashed placeholder rendered inside the Pinned Agents shelf while
/// dragging a worktree over it (LAYOUT-2.324).
public struct PinnedTileDropPlaceholder: View {
    @Environment(\.colorScheme) private var colorScheme
    public var showsPinGlyph: Bool

    public init(showsPinGlyph: Bool = true) {
        self.showsPinGlyph = showsPinGlyph
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: PinnedTileFace.cornerRadius, style: .continuous)
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        ZStack {
            shape
                .fill(Color.accentColor.opacity(isDark ? 0.16 : 0.10))
                .overlay {
                    shape.strokeBorder(
                        Color.accentColor.opacity(isDark ? 0.65 : 0.55),
                        style: StrokeStyle(lineWidth: 1.5, dash: [4, 3])
                    )
                }
            if showsPinGlyph {
                Image(systemName: "pin")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Color.accentColor.opacity(0.75))
            }
        }
        .frame(maxWidth: .infinity, minHeight: PinnedTileFace.height)
        .contentShape(shape)
        .accessibilityLabel("Drop to pin here")
    }
}

/// Row-sized dashed placeholder rendered inside the temporary worktree list
/// while dragging a pinned tile out to unpin it (LAYOUT-2.324).
public struct WorktreeUnpinDropPlaceholder: View {
    @Environment(\.colorScheme) private var colorScheme
    public var height: CGFloat

    public init(height: CGFloat = 42) {
        self.height = height
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        HStack(spacing: 6) {
            Image(systemName: "pin.slash")
                .font(.system(size: 11, weight: .medium))
            Text("Unpin here")
                .font(.system(size: 11.5, weight: .medium))
        }
        .foregroundStyle(Color.accentColor.opacity(0.85))
        .frame(maxWidth: .infinity, minHeight: height)
        .background {
            shape
                .fill(Color.accentColor.opacity(isDark ? 0.13 : 0.08))
                .overlay {
                    shape.strokeBorder(
                        Color.accentColor.opacity(isDark ? 0.6 : 0.5),
                        style: StrokeStyle(lineWidth: 1.5, dash: [4, 3])
                    )
                }
        }
        .contentShape(shape)
        .accessibilityLabel("Drop to unpin here")
    }
}
