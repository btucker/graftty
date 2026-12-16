import SwiftUI
import GrafttyCommandUI

/// A tile accepts the same drops a pinned row does. Tiles sit side by side,
/// so a drop lands before or after a tile by which half it falls on.
/// Uses `.onDrop` with `DropProposal(operation: .move)` so AppKit drags from
/// `SidebarRowDragSourceView` are accepted on macOS (LAYOUT-2.322, LAYOUT-2.324).
struct PinnedTileDropTarget: ViewModifier {
    var projectID: String? = nil
    var isEnabled: Bool
    /// Called continuously while hovering this tile (`after` is true on the trailing half).
    var onHover: (@MainActor (Bool) -> Void)? = nil
    var onExit: (@MainActor () -> Void)? = nil
    /// `after` is true for the trailing half. Returns whether the drop was used.
    let onDrop: @MainActor (WorktreeRowDrop, Bool) -> Bool
    @State private var width: CGFloat = PinnedTile.minimumWidth
    @State private var isTargeted = false

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .onDrop(of: WorktreeRowDrop.contentTypes, delegate: WorktreeMoveDropDelegate(
                isEnabled: isEnabled,
                acceptsActiveDrag: { active in
                    guard let active else { return true }
                    return projectID == nil || active.projectID == projectID
                },
                isTargeted: $isTargeted,
                onHover: onHover.map { handler in { location in handler(location.x > width / 2) } },
                onExit: onExit,
                onDrop: { value, location in
                    _ = onDrop(value, location.x > width / 2)
                }
            ))
            .overlay {
                if isEnabled && isTargeted && onHover == nil {
                    RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.accentColor.opacity(0.18))
                        .allowsHitTesting(false)
                }
            }
    }
}

/// Hovering a tile names it and shows the line its row would show, so a
/// pinned agent's question can be read without opening it (LAYOUT-2.228).
struct PinnedTileHoverCard: ViewModifier {
    let name: String
    let host: String?
    let status: SidebarRowStatus

    func body(content: Content) -> some View {
        content.help(PinnedTile.hoverText(name: name, host: host, status: status))
    }
}
