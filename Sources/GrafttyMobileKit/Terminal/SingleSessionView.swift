import GrafttyProtocol

#if canImport(UIKit)
import GhosttyTerminal
import UniformTypeIdentifiers
import GrafttyCommandUI
import SwiftUI

/// Let SwiftUI build each large part of the terminal in a separate body pass.
/// In debug builds, composing the viewport, chrome and session modifiers inline
/// keeps their temporary values on the stack together, exceeding the iPhone's
/// main-thread stack during navigation. Store only the builder between passes.
private struct SessionLayer<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View { content() }
}

/// Fullscreen terminal view for one session. Owns the authenticated terminal
/// channel and `InMemoryTerminalSession`; transient `.inactive` phases preserve
/// both, while `.background` closes transport but keeps the mounted terminal
/// session alive. Once `.active` and unlocked, the same client re-dials without
/// freeing and remounting Ghostty's renderer during a QuartzCore transaction.
@MainActor
struct SingleSessionView: View {
    static let sessionRole: SessionClient.Role = .fullscreen
    static let autocorrectionDefaultsKey = "GrafttyMobile.terminalAutocorrectionEnabled"

    enum TerminalControlBarItem: String, Hashable {
        case escape
        case tab
        case stickyControl
        case shift
        case controlC
        case controlD
        case navigationDivider
        case left
        case down
        case up
        case right
        case returnDivider
        case submitReturn
        case literalLineFeed
        case autocorrection
        case hideKeyboard
    }

    static let terminalControlBarItems: [TerminalControlBarItem] = [
        .escape,
        .tab,
        .stickyControl,
        .shift,
        .controlC,
        .controlD,
        .navigationDivider,
        .left,
        .down,
        .up,
        .right,
        .returnDivider,
        .submitReturn,
        .literalLineFeed,
        .autocorrection,
        .hideKeyboard,
    ]

