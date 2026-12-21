import SwiftUI
import GrafttyProtocol

/// A collapsed pile of matching pinned worktrees across multiple hosts
/// (LAYOUT-2.318). Keeps the bare-shelf look of `PinnedTileFace` while fanning
/// subtle ghost copies behind the top icon and showing a compact host count pill.
public struct PinnedTilePileFace: View {
    @Environment(\.colorScheme) private var colorScheme

    let identity: WorktreeIconIdentity
    let project: SidebarProject
    let imageData: Data?
    let word: String
    /// Shown only while one of the pile's hosts is selected.
    let hostBadge: String?
    let hostCount: Int
    let state: PinnedTileState
    let isSelected: Bool
    let isAnchor: Bool
    let isOpening: Bool

    public init(identity: WorktreeIconIdentity, project: SidebarProject, imageData: Data? = nil,
                word: String, hostBadge: String?, hostCount: Int, state: PinnedTileState,
                isSelected: Bool, isAnchor: Bool = false, isOpening: Bool = false) {
        self.identity = identity
        self.project = project
        self.imageData = imageData
        self.word = word
        self.hostBadge = hostBadge
        self.hostCount = hostCount
        self.state = state
        self.isSelected = isSelected
        self.isAnchor = isAnchor
        self.isOpening = isOpening
    }

    private var isDark: Bool { colorScheme == .dark }

    public var body: some View {
        PinnedTileChrome(word: word, hostBadge: hostBadge, state: state, isSelected: isSelected,
                         isAnchor: isAnchor, isOpening: isOpening, statusCorner: .topLeading) {
            fannedIcon
                .overlay(alignment: .topTrailing) {
                    countPill
                        .offset(x: 4, y: -2)
                }
        }
    }

    private var fannedIcon: some View {
        ZStack {
            if hostCount >= 3 {
                iconGlyph
                    .scaleEffect(0.84)
                    .rotationEffect(.degrees(10))
                    .offset(x: 6, y: -2)
                    .opacity(isDark ? 0.42 : 0.35)
            }
            if hostCount >= 2 {
                iconGlyph
                    .scaleEffect(0.88)
                    .rotationEffect(.degrees(-8))
                    .offset(x: -5, y: -1)
                    .opacity(isDark ? 0.62 : 0.55)
            }
            iconGlyph
                .scaleEffect(0.94)
                .offset(y: 2)
                .shadow(color: .black.opacity(isDark ? 0.38 : 0.16), radius: 2, y: 1)
        }
        .frame(minWidth: 44)
    }

    @ViewBuilder
    private var iconGlyph: some View {
        if identity == .none {
            Image(systemName: "arrow.triangle.branch").font(.system(size: 17)).foregroundStyle(.secondary)
        } else {
            WorktreeIdentityView(identity: identity, project: project, imageData: imageData, size: 34, maxWidth: 44)
        }
    }

    private var countPill: some View {
        let isWaiting = state == .waiting
        return Text("\(hostCount)")
            .font(.system(size: 9, weight: .bold))
            .monospacedDigit()
            .foregroundStyle(isWaiting ? Color.black.opacity(0.85) : Color.primary)
            .padding(.horizontal, 4)
            .frame(minWidth: 15, minHeight: 15)
            .background {
                Capsule()
                    .fill(isWaiting ? AgentStatusDot.asking : (isDark ? Color(white: 0.22) : Color(white: 0.96)))
                    .overlay {
                        Capsule().strokeBorder(
                            isWaiting ? Color.white.opacity(0.28) : Color.primary.opacity(isDark ? 0.18 : 0.14),
                            lineWidth: 0.75
                        )
                    }
                    .shadow(color: .black.opacity(isDark ? 0.4 : 0.14), radius: 1.5, y: 0.5)
            }
            .allowsHitTesting(false)
    }
}

/// Inline fan-out tray inside `PinnedTileShelf` for an expanded `PinnedTilePile`
/// (LAYOUT-2.318). Hosts render as normal interactive tiles so selection,
/// context menus, and reordering work identically on Mac and mobile.
public struct PinnedTilePileTray<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme

    let title: String
    let hostCount: Int
    let columns: [GridItem]
    let spacing: CGFloat
    let onCollapse: () -> Void
    @ViewBuilder let content: () -> Content

    public init(title: String, hostCount: Int, columns: [GridItem], spacing: CGFloat,
                onCollapse: @escaping () -> Void, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.hostCount = hostCount
        self.columns = columns
        self.spacing = spacing
        self.onCollapse = onCollapse
        self.content = content
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: PinnedTileFace.cornerRadius, style: .continuous) }
    private var isDark: Bool { colorScheme == .dark }

    public var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button(action: onCollapse) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text("· \(hostCount) hosts")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 4)
                    Text("Stack")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.primary.opacity(isDark ? 0.08 : 0.06)))
                }
                .padding(.horizontal, 5)
                .padding(.top, 2)
                #if !os(macOS)
                .frame(minHeight: 32)
                #endif
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Collapse \(title) pile, \(hostCount) hosts")

            LazyVGrid(columns: columns, spacing: spacing) {
                content()
            }
        }
        .padding(5)
        .background {
            shape
                .fill(isDark ? Color.white.opacity(0.055) : Color.white.opacity(0.45))
                .overlay {
                    shape.strokeBorder(Color.primary.opacity(isDark ? 0.10 : 0.08), lineWidth: 0.75)
                }
        }
    }
}

