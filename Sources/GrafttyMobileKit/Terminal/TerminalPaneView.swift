#if canImport(UIKit)
import GhosttyTerminal
import GrafttyCommandUI
import GrafttyProtocol
import SwiftUI
import UIKit

/// A SwiftUI wrapper around `UITerminalView` backed by an
/// `InMemoryTerminalSession` (no PTY — safe inside App Sandbox).
///
/// `pendingFocusRequests` is the number of not-yet-honored keyboard focus
/// requests; while it is positive the wrapped `UITerminalView` calls
/// `becomeFirstResponder` on each update and reports success via
/// `onFocusRequestsConsumed` so the counter owners can zero it. This lets
/// `SingleSessionView`'s "Show keyboard" button programmatically summon the
/// keyboard without the user having to tap the terminal itself. Passing a
/// pending delta (not a monotonic total) is what keeps a remounted pane —
/// whose fresh `Coordinator` has no memory — from replaying an old,
/// already-honored request and re-summoning a dismissed keyboard (IPAD-8.9).
public struct TerminalPaneView: UIViewRepresentable {
    public struct CommittedSoftwareInput {
        public let insertText: (String) -> Void
        public let insertControlByte: ((UInt8) -> Void)?
        public let deleteBackward: () -> Void

        public init(
            insertText: @escaping (String) -> Void,
            insertControlByte: ((UInt8) -> Void)? = nil,
            deleteBackward: @escaping () -> Void
        ) {
            self.insertText = insertText
            self.insertControlByte = insertControlByte
            self.deleteBackward = deleteBackward
        }
    }

    public struct HardwareKeyboardCommand {
        public let id: String
        public let title: String
        public let input: String
        public let modifierFlags: UIKeyModifierFlags
        public let perform: () -> Void

        public init(
            id: String,
            title: String,
            input: String,
            modifierFlags: UIKeyModifierFlags,
            perform: @escaping () -> Void
        ) {
            self.id = id
            self.title = title
            self.input = input
            self.modifierFlags = modifierFlags
            self.perform = perform
        }
    }

    public let session: InMemoryTerminalSession
    public let controller: TerminalController
    /// The leader's grid, from ownership or a paged checkpoint. The canvas preserves
    /// both dimensions while its presentation fits the available container.
    public let authoritativeGrid: SessionClient.GridSize?
    /// Keeps the first row below top chrome while the scroll viewport fills
    /// the pane. Preview tiles do not reserve interactive chrome space.
    public let reservesTopChromeSpace: Bool
    /// Height of fullscreen floating controls and any input request, excluding
    /// the safe area. Applied only while protecting a lone first line.
    public let topChromeClearance: CGFloat
    public let showsAdditionalHistory: Bool
    public let pendingFocusRequests: Int
    /// Fired once per successful keyboard focus so the owners of the
    /// focus-request counters can mark them consumed.
    public let onFocusRequestsConsumed: (() -> Void)?
    public let committedSoftwareInput: CommittedSoftwareInput?
    public let agentCompletion: AgentCompletionModel?
    public let isAutocorrectionEnabled: Bool
    public let hardwareKeyboardCommands: [HardwareKeyboardCommand]
    /// Governs how frequently `UITerminalView` repaints while no host output
    /// is arriving. `.full` (the default) matches display refresh; `.reduced`
    /// throttles idle repaints. Threaded straight through from
    /// `SessionClient.renderPace` at call sites that have a client.
    public let renderPace: TerminalRenderPace
    /// Invoked on any touch that begins on the terminal surface — local
    /// scrolling and selection render without new host output, so a finger
    /// on the surface must still promote the render pace back to `.full`.
    /// Call sites with a `SessionClient` wire this to `client.wakeRenderer()`.
    public let onUserInteraction: (() -> Void)?
    public let onApplicationScrollRequested: (() -> Void)?
    /// Effective config font used as the starting point for libghostty's
    /// built-in one-point pinch steps.
    public let configuredFontSize: Float?
    /// Present only while this pane owns the display. Follower presentation
    /// zoom must never become the saved worktree font preference.
    public let onFontSizeChange: ((Float) -> Void)?
    /// Forces the terminal view's color-scheme appearance, overriding the
    /// iOS system appearance. Use `.dark` or `.light` when the Ghostty
    /// config specifies an explicit single theme so that libghostty's
    /// `traitCollectionDidChange` → `setColorScheme()` path never
    /// substitutes a system-default theme over the user's choice.
    /// Pass `.unspecified` (the default) when the config uses a
    /// `light:X,dark:Y` pair and should adapt to system appearance.
    public let preferredInterfaceStyle: UIUserInterfaceStyle
    /// Invoked when the user taps **Paste** in the long-press menu.
    /// `RootView` wires this to read `UIPasteboard.general.string` and
    /// forward to `SessionClient.sendPaste(_:)`. (IOS-11.8)
    /// Returns whether anything was sent.
    public let onPasteRequested: (() -> Bool)?
    /// Reports each time the user puts something into this terminal.
    public let onUserInput: (() -> Void)?
    /// Files a paste or drop saved on this device, for the pane's host
    /// (IOS-11.36). Nil discards them rather than typing their device paths.
    /// Returns whether the host is taking them.
    public let onFilesPasted: (([URL]) -> Bool)?
    /// Whether this device controls the pane, so its host receives what the
    /// terminal takes in.
    public let isTerminalOwner: Bool
    public let onBackRequested: (() -> Void)?
    /// Captures the live `TerminalInputContainerView` so the SwiftUI
    /// layer can call `cancelActiveSelectionIfAny()` from elsewhere
    /// (e.g., terminal control-bar buttons) per IOS-11.7.
    public let captureContainer: ((TerminalInputContainerView) -> Void)?
    public let retainedContainer: TerminalInputContainerView?
    public let onExplainSelection: ((String) -> Void)?
    /// Opens a link on this device: one that the terminal reports, or a localhost link's Open Link action.
    public let onOpenURL: ((URL) -> Void)?
    /// Opens a link in Chrome on the pane's host.
    public let onOpenURLOnHost: ((URL) -> Void)?
    /// Change when the origin or owner changes to invalidate captured menu actions.
    public let linkContext: AnyHashable?
    /// The host's name, shown on the link action that opens a link there.
    public let hostLabel: String?

