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
/// `becomeFirstResponder` on each `updateUIView` and reports success via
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
    public let onPasteRequested: (() -> Void)?
    /// Files a paste or drop saved on this device, for the pane's host
    /// (IOS-11.36). Nil discards them rather than typing their device paths.
    public let onFilesPasted: (([URL]) -> Void)?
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
        onPasteRequested: (() -> Void)? = nil,
        onFilesPasted: (([URL]) -> Void)? = nil,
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
        self.onFilesPasted = onFilesPasted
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

    public func makeUIView(context: Context) -> TerminalInputContainerView {
        let view = retainedContainer ?? TerminalInputContainerView()
        view.controlAttachmentID = context.coordinator.controlAttachmentID
        apply(to: view, coordinator: context.coordinator)
        return view
    }

    public func updateUIView(_ view: TerminalInputContainerView, context: Context) {
        // An outgoing route can update after another route adopts the container.
        guard view.controlAttachmentID == context.coordinator.controlAttachmentID else { return }
        apply(to: view, coordinator: context.coordinator)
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
        view.onFilesPasted = onFilesPasted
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
#endif
