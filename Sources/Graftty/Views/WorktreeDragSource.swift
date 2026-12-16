import AppKit
import SwiftUI
import UniformTypeIdentifiers
import GrafttyCommandUI

/// Tracks the worktree currently being dragged on macOS so drop targets can
/// show live room-making previews and accurate hover feedback without decoding
/// item providers synchronously during `dropUpdated`.
@MainActor
final class ActiveWorktreeDrag: ObservableObject {
    static let shared = ActiveWorktreeDrag()

    struct Info: Equatable {
        let projectID: String
        let rowID: String
        let isPinned: Bool
    }

    @Published var current: Info?

    func setActive(_ active: Bool, info: Info?) {
        if active {
            current = info
        } else if current == info {
            current = nil
        }
    }
}

/// Pasteboard payload for an AppKit-initiated worktree drag. The data is
/// the JSON that `TransferableWorktreeMove`'s `CodableRepresentation`
/// produces, so the row drop destination decodes it unchanged.
final class WorktreeDragPasteboardWriter: NSObject, NSPasteboardWriting {
    static let pasteboardType = NSPasteboard.PasteboardType(TransferableWorktreeMove.contentType.identifier)
    static let pasteboardTypes = TransferableWorktreeMove.contentTypes.map { NSPasteboard.PasteboardType($0.identifier) }
    let data: Data

    init?(_ payload: TransferableWorktreeMove) {
        guard let data = try? JSONEncoder().encode(payload) else { return nil }
        self.data = data
    }

    func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] { Self.pasteboardTypes }

    func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        Self.pasteboardTypes.contains(type) ? data : nil
    }
}

/// Pasteboard payload for an AppKit-initiated remote worktree drag.
final class RemoteWorktreeDragPasteboardWriter: NSObject, NSPasteboardWriting {
    static let pasteboardType = NSPasteboard.PasteboardType(RemoteWorktreeDragPayload.contentType.identifier)
    static let pasteboardTypes = RemoteWorktreeDragPayload.contentTypes.map { NSPasteboard.PasteboardType($0.identifier) }
    let data: Data

    init?(_ payload: RemoteWorktreeDragPayload) {
        guard let data = try? JSONEncoder().encode(payload) else { return nil }
        self.data = data
    }

    func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] { Self.pasteboardTypes }

    func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        Self.pasteboardTypes.contains(type) ? data : nil
    }
}

/// AppKit selection and drag source laid over a worktree block. SwiftUI's `.draggable`
/// never started a session for these rows on the project column, so this
/// overlay owns the left mouse button: a press-and-release selects, and a
/// drag past the threshold begins an `NSDraggingSession` with the move
/// payload. Right-clicks and ctrl-clicks pass through to the menu overlay.
/// Independently clickable controls pass through within `excludedRects`.
/// A nil payload preserves selection while disabling worktree drags.
/// Its bounds cover the whole worktree block and form the drag image.
struct WorktreeDragSourceOverlay: NSViewRepresentable {
    let payload: TransferableWorktreeMove?
    var dragInfo: ActiveWorktreeDrag.Info? = nil
    var excludedRects: [CGRect] = []
    let onClick: () -> Void

    func makeNSView(context: Context) -> WorktreeDragSourceView {
        let view = WorktreeDragSourceView()
        update(view)
        return view
    }

    func updateNSView(_ view: WorktreeDragSourceView, context: Context) { update(view) }

    private func update(_ view: WorktreeDragSourceView) {
        view.payload = payload
        view.excludedRects = excludedRects
        view.onClick = onClick
        let info = payload != nil ? dragInfo : nil
        view.onDragStateChange = { active in
            ActiveWorktreeDrag.shared.setActive(active, info: info)
        }
    }
}

struct RemoteWorktreeDragSourceOverlay: NSViewRepresentable {
    let payload: RemoteWorktreeDragPayload?
    var dragInfo: ActiveWorktreeDrag.Info? = nil
    var excludedRects: [CGRect] = []
    let onClick: () -> Void

    func makeNSView(context: Context) -> RemoteWorktreeDragSourceView {
        let view = RemoteWorktreeDragSourceView()
        update(view)
        return view
    }

    func updateNSView(_ view: RemoteWorktreeDragSourceView, context: Context) { update(view) }

    private func update(_ view: RemoteWorktreeDragSourceView) {
        view.payload = payload
        view.excludedRects = excludedRects
        view.onClick = onClick
        let info = payload != nil ? dragInfo : nil
        view.onDragStateChange = { active in
            ActiveWorktreeDrag.shared.setActive(active, info: info)
        }
    }
}

final class WorktreeDragSourceView: SidebarRowDragSourceView {
    var payload: TransferableWorktreeMove? {
        // PERF-1.32: SwiftUI updates this on every layout pass; encode only
        // when the payload changes.
        didSet {
            guard payload != oldValue else { return }
            pasteboardWriter = payload.flatMap(WorktreeDragPasteboardWriter.init)
        }
    }
}

final class RemoteWorktreeDragSourceView: SidebarRowDragSourceView {
    var payload: RemoteWorktreeDragPayload? {
        didSet {
            guard payload != oldValue else { return }
            pasteboardWriter = payload.flatMap(RemoteWorktreeDragPasteboardWriter.init)
        }
    }
}
