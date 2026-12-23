import SwiftUI
import AppKit

/// Attach to a view to restore and track its window's frame.
///
/// On first attach, fits the saved frame to the available screens. If no
/// screen shows enough of it, leaves the window where AppKit placed it.
///
/// After attach, subscribes to `didResize` and `didMove` notifications and
/// reports frame changes via `onFrameChange`, debounced so rapid drags don't
/// generate a flood of writes.
///
/// A display being plugged in or unplugged makes AppKit move and shrink the
/// window on its own. Those frames are not the user's choice, so they are not
/// reported; once the displays settle, the user's last frame is put back if
/// a screen can show it.
struct WindowFrameTracker: NSViewRepresentable {
    let initialFrame: CGRect?
    let debounceInterval: TimeInterval
    let onFrameChange: (CGRect) -> Void
    let onAttach: (NSWindow) -> Bool
    let onDetach: (NSWindow) -> Void

    init(
        initialFrame: CGRect? = nil,
        debounceInterval: TimeInterval = 0.25,
        onAttach: @escaping (NSWindow) -> Bool,
        onDetach: @escaping (NSWindow) -> Void,
        onFrameChange: @escaping (CGRect) -> Void
    ) {
        self.initialFrame = initialFrame
        self.debounceInterval = debounceInterval
        self.onAttach = onAttach
        self.onDetach = onDetach
        self.onFrameChange = onFrameChange
    }