    let step: SessionStep
    @Binding var navigationPath: NavigationPath
    /// True for the iPhone compact path (fullscreen route via
    /// NavigationStack push) where the back button and edge-to-edge bleed
    /// belong; false when this view lives inside the iPad
    /// `NavigationSplitView` detail column, where the system already owns
    /// chrome for back-navigation and a hidden navigation bar would also
    /// hide the sidebar-toggle button — leaving no way to re-show a
    /// collapsed sidebar (IPAD-1.7).
    let isFullScreen: Bool
    let showsProjectRail: Bool
    /// RootView's coordinator, from the environment on BOTH size classes,
    /// so `openTerminal()` can negotiate (or reuse) the per-host
    /// `RemoteHostConnection` for SSH-over-WebRTC. `nil` exists only in
    /// preview and narrowly scoped test contexts; production refuses the
    /// dial when pairing is absent or negotiation fails.
    @Environment(\.remoteConnectionCoordinator) private var coordinator
    @Environment(\.multiHostFeed) private var multiHostFeed
    /// Not-yet-honored focus requests owned by app-scoped state (the iPad
    /// layout passes `appState.pendingFocusRequests`). A pending delta, not
    /// a monotonic total, so view recreation cannot replay honored requests.
    let externalPendingFocusRequests: Int
    /// Zeroes the external pending count after a successful keyboard focus
    /// (the iPad layout wires this to `appState.consumeFocusRequests()`).
    let onExternalFocusRequestsConsumed: (() -> Void)?
    let ghosttyCommandContext: MobileGhosttyCommandContext?
    /// Regular-width iPad mounts one real `SingleSessionView` per pane. Only
    /// the selected pane may own UIKit keyboard input and app shortcuts.
    private let parentPaneFocused: Bool
    private var isPaneFocused: Bool { parentPaneFocused && !terminalSheet.isPresented }
    private let isTerminalSheet: Bool
    @State private var decision = WorktreeDecisionPresentation()
    @State private var terminalSheet = CompactTerminalPresentation()
    @State private var agentLink: MobileAgentLink?
    @State private var terminalSheetWorktree: WorktreePanes?
    @State private var agentLaunchSelection = CompactAgentLaunchSelection()
    /// IPAD-2.26: contained routes keep the home-indicator inset, so their
    /// keyboard padding subtracts the gap between the window bottom and the
    /// content bottom. A safe-area inset alone would include the keyboard.
    @State private var windowBottom: CGFloat = 0
    @State private var containedContentBottom: CGFloat = 0
    /// The terminal's bottom edge, which rises with the keyboard and its control bar.
    @State private var terminalContentBottom: CGFloat = 0
    @State private var topSafeAreaInset: CGFloat = 0
    @State private var compactHeaderHeight: CGFloat = 0
    @State private var inputRequestHeight: CGFloat = 0
    @State private var visitStripHeight: CGFloat = 0
    /// What sits under the header's controls and must not cover terminal rows.
    private var headerBannerHeight: CGFloat { max(inputRequestHeight, visitStripHeight) }
    private var containerBottomInset: CGFloat { max(0, windowBottom - containedContentBottom) }
    private var isCompactShellRoute: Bool { compactWorkspace != nil && sessionAgent == nil }
    /// Embedded panes let their shared multi-pane parent manage the keyboard
    /// inset once for the whole split tree.
    let isEmbeddedPane: Bool
    private let embeddedPaneHeader: AnyView?
    /// Shown under an embedded pane's tabs, such as an input request.
    private let embeddedPaneBanner: AnyView?
    /// The agent whose Chat the iPad workspace shows in this pane, or nil for its terminal.
    private let embeddedChatAgent: AgentSessionInfo?
    private let onEmbeddedShowTerminal: (AgentTerminalVisit.Reason) -> Void
    /// Says why an embedded agent shows its terminal while the others show Chat.
    private let embeddedTerminalVisit: AnyView?
    /// Reports each time the user puts something into this terminal.
    private let onUserInput: (() -> Void)?
    /// The iPad workspace's model for this tab, which outlives a tab change.
    private let embeddedChatModel: AgentChatModel?
    /// Kept while Terminal shows, so the draft is here on the way back.
    @State private var whyRequest: TerminalWhyRequest?
    @State private var ownChatModel = AgentChatModel()
    @Environment(\.mobileChatModels) private var chatModels
    private var chatModel: AgentChatModel {
        guard let path = step.worktreePath, let chatModels else { return ownChatModel }
        return chatModels.model(for: .init(hostID: step.host.id, worktreePath: path, sessionName: step.sessionName))
    }
    /// Fired from the terminal's UIKit touch observer before focus/input is
    /// attempted, allowing the split tree to select this leaf first.
    let onPaneInteraction: (() -> Void)?
    /// Embedded regular-width panes use the iPad sidebar rather than a
    /// `NavigationStack`; this callback gives their reconnect/ended actions a
    /// real route back to the worktree list.
    let onBackToWorktrees: (() -> Void)?
    private let fontSizeStore: TerminalFontSizeStore
    private let sidebarNavigation: SidebarNavigationState?
    /// The window's model, whose Chat or Terminal mode the iPhone's session follows.
    /// An iPad pane leaves it to the worktree view that holds the pane.
    private let appState: MobileAppModel?
    private var agentViews: AgentViewStore { appState?.agentViews ?? .shared }
    @State private var window = WindowReference()
    @Environment(\.recentPaneActions) private var recentPaneActions
    @State private var recordedRecentVisit = false
    /// What became of a request for control made by opening this screen.
    private enum ControlOnOpen {
        /// `since` is the first term of control seen since the open.
        case waiting(since: SessionClient.OwnershipTerm?)
        case handled
    }
    @State private var controlOnOpen = ControlOnOpen.waiting(since: nil)
    /// AGENT-6.534: another device gained control since then, or may have while this one was disconnected.
    private var controlOnOpenWasOvertaken: Bool {
        guard case .waiting(let since?) = controlOnOpen, let client, let term = client.ownershipTerm else { return false }
        return term != since && client.isFollower
    }
    private var canHandleControlOnOpen: Bool {
        guard let client, case .waiting = controlOnOpen else { return false }
        return Self.shouldTakeControlOnOpen(
            requested: step.takesControl, handled: controlOnOpenWasOvertaken, isPaneFocused: isPaneFocused,
            isLive: client.connectionState == .live, isEligible: client.isOwner || client.canTakeControl,
            showsChat: showsChat
        )
    }
    private let retainedPanes: RetainedPaneClientPool<RetainedMobilePane>?
    nonisolated private let remoteConnectionProvider: RemoteConnectionProvider?
    private let previewManagementTransport: ((WorktreeManagementRequest, Host) async throws -> WorktreeManagementResponse)?
    @State private var attentionWorktrees: [WorktreePanes] = []
    @State private var hostReportedLive = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.biometricGate) private var gate
    @Environment(\.mobileNotificationPaneActivation) private var notificationPaneActivation

    @State private var client: SessionClient?
    @State private var exitDiagnostic: (key: String, status: Int, output: String)?
    /// IPAD-1.31: embedded panes hand their browser and preview to the toolbar.
    @Environment(\.workspacePaneControlsSink) private var paneControlsSink
    @State private var connection: ConnectionState = .connecting
    @State private var connectedAssignment: String?
    /// Per-host TerminalController constructed with the Mac's ghostty
    /// config as its `configSource` — so `baseConfigTemplate` holds
    /// the Mac config, and libghostty-spm's on-trait-change
    /// `setColorScheme()` reconfigures on top of it instead of
    /// replacing it with the library default. Nil while we're still
    /// fetching the Mac config; replaced with a real controller
    /// once the fetch lands.
    @State private var historyScrollChords: [ShortcutChord] = []
    @State private var controller: TerminalController?
    @State private var preferredStyle: UIUserInterfaceStyle = .unspecified
    /// False after "Hide keyboard" so terminal touches cannot regain keyboard
    /// focus. "Show keyboard" restores eligibility before requesting focus.
    @State private var keyboardAllowed: Bool = true
    /// Monotonic counter: bumping it makes TerminalPaneView call
    /// becomeFirstResponder() on next update. Used to summon the
    /// keyboard programmatically from the show-keyboard button.
    @State private var focusRequestCount: Int = 0
    /// How much of `focusRequestCount` has already been honored with a
    /// successful `becomeFirstResponder()`. Same `@State` lifetime as the
    /// counter itself, so the pair stays consistent across TerminalPaneView
    /// remounts (idle-snapshot swaps) and resets together when this view's
    /// identity changes (IPAD-8.9).
    @State private var consumedFocusRequestCount: Int = 0
    /// Height (pts) of the keyboard's overlap with the screen, used
    /// as an explicit bottom padding on the fullscreen layout
    /// (`IOS-6.9`). Populated from `keyboardWillChangeFrame`.
    @State private var observedKeyboardBottomInset: CGFloat = 0
    /// Embedded panes read their split tree's single keyboard observation
    /// instead of subscribing themselves (IPAD-2.10).
    @Environment(\.multiPaneKeyboardFrame) private var multiPaneKeyboardFrame
    /// Box that holds a weak reference to the live terminal-input
    /// container so the SwiftUI control-bar buttons can cancel an
    /// active selection per IOS-11.7.
    @State private var paneContainerBox = TerminalContainerBox()
    @State private var retainedAttachmentID = UUID()
    @StateObject private var agentCompletion = AgentCompletionModel()
    @State private var stickyControlActivation:
        TerminalInputContainerView.StickyControlActivation = .inactive
    @State private var isTrayShiftSelected = false
    @State private var showsSavedMessages = false
    @State private var scrollbackMapModel: ScrollbackMapModel?
    /// The floating top-right controls' height, so the scrollback map sits below them.
    @State private var floatingControlsHeight: CGFloat = 44
    @AppStorage(autocorrectionDefaultsKey) private var isAutocorrectionEnabled = false
    /// The iOS-scaled Mac ghostty config used to build `controller`.
    /// Cached so owner-selected font preferences can be applied without re-fetching.
    @State private var baseConfigText: String?
    /// Terminal theme, parsed from the Mac-resolved ghostty config.
    /// Painted behind the whole session so the control-bar row and the strip
    /// revealed during keyboard transitions match the terminal's background
    /// instead of showing system chrome. The Mac resolves themes / named /
    /// palette colors to hex before sending the config, so this matches what
    /// libghostty actually renders. Falls back to the shared default. Parsed
    /// once when `baseConfigText` is assigned rather than on every body.
    @State private var terminalTheme = GhosttyThemeColors.fallback
    /// Latest owner-selected size. Pinch actions already update the live
    /// Ghostty surface; this state preserves that size across configuration updates.
    @State private var preferredFontSize: Float?
    /// Last presentation already applied to `controller` so Control Center /
    /// foreground `.task(id: dialKey)` re-runs skip redundant Ghostty reloads.
    @State private var appliedPresentation: RemoteHostPresentation?
    @State private var terminalBrowserRequest: TerminalBrowserRequest?
    @State private var terminalBrowserError: String?

    private var keyboardBottomInset: CGFloat {
        if terminalSheet.isPresented { return 0 }
        if isEmbeddedPane, let multiPaneKeyboardFrame { return multiPaneKeyboardFrame.bottomInset }
        return observedKeyboardBottomInset
    }

    private var isKeyboardVisible: Bool { keyboardBottomInset > 0 }

    /// Runs once per keyboard frame notification. Also dismisses an
    /// in-flight keyboard presentation if Hide keyboard was chosen before
    /// its frame notification arrived.
    private func dismissKeyboardIfDisallowed() {
        guard whyRequest == nil, Self.shouldDismissKeyboard(
            isKeyboardVisible: isKeyboardVisible,
            keyboardAllowed: keyboardAllowed,
            isPaneFocused: isPaneFocused,
            showsChat: showsChat
        ) else { return }
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil, from: nil, for: nil
        )
    }

    private var effectiveBaseConfigText: String? {
        baseConfigText.map {
            Self.configByApplyingFontPreference(preferredFontSize, to: $0)
        }
    }

    init(
        step: SessionStep,
        navigationPath: Binding<NavigationPath>,
        isFullScreen: Bool = true,
        showsProjectRail: Bool = true,
        externalPendingFocusRequests: Int = 0,
        onExternalFocusRequestsConsumed: (() -> Void)? = nil,
        ghosttyCommandContext: MobileGhosttyCommandContext? = nil,
        isPaneFocused: Bool = true,
        isEmbeddedPane: Bool = false,
        embeddedPaneHeader: AnyView? = nil,
        embeddedPaneBanner: AnyView? = nil,
        embeddedChatAgent: AgentSessionInfo? = nil,
        onEmbeddedShowTerminal: @escaping (AgentTerminalVisit.Reason) -> Void = { _ in },
        embeddedTerminalVisit: AnyView? = nil,
        onUserInput: (() -> Void)? = nil,
        embeddedChatModel: AgentChatModel? = nil,
        isTerminalSheet: Bool = false,
        onPaneInteraction: (() -> Void)? = nil,
        onBackToWorktrees: (() -> Void)? = nil,
        fontSizeStore: TerminalFontSizeStore = .shared,
        sidebarNavigation: SidebarNavigationState? = nil,
        retainedPanes: RetainedPaneClientPool<RetainedMobilePane>? = nil,
        attentionWorktrees: [WorktreePanes] = [],
        appState: MobileAppModel? = nil,
        initialClient: SessionClient? = nil,
        initialController: TerminalController? = nil,
        initialKeyboardBottomInset: CGFloat = 0,
        remoteConnectionProvider: RemoteConnectionProvider? = nil,
        previewManagementTransport: ((WorktreeManagementRequest, Host) async throws -> WorktreeManagementResponse)? = nil
    ) {
        self.step = step
        self._navigationPath = navigationPath
        self.isFullScreen = isFullScreen
        self.showsProjectRail = showsProjectRail
        self.externalPendingFocusRequests = externalPendingFocusRequests
        self.onExternalFocusRequestsConsumed = onExternalFocusRequestsConsumed
        self.ghosttyCommandContext = ghosttyCommandContext
        self.parentPaneFocused = isPaneFocused
        self.isTerminalSheet = isTerminalSheet
        self.isEmbeddedPane = isEmbeddedPane
        self.embeddedPaneHeader = embeddedPaneHeader
        self.embeddedPaneBanner = embeddedPaneBanner
        self.embeddedChatAgent = embeddedChatAgent
        self.onEmbeddedShowTerminal = onEmbeddedShowTerminal
        self.embeddedTerminalVisit = embeddedTerminalVisit
        self.onUserInput = onUserInput
        self.embeddedChatModel = embeddedChatModel
        self.onPaneInteraction = onPaneInteraction
        self.onBackToWorktrees = onBackToWorktrees
        self.fontSizeStore = fontSizeStore
        self.sidebarNavigation = sidebarNavigation
        self.retainedPanes = retainedPanes
        self.appState = appState
        self.remoteConnectionProvider = remoteConnectionProvider
        self.previewManagementTransport = previewManagementTransport
        self._attentionWorktrees = State(initialValue: attentionWorktrees)
        self._terminalSheetWorktree = State(initialValue: attentionWorktrees.first { $0.path == step.worktreePath })
        self._client = State(initialValue: initialClient)
        self._controller = State(initialValue: initialController)
        self._connection = State(initialValue: initialClient == nil ? .connecting : .live)
        self._observedKeyboardBottomInset = State(initialValue: initialKeyboardBottomInset)
    }

    var body: some View {
        ZStack {
            // Terminal theme background also fills keyboard transitions.
            // Content reserves keyboard clearance independently.
            terminalBackground
            SessionLayer { sessionView }
        }
        // SwiftUI centers content that overflows the page. That moves the header and changes the
        // safe area measured below, which pads Chat and so changes the overflow again, without end.
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
        // Keep the compact floating header strictly inside the top safe area
        // (outside FullScreenChrome's ignoresSafeArea) so pills never ride up
        // into the Dynamic Island or status bar.
        .overlay(alignment: .top) {
            if let workspace = compactWorkspace {
                compactFloatingHeader(workspace)
            }
        }
        .overlay(alignment: .top) {
            if isFullScreen, appState?.showsAgentViewNotice == true {
                AgentViewNotice(store: agentViews)
                    .foregroundStyle(terminalTheme.foreground)
                    .environment(\.colorScheme, terminalTheme.isDark ? .dark : .light)
                    .padding(.top, compactWorkspace == nil ? floatingChromeClearance : compactHeaderHeight)
            }
        }
        .background { if isFullScreen { modeTracker } }
        // Observe input request height above both compactFloatingHeader and
        // embeddedPaneBanner so terminalTopInset reserves room for the banner.
        .onPreferenceChange(WorkspaceInputRequestHeightKey.self) { inputRequestHeight = $0 }
        // IPAD-2.26: explicit padding is the only keyboard avoidance. Without
        // this, SwiftUI also avoids the keyboard and the UIKit terminal
        // expands back into the keyboard safe area.
        .ignoresSafeArea(.keyboard, edges: isTerminalSheet || compactWorkspace != nil ? .bottom : [])
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { topSafeAreaInset = $0 }
        .onAppear {
            agentLaunchSelection.activate()
            updateTerminalVisibility()
        }
        .onChange(of: showsChat) { _, showsChat in
            updateTerminalVisibility()
            if isFullScreen { keepKeyboard(inChat: showsChat) }
        }
        .onReceive(NotificationCenter.default.publisher(for: UITextView.textDidEndEditingNotification)) {
            window.editingEnded(in: $0.object)
        }
        .onDisappear {
            agentLaunchSelection.invalidate()
            // Chat may not have had a message field to take the keyboard yet.
            if isFullScreen { chatModel.wantsKeyboard = false }
        }
        .onChange(of: compactWorkspace) { _, workspace in
            if let session = agentLaunchSelection.takeReady(in: workspace) { selectWorkspaceSession(session) }
        }
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY + $0.safeAreaInsets.bottom } action: { windowBottom = $0 }
        .modifier(MobileWorktreeContextDrawer(theme: terminalTheme, sidebar: compactWorkspace.map { workspace in
            { close in AnyView(compactSidebar(workspace, close: close)) }
        }, departureKey: phoneDepartureKey))
        .transformEnvironment(\.worktreeContextActions) { [key = phoneDepartureKey] actions in
            if let key { actions?.departureKey = key }
        }
        // A visit begun by the sidebar or the request banner ends when the phone leaves the worktree
        // or the app leaves the foreground (CONTEXT-113).
        .onChange(of: scenePhase) { _, phase in
            if phase != .active, let key = phoneDepartureKey { WorktreeDepartureStore.shared.left(key) }
        }
        .onChange(of: compactWorkspace?.path) { previous, _ in
            if let previous { WorktreeDepartureStore.shared.left(step.host.departureKey(worktreePath: previous)) }
        }
        .onDisappear { if let key = phoneDepartureKey { WorktreeDepartureStore.shared.left(key) } }
        .task(id: isCompactShellRoute) {
            guard isCompactShellRoute, let workspace = compactWorkspace else { return }
            terminalSheetWorktree = workspace
            terminalSheet.select(step.sessionName, in: workspace)
            await terminalSheet.open(in: workspace, create: createCompactTerminal)
        }
        .sheet(isPresented: $terminalSheet.isPresented) {
            if let workspace = compactWorkspace ?? terminalSheetWorktree {
                CompactTerminalSheet(worktree: workspace, presentation: terminalSheet, create: createCompactTerminal, theme: terminalTheme) { session in
                    SingleSessionView(step: SessionStep(host: step.host, worktreePath: step.worktreePath,
                        sessionName: session, title: workspace.layout?.title(for: session) ?? "Terminal", worktreeProject: step.worktreeProject),
                        navigationPath: .constant(NavigationPath()), isFullScreen: false, isTerminalSheet: true,
                        onBackToWorktrees: { terminalSheet.isPresented = false }, fontSizeStore: fontSizeStore, retainedPanes: retainedPanes,
                        attentionWorktrees: attentionWorktrees, remoteConnectionProvider: remoteConnectionProvider)
                }
            }
        }
        .sheet(item: $whyRequest) { TerminalWhyView(request: $0) }
        // Embedded panes share the iPad workspace decision. An explicit shell
        // sheet already represents a request to see the terminal.
        .worktreeDecision(isTerminalSheet || isCompactShellRoute ? nil : worktreeContext,
                          automaticallyPresent: !step.continuesWorktreeVisit, presentation: decision) { context, hide in
            MobileWorktreeDecision(host: step.host, context: context, hide: hide, theme: terminalTheme,
                                   managementTransport: previewManagementTransport)
        }
        .mobileAgentLinks(host: step.host, worktreePath: step.worktreePath, session: step.sessionName, controlsPane: controlsPane)
        .sheet(item: $agentLink) { MobileAgentBrowser(request: $0, controlsPane: canOpenTerminalLinks, belongsToPane: true) }
        .onChange(of: terminalLinkRoute) { _, _ in agentLink = nil }
        .onChange(of: !isPaneFocused || lostPaneControl) { _, lost in if lost { agentLink = nil } }
        .alert("Could not open link", isPresented: Binding(
            get: { terminalBrowserError != nil }, set: { if !$0 { terminalBrowserError = nil } }
        )) { Button("OK") { terminalBrowserError = nil } } message: { Text(terminalBrowserError ?? "") }
        .background {
            ViewAttachmentObserver(didDetach: detachSession).frame(width: 0, height: 0)
        }
    }

    /// Full-screen resources cover the terminal without ending its attachment.
    /// Release controls and transport only after the pane actually leaves the UI.
    private func detachSession() {
        terminalBrowserRequest = nil
        agentCompletion.invalidateBoundary()
        agentCompletion.loadCandidates = nil
        // Removal is deferred beyond the UIKit update. A replacement route
        // may already own the retained container by the time this runs.
        if let container = paneContainerBox.view,
           container.controlAttachmentID == paneContainerBox.controlAttachmentID {
            container.detachBrowserControls()
            container.onBackRequested = nil
            container.onApplicationScrollRequested = nil
            container.resetStickyModifiers()
            container.onTrayShiftSelectionChange = nil
            container.terminalView.resignFirstResponder()
            if let cached = retainedPanes?.cached(retainedPaneKey),
               cached.client === client, cached.container === container {
                cached.detachControls()
            }
        }
        if retainedPanes == nil { client?.stop() }
        retainedPanes?.detach(retainedPaneKey, owner: retainedAttachmentID)
        client = nil
        if connection != .ended { connection = .connecting }
    }

    private var terminalLinkRoute: TerminalBrowserRequest.Scope {
        .init(hostID: step.host.id, worktree: step.worktreePath ?? "", sessionName: step.sessionName, ownerDeviceID: nil)
    }

    private var controlsPane: Bool { connection == .live && client?.isOwner == true }

    private var canOpenTerminalLinks: Bool {
        controlsPane && isPaneFocused && scenePhase == .active && gate?.state == .unlocked
    }

    /// Suspension also clears ownership. Only a live pane can report that another device took control.
    private var lostPaneControl: Bool {
        connection == .live && scenePhase == .active && client?.ownershipSnapshot != nil && client?.isOwner == false
    }

    private var worktreeContext: SidebarWorktreeContext? {
        isEmbeddedPane ? nil : paneWorktreeContext
    }

    private var paneWorktree: WorktreePanes? {
        func matches(_ row: WorktreePanes) -> Bool { row.contains(path: step.worktreePath, session: step.sessionName) }
        guard let raw = attentionWorktrees.first(where: matches) ?? terminalSheetWorktree.flatMap({ matches($0) ? $0 : nil }) else {
            return nil
        }
        return multiHostFeed?.hydrated(raw, on: step.host.id) ?? raw
    }

    private var paneWorktreeContext: SidebarWorktreeContext? {
        guard let row = paneWorktree else { return nil }
        return sidebarNavigation?.worktreeContext(row) ?? SidebarWorktreeContext(worktree: row)
    }

    /// The focused agent pane locates timeline messages in its own scrollback.
    private var agentScrollbackTimeline: WorktreeTimeline? {
        guard isPaneFocused, let context = paneWorktreeContext, context.scrollbackPaneIDs.contains(step.sessionName) else { return nil }
        return WorktreeTimeline(context).inTerminal(step.sessionName, of: context.worktree)
    }

    private var loadEarlierCodexPage: (() -> Void)? {
        guard sessionAgent?.provider == "codex", let paging = client?.paging, paging.status == .available else { return nil }
        return { Task { await paging.loadIfNeeded(prefetch: true) } }
    }

    /// The phone's worktree for where the user left it; nil for iPad panes and the terminal sheet.
    private var phoneDepartureKey: String? { compactWorkspace.map { step.host.departureKey(worktreePath: $0.path) } }

    private var compactWorkspace: WorktreePanes? {
        guard isFullScreen else { return nil }
        guard let raw = CompactTerminalPresentation.agentWorkspace(path: step.worktreePath, rows: attentionWorktrees, fallback: terminalSheetWorktree) else {
            return nil
        }
        return multiHostFeed?.hydrated(raw, on: step.host.id) ?? raw
    }
    private var sessionAgent: AgentSessionInfo? {
        paneWorktree?.agents?.first {
            $0.presentationSessionName == step.sessionName
        }
    }
    private var completedAgent: AgentSessionInfo? { sessionAgent.flatMap { $0.isCompleted ? $0 : nil } }
    private var phoneRow: WorktreePanes? { attentionWorktrees.first { $0.path == step.worktreePath } ?? terminalSheetWorktree }
    /// The agent in this tab whose conversation the host can read.
    private var conversationAgent: AgentSessionInfo? {
        guard !isTerminalSheet else { return nil }
        // An iPad pane doesn't follow its host's rows. The worktree view says when it shows Chat.
        if isEmbeddedPane { return embeddedChatAgent }
        return phoneRow?.chatAgent(session: step.sessionName)
    }
    /// The agent that this tab can show in Chat. One that a person started in a shell stays a terminal.
    private var chatAgent: AgentSessionInfo? {
        guard let agent = conversationAgent else { return nil }
        // Reconciling with the host's rows moves agents out of the terminals and never into
        // them, so the saved layout settles most reads.
        guard !isEmbeddedPane, let row = phoneRow, let store = appState?.workspaceStore,
              store.layout(hostID: step.host.id, worktree: row).terminals.contains(step.sessionName) else { return agent }
        return row.offersChat(step.sessionName, in: store.sidebarLayout(hostID: step.host.id, worktree: row)) ? agent : nil
    }
    private var explainSelection: ((String) -> Void)? {
        guard let agent = conversationAgent, let conversation = agent.chatConversationID,
              let path = step.worktreePath, let coordinator else { return nil }
        let model = embeddedChatModel ?? chatModel
        let host = step.host
        return { text in
            whyRequest = TerminalWhyRequest(
                selection: text, agentID: agent.id, assignmentID: agent.assignmentID,
                conversationID: conversation, model: model,
                connection: coordinator.agentChatConnection(worktreePath: path, agentID: agent.id, on: host))
        }
    }

    private var showsChat: Bool {
        if isEmbeddedPane { return chatAgent != nil }
        return agentTab.map { agentViews.state.showsChat($0, chatAvailable: chatAgent != nil) } ?? false
    }
    private var agentTab: AgentTabKey? {
        step.worktreePath.map { AgentTabKey(hostID: step.host.id, worktreePath: $0, session: step.sessionName) }
    }
    private var agentNeedsInput: Bool { paneWorktreeContext?.needsInput(session: step.sessionName) ?? false }
    /// Why the iPhone's agent shows its terminal while the others show Chat.
    private var phoneTerminalVisit: AgentTerminalVisit? {
        guard isFullScreen, let agentTab else { return nil }
        return agentViews.state.shownVisit(agentTab, chatAvailable: chatAgent != nil)
    }
    private func showTerminal(_ reason: AgentTerminalVisit.Reason) {
        if isEmbeddedPane { return onEmbeddedShowTerminal(reason) }
        if let agentTab { agentViews.visit(agentTab, reason: reason, needsInput: agentNeedsInput) }
    }
    private var reportTyping: (() -> Void)? {
        guard isFullScreen, let agentTab else { return onUserInput }
        return { [agentViews] in agentViews.typed(in: agentTab) }
    }

    private var agentViewSwitch: some View {
        AgentViewSwitch(mode: agentViews.state.mode, size: AgentViewSwitch.touchSize,
                        foreground: terminalTheme.foreground, onFlip: { appState?.flipAgentView() })
    }

    /// Ties this screen to the app-wide mode: the agent it has on stage, its
    /// prompts during a visit, and the keyboard command.
    private var modeTracker: some View {
        WindowReader(window: window).accessibilityHidden(true)
            .background {
                if let appState {
                    Color.clear.modifier(AgentStage(window: appState, tabs: { agentTab.map { [$0] } ?? [] }, sizeClass: .compact))
                }
            }
            .reportsVisitPrompts(to: agentViews, among: agentTab.map { [$0] } ?? [], key: { $0 }, needsInput: { _ in agentNeedsInput })
            .background { MobileUnlistedCommandShortcuts(context: commandContext) }
    }

    private var commandContext: MobileGhosttyCommandContext? {
        guard isFullScreen else { return ghosttyCommandContext }
        return MobileGhosttyCommandContext(
            keybindingSet: appliedPresentation.map { GhosttyKeybindingsFetcher.pairedPresentation($0.keybindings) } ?? .bundledFallback,
            isPhoneSession: true,
            perform: { [appState] in if $0 == .switchAgentView { appState?.flipAgentView() } },
            isEnabled: { _ in false })
    }

    /// A change of view never opens the iPhone's keyboard. One that is already
    /// up stays up for the new view.
    private func keepKeyboard(inChat showsChat: Bool) {
        let isUp = window.isActive && window.pageHasKeyboard
        if showsChat {
            // A request left over from the hidden terminal would open the keyboard later.
            consumedFocusRequestCount = focusRequestCount
        } else if isUp || (window.isActive && window.coverTookKeyboard) {
            keyboardAllowed = true
            focusRequestCount += 1
        }
        chatModel.wantsKeyboard = showsChat && isUp
    }

    private var compactAgentKey: String { "workspace.iphone.agent.\(step.host.id).\(step.worktreePath ?? "")" }
    private func selectCreatedAgent(_ target: String, generation: UUID) {
        if let session = agentLaunchSelection.created(target, generation: generation, in: compactWorkspace) {
            selectWorkspaceSession(session)
        }
    }
    private func selectWorkspaceSession(_ target: String) {
        guard target != step.sessionName, let workspace = compactWorkspace,
              workspace.layout?.leaves.contains(where: { $0.sessionName == target }) == true
                || workspace.agents?.contains(where: { $0.presentationSessionName == target }) == true else { return }
        if workspace.agents?.contains(where: { $0.sessionName == step.sessionName }) == true {
            UserDefaults.standard.set(step.sessionName, forKey: compactAgentKey)
        }
        let destination = SessionStep(host: step.host, worktreePath: step.worktreePath, sessionName: target,
            title: workspace.agents?.first { $0.presentationSessionName == target }?.name ?? workspace.layout?.title(for: target) ?? "Terminal",
            worktreeProject: step.worktreeProject, continuesWorktreeVisit: true, returnsToHome: step.returnsToHome)
        agentLaunchSelection.invalidate()
        if !navigationPath.isEmpty { navigationPath.removeLast() }
        navigationPath.append(destination)
    }

    private func openCompactTerminal(in workspace: WorktreePanes) {
        terminalSheetWorktree = workspace
        Task { await terminalSheet.open(in: workspace, create: createCompactTerminal) }
    }

    private func createCompactTerminal() async throws -> String? {
        guard let coordinator, let workspace = compactWorkspace else {
            throw CompactTerminalError.unavailable
        }
        if let target = workspace.layout?.leaves.first?.sessionName {
            let environment = await buildPaneEnvironment(remoteHost: coordinator.connection(for: step.host))
            guard let control = environment.paneControlClient else { throw CompactTerminalError.unavailable }
            do {
                let response = try await control.split(target: target, direction: .down)
                await environment.close()
                switch response {
                case .splitCreated(let session): return session
                case .error(_, let message): throw CompactTerminalError.host(message)
                case .ok: return nil // Legacy host: select its pushed shell inventory.
                }
            } catch {
                await environment.close()
                throw error
            }
        }
        let response = try await coordinator.sendWorktreeManagement(.open(worktreeID: workspace.path), to: step.host)
        if case .error(_, let message, _, _) = response { throw CompactTerminalError.host(message) }
        if case .created(_, let session) = response { return session }
        return nil
    }

    private enum CompactTerminalError: LocalizedError {
        case unavailable, host(String)
        var errorDescription: String? {
            switch self {
            case .unavailable: "Connect to the host to open a terminal."
            case .host(let message): message
            }
        }
    }

    @ViewBuilder
    private var terminalBackground: some View {
        if isFullScreen {
            terminalTheme.background.ignoresSafeArea()
        } else {
            terminalTheme.background
        }
    }

    private var sessionViewport: some View {
        VStack(spacing: 0) {
            if isEmbeddedPane, embeddedPaneHeader != nil || (step.worktreePath != nil && coordinator != nil) {
                HStack(spacing: 0) {
                    if let embeddedPaneHeader { embeddedPaneHeader }
                    else { Spacer(minLength: 0) }
                    remoteOpenControls
                }
                // A lone pane has no header: its controls are in the toolbar, and
                // the row would only push the stage below the sidebar column.
                .frame(minHeight: Self.embeddedHeaderRowHeight(hasHeader: embeddedPaneHeader != nil,
                                                               exportsControls: paneControlsSink != nil))
                // IPAD-1.31: top-row tab headers draw their slice of the wash.
                .background { terminalTheme.background.worktreeHeaderWash() }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("workspace.pane.header")
            }
            if let embeddedTerminalVisit { embeddedTerminalVisit }
            Group {
            if isCompactShellRoute {
                ContentUnavailableView("Select an agent", systemImage: "terminal",
                    description: Text("Choose an agent or open Terminal from the sidebar."))
                    .foregroundStyle(terminalTheme.foreground)
                    .padding(.top, compactContentTopInset)
            } else if let agent = completedAgent, let path = step.worktreePath {
                VStack(spacing: 0) {
                    let generation = agentLaunchSelection.generation
                    MobileAgentConversationView(host: step.host, worktreePath: path, agent: agent,
                        openTerminal: compactWorkspace.map { workspace in { openCompactTerminal(in: workspace) } }) { session in
                        selectCreatedAgent(session, generation: generation)
                    }
                }
                .padding(.top, compactContentTopInset)
            } else if showsChat, let agent = chatAgent, let path = step.worktreePath {
                // The terminal session stays attached underneath; only this view changes.
                MobileAgentChatView(host: step.host, worktreePath: path, agent: agent, model: embeddedChatModel ?? chatModel,
                    theme: terminalTheme, isPaneFocused: isPaneFocused,
                    railTopInset: Self.chatRailTopInset(
                        isEmbeddedPane: isEmbeddedPane,
                        hasCompactWorkspace: compactWorkspace != nil,
                        topSafeAreaInset: topSafeAreaInset,
                        hasFloatingControls: step.worktreePath != nil && coordinator != nil,
                        floatingControlsHeight: floatingControlsHeight,
                        inputRequestHeight: inputRequestHeight,
                        topOverlayInset: topOverlayInset
                    ),
                    attentionContext: paneWorktreeContext,
                    showTerminal: showTerminal)
                    .frame(minHeight: 0, maxHeight: .infinity, alignment: .bottom)
                    .clipped()
                    .padding(.top, compactContentTopInset)
                    // The terminal reports its own touches. Chat selects its pane here.
                    .simultaneousGesture(TapGesture().onEnded { _ in onPaneInteraction?() })
            } else {
            switch connection.presentation {
            case .loading:
                loadingPlaceholder.padding(.top, compactContentTopInset)
            case .terminal:
                GeometryReader { _ in
                    VStack(spacing: 0) {
                        terminalContent
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                            .padding(.top, terminalTopInset)
                            .overlay(alignment: .bottom) {
                                if agentCompletion.isActive, isPaneFocused {
                                    AgentCompletionPicker(model: agentCompletion)
                                        .frame(maxHeight: 240)
                                        .padding(.horizontal, 8)
                                        .padding(.bottom, 8)
                                }
                            }
                            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { terminalContentBottom = $0 }
                        // While the keyboard is up, the control bar is laid out
                        // in-flow directly below the terminal. Because this VStack
                        // already lives inside the keyboard-reduced area, the bar
                        // lands at the keyboard top and the terminal inherently
                        // reserves its height — no PreferenceKey measurement, no
                        // overlay/keyboard-avoidance mismatch.
                        if isKeyboardVisible && isPaneFocused {
                            terminalChrome
                        }
                    }
                }
            case .ended:
                endedBanner.padding(.top, compactContentTopInset)
            }
            }
            }
            .overlay(alignment: .top) {
                if isEmbeddedPane, let embeddedPaneBanner { embeddedPaneBanner }
            }
            .clipped()
        }
        .task(id: "\(step.host.id.uuidString)\u{0}\(paneWorktree?.path ?? "")\u{0}\(paneWorktree?.sidebar?.detailRevision ?? "")\u{0}\(multiHostFeed?.isLive(step.host.id) == true)") {
            guard let row = paneWorktree, multiHostFeed?.isLive(step.host.id) == true else { return }
            await multiHostFeed?.ensureDetailLoaded(for: row, on: step.host)
        }
        // IOS-6.9: explicit bottom padding lifts the terminal above
        // the keyboard. SwiftUI's automatic `.keyboard` safe-area
        // avoidance is unreliable when UITerminalView is the focused
        // responder, so we drive it ourselves.
        .padding(.bottom, isEmbeddedPane ? 0 : max(0, keyboardBottomInset - (isTerminalSheet ? containerBottomInset : 0)))
        // Fullscreen terminals reach the screen edges. Embedded terminals
        // respect the workspace's header and safe-area boundaries.
        .modifier(FullScreenChrome(enabled: isFullScreen, contained: isEmbeddedPane || isTerminalSheet))
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { containedContentBottom = $0 }
    }

    private var sessionChrome: some View {
        SessionLayer { sessionViewport }
            .overlay(alignment: .top) {
                if let workspace = compactWorkspace {
                    MobileTerminalHeaderWash(worktree: workspace, theme: terminalTheme)
                        .frame(height: topSafeAreaInset + 100)
                        .offset(y: -topSafeAreaInset)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .overlay(alignment: .topLeading) {
                if isFullScreen, compactWorkspace == nil {
                    backButton
                        .modifier(TerminalFloatingControlPlacement())
                }
            }
            .overlay(alignment: .top) {
                if !showsChat, let client, client.connectionState != .live {
                    reconnectBanner(client: client)
                        .padding(.top, topOverlayInset)
                        .padding(.horizontal, 16)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .overlay(alignment: .top) {
                if !showsChat, let client, let paging = client.paging, isPaneFocused,
                   client.connectionState == .live, client.imagePasteProgress == nil {
                    PagedHistoryBanner(paging: paging)
                        .padding(.top, topOverlayInset)
                        .padding(.horizontal, 16)
                }
            }
            .overlay(alignment: .top) {
                // AGENT-6.533: a paste is the terminal's, and its error can say that control of it changed.
                if !showsChat, let client, isPaneFocused {
                    if let progress = client.imagePasteProgress {
                        VStack(spacing: 6) {
                            let noun = client.imagePasteIsFile ? "file" : "image"
                            Text(progress < 1 ? "Uploading \(noun)…" : "Pasting \(noun)…")
                            ProgressView(value: progress)
                        }
                        .padding(12)
                        .frame(maxWidth: 260)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                        .padding(.top, topOverlayInset)
                    } else if let error = client.imagePasteError {
                        HStack {
                            Text(error).font(.callout)
                            Button { client.imagePasteError = nil } label: {
                                Image(systemName: "xmark.circle.fill")
                            }
                            .accessibilityLabel("Dismiss paste error")
                        }
                        .padding(12)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                        .padding(.horizontal, 16)
                        .padding(.top, topOverlayInset)
                    }
                }
            }
            .overlay(alignment: .topTrailing) {
                if !isEmbeddedPane, compactWorkspace == nil {
                    remoteOpenControls
                        // The terminal's theme can be dark in a light app.
                        .foregroundStyle(terminalTheme.foreground)
                        .environment(\.colorScheme, terminalTheme.isDark ? .dark : .light)
                        .modifier(TerminalFloatingControlPlacement())
                        .padding(.trailing, 12)
                }
            }
            .overlay(alignment: .topTrailing) {
                if Self.showsTerminalScrollbackRail(showsChat: showsChat),
                   let model = scrollbackMapModel, let timeline = agentScrollbackTimeline {
                    // CONTEXT-37: below the floating controls, which hold Worktree context.
                    ScrollbackMapOverlayHost(model: model, timeline: timeline, terminalTheme: terminalTheme,
                                             isVisible: scenePhase == .active && connection == .live,
                                             recovery: .pairedCodex(sessionAgent),
                                             loadEarlier: loadEarlierCodexPage,
                                             showSavedMessages: sessionAgent?.provider == "codex" && coordinator != nil
                                                 ? { showsSavedMessages = true } : nil,
                                             forge: paneWorktreeContext?.worktree.sidebar?.history?.forgeEvents ?? [])
                        .onChange(of: client?.paging?.historyRevision) { model.terminalHistoryDidChange() }
                        .sheet(isPresented: $showsSavedMessages) {
                            if let agent = sessionAgent, let path = paneWorktree?.path {
                                MobileSavedMessagesView(host: step.host, path: path, agent: agent,
                                                        loadTerminalPage: loadEarlierCodexPage)
                                    .mobileAgentLinks(host: step.host, worktreePath: step.worktreePath, session: step.sessionName,
                                                      controlsPane: controlsPane)
                                    .id(agent.assignmentID ?? agent.id)
                            }
                        }
                        .padding(.top, Self.floatingRailTopInset(
                            hasFloatingControls: step.worktreePath != nil && coordinator != nil,
                            floatingControlsHeight: floatingControlsHeight,
                            inputRequestHeight: headerBannerHeight,
                            topOverlayInset: topOverlayInset
                        ))
                        // CONTEXT-49: the map ends where the terminal does, above the keyboard and its control bar.
                        .padding(.bottom, terminalContentBottom > 0 ? max(0, containedContentBottom - terminalContentBottom) : 0)
                }
            }
    }

    private var sessionView: some View {
        SessionLayer { sessionChrome }
            .overlay(alignment: .bottom) {
                // Keyboard-hidden affordances (Take Control / show-keyboard)
                // float over the edge-to-edge terminal. When the keyboard is up
                // the bar is laid out in-flow instead (see the `.live` VStack),
                // so the terminal reserves its height.
                if connection == .live, !isKeyboardVisible, isPaneFocused {
                    terminalChrome
                }
            }
            .animation(.easeInOut(duration: 0.25), value: keyboardBottomInset)
            .animation(.easeInOut(duration: 0.15), value: keyboardAllowed)
            .onChange(of: decision.isPresented) { _, presented in
                if presented { observedKeyboardBottomInset = 0 }
            }
            .onKeyboardBottomInsetChange(isEnabled: !isEmbeddedPane) { newInset in
                // UIKit lays out both hosting views synchronously during sheet keyboard
                // changes. Do not resize the covered terminal or dismiss the reply.
                guard !decision.isPresented else { return }
                if newInset != observedKeyboardBottomInset {
                    observedKeyboardBottomInset = newInset
                }
                dismissKeyboardIfDisallowed()
            }
            .onChange(of: isEmbeddedPane ? multiPaneKeyboardFrame : nil) {
                dismissKeyboardIfDisallowed()
            }
            // Reads gate?.state inside `dialKey` so the @Observable
            // gate's unlock triggers re-evaluation. `connection` is
            // deliberately *not* in the key — it's the state-machine's
            // output, and including it would re-fire the task on every
            // transition (each re-fire only to hit a no-op early return).
            .task(id: ConversationDialKey(dial: dialKey, completionID: isCompactShellRoute ? "shell-in-sheet" : completedAgent?.completionID, assignmentID: sessionAgent?.assignmentID)) {
                if let assignment = sessionAgent?.assignmentID, assignment != connectedAssignment {
                    let replaced = completedAgent == nil && RetainedMobilePane.discardPreviousAssignment(
                        from: retainedPanes, key: retainedPaneKey, assignmentID: assignment)
                    if completedAgent == nil && (replaced || connectedAssignment != nil || connection == .ended) {
                        detachSession()
                        retainedPanes?.remove(retainedPaneKey)
                        connection = .connecting
                    }
                    connectedAssignment = assignment
                }
                if completedAgent == nil && !isCompactShellRoute { await driveConnection() }
                else { detachSession() }
            }
            .task(id: dialKey) {
                guard LiveSessionReadiness.isActive(
                    scene: scenePhase,
                    gateUnlocked: gate.isUnlocked
                ) else {
                    return
                }
                // Apply cached host presentation synchronously when available so
                // TerminalController and UITerminalView mount immediately across
                // reconnects instead of waiting on a `.hostPresentation` RPC,
                // then refresh asynchronously in the background.
                let cached = coordinator?.cachedPresentation(for: step.host)
                if let cached, controller == nil || appliedPresentation != cached {
                    applyPresentation(cached)
                }
                let fetched = await coordinator?.refreshPresentation(for: step.host)
                // `.task(id:)` cancellation is cooperative. A presentation
                // lookup may still return after backgrounding or locking;
                // never create/configure a Ghostty surface from that stale
                // lifecycle task.
                guard !Task.isCancelled,
                      LiveSessionReadiness.isActive(
                          scene: scenePhase,
                          gateUnlocked: gate.isUnlocked
                      )
                else { return }
                if let fetched {
                    if controller == nil || appliedPresentation != fetched {
                        applyPresentation(fetched)
                    }
                } else if controller == nil {
                    applyPresentation(nil)
                }
            }
            // The worktree list beneath reconciles navigation with every host's rows.
            // Empty once the host goes unreachable, so no stale count shows.
            .modifier(FollowsFeed(
                isFollowing: isFullScreen && parentPaneFocused
                    && LiveSessionReadiness.isActive(scene: scenePhase, gateUnlocked: gate.isUnlocked),
                read: { [hostID = step.host.id] in
                    HostRowsReading(isLive: $0.state.isLive(hostID), rows: $0.state.presentedRows(of: hostID))
                },
                apply: applyHostRows))
            .task(id: notificationRecoveryKey) {
                guard !Task.isCancelled, notificationRecoveryKey.isReady, let client,
                      client.sessionName == step.sessionName,
                      notificationPaneActivation?.consume(hostID: step.host.id,
                                                          sessionName: step.sessionName) == true else { return }
                if client.paging?.status == .requiresRecovery { await client.paging?.recover() }
            }
            .onChange(of: client?.connectionState) { _, state in
                if state != .live {
                    paneContainerBox.view?.cancelPendingApplicationScroll()
                    agentCompletion.cancel(preserveLiteral: false)
                }
                guard state == .ended else { return }
                if let status = client?.terminalExitStatus, status != 0, client?.sessionName == step.sessionName {
                    let container = paneContainerBox.view
                    let rows = container?.controlAttachmentID == paneContainerBox.controlAttachmentID
                        ? container?.scrollbackRows(limit: 100)?.rows : nil
                    exitDiagnostic = (exitKey, status, rows?.joined(separator: "\n") ?? "")
                } else {
                    exitDiagnostic = nil
                }
                connection = .ended
                detachSession()
            }
            .onChange(of: connection) { _, _ in recordRecentVisit() }
            .onChange(of: client?.ownershipTerm, initial: true) { _, term in
                guard step.takesControl, case .waiting(let since) = controlOnOpen, let term else { return }
                if since == nil {
                    controlOnOpen = .waiting(since: term)
                } else if controlOnOpenWasOvertaken {
                    controlOnOpen = .handled
                }
            }
            .onChange(of: canHandleControlOnOpen, initial: true) { _, ready in
                guard ready, canHandleControlOnOpen, let client else { return }
                controlOnOpen = .handled
                // This can run before the change from Chat reports the terminal visible.
                updateTerminalVisibility()
                client.takeControl()
            }
            .onChange(of: isPaneFocused) { _, isFocused in
                recordedRecentVisit = false
                recordRecentVisit()
                if isFocused {
                    if client?.isOwner == true, keyboardAllowed, !showsChat {
                        focusRequestCount &+= 1
                    }
                } else {
                    paneContainerBox.view?.cancelPendingApplicationScroll()
                    paneContainerBox.view?.resetStickyModifiers()
                    paneContainerBox.view?.terminalView.resignFirstResponder()
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { paneContainerBox.view?.cancelPendingApplicationScroll() }
                Self.handleAgentCompletionSceneChange(
                    phase, model: agentCompletion,
                    transportIsAvailable: client?.isOwner == true && client?.connectionState == .live
                )
            }
    }

    private var floatingChromeClearance: CGFloat { compactWorkspace == nil ? 68 : max(68, compactHeaderHeight + 12) }
    /// An agent terminal's rows run up behind the floating controls and dissolve into
    /// the header wash (IOS-4.56). A plain terminal, or one under an input request or
    /// a visit's strip, reserves the chrome so every row stays readable.
    private var terminalTopInset: CGFloat {
        if isEmbeddedPane || isTerminalSheet { return 0 }
        if compactWorkspace != nil, headerBannerHeight == 0 { return topSafeAreaInset }
        return topSafeAreaInset + floatingChromeClearance
    }
    /// The part of the terminal behind the floating header.
    private var terminalCoveredHeight: CGFloat {
        isEmbeddedPane || isTerminalSheet ? 0 : max(0, compactContentTopInset - terminalTopInset)
    }
    private var compactContentTopInset: CGFloat { compactWorkspace == nil ? 0 : topSafeAreaInset + floatingChromeClearance }
    private var topOverlayInset: CGFloat {
        guard headerBannerHeight > 0 else { return 64 }
        let controlsHeight = isEmbeddedPane ? max(44, floatingControlsHeight) + inputRequestHeight : topSafeAreaInset + compactHeaderHeight
        return max(64, controlsHeight + 12)
    }

    /// IOS-13.35: the phone's one sidebar.
    private func compactSidebar(_ workspace: WorktreePanes,
                                close: @escaping (MobileWorktreeContextDrawer.Dismissal) -> Void) -> some View {
        let generation = agentLaunchSelection.generation
        return MobileAgentSidebar(host: step.host, worktree: workspace,
            context: worktreeContext ?? SidebarWorktreeContext(worktree: workspace),
            stagedSession: step.sessionName, theme: terminalTheme,
            onSelect: { session in
                close(session == step.sessionName ? .toPage : .elsewhere)
                selectWorkspaceSession(session)
            },
            onNewAgent: { session in close(.elsewhere); selectCreatedAgent(session, generation: generation) },
            onOpenTerminal: { close(.elsewhere); openCompactTerminal(in: workspace) },
            onClose: { close(.toPage) })
            .task(id: "\(step.host.id.uuidString)\u{0}\(workspace.path)\u{0}\(workspace.sidebar?.detailRevision ?? "")\u{0}\(multiHostFeed?.isLive(step.host.id) == true)") {
                guard multiHostFeed?.isLive(step.host.id) == true else { return }
                await multiHostFeed?.ensureDetailLoaded(for: workspace, on: step.host)
            }
    }

    private func compactFloatingHeader(_ workspace: WorktreePanes) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                TerminalFloatingControlGroup(compactGlyphs: true) {
                    backButton
                }
                TerminalFloatingControlGroup(compactGlyphs: true) {
                    CompactAgentBar(worktree: workspace, session: step.sessionName, host: step.host,
                                    theme: terminalTheme, centered: true)
                }
                .allowsHitTesting(false)
                // The name shortens first. The controls keep their size.
                .frame(maxWidth: .infinity)
                .layoutPriority(-1)
                remoteOpenControls.fixedSize()
            }
            if let phoneTerminalVisit {
                AgentTerminalVisitStrip(visit: phoneTerminalVisit, theme: terminalTheme) {
                    if let agentTab { agentViews.endVisit(agentTab) }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { visitStripHeight = $0 }
                .onDisappear { visitStripHeight = 0 }
            }
            WorkspaceInputRequest(context: worktreeContext, selectedSession: step.sessionName,
                                  reservesSpaceWhenDismissed: true, onSelect: { session in
                                      // Going to the question acts in this worktree (CONTEXT-113).
                                      WorktreeDepartureStore.shared.acted(in: step.host.departureKey(worktreePath: workspace.path))
                                      selectWorkspaceSession(session)
                                  })
                .environment(\.chatSessionsOnStage, showsChat ? [step.sessionName] : [])
            if let chip = CompactAgentBar.askingChip(worktree: workspace,
                context: worktreeContext ?? SidebarWorktreeContext(worktree: workspace), session: step.sessionName) {
                Button { selectWorkspaceSession(chip.session) } label: {
                    HStack(spacing: 6) {
                        AgentStatusDot(dot: .asking)
                        Text("\(chip.title) asks").lineLimit(1)
                    }
                    .font(.footnote.weight(.medium))
                    .padding(.horizontal, 12).frame(minHeight: 36)
                    .background(.regularMaterial, in: Capsule())
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("workspace.agent.askingChip")
            }
        }
        .padding(.horizontal, 12).padding(.top, 8)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { compactHeaderHeight = $0 }
        .foregroundStyle(terminalTheme.foreground)
        .environment(\.colorScheme, terminalTheme.isDark ? .dark : .light)
    }

    private struct NotificationRecoveryKey: Equatable {
        let occurrenceID: UUID?
        let clientID: ObjectIdentifier?
        let isReady: Bool
    }

    private var notificationRecoveryKey: NotificationRecoveryKey {
        // Let a pending page declare expiry before consuming the notification.
        // Recovery enters .installing itself; that must not cancel this task.
        .init(occurrenceID: notificationPaneActivation?.request?.id,
              clientID: client.map(ObjectIdentifier.init),
              isReady: connection == .live && client?.connectionState == .live && isPaneFocused
                  && client?.paging?.status != .loading
                  && scenePhase == .active && gate.isUnlocked)
    }

    private var dialKey: DialKey {
        DialKey(scene: scenePhase, gateUnlocked: gate.isUnlocked)
    }

    private struct DialKey: Hashable {
        let scene: ScenePhase
        let gateUnlocked: Bool
    }

    private struct ConversationDialKey: Hashable {
        let dial: DialKey
        let completionID: String?
        let assignmentID: String?
    }

    private func driveConnection() async {
        await Self.driveConnection(
            scene: scenePhase, gateUnlocked: gate.isUnlocked, connection: $connection,
            client: client, retainedPane: retainedPanes?.cached(retainedPaneKey),
            openTerminal: { await openTerminal() }, verifyThenOpen: verifyThenOpen
        )
    }

    static func driveConnection(
        scene: ScenePhase, gateUnlocked: Bool, connection: Binding<ConnectionState>,
        client: SessionClient?, retainedPane: RetainedMobilePane?,
        openTerminal: () async -> Void, verifyThenOpen: () async -> Void
    ) async {
        guard !Task.isCancelled else { return }
        if LiveSessionReadiness.shouldSuspendTransport(scene: scene) {
            client?.suspend()
            if connection.wrappedValue != .ended { connection.wrappedValue = .suspended }
            // RootView's coordinator access gate tears down the negotiated
            // connection on the same `.background` transition. The
            // foreground provider re-negotiates after that eviction.
            return
        }
        guard LiveSessionReadiness.isActive(scene: scene, gateUnlocked: gateUnlocked) else { return }
        switch connection.wrappedValue {
        case .ended:
            return
        case .live:
            // RootView can suspend the pool even if SwiftUI cancels this
            // pane's background task before it records .suspended.
            guard let retainedPane, retainedPane.client === client,
                  retainedPane.requiresValidation, retainedPane.client.connectionState != .ended
            else { return }
            await verifyThenOpen()
        case .connecting:
            // First dial — trust the paired panes snapshot that put the
            // user here. Skip verification to keep the cold-open fast.
            await openTerminal()
        case .suspended:
            // IOS-7.2 / IOS-7.3: verify the session still exists before
            // re-opening a terminal channel that the host can't satisfy.
            await verifyThenOpen()
        }
    }

    private func applyPresentation(_ presentation: RemoteHostPresentation?) {
        let macConfig = presentation?.ghosttyConfig
        appliedPresentation = presentation
        historyScrollChords = presentation?.keybindings.historyChords ?? []
        let savedFontSize = step.worktreePath.flatMap {
            fontSizeStore.fontSize(
                hostID: step.host.id,
                worktreePath: $0
            )
        }
        let text = GhosttyConfigFetcher.terminalConfig(
            macConfig: macConfig,
            savedFontSize: savedFontSize
        )
        let previousEffective = effectiveBaseConfigText
        preferredStyle = GhosttyConfigFetcher.preferredInterfaceStyle(
            for: macConfig
        )
        baseConfigText = text
        terminalTheme = GhosttyThemeColors(parsingConfigText: macConfig ?? "")
        if controller == nil {
            controller = retainedPanes?.cached(retainedPaneKey)?.container?.terminalView.controller
                ?? MobileTerminalControllerFactory.make(configText: text)
            if preferredFontSize == nil {
                preferredFontSize = savedFontSize
            }
        } else {
            let effective = Self.configByApplyingFontPreference(preferredFontSize, to: text)
            if effective != previousEffective {
                controller?.updateConfigSource(.generated(effective + "\nlink-previews = true\n"))
            }
        }
    }

    private func verifyThenOpen() async {
        guard let coordinator else {
            await openTerminal(skipValidation: true)
            return
        }
        // Start terminal resume immediately in parallel with panes-state
        // verification so both channels share the same SSH handshake without
        // serializing terminal attach behind panes-state (saving 3 RTTs).
        var validatedPane: RetainedMobilePane?
        await SessionRehydration.verifyConcurrently(
            sessionName: step.sessionName,
            openTerminal: {
                openTerminalNow()
                validatedPane = retainedPanes?.cached(retainedPaneKey)
            },
            fetchWorktrees: {
                try await coordinator.worktreePanes(for: step.host)
            },
            onEnded: {
                guard connection != .ended,
                      retainedPanes?.cached(retainedPaneKey) === validatedPane else { return }
                retainedPanes?.remove(retainedPaneKey)
                connection = .ended
                detachSession()
            }
        )
    }

    private func openTerminal(skipValidation: Bool = false) async {
        // Guard before the dial so we do not negotiate an authenticated
        // channel that we would immediately abort.
        if Task.isCancelled || connection == .ended { return }
        var deferredValidationPane: RetainedMobilePane?
        if let cached = retainedPanes?.cached(retainedPaneKey) {
            if cached.client.connectionState == .ended {
                connection = .ended
                detachSession()
                return
            }
            if !skipValidation, cached.requiresValidation, coordinator != nil {
                // Routes popped during backgrounding still validate on reuse,
                // but concurrently with resume rather than blocking attach.
                deferredValidationPane = cached
            }
        }
        openTerminalNow()

        if let validatedPane = deferredValidationPane, let coordinator {
            let rows = try? await coordinator.worktreePanes(for: step.host)
            guard !Task.isCancelled, connection != .ended else { return }
            if retainedPanes?.cached(retainedPaneKey) === validatedPane, let rows,
               SessionRehydration.decide(sessionName: step.sessionName, worktreesResult: .success(rows)) == .ended {
                retainedPanes?.remove(retainedPaneKey)
                connection = .ended
                detachSession()
            }
        }
    }

    private func updateTerminalVisibility() {
        guard let client else { return }
        if let retainedPanes, retainedPanes.cached(retainedPaneKey)?.client === client {
            retainedPanes.attach(retainedPaneKey, owner: retainedAttachmentID, visible: !showsChat)
        } else {
            client.setVisibility(showsChat ? .hidden : .visible)
        }
    }

    private func openTerminalNow() {
        if Task.isCancelled || connection == .ended { return }
        if let cached = retainedPanes?.cached(retainedPaneKey), cached.client.connectionState == .ended {
            connection = .ended
            detachSession()
            return
        }
        if let client {
            guard client.connectionState != .ended else {
                connection = .ended
                detachSession()
                return
            }
            updateTerminalVisibility()
            if let cached = retainedPanes?.cached(retainedPaneKey), cached.client === client {
                cached.resume()
            } else {
                client.resume()
            }
            connection = .live
            return
        }
        let makeClient = { () -> SessionClient in
            let sessionClient = SessionClient.live(
                sessionName: step.sessionName,
                role: Self.sessionRole,
                // REMOTE-2.1 (substance; the spec ID itself lands in W4):
                // `makeRemoteConnectionProvider` captures the COORDINATOR +
                // host, not a pre-resolved connection — every dial
                // `SessionClient`'s backoff loop performs asks the
                // coordinator fresh (and is the ONLY negotiation path;
                // there is no separate pre-resolve here), so a
                // degraded/evicted connection heals via a real
                // re-negotiation instead of redialing the same dead actor forever.
                remoteConnectionProvider: makeRemoteConnectionProvider(
                    coordinator: coordinator, host: step.host, sessionName: step.sessionName, supplied: remoteConnectionProvider
                )
            )
            sessionClient.isLinuxHost = coordinator?.pairedKind(for: step.host) == .linux
            let initialViewport = seededInitialViewport()
            sessionClient.seedInitialViewport(cols: initialViewport.cols, rows: initialViewport.rows)
            return sessionClient
        }
        let new: SessionClient
        if let retainedPanes {
            retainedPanes.attach(retainedPaneKey, owner: retainedAttachmentID, visible: !showsChat)
            new = retainedPanes.acquire(retainedPaneKey) { RetainedMobilePane(client: makeClient(), assignmentID: sessionAgent?.assignmentID) }.client
        } else {
            new = makeClient()
            new.setVisibility(showsChat ? .hidden : .visible)
            new.start()
        }
        if Task.isCancelled || connection == .ended || new.connectionState == .ended {
            if new.connectionState == .ended { connection = .ended }
            if let retainedPanes {
                retainedPanes.detach(retainedPaneKey, owner: retainedAttachmentID)
            } else {
                new.stop()
            }
            return
        }
        client = new
        connection = .live
    }

    private func seededInitialViewport() -> (cols: UInt16, rows: UInt16) {
        let savedFontSize = step.worktreePath.flatMap {
            fontSizeStore.fontSize(hostID: step.host.id, worktreePath: $0)
        }
        let cachedConfig = baseConfigText ?? coordinator?.cachedPresentation(for: step.host)?.ghosttyConfig
        let resolvedFontSize = preferredFontSize
            ?? savedFontSize
            ?? cachedConfig.flatMap { GhosttyConfigFetcher.lastFontSize(in: $0).map(Float.init) }
            ?? 13
        let screenBounds = Self.activeWindowScreenBounds()
        return TerminalViewportGeometryCache.shared.initialViewport(
            screenSize: screenBounds.size,
            layoutMode: viewportCacheLayoutMode,
            fontSize: resolvedFontSize
        )
    }

    private var viewportCacheLayoutMode: TerminalViewportGeometryCache.LayoutMode {
        if isTerminalSheet { return .sheet }
        if isEmbeddedPane { return .embedded }
        return .fullscreen
    }

    private static func activeWindowScreenBounds() -> CGRect {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let active = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first {
            return active.screen.bounds
        }
        return CGRect(x: 0, y: 0, width: 390, height: 844)
    }

    private var loadingPlaceholder: some View {
        Color.black.overlay(ProgressView().tint(.white))
    }

    private var exitKey: String {
        "\(step.host.id)/\(step.sessionName)/\(connectedAssignment ?? "")"
    }

    private var endedBanner: some View {
        ContentUnavailableView {
            Label("Session no longer running", systemImage: "xmark.circle")
        } description: {
            if let diagnostic = exitDiagnostic, diagnostic.key == exitKey {
                Text("Process exited with status \(diagnostic.status).")
                if !diagnostic.output.isEmpty {
                    ScrollView {
                        Text(diagnostic.output).font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled).multilineTextAlignment(.leading)
                    }.frame(maxHeight: 240)
                }
            } else {
                Text("This pane's process exited.")
            }
        } actions: {
            if !isEmbeddedPane || onBackToWorktrees != nil {
                Button("Back to worktrees", action: popToParent)
                    .buttonStyle(.borderedProminent)
            }
        }
        .background(.regularMaterial)
    }

    /// Partially-transparent back button in the top-left. The nav bar is
    /// hidden while the terminal is full-screen, so this is the only
    /// in-app affordance for going back (edge-swipe is still available
    /// but undiscoverable).
    private var backButton: some View { backControl }

    var backAccessibilityLabel: String { backControl.hostAccessibilityLabel }

    private var backControl: TerminalBackControl {
        TerminalBackControl(
            step: step, hostRows: attentionWorktrees, navigation: sidebarNavigation,
            showsProjectRail: showsProjectRail,
            entries: recentPaneActions?.history.entries.filter {
                $0.hostID != step.host.id || $0.visit.item.paneID != step.sessionName
                    || $0.visit.item.worktreeID != step.worktreePath
            } ?? [],
            back: popToParent,
            open: { recentPaneActions?.open($0) }
        )
    }

    private var retainedPaneKey: RetainedPaneClientPool<RetainedMobilePane>.Key {
        .init(hostID: step.host.id, sessionName: step.sessionName)
    }

    private func applyHostRows(_ reading: HostRowsReading?) {
        guard let reading else { return }
        let rows: [WorktreePanes]
        (rows, hostReportedLive) = Self.hostRows(after: reading, current: attentionWorktrees, hostReported: hostReportedLive)
        attentionWorktrees = rows
        guard !rows.isEmpty else { return }
        let projects = multiHostFeed?.state.snapshot(of: step.host.id)?.projects ?? SidebarProjection.projects(rows)
        recentPaneActions?.history.reconcile(hostID: step.host.id, worktrees: rows, projects: projects)
        if let current = rows.first(where: { $0.path == step.worktreePath }) {
            terminalSheetWorktree = current
            // AGENT-6.544: remembers which sessions are shells, for when an agent starts in one.
            if current.layout != nil {
                appState?.workspaceStore.synchronize(hostID: step.host.id, worktree: current, focused: nil, revealFocused: false)
            }
        }
        recordRecentVisit()
    }

    private func recordRecentVisit() {
        guard !recordedRecentVisit, isPaneFocused, connection == .live,
              let history = recentPaneActions?.history,
              let row = attentionWorktrees.first(where: {
                  $0.path == step.worktreePath && $0.layout?.leaves.contains(where: { $0.sessionName == step.sessionName }) == true
              }) else { return }
        history.record(hostID: step.host.id, hostLabel: step.host.label, worktree: row, sessionName: step.sessionName)
        recordedRecentVisit = true
    }

    func popToParent() {
        agentLaunchSelection.invalidate()
        if let onBackToWorktrees {
            onBackToWorktrees()
            return
        }
        guard !navigationPath.isEmpty else { return }
        navigationPath = step.worktreePickerPath(showsProjectRail: showsProjectRail)
    }

    var terminalBackSwipeAction: (() -> Void)? {
        guard isFullScreen else { return nil }
        return { popToParent() }
    }

    @ViewBuilder
    private func reconnectBanner(client: SessionClient) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "wifi.exclamationmark")
            VStack(alignment: .leading, spacing: 2) {
                Text("Reconnecting…")
                    .font(.subheadline.weight(.semibold))
                if case .reconnecting(let attempt) = client.connectionState {
                    Text("Attempt \(attempt)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button("Reconnect") { client.forceReconnectNow() }
                .buttonStyle(.bordered)
                .controlSize(.small)
            Button("Back to worktrees") { popToParent() }
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(.separator.opacity(0.35), lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private var terminalChrome: some View {
        let shouldShowTakeControl = client.map {
            Self.shouldShowTakeControl(clientCanTakeControl: $0.canTakeControl, showsChat: showsChat)
        } ?? false
        let shouldExposeKeyboard = client.map {
            Self.shouldExposeKeyboard(clientIsOwner: $0.isOwner)
        } ?? false
        if shouldShowTakeControl || shouldExposeKeyboard {
            VStack(spacing: 8) {
                if let client, shouldShowTakeControl {
                    takeControlButton(client: client)
                }
                if shouldExposeKeyboard && isKeyboardVisible {
                    terminalControlBar
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if shouldExposeKeyboard && !keyboardAllowed && !showsChat {
                    HStack {
                        Spacer()
                        keyboardButton
                            .transition(.opacity.combined(with: .scale))
                    }
                    .padding(.trailing, 12)
                }
            }
            // No gap below the bar while the keyboard is up — it should sit
            // flush against the keyboard. The 8pt breathing room is only for
            // the keyboard-hidden affordances (compact button / take-control),
            // which float above the home indicator.
            .padding(.bottom, isKeyboardVisible ? 0 : 8)
        } else {
            Color.clear
                .frame(width: 0, height: 0)
        }
    }

    /// When the keyboard is hidden by user intent, the only visible
    /// terminal chrome is a compact show-keyboard affordance.
    @ViewBuilder
    private var keyboardButton: some View {
        if !keyboardAllowed {
            TerminalFloatingGlyphButton(
                systemName: "keyboard",
                accessibilityLabel: "Show keyboard"
            ) {
                keyboardAllowed = true
                focusRequestCount += 1
            }
            // CONTEXT-49.6: the scrollback map's strip runs behind this button.
            .coversScrollbackRail()
        }
    }

    private func takeControlButton(client: SessionClient) -> some View {
        Button {
            client.takeControl()
        } label: {
            Label("Take Control", systemImage: "hand.raised.fill")
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .modifier(TerminalFloatingGlass())
        // The scrollback map's cards run behind this button.
        .coversScrollbackRail()
        .accessibilityLabel("Take Control")
    }

    private var terminalControlBar: some View {
        // Bar is only mounted when `connection == .live`, where
        // `client != nil` — the optional-chaining is purely to satisfy
        // the compiler.
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Self.terminalControlBarItems, id: \.self) { item in
                    terminalControlBarItem(item)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(.separator.opacity(0.35), lineWidth: 0.5)
        )
        .padding(.horizontal, 8)
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private func terminalControlBarItem(_ item: TerminalControlBarItem) -> some View {
        switch item {
        case .escape:
            terminalTextControl("Esc", accessibilityLabel: "Escape", completionKey: .escape) {
                client?.sendEscape()
            }
        case .tab:
            terminalTextControl("Tab", accessibilityLabel: "Tab", completionKey: .accept) {
                client?.sendTab(shift: paneContainerBox.view?.isTrayShiftSelected == true)
            }
        case .stickyControl:
            terminalModifierControl(
                "Ctrl",
                accessibilityLabel: "Sticky Control",
                activation: stickyControlActivation
            ) {
                paneContainerBox.view?.toggleStickyControlModifier()
            }
        case .controlC:
            terminalTextControl("^C", accessibilityLabel: "Control C") {
                client?.sendControl(.c)
            }
        case .shift:
            terminalModifierControl(
                "Shift",
                accessibilityLabel: "Tray Shift",
                activation: isTrayShiftSelected ? .locked : .inactive
            ) {
                paneContainerBox.view?.toggleTrayShift()
            }
        case .controlD:
            terminalTextControl("^D", accessibilityLabel: "Control D") {
                client?.sendControl(.d)
            }
        case .navigationDivider, .returnDivider:
            Divider().frame(height: 28)
        case .left:
            terminalIconControl("arrow.left", accessibilityLabel: "Left arrow") {
                client?.sendArrow(.left, shift: paneContainerBox.view?.isTrayShiftSelected == true)
            }
        case .down:
            terminalIconControl("arrow.down", accessibilityLabel: "Down arrow", completionKey: .down) {
                client?.sendArrow(.down, shift: paneContainerBox.view?.isTrayShiftSelected == true)
            }
        case .up:
            terminalIconControl("arrow.up", accessibilityLabel: "Up arrow", completionKey: .up) {
                client?.sendArrow(.up, shift: paneContainerBox.view?.isTrayShiftSelected == true)
            }
        case .right:
            terminalIconControl("arrow.right", accessibilityLabel: "Right arrow") {
                client?.sendArrow(.right, shift: paneContainerBox.view?.isTrayShiftSelected == true)
            }
        case .submitReturn:
            terminalIconControl("return", accessibilityLabel: "Submit return", completionKey: .accept) {
                client?.submitReturn()
            }
        case .literalLineFeed:
            terminalTextControl("LF", accessibilityLabel: "Insert newline") {
                client?.insertNewline()
            }
        case .autocorrection:
            terminalAutocorrectionControl
        case .hideKeyboard:
            terminalIconControl(
                "keyboard.chevron.compact.down",
                accessibilityLabel: "Hide keyboard",
                sendsInput: false
            ) {
                paneContainerBox.view?.resetStickyModifiers()
                keyboardAllowed = false
                UIApplication.shared.sendAction(
                    #selector(UIResponder.resignFirstResponder),
                    to: nil, from: nil, for: nil
                )
            }
        }
    }

    @ViewBuilder
    private var remoteOpenControls: some View {
        if !isTerminalSheet, let worktree = step.worktreePath, let coordinator {
            RemoteOpenButton(host: step.host, worktree: worktree, coordinator: coordinator,
                sessionName: step.sessionName,
                ownerDeviceID: client?.isOwner == true ? coordinator.localDeviceID : nil,
                isActive: isPaneFocused && scenePhase == .active && gate?.state == .unlocked && connection == .live,
                managementTransport: previewManagementTransport,
                browserConnectionReady: connection == .live,
                isPaneFocused: isPaneFocused,
                hasOwnershipSnapshot: client?.ownershipSnapshot != nil,
                theme: terminalTheme,
                showsWorktreeContext: !isEmbeddedPane,
                showsPreviewLibrary: compactWorkspace != nil,
                leadingControl: isFullScreen ? AnyView(agentViewSwitch) : nil,
                exportControls: isEmbeddedPane ? paneControlsSink.map { sink in { sink(step.sessionName, $0) } } : nil,
                isPaneOwner: { client?.isOwner == true },
                canPresentAuthentication: { true },
                terminalRequest: $terminalBrowserRequest)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { floatingControlsHeight = $0 }
                .fixedSize(horizontal: isEmbeddedPane, vertical: isEmbeddedPane)
        } else if isFullScreen {
            TerminalFloatingControlGroup(compactGlyphs: compactWorkspace != nil) { agentViewSwitch }
        }
    }

    private func openTerminalLink(_ url: URL, client: SessionClient, onHost: Bool) {
        guard let coordinator, let worktree = step.worktreePath else {
            terminalBrowserError = "Browser links require a tracked worktree on the originating host."
            return
        }
        if AgentLink.handles(url) {
            let link = MobileAgentLink(url: url, host: step.host, worktreePath: worktree, session: step.sessionName,
                                       onHost: onHost, feed: multiHostFeed)
            guard canOpenTerminalLinks else {
                terminalBrowserError = "Reconnect and take control of the originating pane to open this link."
                return
            }
            guard link.worktree != nil else {
                terminalBrowserError = BrowserPlace.thisDevice(host: step.host.label).paneNotListed
                return
            }
            agentLink = link
            return
        }
        terminalBrowserRequest = TerminalBrowserRequest(url: url, scope: .init(
            hostID: step.host.id, worktree: worktree, sessionName: step.sessionName,
            ownerDeviceID: client.isOwner ? coordinator.localDeviceID : nil), onHost: onHost)
    }

    /// Followers scale an authoritative canvas; owners use the physical viewport.
    @ViewBuilder
    private var terminalContent: some View {
        if let controller, let client {
            activeTerminal(
                client: client,
                controller: controller
            )
        } else {
            // Mac-config fetch in flight, or client not yet assigned.
            loadingPlaceholder
        }
    }

    @ViewBuilder
    private func activeTerminal(
        client: SessionClient,
        controller: TerminalController
    ) -> some View {
        let terminalHost = paneWorktree?.origin?.deviceID ?? step.host.remoteDeviceID
        let pane = TerminalPaneView(
            session: client.session,
            controller: controller,
            authoritativeGrid: client.snapshotCanvasGrid,
            showsAdditionalHistory: true,
            pendingFocusRequests: decision.isPresented ? 0 :
                max(0, focusRequestCount - consumedFocusRequestCount)
                + externalPendingFocusRequests,
            onFocusRequestsConsumed: {
                consumedFocusRequestCount = focusRequestCount
                onExternalFocusRequestsConsumed?()
            },
            committedSoftwareInput: Self.isTerminalKeyboardEligible(
                clientIsOwner: client.isOwner,
                isPaneFocused: isPaneFocused,
                keyboardAllowed: keyboardAllowed && !decision.isPresented
            ) ? .init(
                insertText: { text in
                    // A focus/eligibility update can flush the pending token
                    // after ownership changed. It must not request takeover.
                    guard client.isOwner, client.connectionState == .live else { return }
                    client.sendSoftwareKeyboardText(text)
                },
                insertControlByte: { byte in client.sendControlByte(byte) },
                deleteBackward: { client.deleteBackward() }
            ) : nil,
            agentCompletion: agentCompletion,
            isAutocorrectionEnabled: isAutocorrectionEnabled,
            hardwareKeyboardCommands: isPaneFocused ? commandContext.map {
                    MobileGhosttyCommandButtons.hardwareKeyboardCommands(for: $0)
                } ?? [] : [],
            renderPace: client.renderPace,
            onUserInteraction: { [weak client] in
                client?.wakeRenderer()
                onPaneInteraction?()
            },
            onApplicationScrollRequested: { [weak client] in
                guard let client, client.canTakeControl else { return }
                keyboardAllowed = false
                client.takeControl()
            },
            configuredFontSize: effectiveBaseConfigText.flatMap {
                GhosttyConfigFetcher.lastFontSize(in: $0).map(Float.init)
            },
            onFontSizeChange: fontSizeChangeHandler(isOwner: client.isOwner),
            preferredInterfaceStyle: preferredStyle,
            onPasteRequested: { [weak client] in
                client?.pasteFromClipboard() ?? false
            },
            onUserInput: reportTyping,
            onFilesPasted: { [weak client] files in
                guard let client else {
                    SessionClient.discardFiles(files)
                    return false
                }
                return client.sendFilePaste(files)
            },
            isTerminalOwner: client.isOwner,
            onBackRequested: terminalBackSwipeAction,
            captureContainer: { [paneContainerBox, client, hostID = step.host.id, terminalCoveredHeight] view in
                view.topCoveredHeight = terminalCoveredHeight
                let decode: @MainActor @Sendable (Data) -> String? = { data in
                    MobileWorktreeDrag.address(data, for: terminalHost)
                }
                view.terminalView.localTextDrop = (MobileWorktreeDrag.referenceType.identifier, decode)
                if paneContainerBox.view !== view || paneContainerBox.controlAttachmentID != view.controlAttachmentID {
                    paneContainerBox.view = view
                    paneContainerBox.controlAttachmentID = view.controlAttachmentID
                    MobileTerminalRegistry.shared.register(view, hostID: hostID, sessionName: client.sessionName)
                    let mapModel = view.scrollbackMapModel
                    DispatchQueue.main.async { if scrollbackMapModel !== mapModel { scrollbackMapModel = mapModel } }
                    let shiftSelected = view.isTrayShiftSelected
                    DispatchQueue.main.async { isTrayShiftSelected = shiftSelected }
                }
                view.onTrayShiftSelectionChange = { selected in
                    DispatchQueue.main.async { isTrayShiftSelected = selected }
                }
                if let cached = retainedPanes?.cached(retainedPaneKey), cached.client === client {
                    cached.container = view
                }
                client.additionalHistoryRowCapacity = { [weak view] in
                    view?.snapshotScrollView.additionalHistoryRowCapacity ?? 0
                }
                view.historyScrollChords = historyScrollChords
                view.onHistoryViewportChange = { [weak client] requestHistory in
                    Task { @MainActor in
                        await client?.historyViewportDidChange(requestHistory: requestHistory)
                    }
                }
                view.onPhysicalViewportReady = { [weak client = client, weak view, layoutMode = viewportCacheLayoutMode, preferredFontSize, baseConfigText, keyboardVisible = isKeyboardVisible] viewport in
                    let screenSize = Self.activeWindowScreenBounds().size
                    let isNarrowEmbeddedSplit = layoutMode == .embedded
                        && (view?.bounds.width ?? 0) > 0
                        && (view?.bounds.width ?? 0) < screenSize.width * 0.5
                    if !keyboardVisible && !isNarrowEmbeddedSplit {
                        let fontSize = preferredFontSize
                            ?? baseConfigText.flatMap { GhosttyConfigFetcher.lastFontSize(in: $0).map(Float.init) }
                            ?? 13
                        TerminalViewportGeometryCache.shared.record(
                            cols: viewport.columns,
                            rows: viewport.rows,
                            screenSize: screenSize,
                            layoutMode: layoutMode,
                            fontSize: fontSize
                        )
                    }
                    client?.physicalViewportDidBecomeReady(viewport)
                }
                view.setStickyControlActivationChangeHandler { activation in
                    // This callback can fire while UIViewRepresentable is
                    // applying input eligibility. Leave that update cycle
                    // before mutating SwiftUI state.
                    DispatchQueue.main.async {
                        stickyControlActivation = activation
                    }
                }
            },
            retainedContainer: retainedPanes?.cached(retainedPaneKey)?.container,
            onExplainSelection: explainSelection,
            onOpenURL: { openTerminalLink($0, client: client, onHost: false) },
            onOpenURLOnHost: { openTerminalLink($0, client: client, onHost: true) },
            linkContext: AnyHashable(TerminalBrowserRequest.Scope(hostID: step.host.id,
                worktree: step.worktreePath ?? "", sessionName: step.sessionName,
                ownerDeviceID: client.isOwner ? coordinator?.localDeviceID : nil)),
            hostLabel: step.host.label
        )
        pane
            .onAppear {
                agentCompletion.currentWorktreePath = step.worktreePath
                let provider: RemoteConnectionProvider? = coordinator == nil ? nil : makeRemoteConnectionProvider(
                    coordinator: coordinator, host: step.host, sessionName: step.sessionName
                )
                let baseURL = step.host.baseURL
                let worktreePath = step.worktreePath
                agentCompletion.loadCandidates = {
                    try await AgentCompletionsFetcher.fetch(
                        baseURL: baseURL, provider: provider, worktreePath: worktreePath
                    )
                }
            }
            .onChange(of: client.isOwner) { wasOwner, isOwner in
                if !isOwner { agentCompletion.cancel(preserveLiteral: false) }
                if Self.shouldSynchronizeViewportOnOwnerTransition(
                    wasOwner: wasOwner,
                    isOwner: isOwner
                ) {
                    // Publish the physical viewport after the follower canvas is released.
                    DispatchQueue.main.async { [paneContainerBox] in
                        paneContainerBox.fitTerminalToCurrentSize()
                    }
                }
                if Self.shouldFocusKeyboardOnOwnerTransition(
                    wasOwner: wasOwner,
                    isOwner: isOwner,
                    keyboardAllowed: keyboardAllowed && !decision.isPresented
                ), isPaneFocused {
                    focusRequestCount += 1
                }
            }
    }

    private func fontSizeChangeHandler(
        isOwner: Bool
    ) -> ((Float) -> Void)? {
        guard isOwner, let worktreePath = step.worktreePath else { return nil }
        let hostID = step.host.id
        return { [fontSizeStore] fontSize in
            preferredFontSize = fontSize
            fontSizeStore.setFontSize(
                fontSize,
                hostID: hostID,
                worktreePath: worktreePath
            )
        }
    }

    /// Wraps a control-bar action so that pressing any key while a
    /// terminal selection is active first cancels the selection
    /// (IOS-11.7). Terminal key entries in `terminalControlBar` route their
    /// action through this wrapper.
    private func controlBarAction(
        _ body: @escaping () -> Void,
        resetsInputContext: Bool = true,
        sendsInput: Bool = true,
        completionKey: AgentCompletionKey? = nil
    ) -> () -> Void {
        { [paneContainerBox, reportTyping] in
            paneContainerBox.view?.cancelPendingApplicationScroll()
            paneContainerBox.cancelActiveSelectionIfAny()
            if sendsInput { reportTyping?() }
            if let completionKey, paneContainerBox.view?.handleAgentCompletionControl(completionKey) == true { return }
            if resetsInputContext { paneContainerBox.view?.terminalView.commitAndResetTextContext() }
            body()
        }
    }

    private func terminalTextControl(
        _ title: String,
        accessibilityLabel: String,
        completionKey: AgentCompletionKey? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: controlBarAction(action, completionKey: completionKey)) {
            Text(title)
                .font(.footnote.monospaced().weight(.semibold))
                .foregroundStyle(.primary)
                .frame(minWidth: 44, minHeight: 34)
                .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityLabel(accessibilityLabel)
    }

    private func terminalModifierControl(
        _ title: String,
        accessibilityLabel: String,
        activation: TerminalInputContainerView.StickyControlActivation,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: controlBarAction(action, resetsInputContext: false, sendsInput: false)) {
            Text(title)
                .font(.footnote.monospaced().weight(.semibold))
                .foregroundStyle(activation == .inactive ? Color.primary : Color.accentColor)
                .frame(minWidth: 44, minHeight: 34)
                .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(
                    activation == .inactive ? Color.clear : Color.accentColor,
                    lineWidth: activation == .locked ? 2 : 1
                )
        }
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(stickyControlAccessibilityValue(activation))
    }

    private func stickyControlAccessibilityValue(
        _ activation: TerminalInputContainerView.StickyControlActivation
    ) -> String {
        switch activation {
        case .inactive: "Off"
        case .armed: "On for next key"
        case .locked: "Locked"
        }
    }

    private func terminalIconControl(
        _ systemName: String,
        accessibilityLabel: String,
        completionKey: AgentCompletionKey? = nil,
        sendsInput: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: controlBarAction(action, sendsInput: sendsInput, completionKey: completionKey)) {
            Image(systemName: systemName)
                .font(.body.weight(.semibold))
                .foregroundStyle(.primary)
                .frame(width: 38, height: 34)
                .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityLabel(accessibilityLabel)
    }

    private var terminalAutocorrectionControl: some View {
        // A preference change must preserve the current input context and
        // completion token, so it does not use the terminal-key action wrapper.
        Button { isAutocorrectionEnabled.toggle() } label: {
            Image(systemName: "textformat.abc")
                .font(.body.weight(.semibold))
                .foregroundStyle(isAutocorrectionEnabled ? Color.accentColor : Color.primary)
                .frame(width: 38, height: 34)
                .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(isAutocorrectionEnabled ? Color.accentColor : Color.clear, lineWidth: 2)
        }
        .accessibilityLabel("Auto-correct")
        .accessibilityValue(isAutocorrectionEnabled ? "On" : "Off")
        .accessibilityAddTraits(isAutocorrectionEnabled ? .isSelected : [])
    }
}

/// Persists recently observed physical terminal dimensions keyed by screen size,
/// layout mode, and font size so cold pane opens can start `openTerminalSession`
/// immediately with accurate geometry instead of waiting for UIKit layout.
@MainActor
final class TerminalViewportGeometryCache {
    enum LayoutMode: String {
        case fullscreen = "f"
        case embedded = "e"
        case sheet = "s"
    }

    static let shared = TerminalViewportGeometryCache()
    private static let defaultsKey = "GrafttyMobile.cachedTerminalViewports.v1"
    private static let maxEntries = 16

    struct Entry: Codable, Equatable {
        let key: String
        let cols: UInt16
        let rows: UInt16
    }

    private let defaults: UserDefaults
    private var entries: [Entry]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder.shared.decode([Entry].self, from: data) {
            self.entries = decoded
        } else {
            self.entries = []
        }
    }

    func record(cols: UInt16, rows: UInt16, screenSize: CGSize, layoutMode: LayoutMode, fontSize: Float) {
        guard cols >= 10, rows >= 5,
              let key = Self.cacheKey(screenSize: screenSize, layoutMode: layoutMode, fontSize: fontSize) else {
            return
        }
        if let existing = entries.last, existing.key == key, existing.cols == cols, existing.rows == rows {
            return
        }
        entries.removeAll { $0.key == key }
        entries.append(Entry(key: key, cols: cols, rows: rows))
        if entries.count > Self.maxEntries {
            entries.removeFirst(entries.count - Self.maxEntries)
        }
        if let encoded = try? JSONEncoder.shared.encode(entries) {
            defaults.set(encoded, forKey: Self.defaultsKey)
        }
    }

    func initialViewport(screenSize: CGSize, layoutMode: LayoutMode, fontSize: Float) -> (cols: UInt16, rows: UInt16) {
        if let key = Self.cacheKey(screenSize: screenSize, layoutMode: layoutMode, fontSize: fontSize),
           let hit = entries.last(where: { $0.key == key }) {
            return (hit.cols, hit.rows)
        }
        return Self.estimateViewport(screenSize: screenSize, layoutMode: layoutMode, fontSize: fontSize)
    }

    static func estimateViewport(screenSize: CGSize, layoutMode: LayoutMode, fontSize: Float) -> (cols: UInt16, rows: UInt16) {
        let validFont = fontSize.isFinite && fontSize > 0 ? Double(fontSize) : 13.0
        let clampedFont = max(8.0, min(64.0, validFont))
        let cellWidth = clampedFont * 0.62
        let cellHeight = clampedFont * 1.28
        let width = (screenSize.width.isFinite && screenSize.width > 0) ? Double(screenSize.width) : 390.0
        let height = (screenSize.height.isFinite && screenSize.height > 0) ? Double(screenSize.height) : 844.0
        let availableWidth = layoutMode == .embedded ? max(240.0, width * 0.65) : width
        let verticalChrome: Double = switch layoutMode {
        case .embedded: 120.0
        case .sheet: 180.0
        case .fullscreen: 140.0
        }
        let availableHeight = max(200.0, height - verticalChrome)
        let cols = UInt16(clamping: max(20, min(300, Int(availableWidth / cellWidth))))
        let rows = UInt16(clamping: max(10, min(150, Int(availableHeight / cellHeight))))
        return (cols, rows)
    }

    private static func cacheKey(screenSize: CGSize, layoutMode: LayoutMode, fontSize: Float) -> String? {
        guard screenSize.width.isFinite, screenSize.width > 0,
              screenSize.height.isFinite, screenSize.height > 0,
              fontSize.isFinite, fontSize > 0 else {
            return nil
        }
        let w = Int(min(10_000, screenSize.width).rounded())
        let h = Int(min(10_000, screenSize.height).rounded())
        let f = Int(min(1000.0, Double(fontSize) * 10.0).rounded())
        return "\(layoutMode.rawValue):\(w)x\(h)@\(f)"
    }
}
#endif

public extension SessionRehydration {
    /// Synchronously launches `openTerminal` before awaiting `fetchWorktrees` so
    /// foreground resume does not serialize terminal attach behind panes-state,
    /// then tears down via `onEnded` if the fresh snapshot shows the pane gone.
    @MainActor
    static func verifyConcurrently(
        sessionName: String,
        openTerminal: @MainActor () -> Void,
        fetchWorktrees: @MainActor () async throws -> [WorktreePanes],
        onEnded: @MainActor () -> Void
    ) async {
        openTerminal()
        guard !Task.isCancelled else { return }
        let result: Result<[WorktreePanes], Error>
        do {
            result = .success(try await fetchWorktrees())
        } catch {
            result = .failure(error)
        }
        guard !Task.isCancelled else { return }
        if decide(sessionName: sessionName, worktreesResult: result) == .ended {
            onEnded()
        }
    }
}
