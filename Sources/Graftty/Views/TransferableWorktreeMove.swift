import CoreTransferable
import CoreGraphics
import Foundation
import os
import SwiftUI
import UniformTypeIdentifiers
import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol

/// Drag-payload for reordering worktree rows inside one sidebar repo
/// section. Kept separate from `TransferablePaneSlotID` so pane moves
/// and worktree moves cannot share a decoded payload.
struct TransferableWorktreeMove: Codable, Equatable, Transferable {
    static let contentType = UTType(exportedAs: "com.graftty.sidebar-worktree-move", conformingTo: .data)
    /// Self-describing dynamic UTType fallback so AppKit pasteboard drags decode
    /// through SwiftUI's `DropInfo` even in unbundled builds (`swift run`, CI `xctest`)
    /// where LaunchServices has not registered `com.graftty.sidebar-worktree-move`.
    static let unbundledContentType = UTType(tag: "graftty-sidebar-worktree-move", tagClass: .filenameExtension, conformingTo: .data) ?? contentType
    static let contentTypes = [contentType, unbundledContentType]

    let repoID: RepoEntry.ID
    let worktreeID: WorktreeEntry.ID

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: contentType)
        CodableRepresentation(contentType: unbundledContentType)
    }
}

enum WorktreeDropPlacement: Equatable {
    case before
    case after

    static func fromRowDropLocation(
        _ location: CGPoint,
        rowHeight: CGFloat
    ) -> WorktreeDropPlacement {
        location.y < rowHeight / 2 ? .before : .after
    }
}

enum WorktreeDropReorder {
    @discardableResult
    static func pin(_ payload: TransferableWorktreeMove, repoID: UUID,
                    targetWorktreeID: UUID? = nil, placement: WorktreeDropPlacement = .after,
                    to state: inout AppState) -> Bool {
        guard payload.repoID == repoID,
              let repo = state.repos.first(where: { $0.id == repoID }),
              let source = repo.worktrees.first(where: { $0.id == payload.worktreeID }) else { return false }
        let target = targetWorktreeID.flatMap { id in repo.worktrees.first { $0.id == id } }
        guard targetWorktreeID == nil || target != nil else { return false }
        return SidebarHostNavigation.pinWorktree(in: &state, repositoryID: repo.path,
            worktreeID: source.path, relativeTo: target?.path, after: placement == .after)
    }

    @discardableResult
    static func unpin(_ payload: TransferableWorktreeMove, repoID: UUID,
                      to state: inout AppState) -> Bool {
        guard payload.repoID == repoID,
              let repo = state.repos.first(where: { $0.id == repoID }),
              let source = repo.worktrees.first(where: { $0.id == payload.worktreeID }) else { return false }
        return SidebarHostNavigation.unpinWorktree(in: &state, repositoryID: repo.path, worktreeID: source.path)
    }

    @discardableResult
    static func apply(
        _ payload: TransferableWorktreeMove,
        targetWorktreeID: WorktreeEntry.ID,
        placement: WorktreeDropPlacement,
        to appState: inout AppState
    ) -> Bool {
        guard let repo = appState.repos.first(where: { $0.id == payload.repoID }),
              let source = repo.worktrees.first(where: { $0.id == payload.worktreeID }),
              let target = repo.worktrees.first(where: { $0.id == targetWorktreeID }) else { return false }
        return SidebarHostNavigation.moveWorktree(in: &appState, repositoryID: repo.path,
                                                 worktreeID: source.path, relativeTo: target.path,
                                                 after: placement == .after)
    }

}

enum WorktreeRowDrop: Transferable {
    case worktree(TransferableWorktreeMove)
    /// A remote row, dropped here to reorder pinned agents across hosts.
    case remote(RemoteWorktreeDragPayload)

    static let contentTypes = TransferableWorktreeMove.contentTypes + RemoteWorktreeDragPayload.contentTypes
    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(importing: { WorktreeRowDrop.worktree($0 as TransferableWorktreeMove) })
        ProxyRepresentation(importing: { WorktreeRowDrop.remote($0 as RemoteWorktreeDragPayload) })
    }

    enum Result: Equatable {
        case rejected
        case reordered
        case pinned
        case unpinned
    }

    func apply(repoID: RepoEntry.ID, targetWorktreeID: WorktreeEntry.ID,
               placement: WorktreeDropPlacement, allowsReordering: Bool,
               to state: inout AppState) -> Result {
        guard let repo = state.repos.first(where: { $0.id == repoID }),
              let target = repo.worktrees.first(where: { $0.id == targetWorktreeID }),
              !target.state.isInFlight else { return .rejected }
        switch self {
        case .remote:
            return .rejected
        case .worktree(let payload):
            guard payload.repoID == repoID,
                  let source = repo.worktrees.first(where: { $0.id == payload.worktreeID }) else { return .rejected }
            let targetPinned = SidebarHostNavigation.isPinned(target, in: repo)
            if targetPinned, !source.isPinned {
                guard allowsReordering else { return .rejected }
                return WorktreeDropReorder.pin(payload, repoID: repoID, targetWorktreeID: targetWorktreeID,
                    placement: placement, to: &state) ? .pinned : .rejected
            }
            if !targetPinned, source.isPinned {
                return WorktreeDropReorder.unpin(payload, repoID: repoID, to: &state) ? .unpinned : .rejected
            }
            guard allowsReordering else { return .rejected }
            return WorktreeDropReorder.apply(payload, targetWorktreeID: targetWorktreeID,
                                             placement: placement, to: &state) ? .reordered : .rejected
        }
    }
}

