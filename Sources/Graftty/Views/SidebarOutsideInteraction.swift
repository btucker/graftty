import AppKit
import SwiftUI

/// Goes behind the sidebar to report a click or key press meant for the rest of its window.
struct SidebarOutsideInteraction: NSViewRepresentable {
    let isObserving: Bool
    let onInteraction: () -> Void

    func makeNSView(context: Context) -> SidebarOutsideInteractionView { SidebarOutsideInteractionView() }

    func updateNSView(_ view: SidebarOutsideInteractionView, context: Context) {
        view.onInteraction = onInteraction
        view.isObserving = isObserving
    }

    static func dismantleNSView(_ view: SidebarOutsideInteractionView, coordinator: ()) {
        view.isObserving = false
    }
}

final class SidebarOutsideInteractionView: NSView {
    var onInteraction: () -> Void = {}
    private var monitor: Any?

    var isObserving = false {
        didSet {
            guard isObserving != oldValue else { return }
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = isObserving ? NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]
            ) { [weak self] event in
                self?.observe(event)
                return event
            } : nil
        }
    }

    isolated deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func observe(_ event: NSEvent) {
        guard let window, event.window === window, isOutside(event, in: window) else { return }
        onInteraction()
    }

    private func isOutside(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard event.type == .keyDown else { return !containsWindowPoint(event.locationInWindow) }
        guard !event.modifierFlags.contains(.command), let focused = window.firstResponder as? NSView else { return false }
        let frame = focused.convert(focused.bounds, to: nil)
        return !containsWindowPoint(CGPoint(x: frame.midX, y: frame.midY))
    }

    /// The title bar above this view is in the sidebar's column.
    private func containsWindowPoint(_ point: CGPoint) -> Bool {
        (bounds.minX..<bounds.maxX).contains(convert(point, from: nil).x)
    }
}
