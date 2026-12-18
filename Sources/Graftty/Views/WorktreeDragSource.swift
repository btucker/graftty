import AppKit
import SwiftUI
import UniformTypeIdentifiers
import GrafttyCommandUI
import GrafttyProtocol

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
/// A nil move payload still permits a terminal reference, e.g. for main.
/// Its bounds cover the whole worktree block and form the drag image.
struct WorktreeDragSourceOverlay: NSViewRepresentable {
    let payload: TransferableWorktreeMove?
    var reference: WorktreeReference? = nil
    var previewLabel: String? = nil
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
        view.reference = reference
        view.previewLabel = previewLabel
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
    var reference: WorktreeReference? = nil
    var previewLabel: String? = nil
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
        view.reference = reference
        view.previewLabel = previewLabel
        view.excludedRects = excludedRects
        view.onClick = onClick
        let info = payload != nil ? dragInfo : nil
        view.onDragStateChange = { active in
            ActiveWorktreeDrag.shared.setActive(active, info: info)
        }
    }
}

/// The private marker lets a fixed row start a drag without offering a move.
/// Terminals take the reference from the in-process source, never external data.
class WorktreeReferenceDragView: SidebarRowDragSourceView {
    static let marker = NSPasteboard.PasteboardType("com.graftty.worktree-reference")
    var reference: WorktreeReference?
    var previewLabel: String?
    private(set) var draggedReference: WorktreeReference?

    override var dragWriter: (any NSPasteboardWriting)? {
        if let pasteboardWriter { return pasteboardWriter }
        guard reference != nil else { return nil }
        let item = NSPasteboardItem()
        item.setData(Data(), forType: Self.marker)
        return item
    }

    override func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        guard context == .withinApplication else { return [] }
        guard reference != nil else { return .move }
        return pasteboardWriter == nil ? .copy : [.copy, .move]
    }

    override func dragImage() -> NSImage {
        // SwiftUI can reuse the source while the pinned shelf opens a slot.
        draggedReference = reference
        let label = previewLabel ?? (reference?.path as NSString?)?.lastPathComponent ?? "Worktree"
        return NSImage(size: bounds.size, flipped: false) { rect in
            NSColor.controlAccentColor.withAlphaComponent(0.92).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7).fill()
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingMiddle
            style.alignment = .center
            let line = NSRect(x: 4, y: rect.midY - 8, width: max(0, rect.width - 8), height: 16)
            (label as NSString).draw(in: line, withAttributes: [
                .foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                .paragraphStyle: style
            ])
            return true
        }
    }
}

final class WorktreeDragSourceView: WorktreeReferenceDragView {
    var payload: TransferableWorktreeMove? {
        // PERF-1.32: SwiftUI updates this on every layout pass; encode only
        // when the payload changes.
        didSet {
            guard payload != oldValue else { return }
            pasteboardWriter = payload.flatMap(WorktreeDragPasteboardWriter.init)
        }
    }
}

final class RemoteWorktreeDragSourceView: WorktreeReferenceDragView {
    var payload: RemoteWorktreeDragPayload? {
        didSet {
            guard payload != oldValue else { return }
            pasteboardWriter = payload.flatMap(RemoteWorktreeDragPasteboardWriter.init)
        }
    }
}
