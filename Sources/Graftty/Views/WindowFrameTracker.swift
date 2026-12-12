import SwiftUI
import AppKit

/// Attach to a view to restore and track its window's frame.
///
/// On first attach to a window, applies `initialFrame` to the window — unless
/// that frame is off-screen, in which case the OS's automatic window placement
/// is used instead (avoids the classic "my saved position points to a monitor I
/// no longer have plugged in" bug).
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
        private weak var window: NSWindow?
        private var didApplyInitialFrame = false
        /// Visible frames of the connected screens.
        private let screens: () -> [CGRect]
        private let settleInterval: TimeInterval
        /// Where display reconfigurations are announced; tests pass their own.
        private let displayChanges: NotificationCenter
        private var displayObserver: NSObjectProtocol?
        private var settleTask: Task<Void, Never>?
        /// The last frame the user chose, as opposed to one AppKit or this
        /// tracker imposed.
        private var userFrame: CGRect?
        /// A frame this tracker set; its resize and move notifications are
        /// not the user's.
        private var appliedFrame: CGRect?

        init(
            initialFrame: CGRect?,
            onFrameChange: @escaping (CGRect) -> Void,
            debounceInterval: TimeInterval,
            onAttach: @escaping (NSWindow) -> Bool = { _ in true },
            onDetach: @escaping (NSWindow) -> Void = { _ in },
            screens: @escaping () -> [CGRect] = { NSScreen.screens.map(\.visibleFrame) },
            settleInterval: TimeInterval = 1,
            displayChanges: NotificationCenter = .default
        ) {
            self.initialFrame = initialFrame
            self.onFrameChange = onFrameChange
            self.debounceInterval = debounceInterval
            self.onAttach = onAttach
            self.onDetach = onDetach
            self.screens = screens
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
            let resize = nc.addObserver(
                forName: NSWindow.didResizeNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleFrameChange() }
            }
            let move = nc.addObserver(
                forName: NSWindow.didMoveNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleFrameChange() }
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
            observers = [resize, move, close] + restorationObservers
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
            guard let fitted = Self.constrained(frame, to: screens()) else {
                // Saved frame is on a monitor that's no longer attached.
                // Leave the window where SwiftUI/AppKit placed it.
                return
            }
            apply(fitted, to: window)
        }

        private func apply(_ frame: CGRect, to window: NSWindow) {
            appliedFrame = frame
            window.setFrame(frame, display: true)
        }

        /// @spec LAYOUT-5.6
        /// AppKit is about to move the window off a display that left, or
        /// has a display back. Drop what it reported meanwhile and decide
        /// once the screens stop changing.
        private func screensDidChange() {
            pendingTask?.cancel()
            pendingTask = nil
            pendingFrame = nil
            settleTask?.cancel()
            settleTask = Task { [weak self] in
                guard let self else { return }
                try? await Task.sleep(for: .seconds(self.settleInterval))
                if Task.isCancelled { return }
                self.settleTask = nil
                self.restoreUserFrame()
            }
        }

        /// Puts the user's frame back where a screen can show it; otherwise
        /// keeps AppKit's placement, made to fit the screen it is on.
        private func restoreUserFrame() {
            guard let window else { return }
            let screens = screens()
            let target = userFrame.flatMap { Self.constrained($0, to: screens) }
                ?? Self.constrained(window.frame, to: screens)
            guard let target, target != window.frame else { return }
            apply(target, to: window)
        }

        /// @spec LAYOUT-5.5
        /// The frame moved and, if needed, shrunk to lie inside the visible
        /// frame of the screen it overlaps most; nil when no screen shows
        /// enough of it to grab (see `frameIsVisibleOnAnyScreen`).
        static func constrained(_ frame: CGRect, to screens: [CGRect]) -> CGRect? {
            let minOverlap: CGFloat = 40
            let best = screens
                .map { (screen: $0, overlap: $0.intersection(frame)) }
                .filter { $0.overlap.width >= minOverlap && $0.overlap.height >= minOverlap }
                .max { $0.overlap.width * $0.overlap.height < $1.overlap.width * $1.overlap.height }
            guard let screen = best?.screen else { return nil }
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
            constrained(frame, to: NSScreen.screens.map(\.visibleFrame)) != nil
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
            // A pending frame dropped by a display change never becomes the
            // user's.
            userFrame = frame
            onFrameChange(frame)
        }

        deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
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