private struct WorktreeRowDropDelegate: DropDelegate {
    /// `log stream --predicate 'subsystem == "com.graftty.app" AND category == "sidebar-drag"'`
    private static let log = Logger(subsystem: "com.graftty.app", category: "sidebar-drag")
    let rowHeight: CGFloat
    let allowsReordering: Bool
    let isInFlight: Bool
    @Binding var placement: WorktreeDropPlacement?
    let onDrop: (WorktreeRowDrop, WorktreeDropPlacement) -> Void

    func validateDrop(info: DropInfo) -> Bool {
        !isInFlight && allowsReordering && info.hasItemsConforming(to: WorktreeRowDrop.contentTypes)
    }

    func dropEntered(info: DropInfo) {
        // One line per drag entering a row: the first signal that a drag
        // session started at all, and whether this row's gate accepted it.
        Self.log.info("dropEntered valid=\(validateDrop(info: info), privacy: .public) reordering=\(allowsReordering, privacy: .public) inFlight=\(isInFlight, privacy: .public)")
        updateIndicator(info)
    }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard validateDrop(info: info) else { return DropProposal(operation: .forbidden) }
        updateIndicator(info)
        return DropProposal(operation: .move)
    }
    func dropExited(info: DropInfo) { clearIndicator() }

    private func updateIndicator(_ info: DropInfo) {
        guard validateDrop(info: info) else { clearIndicator(); return }
        let isWorktree = info.hasItemsConforming(to: WorktreeRowDrop.contentTypes)
        placement = isWorktree ? WorktreeDropPlacement.fromRowDropLocation(info.location, rowHeight: rowHeight) : nil
    }
    private func clearIndicator() { placement = nil }

    func performDrop(info: DropInfo) -> Bool {
        clearIndicator()
        guard validateDrop(info: info),
              let provider = info.itemProviders(for: WorktreeRowDrop.contentTypes).first else { return false }
        let destination = WorktreeDropPlacement.fromRowDropLocation(info.location, rowHeight: rowHeight)
        _ = provider.loadTransferable(type: WorktreeRowDrop.self) { result in
            Task { @MainActor in
                switch result {
                case .success(let payload): onDrop(payload, destination)
                case .failure(let error):
                    Self.log.error("loadTransferable failed: \(String(describing: error), privacy: .public)")
                }
            }
        }
        return true
    }
}