    func makeNSView(context: Context) -> NSView {
        let view = TrackerNSView()
        view.coordinator = context.coordinator
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let window = nsView.window {
            WindowRestorationPolicy.disableRestoration(on: window)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(
            initialFrame: initialFrame,
            onFrameChange: onFrameChange,
            debounceInterval: debounceInterval,
            onAttach: onAttach,
            onDetach: onDetach
        )
    }

    struct Display: Equatable {
        /// The whole display, which a full-screen window covers.
        let frame: CGRect
        /// The part left over by the menu bar and Dock.
        let visibleFrame: CGRect

        static var connected: [Display] {
            NSScreen.screens.map { Display(frame: $0.frame, visibleFrame: $0.visibleFrame) }
        }
    }

    @MainActor
    final class Coordinator {
        var initialFrame: CGRect?
        private let onFrameChange: (CGRect) -> Void
        private let debounceInterval: TimeInterval
        private let onAttach: (NSWindow) -> Bool
        private let onDetach: (NSWindow) -> Void
        private var observers: [NSObjectProtocol] = []
        private var pendingTask: Task<Void, Never>?
        private var pendingFrame: CGRect?
        /// A display may disappear between a drag and its debounced save.
        private var gestureDisplays: [Display]?
        private weak var window: NSWindow?
        private var didApplyInitialFrame = false
        private let displays: () -> [Display]
        private let settleInterval: TimeInterval
        /// Where display reconfigurations are announced; tests pass their own.
        private let displayChanges: NotificationCenter
        private var displayObserver: NSObjectProtocol?
        private var settleTask: Task<Void, Never>?
        /// The last frame the user chose, as opposed to one AppKit or this
        /// tracker imposed.
        private var userFrame: CGRect?
        /// Full display bounds at the time of the user's choice. A Dock
        /// change alters visible bounds without moving the display.
        private var userDisplayFrames: [CGRect] = []
        /// A frame this tracker set; its resize and move notifications are
        /// not the user's.
        private var appliedFrame: CGRect?

        init(
            initialFrame: CGRect?,
            onFrameChange: @escaping (CGRect) -> Void,
            debounceInterval: TimeInterval,
            onAttach: @escaping (NSWindow) -> Bool = { _ in true },
            onDetach: @escaping (NSWindow) -> Void = { _ in },
            displays: @escaping () -> [Display] = { Display.connected },
            settleInterval: TimeInterval = 1,
            displayChanges: NotificationCenter = .default
        ) {
            self.initialFrame = initialFrame
            self.onFrameChange = onFrameChange
            self.debounceInterval = debounceInterval
            self.onAttach = onAttach
            self.onDetach = onDetach
            self.displays = displays
            self.settleInterval = settleInterval
            self.displayChanges = displayChanges
        }

        func attach(to window: NSWindow) {
            guard self.window !== window else { return }
            detach()
            self.window = window
            window.tabbingMode = .disallowed
            let restorationObservers = WindowRestorationPolicy.observeAndDisableRestoration(on: window)

            if onAttach(window) { applyInitialFrameIfNeeded(to: window) }

            let nc = NotificationCenter.default
            let changes = [NSWindow.didResizeNotification, NSWindow.didMoveNotification].map { name in
                nc.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.scheduleFrameChange() }
                }
            }
            let gestures = [NSWindow.willMoveNotification, NSWindow.willStartLiveResizeNotification].map { name in
                nc.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        // Let the following move/resize notifications save the new frame.
                        guard let self else { return }
                        self.settleTask?.cancel()
                        self.settleTask = nil
                        self.appliedFrame = nil
                        self.gestureDisplays = self.displays()
                    }
                }
            }
            let close = nc.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.reportPendingFrame()
                    self?.detach()
                }
            }
            let screensChanged = displayChanges.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.screensDidChange() }
            }
            observers = changes + gestures + [close] + restorationObservers
            displayObserver = screensChanged
        }

        func detach() {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers.removeAll()
            displayObserver.map(displayChanges.removeObserver)
            displayObserver = nil
            pendingTask?.cancel()
            pendingTask = nil
            pendingFrame = nil
            gestureDisplays = nil
            userFrame = nil
            userDisplayFrames = []
            appliedFrame = nil
            settleTask?.cancel()
            settleTask = nil
            if let window {
                self.window = nil
                onDetach(window)
            }
        }

        private func applyInitialFrameIfNeeded(to window: NSWindow) {
            guard !didApplyInitialFrame, let frame = initialFrame else { return }
            didApplyInitialFrame = true
            userFrame = frame
            let screens = displays()
            guard let fitted = Self.constrained(frame, to: screens.map(\.visibleFrame)) else {
                // Saved frame is on a monitor that's no longer attached.
                // Leave the window where SwiftUI/AppKit placed it.
                return
            }
            // A saved frame has no display history. Only associate it with
            // these screens if it actually fits here without adjustment.
            if fitted == frame { userDisplayFrames = screens.map(\.frame).filter { $0.intersects(frame) } }
            apply(fitted, to: window)
        }

        private func apply(_ frame: CGRect, to window: NSWindow) {
            window.setFrame(frame, display: true)
            // AppKit can adjust the request. Ignore delayed notifications
            // for the resulting frame as well as those during setFrame.
            appliedFrame = window.frame
        }

        /// @spec LAYOUT-5.6
        /// AppKit is about to move the window off a display that left, or
        /// has a display back. Drop what it reported meanwhile and decide
        /// once the screens stop changing.
        private func screensDidChange() {
            pendingTask?.cancel()
            pendingTask = nil
            // A second display notification can beat the drag's debounce.
            if gestureDisplays != nil { reportPendingFrame() }
            gestureDisplays = nil
            pendingFrame = nil
            settleTask?.cancel()
            settleTask = Task { [weak self] in
                guard let self else { return }
                try? await Task.sleep(for: .seconds(self.settleInterval))
                if Task.isCancelled { return }
                self.restoreUserFrame()
                self.settleTask = nil
            }
        }

        /// Keep the exact placement on unchanged displays, including any
        /// intentional overhang. Otherwise fit the window to what remains.
        private func restoreUserFrame() {
            guard let window, !window.styleMask.contains(.fullScreen) else { return }
            let screens = displays()
            let visible = screens.map(\.visibleFrame)
            let target = userFrame.flatMap { frame in
                if !userDisplayFrames.isEmpty, userDisplayFrames.allSatisfy(screens.map(\.frame).contains) {
                    return frame
                }
                return Self.constrained(frame, to: visible)
            } ?? Self.constrained(window.frame, to: visible)
            guard let target, target != window.frame else { return }
            apply(target, to: window)
        }

        /// @spec LAYOUT-5.5
        /// Keep frames covered by several screens. Fit a partly hidden
        /// frame to its best screen, or reject it if too little is visible.
        static func constrained(_ frame: CGRect, to screens: [CGRect]) -> CGRect? {
            let best = screens
                .map { (screen: $0, overlap: $0.intersection(frame)) }
                .filter { enoughOverlap($0.overlap) }
                .max { $0.overlap.width * $0.overlap.height < $1.overlap.width * $1.overlap.height }
            guard let screen = best?.screen else { return nil }
            if screen.contains(frame) { return frame }
            if screens.count > 1 {
                // A bounding box would also include gaps between displays.
                let visible = CGMutablePath()
                visible.addRects(screens)
                if CGPath(rect: frame, transform: nil).subtracting(visible).isEmpty { return frame }
            }
            let width = min(frame.width, screen.width)
            let height = min(frame.height, screen.height)
            let x = min(max(frame.minX, screen.minX), screen.maxX - width)
            let y = min(max(frame.minY, screen.minY), screen.maxY - height)
            return CGRect(x: x, y: y, width: width, height: height)
        }

        /// A frame is "visible" if it overlaps any connected screen's visible
        /// frame by at least 40pt in each dimension — enough to see the
        /// title bar and grab it.
        static func frameIsVisibleOnAnyScreen(_ frame: CGRect) -> Bool {
            NSScreen.screens.contains { enoughOverlap($0.visibleFrame.intersection(frame)) }
        }

        private static func enoughOverlap(_ overlap: CGRect) -> Bool {
            overlap.width >= 40 && overlap.height >= 40
        }

        private func scheduleFrameChange() {
            guard let window, settleTask == nil, window.frame != appliedFrame else { return }
            pendingTask?.cancel()
            appliedFrame = nil
            pendingFrame = window.frame
            pendingTask = Task { [weak self] in
                guard let self else { return }
                try? await Task.sleep(for: .seconds(self.debounceInterval))
                if Task.isCancelled { return }
                self.reportPendingFrame()
            }
        }

        private func reportPendingFrame() {
            guard let frame = pendingFrame else { return }
            pendingFrame = nil
            let screens = gestureDisplays ?? displays()
            gestureDisplays = nil
            userFrame = frame
            userDisplayFrames = screens.map(\.frame).filter { $0.intersects(frame) }
            onFrameChange(frame)
        }

        deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
            displayObserver.map(displayChanges.removeObserver)
            settleTask?.cancel()
        }
    }

    private final class TrackerNSView: NSView {
        var coordinator: Coordinator?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { coordinator?.attach(to: window) }
            else { coordinator?.detach() }
        }
    }
}

extension View {
    /// Restore and observe the host window's frame. On first attach, applies
    /// `initialFrame` to the window (if visible on any screen). After attach,
    /// reports frame changes via `onChange`, debounced.
    func trackWindowFrame(
        initialFrame: CGRect?,
        debounceInterval: TimeInterval = 0.25,
        onAttach: @escaping (NSWindow) -> Bool,
        onDetach: @escaping (NSWindow) -> Void,
        onChange: @escaping (CGRect) -> Void
    ) -> some View {
        background(
            WindowFrameTracker(
                initialFrame: initialFrame,
                debounceInterval: debounceInterval,
                onAttach: onAttach,
                onDetach: onDetach,
                onFrameChange: onChange
            )
        )
    }
}
