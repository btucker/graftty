import AppKit
import SwiftUI

/// Disables AppKit persistent UI restoration (`NSPersistentUI`) on Graftty
/// windows so macOS does not run periodic background bitmap snapshots
/// (`NSPersistentUIWindowSnapshotter`) of terminal and auxiliary windows.
///
/// Graftty manages its own session and window-frame restoration through
/// `AppState` and `WindowFrameTracker`.
///
/// Because `Package.swift` targets macOS 14 (`SceneBuilder` lacks conditional
/// availability branching for macOS 15's `Scene.restorationBehavior`), Graftty
/// enforces `window.isRestorable = false` directly on every hosted `NSWindow`
/// across attach, next-runloop presentation, key/main transitions, and
/// occlusion changes.
enum WindowRestorationPolicy {
    static let quitAlwaysKeepsWindowsKey = "NSQuitAlwaysKeepsWindows"

    /// Registers an app-level default opting out of AppKit's relaunch window
    /// restoration without modifying the user's persistent defaults domain.
    /// Per-window `isRestorable = false` remains authoritative even when
    /// `NSGlobalDomain` sets `NSQuitAlwaysKeepsWindows = true`.
    static func registerDefaults(in defaults: UserDefaults = .standard) {
        defaults.register(defaults: [quitAlwaysKeepsWindowsKey: false])
    }

    /// Marks `window` non-restorable so AppKit skips persistent UI state
    /// encoding and background pixel snapshotting.
    ///
    /// Guards the write on `window.isRestorable` so repeated SwiftUI view
    /// updates and window notifications never trigger redundant AppKit
    /// mutations.
    @MainActor
    static func disableRestoration(on window: NSWindow) {
        if window.isRestorable {
            window.isRestorable = false
        }
    }

    /// Disables AppKit persistent UI restoration on `window` immediately,
    /// re-checks once on the next main-queue turn after SwiftUI finishes
    /// initial presentation, and observes key, main, and occlusion changes
    /// so any later AppKit/SwiftUI re-enable is immediately cleared.
    @MainActor
    static func observeAndDisableRestoration(on window: NSWindow) -> [NSObjectProtocol] {
        disableRestoration(on: window)
        DispatchQueue.main.async { [weak window] in
            if let window {
                disableRestoration(on: window)
            }
        }
        let names: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didBecomeMainNotification,
            NSWindow.didChangeOcclusionStateNotification,
        ]
        return names.map { name in
            NotificationCenter.default.addObserver(
                forName: name,
                object: window,
                queue: .main
            ) { [weak window] _ in
                MainActor.assumeIsolated {
                    if let window {
                        disableRestoration(on: window)
                    }
                }
            }
        }
    }
}

/// Disables AppKit persistent UI restoration on the hosting `NSWindow` across
/// attach, presentation, key/main/occlusion changes, and view updates.
struct WindowRestorationDisabler: NSViewRepresentable {
    func makeNSView(context: Context) -> DisablerNSView {
        DisablerNSView()
    }

    func updateNSView(_ nsView: DisablerNSView, context: Context) {
        if let window = nsView.window {
            WindowRestorationPolicy.disableRestoration(on: window)
        }
    }

    final class DisablerNSView: NSView {
        private weak var observedWindow: NSWindow?
        private var observers: [NSObjectProtocol] = []

        deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if observedWindow !== window || window == nil {
                observers.forEach(NotificationCenter.default.removeObserver)
                observers.removeAll()
                observedWindow = window
                if let window {
                    observers = WindowRestorationPolicy.observeAndDisableRestoration(on: window)
                }
            } else if let window {
                WindowRestorationPolicy.disableRestoration(on: window)
            }
        }
    }
}

extension View {
    /// Opts the hosting `NSWindow` out of AppKit persistent UI restoration
    /// and background window snapshotting.
    func disableWindowRestoration() -> some View {
        background(WindowRestorationDisabler())
    }
}