/// Bounds of independently clickable controls inside a worktree block.
/// The native selection target lets pane, badge, and report clicks through.
struct WorktreeControlAnchors: PreferenceKey {
    enum Region: Hashable { case prBadge, reportButton, removeWorktree, clearAttention, question, agentLogos, pane(PaneSlotID) }
    static let defaultValue: [Region: Anchor<CGRect>] = [:]
    static func reduce(value: inout [Region: Anchor<CGRect>], nextValue: () -> [Region: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

/// Drag source + drop target for one worktree block (heading + pane
/// rows). The source is an AppKit overlay (`WorktreeDragSourceOverlay`)
/// because SwiftUI's `.draggable` never began a session for these rows on
/// the project column; it selects and drags the block outside its controls.
/// Drops resolve against the block's midpoint, so a worktree lands before
/// or after another whole worktree, never between its panes.
struct WorktreeReorderTarget: ViewModifier {
    static func canDrag(_ worktree: WorktreeEntry, in repo: RepoEntry, isEnabled: Bool) -> Bool {
        isEnabled && worktree.path != repo.path && !worktree.state.isInFlight
    }

    let repoID: RepoEntry.ID
    let worktreeID: WorktreeEntry.ID
    @Binding var appState: AppState
    var isEnabled: Bool = true
    var dragProjectID: String? = nil
    var dragRowID: String? = nil
    let onSelect: () -> Void
    /// Handles the drop when pinned rows span hosts. Returning false leaves it
    /// to the local path, which pins a temporary row.
    var onDrop: ((WorktreeRowDrop, WorktreeDropPlacement) -> Bool)? = nil
    /// Handles live hover and drop when a pinned worktree is dragged over this
    /// list row to unpin it, including a pinned agent's Needs you card.
    var onUnpinHover: (@MainActor (Bool) -> Void)? = nil
    var onUnpinExit: (@MainActor () -> Void)? = nil
    var onUnpinDrop: (@MainActor (WorktreeRowDrop) -> Bool)? = nil
    @State private var rowHeight: CGFloat = 28
    @State private var placement: WorktreeDropPlacement?

    private var worktree: WorktreeEntry? {
        appState.repos.first { $0.id == repoID }?.worktrees.first { $0.id == worktreeID }
    }
    private var allowsReordering: Bool {
        guard isEnabled, let worktree,
              let repo = appState.repos.first(where: { $0.id == repoID }) else { return false }
        return SidebarHostNavigation.isPinned(worktree, in: repo)
    }

    private func dragSource(_ content: Content) -> some View {
        // Resolved once per body, not in the geometry closure that every
        // scroll and layout commit re-runs.
        let repo = appState.repos.first { $0.id == repoID }
        let entry = repo?.worktrees.first { $0.id == worktreeID }
        // The tile owns moves for a waiting pin. Its card still offers a terminal reference.
        let payload: TransferableWorktreeMove? = if let repo, let entry,
            onUnpinDrop == nil || !entry.isPinned, Self.canDrag(entry, in: repo, isEnabled: isEnabled) {
            TransferableWorktreeMove(repoID: repoID, worktreeID: worktreeID)
        } else { nil }
        let previewLabel = entry?.customName
        let reference = entry.flatMap { entry in
            entry.state.hasOnDiskWorktree ? WorktreeReference(path: entry.path, host: nil) : nil
        }
        let dragInfo = dragProjectID.map {
            ActiveWorktreeDrag.Info(projectID: $0, rowID: dragRowID ?? worktreeID.uuidString, isPinned: allowsReordering)
        }
        return content.overlayPreferenceValue(WorktreeControlAnchors.self) { anchors in
            GeometryReader { proxy in
                WorktreeDragSourceOverlay(
                    payload: payload,
                    reference: reference,
                    previewLabel: previewLabel,
                    dragInfo: dragInfo,
                    excludedRects: anchors.values.map { proxy[$0] },
                    onClick: onSelect)
            }
        }
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if onUnpinDrop == nil && allowsReordering {
            dragSource(content)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { rowHeight = $0 }
                .onDrop(of: WorktreeRowDrop.contentTypes, delegate: WorktreeRowDropDelegate(
                    rowHeight: rowHeight, allowsReordering: allowsReordering,
                    isInFlight: worktree?.state.isInFlight ?? true,
                    placement: $placement,
                    onDrop: { payload, destination in
                        if onDrop?(payload, destination) == true { return }
                        _ = payload.apply(repoID: repoID, targetWorktreeID: worktreeID, placement: destination,
                                      allowsReordering: allowsReordering, to: &appState)
                    }))
                .overlay(alignment: placement == .after ? .bottom : .top) {
                    if placement != nil { Rectangle().fill(Color.accentColor).frame(height: 2).allowsHitTesting(false) }
                }
        } else if let onUnpinDrop {
            dragSource(content)
                .modifier(UnpinWorktreeDropTarget(
                    projectID: dragProjectID,
                    isEnabled: isEnabled,
                    showsHighlight: onUnpinHover == nil,
                    onHover: onUnpinHover.map { handler in
                        { location, height in handler(location.y >= height / 2) }
                    },
                    onExit: onUnpinExit,
                    onDrop: onUnpinDrop
                ))
        } else {
            dragSource(content)
        }
    }
}

/// Drop delegate shared by the pinned shelf, pinned tiles, placeholders, and unpin zones.
/// Explicitly propose a move for sidebar reordering, leaving copy for terminals.
struct WorktreeMoveDropDelegate: DropDelegate {
    private static let log = Logger(subsystem: "com.graftty.app", category: "sidebar-drag")
    let isEnabled: Bool
    let acceptsActiveDrag: @MainActor (ActiveWorktreeDrag.Info?) -> Bool
    @Binding var isTargeted: Bool
    let onHover: (@MainActor (CGPoint) -> Void)?
    let onExit: (@MainActor () -> Void)?
    let onDrop: @MainActor (WorktreeRowDrop, CGPoint) -> Void

    private func isValid(_ info: DropInfo) -> Bool {
        guard isEnabled, info.hasItemsConforming(to: WorktreeRowDrop.contentTypes) else { return false }
        return MainActor.assumeIsolated { acceptsActiveDrag(ActiveWorktreeDrag.shared.current) }
    }

    func validateDrop(info: DropInfo) -> Bool { isValid(info) }

    func dropEntered(info: DropInfo) {
        let valid = isValid(info)
        isTargeted = valid
        if valid {
            MainActor.assumeIsolated { onHover?(info.location) }
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard isValid(info) else {
            isTargeted = false
            MainActor.assumeIsolated { onExit?() }
            return DropProposal(operation: .forbidden)
        }
        isTargeted = true
        MainActor.assumeIsolated { onHover?(info.location) }
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        isTargeted = false
        MainActor.assumeIsolated { onExit?() }
    }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted = false
        guard isValid(info),
              let provider = info.itemProviders(for: WorktreeRowDrop.contentTypes).first else { return false }
        let location = info.location
        _ = provider.loadTransferable(type: WorktreeRowDrop.self) { result in
            Task { @MainActor in
                switch result {
                case .success(let payload):
                    onDrop(payload, location)
                case .failure(let error):
                    Self.log.error("loadTransferable failed: \(String(describing: error), privacy: .public)")
                }
            }
        }
        return true
    }
}

/// Drop target for the pinned tile shelf itself: accepts both temporary worktrees
/// (to pin) and pinned tiles (to keep the live shelf preview steady across gaps)
/// (LAYOUT-2.113, LAYOUT-2.322, LAYOUT-2.324).
struct PinnedWorktreeDropTarget: ViewModifier {
    let projectID: String?
    var isEnabled: Bool
    var onHover: (@MainActor () -> Void)? = nil
    var onExit: (@MainActor () -> Void)? = nil
    let onDrop: @MainActor (WorktreeRowDrop) -> Bool
    @State private var isTargeted = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: PinnedTileShelf.cornerRadius, style: .continuous)
        content
            .overlay {
                if isEnabled && isTargeted {
                    shape
                        .strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
            .onDrop(of: WorktreeRowDrop.contentTypes, delegate: WorktreeMoveDropDelegate(
                isEnabled: isEnabled,
                acceptsActiveDrag: { active in
                    guard let active else { return true }
                    return projectID == nil || active.projectID == projectID
                },
                isTargeted: $isTargeted,
                onHover: onHover.map { handler in { _ in handler() } },
                onExit: onExit,
                onDrop: { drop, _ in _ = onDrop(drop) }
            ))
    }
}

/// Drop target for the temporary worktree section and its rows: opens room for
/// a dragged pinned linked worktree and unpins it on drop (LAYOUT-2.321, LAYOUT-2.324).
struct UnpinWorktreeDropTarget: ViewModifier {
    let projectID: String?
    var isEnabled: Bool
    var showsHighlight: Bool = false
    var cornerRadius: CGFloat = 8
    var onHover: (@MainActor (CGPoint, CGFloat) -> Void)? = nil
    var onExit: (@MainActor () -> Void)? = nil
    let onDrop: @MainActor (WorktreeRowDrop) -> Bool
    @State private var height: CGFloat = 42
    @State private var isTargeted = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            .overlay {
                if isEnabled && isTargeted && showsHighlight {
                    shape
                        .fill(Color.accentColor.opacity(0.08))
                        .overlay { shape.strokeBorder(Color.accentColor.opacity(0.45), lineWidth: 1.5) }
                        .padding(2)
                        .allowsHitTesting(false)
                }
            }
            .onDrop(of: WorktreeRowDrop.contentTypes, delegate: WorktreeMoveDropDelegate(
                isEnabled: isEnabled,
                acceptsActiveDrag: { active in
                    guard let active else { return true }
                    return active.isPinned && (projectID == nil || active.projectID == projectID)
                },
                isTargeted: $isTargeted,
                onHover: onHover.map { handler in { location in handler(location, height) } },
                onExit: onExit,
                onDrop: { drop, _ in _ = onDrop(drop) }
            ))
    }
}

extension View {
    func worktreeReorderTarget(
        repoID: RepoEntry.ID,
        worktreeID: WorktreeEntry.ID,
        appState: Binding<AppState>,
        isEnabled: Bool = true,
        dragProjectID: String? = nil,
        dragRowID: String? = nil,
        onSelect: @escaping () -> Void,
        onDrop: ((WorktreeRowDrop, WorktreeDropPlacement) -> Bool)? = nil,
        onUnpinHover: (@MainActor (Bool) -> Void)? = nil,
        onUnpinExit: (@MainActor () -> Void)? = nil,
        onUnpinDrop: (@MainActor (WorktreeRowDrop) -> Bool)? = nil
    ) -> some View {
        modifier(WorktreeReorderTarget(
            repoID: repoID, worktreeID: worktreeID,
            appState: appState, isEnabled: isEnabled,
            dragProjectID: dragProjectID, dragRowID: dragRowID,
            onSelect: onSelect, onDrop: onDrop,
            onUnpinHover: onUnpinHover, onUnpinExit: onUnpinExit, onUnpinDrop: onUnpinDrop
        ))
    }
}
