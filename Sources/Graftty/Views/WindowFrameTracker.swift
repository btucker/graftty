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
/// After launch, AppKit owns placement across display changes. The
/// tracker only records the resulting windowed frame.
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

        init(
            initialFrame: CGRect?,
            onFrameChange: @escaping (CGRect) -> Void,
            debounceInterval: TimeInterval,
            onAttach: @escaping (NSWindow) -> Bool = { _ in true },
            onDetach: @escaping (NSWindow) -> Void = { _ in }
        ) {
            self.initialFrame = initialFrame
            self.onFrameChange = onFrameChange
            self.debounceInterval = debounceInterval
            self.onAttach = onAttach
            self.onDetach = onDetach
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
            observers = [resize, move, close] + restorationObservers
        }

        func detach() {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers.removeAll()
            pendingTask?.cancel()
            pendingTask = nil
            pendingFrame = nil
            if let window {
                self.window = nil
                onDetach(window)
            }
        }

        private func applyInitialFrameIfNeeded(to window: NSWindow) {
            guard !didApplyInitialFrame, let frame = initialFrame else { return }
            didApplyInitialFrame = true
            guard !window.styleMask.contains(.fullScreen),
                  let fitted = Self.constrained(frame, to: NSScreen.screens.map(\.visibleFrame)) else { return }
            window.setFrame(fitted, display: true)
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
            guard let window, !window.styleMask.contains(.fullScreen) else { return }
            pendingTask?.cancel()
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
            onFrameChange(frame)
        }

        deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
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