    public init(
        session: InMemoryTerminalSession,
        controller: TerminalController,
        authoritativeGrid: SessionClient.GridSize? = nil,
        reservesTopChromeSpace: Bool = false,
        topChromeClearance: CGFloat = 68,
        showsAdditionalHistory: Bool = false,
        pendingFocusRequests: Int = 0,
        onFocusRequestsConsumed: (() -> Void)? = nil,
        committedSoftwareInput: CommittedSoftwareInput? = nil,
        agentCompletion: AgentCompletionModel? = nil,
        isAutocorrectionEnabled: Bool = false,
        hardwareKeyboardCommands: [HardwareKeyboardCommand] = [],
        renderPace: TerminalRenderPace = .full,
        onUserInteraction: (() -> Void)? = nil,
        onApplicationScrollRequested: (() -> Void)? = nil,
        configuredFontSize: Float? = nil,
        onFontSizeChange: ((Float) -> Void)? = nil,
        preferredInterfaceStyle: UIUserInterfaceStyle = .unspecified,
        onPasteRequested: (() -> Bool)? = nil,
        onUserInput: (() -> Void)? = nil,
        onFilesPasted: (([URL]) -> Bool)? = nil,
        isTerminalOwner: Bool = false,
        onBackRequested: (() -> Void)? = nil,
        captureContainer: ((TerminalInputContainerView) -> Void)? = nil,
        retainedContainer: TerminalInputContainerView? = nil,
        onExplainSelection: ((String) -> Void)? = nil,
        onOpenURL: ((URL) -> Void)? = nil,
        onOpenURLOnHost: ((URL) -> Void)? = nil,
        linkContext: AnyHashable? = nil,
        hostLabel: String? = nil
    ) {
        self.session = session
        self.controller = controller
        self.authoritativeGrid = authoritativeGrid
        self.reservesTopChromeSpace = reservesTopChromeSpace
        self.topChromeClearance = topChromeClearance
        self.showsAdditionalHistory = showsAdditionalHistory
        self.pendingFocusRequests = pendingFocusRequests
        self.onFocusRequestsConsumed = onFocusRequestsConsumed
        self.committedSoftwareInput = committedSoftwareInput
        self.agentCompletion = agentCompletion
        self.isAutocorrectionEnabled = isAutocorrectionEnabled
        self.hardwareKeyboardCommands = hardwareKeyboardCommands
        self.renderPace = renderPace
        self.onUserInteraction = onUserInteraction
        self.onApplicationScrollRequested = onApplicationScrollRequested
        self.configuredFontSize = configuredFontSize
        self.onFontSizeChange = onFontSizeChange
        self.preferredInterfaceStyle = preferredInterfaceStyle
        self.onPasteRequested = onPasteRequested
        self.onUserInput = onUserInput
        self.onFilesPasted = onFilesPasted
        self.isTerminalOwner = isTerminalOwner
        self.onBackRequested = onBackRequested
        self.captureContainer = captureContainer
        self.retainedContainer = retainedContainer
        self.onExplainSelection = onExplainSelection
        self.onOpenURL = onOpenURL
        self.onOpenURLOnHost = onOpenURLOnHost
        self.linkContext = linkContext
        self.hostLabel = hostLabel
    }

