#if canImport(UIKit)
import Foundation

/// Holds a weak reference to the live `TerminalInputContainerView` so
/// SwiftUI-side code (e.g., terminal control-bar buttons) can reach into
/// the UIKit container to cancel an active selection per IOS-11.7. The
/// container is owned by the `TerminalPaneView` representable; this box
/// is updated via `captureContainer` while the representable is on screen.
@MainActor
final class TerminalContainerBox {
    weak var view: TerminalInputContainerView?
    var controlAttachmentID: UUID?
    func cancelActiveSelectionIfAny() { view?.cancelActiveSelectionIfAny() }
    func fitTerminalToCurrentSize() { view?.terminalView.fitToSize() }
}
#endif
