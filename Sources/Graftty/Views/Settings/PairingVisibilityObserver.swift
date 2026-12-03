import AppKit
import SwiftUI

/// Feeds `PairingVisibility` from the window the Devices pane is in: whether
/// that window can be seen, whether the screen is locked, and whether the
/// person is using it. Removing the view reports the pane as closed.
struct PairingVisibilityObserver: NSViewRepresentable {
    let visibility: PairingVisibility

    func makeNSView(context: Context) -> NSView { ObserverView(visibility: visibility) }
    func updateNSView(_ nsView: NSView, context: Context) {}
    static func dismantleNSView(_ nsView: NSView, coordinator: ()) { (nsView as? ObserverView)?.stop() }

    /// A window counts as on screen when it is visible, not minimized and not fully covered.
    static func isOnScreen(isVisible: Bool, isMiniaturized: Bool, occluded: Bool) -> Bool {
        isVisible && !isMiniaturized && !occluded
    }

    private final class ObserverView: NSView {
        private let visibility: PairingVisibility
        private var observers: [NSObjectProtocol] = []
        private var distributedObservers: [NSObjectProtocol] = []
        private var eventMonitor: Any?
        private var timer: Timer?

        init(visibility: PairingVisibility) {
            self.visibility = visibility
            super.init(frame: .zero)
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // Deferred: this can run inside a SwiftUI update pass.
            DispatchQueue.main.async { [weak self] in self?.attach() }
        }

        private func attach() {
            stopObserving()
            guard let window else {
                visibility.update(paneShown: false, windowOnScreen: false)
                return
            }
            let center = NotificationCenter.default
            for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                         NSWindow.didDeminiaturizeNotification, NSWindow.willCloseNotification,
                         NSWindow.didBecomeKeyNotification] {
                observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] note in
                    MainActor.assumeIsolated { self?.report(closing: note.name == NSWindow.willCloseNotification) }
                })
            }
            for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
                observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.report(closing: false) }
                })
            }
            let distributed = DistributedNotificationCenter.default()
            for (name, locked) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)] {
                distributedObservers.append(distributed.addObserver(forName: .init(name), object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.visibility.update(screenLocked: locked) }
                })
            }
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .keyDown, .scrollWheel]) { [weak self] event in
                if let self, event.window === self.window { self.visibility.noteInteraction() }
                return event
            }
            let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.visibility.tick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
            visibility.update(paneShown: true)
            report(closing: false)
        }

        private func report(closing: Bool) {
            guard let window, !closing else {
                visibility.update(windowOnScreen: false)
                return
            }
            visibility.update(windowOnScreen: PairingVisibilityObserver.isOnScreen(
                isVisible: window.isVisible && !NSApp.isHidden, isMiniaturized: window.isMiniaturized,
                occluded: !window.occlusionState.contains(.visible)))
        }

        func stop() {
            stopObserving()
            visibility.update(paneShown: false, windowOnScreen: false)
        }

        private func stopObserving() {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            distributedObservers.forEach(DistributedNotificationCenter.default().removeObserver)
            distributedObservers = []
            if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
            eventMonitor = nil
            timer?.invalidate()
            timer = nil
        }
    }
}