    public func makeCoordinator() -> Coordinator { Coordinator() }

    public final class Coordinator {
        let controlAttachmentID = UUID()
        /// Fired once per successful keyboard focus so the counter owners
        /// can zero the pending count. Consumption lives with the counters
        /// (not here) because this Coordinator dies with the representable
        /// while the counters survive remounts (IPAD-8.9).
        var onFocusRequestsConsumed: (() -> Void)?

        private var hasPendingFocusRequest = false
        private var isWaitingToBeUncovered = false

        func applyFocusRequest(_ pendingRequests: Int, to view: TerminalInputContainerView) {
            hasPendingFocusRequest = pendingRequests > 0
            guard hasPendingFocusRequest else { return }
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let view else { return }
                self.focusOnceUncovered(view)
            }
        }

        private func focusOnceUncovered(_ view: TerminalInputContainerView, afterWaiting: Bool = false) {
            guard hasPendingFocusRequest, !isWaitingToBeUncovered,
                  view.controlAttachmentID == controlAttachmentID else { return }
            guard view.isCovered else {
                let userChoseAnotherField = afterWaiting && view.window?.focusedResponder is UITextInput
                if userChoseAnotherField || view.focusKeyboardInput() { onFocusRequestsConsumed?() }
                return
            }
            // UIKit doesn't announce when a view controller's presentation ends.
            isWaitingToBeUncovered = true
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self, weak view] in
                guard let self else { return }
                self.isWaitingToBeUncovered = false
                if let view { self.focusOnceUncovered(view, afterWaiting: true) }
            }
        }
    }

    public func makeUIView(context: Context) -> TerminalPaneHost {
        let host = TerminalPaneHost(container: retainedContainer ?? TerminalInputContainerView())
        updateUIView(host, context: context)
        return host
    }

    public func updateUIView(_ host: TerminalPaneHost, context: Context) {
        host.onEnterWindow = { [coordinator = context.coordinator] view in
            view.controlAttachmentID = coordinator.controlAttachmentID
            apply(to: view, coordinator: coordinator)
        }
        // A page that is not on screen yet, or whose terminal another page took, changes nothing.
        guard host.container.controlAttachmentID == context.coordinator.controlAttachmentID else { return }
        apply(to: host.container, coordinator: context.coordinator)
    }

    private func apply(to view: TerminalInputContainerView, coordinator: Coordinator) {
        view.overrideUserInterfaceStyle = preferredInterfaceStyle
        view.reservesTopChromeSpace = reservesTopChromeSpace
        view.topChromeClearance = topChromeClearance
        view.authoritativeGrid = authoritativeGrid
        view.snapshotScrollView.showsAdditionalHistory = showsAdditionalHistory
        view.terminalView.controller = controller
        view.terminalView.configuration = TerminalSurfaceOptions(backend: .inMemory(session))
        view.scrollbackSession = session
        view.agentCompletion = agentCompletion
        view.terminalView.isAutocorrectionEnabled = isAutocorrectionEnabled
        view.committedSoftwareInput = committedSoftwareInput
        view.hardwareKeyboardCommands = hardwareKeyboardCommands
        view.terminalView.renderPace = renderPace
        view.onUserInteraction = onUserInteraction
        view.onApplicationScrollRequested = onApplicationScrollRequested
        view.configureFontSizeObservation(
            initialFontSize: configuredFontSize,
            onChange: onFontSizeChange
        )
        view.onPasteRequested = onPasteRequested
        view.onUserInput = onUserInput
        view.onFilesPasted = onFilesPasted
        view.isTerminalOwner = isTerminalOwner
        view.onBackRequested = onBackRequested
        view.onExplainSelection = onExplainSelection
        view.openURL = onOpenURL ?? { _ in }
        view.openURLOnHost = onOpenURLOnHost ?? { _ in }
        view.linkContext = linkContext
        view.hostLabel = hostLabel
        coordinator.onFocusRequestsConsumed = onFocusRequestsConsumed
        captureContainer?(view)
        coordinator.applyFocusRequest(pendingFocusRequests, to: view)
    }
}

/// Holds a terminal that pages take from each other. When a window changes
/// width, SwiftUI makes the new page twice and throws one copy away, so a page
/// takes the terminal only when it enters a window (IPAD-2.34).
public final class TerminalPaneHost: UIView {
    let container: TerminalInputContainerView
    /// Gives the container this page's controls. They can be lost while the page is off screen.
    var onEnterWindow: ((TerminalInputContainerView) -> Void)?

    init(container: TerminalInputContainerView) {
        self.container = container
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override public func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        onEnterWindow?(container)
        if container.superview !== self { addSubview(container) }
    }

    override public func layoutSubviews() {
        super.layoutSubviews()
        if container.superview === self { container.frame = bounds }
    }
}
#endif