/// Lays out pinned tiles and piles inside a `PinnedTileShelf`, splitting the
/// adaptive grid into fixed leading/expanded/trailing slots so an expanded pile
/// fans out full-width while surrounding grids keep stable SwiftUI identity
/// (LAYOUT-2.318). Also supports a live `dragPreview` that opens a placeholder
/// slot wherever a dragged worktree hovers (LAYOUT-2.324).
public struct PinnedTileShelfContent<SingleTile: View, PileTile: View, FannedTile: View, Placeholder: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    @State private var shelfWidth: CGFloat = 0
    let items: [PinnedTileItem]
    let expandedPileID: String?
    let dragPreview: PinnedShelfDragPreview?
    let columns: [GridItem]
    let spacing: CGFloat
    let availableWidth: CGFloat?
    let onWidthMeasured: ((CGFloat) -> Void)?
    let onCollapse: () -> Void
    @ViewBuilder let single: (MergedWorktreeRow) -> SingleTile
    @ViewBuilder let pile: (PinnedTilePile) -> PileTile
    @ViewBuilder let fanned: (PinnedTilePile, MergedWorktreeRow) -> FannedTile
    @ViewBuilder let placeholder: () -> Placeholder

    public init(
        items: [PinnedTileItem],
        expandedPileID: String?,
        dragPreview: PinnedShelfDragPreview? = nil,
        columns: [GridItem],
        spacing: CGFloat,
        onCollapse: @escaping () -> Void,
        @ViewBuilder single: @escaping (MergedWorktreeRow) -> SingleTile,
        @ViewBuilder pile: @escaping (PinnedTilePile) -> PileTile,
        @ViewBuilder fanned: @escaping (PinnedTilePile, MergedWorktreeRow) -> FannedTile,
        @ViewBuilder placeholder: @escaping () -> Placeholder
    ) {
        self.init(
            items: items,
            expandedPileID: expandedPileID,
            dragPreview: dragPreview,
            columns: columns,
            spacing: spacing,
            availableWidth: nil,
            onWidthMeasured: nil,
            onCollapse: onCollapse,
            single: single,
            pile: pile,
            fanned: fanned,
            placeholder: placeholder
        )
    }

    init(
        items: [PinnedTileItem],
        expandedPileID: String?,
        dragPreview: PinnedShelfDragPreview? = nil,
        columns: [GridItem],
        spacing: CGFloat,
        availableWidth: CGFloat?,
        onWidthMeasured: ((CGFloat) -> Void)? = nil,
        onCollapse: @escaping () -> Void,
        @ViewBuilder single: @escaping (MergedWorktreeRow) -> SingleTile,
        @ViewBuilder pile: @escaping (PinnedTilePile) -> PileTile,
        @ViewBuilder fanned: @escaping (PinnedTilePile, MergedWorktreeRow) -> FannedTile,
        @ViewBuilder placeholder: @escaping () -> Placeholder
    ) {
        self.items = items
        self.expandedPileID = expandedPileID
        self.dragPreview = dragPreview
        self.columns = columns
        self.spacing = spacing
        self.availableWidth = availableWidth
        self.onWidthMeasured = onWidthMeasured
        self.onCollapse = onCollapse
        self.single = single
        self.pile = pile
        self.fanned = fanned
        self.placeholder = placeholder
    }

    private var resolvedWidth: CGFloat {
        availableWidth ?? shelfWidth
    }

    public var body: some View {
        let split = PinnedShelfDragPreview.slotSplit(
            items: items,
            expandedPileID: expandedPileID,
            preview: dragPreview
        )
        let beforeResolved = PinnedTileShelfSlotSplit.resolvedShelfLayout(
            columns: columns,
            slotCount: split.before.count,
            width: resolvedWidth,
            spacing: spacing
        )
        let dividerSlotIndex = split.anchorDividerSlotIndex(columnCount: beforeResolved.columnCount)
        let dividerSlotID = dividerSlotIndex.map { split.before[$0].id }
        let dividerGutter: CGFloat = {
            guard let index = dividerSlotIndex, beforeResolved.columnCount > 0, !beforeResolved.columns.isEmpty else {
                return spacing
            }
            let column = index % beforeResolved.columnCount
            return max(0, beforeResolved.columns[min(column, beforeResolved.columns.count - 1)].spacing ?? spacing)
        }()
        let missingExpandedPile = expandedPileID != nil && split.expanded == nil
        VStack(alignment: .leading, spacing: spacing) {
            if !split.before.isEmpty {
                grid(
                    split.before,
                    layout: beforeResolved.columns,
                    dividerSlotID: dividerSlotID,
                    dividerGutter: dividerGutter
                )
            }
            if let grouped = split.expanded {
                PinnedTilePileTray(
                    title: grouped.baseWord,
                    hostCount: grouped.rows.count,
                    columns: columns,
                    spacing: spacing,
                    onCollapse: onCollapse
                ) {
                    // LAYOUT-2.232: fanned tiles keep their per-host row identity.
                    ForEach(grouped.rows) { row in
                        fanned(grouped, row)
                    }
                }
                .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
            }
            if !split.after.isEmpty {
                let afterLayout = PinnedTile.shelfColumns(columns, count: split.after.count, available: resolvedWidth)
                grid(split.after, layout: afterLayout)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            shelfWidth = width
            onWidthMeasured?(width)
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: expandedPileID)
        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: dragPreview)
        .onChange(of: missingExpandedPile, initial: true) { _, isMissing in
            if isMissing { onCollapse() }
        }
    }

    private func grid(
        _ slice: [PinnedTileShelfSlot],
        layout: [GridItem],
        dividerSlotID: String? = nil,
        dividerGutter: CGFloat = 0
    ) -> some View {
        LazyVGrid(columns: layout, spacing: spacing) {
            // LAYOUT-2.232: items are keyed by host+worktree identity, never path alone.
            ForEach(slice) { slot in
                slotView(slot)
                    .overlay(alignment: .trailing) {
                        if slot.id == dividerSlotID {
                            anchorDivider(gutter: dividerGutter)
                        }
                    }
            }
        }
    }

    @ViewBuilder
    private func slotView(_ slot: PinnedTileShelfSlot) -> some View {
        switch slot {
        case .item(.single(let row)): single(row)
        case .item(.pile(let grouped)): pile(grouped)
        case .placeholder: placeholder()
        }
    }

    private func anchorDivider(gutter: CGFloat) -> some View {
        let isDark = colorScheme == .dark
        return Rectangle()
            .fill(Color.primary.opacity(isDark ? 0.14 : 0.12))
            .frame(width: 1)
            .padding(.vertical, 10)
            .offset(x: (gutter + 1) / 2)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

extension PinnedTileShelfContent where Placeholder == EmptyView {
    public init(
        items: [PinnedTileItem],
        expandedPileID: String?,
        columns: [GridItem],
        spacing: CGFloat,
        onCollapse: @escaping () -> Void,
        @ViewBuilder single: @escaping (MergedWorktreeRow) -> SingleTile,
        @ViewBuilder pile: @escaping (PinnedTilePile) -> PileTile,
        @ViewBuilder fanned: @escaping (PinnedTilePile, MergedWorktreeRow) -> FannedTile
    ) {
        self.init(
            items: items,
            expandedPileID: expandedPileID,
            dragPreview: nil,
            columns: columns,
            spacing: spacing,
            onCollapse: onCollapse,
            single: single,
            pile: pile,
            fanned: fanned,
            placeholder: { EmptyView() }
        )
    }
}

/// Memoizes `PinnedTilePile.items(from:localDeviceID:)` and
/// `PinnedTilePile.singleTileLabels(for:selectedRowID:)` per project for the
/// lifetime of a `SidebarListProjection` instance so unrelated sidebar
/// invalidations do not regroup pinned tiles or reallocate label dictionaries.
@MainActor
public final class PinnedTileShelfCache {
    public struct Entry {
        public let items: [PinnedTileItem]
        public let labels: (words: [String: String], badges: [String: String?])
    }

    private struct BufferIdentity: Equatable {
        let baseAddress: UnsafeRawPointer?
        let count: Int
        let localDeviceID: RemoteDeviceID?
    }

    private struct CachedProject {
        let buffer: BufferIdentity
        let rows: [MergedWorktreeRow]
        let items: [PinnedTileItem]
        var selectedRowID: String?
        var labels: (words: [String: String], badges: [String: String?])
    }

    private weak var cachedList: AnyObject?
    private var entries: [String: CachedProject] = [:]

    public init() {}

    public func entry(
        for list: AnyObject,
        projectID: String,
        rows: [MergedWorktreeRow],
        localDeviceID: RemoteDeviceID?,
        selectedRowID: String?
    ) -> Entry {
        if cachedList !== list {
            cachedList = list
            entries.removeAll(keepingCapacity: true)
        }
        let buffer = BufferIdentity(
            baseAddress: rows.withUnsafeBufferPointer { $0.baseAddress.map(UnsafeRawPointer.init) },
            count: rows.count,
            localDeviceID: localDeviceID
        )
        if var cached = entries[projectID], cached.buffer == buffer {
            if cached.selectedRowID != selectedRowID {
                cached.selectedRowID = selectedRowID
                cached.labels = PinnedTilePile.singleTileLabels(for: cached.items, selectedRowID: selectedRowID)
                entries[projectID] = cached
            }
            return Entry(items: cached.items, labels: cached.labels)
        }
        let items = PinnedTilePile.items(from: rows, localDeviceID: localDeviceID)
        let labels = PinnedTilePile.singleTileLabels(for: items, selectedRowID: selectedRowID)
        entries[projectID] = CachedProject(
            buffer: buffer,
            rows: rows,
            items: items,
            selectedRowID: selectedRowID,
            labels: labels
        )
        return Entry(items: items, labels: labels)
    }
}
