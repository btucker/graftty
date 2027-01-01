import AppKit
import Combine
import GhosttyKit
import GrafttyKit
import GrafttyProtocol
import GrafttyCommandUI
@preconcurrency import UserNotifications

/// Spatial direction for pane navigation (goto_split left/right/up/down).
/// Promoted to top-level so both `TerminalManager` (callback signature) and
/// `GrafttyApp` (dispatch and menu) can reference it without qualification.
enum NavigationDirection {
    case left, right, up, down

    /// Bridge to `SplitTree.SpatialDirection`. Kept as a simple 1:1 map so
    /// the UI-layer enum stays app-local while the navigation policy lives
    /// in GrafttyKit where it can be unit-tested (TERM-7.3).
    var asSpatial: SplitTree.SpatialDirection {
        switch self {
        case .left: return .left
        case .right: return .right
        case .up: return .up
        case .down: return .down
        }
    }
}

enum HostManagedPaneCommand: Equatable {
    case split(PaneSplit)
    case close
    case surfaceClosed
    case focus(NavigationDirection)
    case focusOrder(forward: Bool)
    case toggleZoom
    case resize(direction: ResizeDirection, amount: UInt16)
    case equalize
}

/// Compound key identifying "this terminal's most recent position inside
/// this worktree." Used by `TerminalManager` to remember where a pane was
/// so it can be restored if the pane returns.
struct PaneHistoryKey: Hashable {
    let terminalID: PaneSlotID
    let worktreePath: String
}

/// Central lifecycle manager for libghostty surfaces.
///
/// Owns a single `ghostty_app_t` (via `GhosttyApp`) and a map from `PaneSlotID`
/// to `SurfaceHandle`. Bridges the model layer to libghostty.
///
/// # Threading
/// `@MainActor`-isolated. The underlying `GhosttyApp` may fire wakeup/action
/// callbacks from background threads; wakeups arrive as `Notification.Name.ghosttyWakeup`
/// which we translate into deferred main-queue `tick()` calls.
@MainActor
final class TerminalManager: ObservableObject {
    private var ghosttyApp: GhosttyApp?
    private var ghosttyConfig: GhosttyConfig?
    private var surfaces: [PaneSlotID: SurfaceHandle] = [:]
    nonisolated let ghosttyActions = GhosttyActionBridge()
    @Published private(set) var attachmentFailures: [PaneSlotID: TerminalFailure] = [:]
    private var evictedGridSizes: [PaneSlotID: GridSize] = [:]
    private var paneSessionIDs: [PaneSlotID: PaneSessionID] = [:]
    private var paneSlotIDsBySessionName: [String: PaneSlotID] = [:]
    private var paneWorktreePaths: [PaneSlotID: String] = [:]
    private var remoteViewerPaneSlots: Set<PaneSlotID> = []
    private var hostManagedPaneCommandHandlers:
        [PaneSlotID: (HostManagedPaneCommand) -> Void] = [:]
    /// The tabs of paired Macs' panes. A local pane's tab comes from its worktree.
    private var remoteAgentTabs: [PaneSlotID: AgentTabKey] = [:]
    var agentViews = AgentViewStore.shared
    private(set) var focusedTerminalID: PaneSlotID?
    let worktreeSleepState = WorktreeSleepState()
    var sleepingWorktreePaths: Set<String> { worktreeSleepState.paths }
    lazy var autoSleep = WorktreeAutoSleepController(terminalManager: self)

    func setSleepingWorktreePaths(_ paths: Set<String>) {
        if paths != sleepingWorktreePaths { worktreeSleepState.paths = paths }
    }

    func wakeWorktree(_ path: String) -> Bool { autoSleep.wake(path: path) }

    func wakePane(_ pane: PaneSlotID) -> Bool {
        if remoteViewerPaneSlots.contains(pane) { return true }
        guard let path = paneWorktreePaths[pane] else { return true }
        return wakeWorktree(path)
    }

    func isShellReady(_ pane: PaneSlotID) -> Bool { shellReadyFired.contains(pane) }

    /// Caps the number of worktrees with live surfaces (MEM-1.1).
    /// Lazy so it can capture `self` in the eviction callback after `init`.
    lazy var surfaceBudget = WorktreeSurfaceBudget(retainedBytes: { [weak self] slot in
        self?.surfaces[slot]?.estimatedRendererBytes
    }) { [weak self] leafID in
        self?.evictSurface(terminalID: leafID)
    }

    var ptyDeviceAvailability: () -> PtyDeviceAvailability = {
        PtyDeviceAvailability.live()
    }

    /// Terminal IDs for which `onShellReady` has already fired. Used to
    /// gate the callback to exactly one invocation per pane.
    private var shellReadyFired: Set<PaneSlotID> = []
    /// Fresh panes that already received an explicit spawn-time command.
    /// Their first shell-ready event must not also inject the user's default
    /// command, which could otherwise start a second agent on top of the one
    /// requested by `graftty worktree add --agent`.
    private var explicitInitialInputSurfaces: Set<PaneSlotID> = []
    /// Host-managed panes hold explicit launch input until shell integration
    /// reports the first prompt. Writing immediately after `zmx attach`
    /// starts can race shell startup and be consumed or discarded by init.
    private struct PendingInitialInput {
        let text: String
        let generation = UUID()
        var waiters: [CheckedContinuation<Bool, Never>] = []
    }

    private var pendingShellReadyInitialInput: [PaneSlotID: PendingInitialInput] = [:]
    private var shellStartupCommands: [PaneSlotID: String] = [:]
    private var shellStartupReceipts: [PaneSlotID: URL] = [:]
    /// ATTN-1.28: cleanup for an agent launch staged in a pane (its prompt
    /// file and durable initial task), run when the pane is destroyed.
    private var stagedLaunchCleanups: [PaneSlotID: () -> Void] = [:]
    private var initialInputDeliveryResults: [PaneSlotID: Bool] = [:]

    /// One probe serves every missing leaf in a restore request. Dropping a slot's
    /// entry invalidates the result for that slot without cancelling its siblings.
    private struct SurfaceRestore {
        let id: UUID
        let task: Task<Bool, Never>
        var visible: Bool?
        var startInBackground = false
    }

    private var surfaceRestores: [PaneSlotID: SurfaceRestore] = [:]

    func pendingSurfaceRestore(for slot: PaneSlotID) -> Task<Bool, Never>? {
        surfaceRestores[slot]?.task
    }

    /// Eviction can replace an in-flight restore while a caller waits.
    @discardableResult
    func waitForSurfaceRestores(in tree: SplitTree) async -> Bool {
        let slots = tree.allLeaves
        var completed = true
        while true {
            let tasks = Set(slots.compactMap { pendingSurfaceRestore(for: $0) })
            guard !tasks.isEmpty else { return completed }
            for task in tasks where !(await task.value) { completed = false }
        }
    }

    /// Cached grid size for a pane whose surface was evicted by the LRU
    /// budget. Replayed as `initialGridSize:` on the next `createSurface`
    /// for the same pane so the outer `zmx attach` PTY is spawned at the
    /// captured winsize. Cleared on consume or on destroy.
    struct GridSize: Equatable {
        var cols: UInt16
        var rows: UInt16
        var widthPx: UInt32
        var heightPx: UInt32

        init(_ s: ghostty_surface_size_s) {
            cols = s.columns
            rows = s.rows
            widthPx = s.width_px
            heightPx = s.height_px
        }

        var asGhosttySize: ghostty_surface_size_s {
            ghostty_surface_size_s(
                columns: cols,
                rows: rows,
                width_px: widthPx,
                height_px: heightPx,
                cell_width_px: 0,
                cell_height_px: 0
            )
        }
    }

    /// Terminal IDs that are the primary pane of a worktree — the pane
    /// eligible for first-pane-only startup behavior. Populated from each
    /// worktree's persisted `primaryPaneSlotID`.
    private var firstPaneMarkers: Set<PaneSlotID> = []

    /// Terminal IDs that were recreated by restore-on-launch rather than
    /// user-initiated open. Populated by `markRehydrated(_:)` from
    /// `GrafttyApp.restoreRunningWorktrees`.
    private var rehydratedSurfaces: Set<PaneSlotID> = []

    private var wakeupObserver: NSObjectProtocol?

    /// Set by `GrafttyApp` at startup. When non-nil and `isAvailable`,
    /// every new surface spawns `zmx attach <session> $SHELL` so the
    /// session survives Graftty quits. When nil or unavailable, surfaces
    /// fall back to libghostty's default $SHELL spawn.
    var zmxLauncher: ZmxLauncher?
    var spawnEnvironmentForTesting: [String: String]?

    /// Per-session remote attach counts; injected by GrafttyApp.startup()
    /// like zmxLauncher. Native display size/input authority is handled by
    /// `displayOwnershipStore`, so this remains connection accounting only.
    var remoteAttachmentRegistry: RemoteAttachmentRegistry?

    /// Process-wide display ownership state for native pane participation.
    /// Task 3 only assembles the dependency; Task 4 wires Mac resize/input
    /// authority through this store. Observed so the per-pane "Take Control"
    /// affordance appears/disappears reactively when another client (iOS/web)
    /// takes or releases a pane — those mutations happen off the main thread,
    /// so the notification is hopped onto the main actor.
    var displayOwnershipStore: SessionDisplayOwnershipStore? {
        didSet {
            ownershipObserverToken = displayOwnershipStore?.addObserver { [weak self] snapshot in
                Task { @MainActor in
                    let handle = self?.handle(forSessionName: snapshot.sessionName)
                    if handle?.canTakeDisplayControl() == true {
                        (handle?.view as? SurfaceNSView)?.agentCompletion.cancel(preserveLiteral: false)
                    }
                    handle?.synchronizeDisplayOwnership()
                }
            }
        }
    }
    private var ownershipObserverToken: SessionDisplayOwnershipStore.ObserverToken?

    /// Set by `GrafttyApp` after construction. When non-nil, pane add /
    /// remove flows propagate registration so the scanner can poll
    /// listening sockets for each pane's process subtree.
    var portScanner: PortScanner?

    /// `(terminalID → inner-shell PID)` cache. Resolving the shell PID
    /// from a zmx session log involves a disk read; the menu's "Move to
    /// current worktree" action calls `shellCwd(for:)` per right-click,
    /// so a one-shot lookup that re-uses the cached PID across clicks
    /// keeps that interaction snappy. Entries are dropped lazily on miss
    /// (shell exited / respawned) and via `forgetSurfaceRuntimeState`.
    private var cachedShellPIDs: [PaneSlotID: Int32] = [:]
    // Daemon logs outlive their shells. Do not reload a known-dead PID while
    // an asynchronous replacement is starting and has not written its log yet.
    private var obsoleteShellPIDs: [PaneSlotID: Int32] = [:]
    private var portScanSessionQuery: (id: UUID, launcher: ZmxLauncher, task: Task<ZmxLauncher.SessionInventory?, Never>)?
    private var portScanPaneGenerations: [PaneSlotID: UUID] = [:]
    lazy var paneForegroundProcess: @MainActor (PaneSlotID) -> PaneForegroundProcess = { [weak self] in
        guard let pid = self?.lookupShellPID(for: $0) else { return .unknown }
        return .read(rootPID: pid)
    }
    /// Asks the user before a close ends running work. Tests replace it.
    var confirmPaneClose: @MainActor (PaneRunningWork) async -> Bool = PaneCloseConfirmation.ask

    var shellPIDLogReader: @Sendable (URL, String) -> pid_t? = {
        ZmxPIDLookup.shellPID(logFile: $0, sessionName: $1)
    }

    /// Theme colors pulled from the ghostty config (background, foreground).
    /// Emitted post-`initialize()` once the config is read; defaults to
    /// `.fallback` before that so views have something to render with.
    @Published var theme: GhosttyTheme = .fallback

    /// Self-contained host presentation for mobile, where named theme files
    /// and config includes from this Mac are unavailable.
    func mobilePresentationConfig() -> String {
        let text = GhosttyConfigReader.portableConfig()
        guard let config = ghosttyConfig?.config else { return text }
        return GhosttyPresentationConfig.render(config: config, text: text)
    }

    func drawingThemeContext() -> String? {
        guard let config = ghosttyConfig?.config else { return nil }
        return GhosttyPresentationConfig.drawingContext(config: config)
    }

    /// Per-pane titles set by the running program via the OSC-0/OSC-2 escape
    /// sequences (e.g. `\033]0;TITLE\007`). Populated in response to
    /// `GHOSTTY_ACTION_SET_TITLE` after filtering obvious env-assignment
    /// leaks via `PaneTitle.isLikelyEnvAssignment`; cleaned up on
    /// `destroySurface`. Raw titles and PWDs are snapshotted at quit so a
    /// surviving shell keeps the same title priority when reattached.
    var titles: [PaneSlotID: String] = [:]
    var agentCompletionLoader: ((String?, AgentCompletionModel.CatalogUpdate?) async -> [AgentCompletionCandidate])?

    /// Per-pane last-known working directory, populated from OSC 7
    /// (`GHOSTTY_ACTION_PWD`). Used as the second tier of the sidebar
    /// label fallback chain after `titles`. Cleaned up on
    /// `destroySurface` alongside `titles`.
    var pwds: [PaneSlotID: String] = [:]

    /// Sidebar-only invalidation source for pane title changes. Keep this
    /// separate from TerminalManager's own objectWillChange because
    /// MainWindow observes the manager for theme/keybind changes; publishing
    /// pane titles through the manager invalidates the entire split view.
    let paneTitleInvalidations = PaneTitleInvalidationSource()

    /// Cached sidebar-visible pane titles. Raw `titles`/`pwds` can change
    /// frequently from shell integration; only display-equivalent changes
    /// trigger the sidebar-only invalidation source above.
    private var renderedTitles: [PaneSlotID: String] = [:]

    var displayTitles: [PaneSlotID: String] { renderedTitles }

    var paneTitleMetadata: [PaneSlotID: PaneTitleMetadata] {
        let slots = Set(titles.keys).union(pwds.keys)
        return Dictionary(uniqueKeysWithValues: slots.map { slot in
            (slot, PaneTitleMetadata(title: titles[slot], pwd: pwds[slot]))
        })
    }

    func restorePaneTitleMetadata(_ metadata: [PaneSlotID: PaneTitleMetadata]) {
        var changed = false
        for (slot, value) in metadata where renderedTitles[slot] == nil {
            let title = value.title.flatMap(PaneTitle.sanitize)
            let pwd = value.pwd
            guard title != nil || pwd != nil else { continue }
            if let title { titles[slot] = title }
            if let pwd { pwds[slot] = pwd }
            let display = PaneTitle.display(storedTitle: title, pwd: pwd)
            if !display.isEmpty {
                renderedTitles[slot] = display
                changed = true
            }
        }
        if changed { paneTitleInvalidations.schedule() }
    }

    /// Ghostty-config-derived keybind map, built in `initialize()` from the
    /// live `ghostty_config_t` via `GhosttyTriggerAdapter.resolver`.
    /// `GrafttyApp.commands` reads this to set menu `.keyboardShortcut(...)`
    /// modifiers dynamically.
    @Published private(set) var keybindBridge: GhosttyKeybindBridge =
        GhosttyKeybindBridge(resolver: { _ in nil }) {
        didSet { cachedHistoryScrollChords = keybindBridge.watchedHistoryChords }
    }

    /// Cached snapshot of `keybindBridge.watchedHistoryChords` so per-key
    /// dispatch avoids copying the bridge or allocating an array.
    private(set) var cachedHistoryScrollChords: [ShortcutChord] = []

    /// True when the user's Ghostty config has `split-preserve-zoom =
    /// navigation` (explicit opt-in from Ghostty 1.3). When true, a
    /// goto_split from a zoomed pane transfers zoom to the newly focused
    /// leaf instead of unzooming. Not `@Published` — only `navigatePane`
    /// reads it (synchronously), so a SwiftUI invalidation cascade here
    /// would just cause no-op re-renders.
    private(set) var splitPreserveZoomOnNavigation: Bool = false

    /// Remembered split-tree positions for terminals that have moved *out*
    /// of a worktree via PWD change. If the same pane later hops back
    /// (e.g., user `cd`s in/out/in), we use the breadcrumb to reinsert it
    /// next to its former neighbor instead of an arbitrary leaf.
    ///
    /// Outer key is `(terminalID, worktreePath)` compressed into a struct —
    /// a single terminal can accumulate history across several worktrees
    /// if the user keeps bouncing it around.
    private var rememberedPositions: [PaneHistoryKey: SplitTree.LeafPosition] = [:]

    /// Called when a terminal surface requests a split (from the right-click
    /// context menu, from libghostty action callbacks, or from future keyboard
    /// bindings). The host (GrafttyApp) wires this up to mutate AppState and
    /// spawn a new surface; without it, split requests no-op.
    var onSplitRequest: ((PaneSlotID, PaneSplit) -> Void)?

    /// Called when a terminal surface's right-click menu requests a
    /// move-to-worktree (PWD-1.1 / PWD-1.3). The host (GrafttyApp) wires
    /// this up to mutate AppState through the same `reassignPaneByPWD`
    /// path that the sidebar's pane-row menu uses. Without this wired,
    /// the menu items are no-ops.
    var onMovePane: ((PaneSlotID, String) -> Void)?

    /// Resolves the snapshot of model state needed to build the
    /// Move-to-worktree menu items for `terminalID`. Returns nil when
    /// the pane isn't currently parked in any worktree (e.g. mid-move
    /// race window). The host (GrafttyApp) wires this against
    /// `AppState`; the surface menu (`SurfaceContextMenu`) calls it at
    /// menu-open time so the sampled state is fresh.
    var currentPaneMoveContext: ((PaneSlotID) -> PaneMoveMenuContext?)?

    /// A web URL for this pane, or nil when the web server isn't listening.
    var paneWebURL: ((PaneSlotID) -> String?)?

    /// Called when a surface emits a user close action. The host removes the
    /// pane from its split tree and calls `destroySurface`.
    var onCloseRequest: ((PaneSlotID) -> Void)?

    /// Called when libghostty reports that a surface itself has closed.
    /// This is distinct from a user-issued close action: a host-managed
    /// remote surface can close because its transport dropped, which must
    /// never close the owning Mac's pane.
    var onSurfaceClosed: ((PaneSlotID) -> Void)?

    /// Called on shell-integration "command finished" events (requires
    /// ghostty shell integration to be sourced, which our env injection
    /// takes care of when Ghostty.app's resources are available). The
    /// host maps this to the worktree's attention badge — errors become
    /// red badges, long successful commands become subtle pings so the
    /// user knows the pane is idle again.
    var onCommandFinished: ((PaneSlotID, _ exitCode: Int16, _ duration: UInt64) -> Void)?

    /// Fired exactly once per `PaneSlotID` — on the first
    /// `GHOSTTY_ACTION_PWD` event received for that pane. This is our
    /// "shell is ready to accept typed input" signal: Ghostty's shell
    /// integration emits OSC 7 from `precmd`, which runs before every
    /// prompt including the first one. If shell integration is absent
    /// (or the user is using an unsupported shell), this callback
    /// never fires — consumers should treat that as a silent no-op
    /// rather than fall back to time-based heuristics.
    var onShellReady: ((PaneSlotID) -> Void)?

    /// Called when libghostty dispatches `goto_split` with a spatial
    /// direction (left/right/up/down). Host navigates focus to the
    /// nearest neighbor in that direction.
    var onGotoSplit: ((PaneSlotID, NavigationDirection) -> Void)?

    /// Called when libghostty dispatches `goto_split:previous` or
    /// `goto_split:next`. Host cycles focus in split-tree leaf order.
    /// `forward` is `true` for next, `false` for previous.
    var onGotoSplitOrder: ((PaneSlotID, _ forward: Bool) -> Void)?

    /// Called when libghostty dispatches `toggle_split_zoom`. Host flips the
    /// `zoomed` state on the worktree containing `terminalID`.
    var onToggleZoom: ((PaneSlotID) -> Void)?

    /// Called on `resize_split`. Host walks up the split tree for the focused
    /// worktree and applies `SplitTree.resizing(...)`.
    var onResizeSplit: ((PaneSlotID, ResizeDirection, UInt16) -> Void)?

    /// Called on `equalize_splits`. Host runs `SplitTree.equalizing()` on the
    /// worktree containing `terminalID`.
    var onEqualizeSplits: ((PaneSlotID) -> Void)?

    /// Called on `reload_config`. Host rebuilds the keybind bridge so menu
    /// shortcuts update to match the new config.
    var onReloadConfig: (() -> Void)?

    /// Called on `open_config`. Host resolves the on-disk config file and
    /// hands it to the user's default editor via `NSWorkspace`. `TERM-9.2`.
    var onOpenConfig: (() -> Void)?

    /// Resolves the user's configured editor (Settings → shell $EDITOR → vi).
    /// Optional so tests can construct without a real probe; production always
    /// sets it via `GrafttyApp`.
    var editorPreference: EditorPreference?

    /// Fires once per surface destruction so the team-presence pipeline can
    /// evict records keyed off the pane's session name. Wired by
    /// `NativeTeamDelivery.install()` during `GrafttyApp.startup()`.
    var paneClosed: ((PaneSlotID, String?) -> Void)?
    /// Returns true when the lifecycle service owns asynchronous managed teardown.
    var managedPaneClose: ((PaneSlotID, Bool) -> Bool)?
    var managedSessionMissing: ((PaneSlotID) throws -> Void)?

    /// Fired when cmd-click resolves to a CLI editor; owner spawns a new
    /// pane split-right of the source with `initialInput` as the command.
    var onOpenInEditorPane: ((PaneSlotID, String) -> Void)?

    /// Routes sidebar files through the terminal's configured editor.
    @discardableResult
    func openURL(_ urlString: String, from sourceID: PaneSlotID?) -> Bool {
        let cwd = sourceID.flatMap { pwds[$0] }

        let allowsLocalFiles = sourceID.map { !remoteViewerPaneSlots.contains($0) } ?? false
        let classified = EditorOpenRouter.classify(urlString: urlString, paneCwd: cwd, allowsLocalFiles: allowsLocalFiles)

        let editorAction = EditorOpenRouter.resolve(
            target: classified,
            editor: editorPreference?.resolve()
        )

        switch editorAction {
        case .openInBrowser(let url):
            guard AgentLink.handles(url) else {
                NSWorkspace.shared.open(url)
                return true
            }
            guard let sourceID, let surface = surfaces[sourceID] else {
                AgentLinkAlert.show(AgentLink.Failure.unavailable)
                return false
            }
            if remoteViewerPaneSlots.contains(sourceID) || surface.openRemoteAgentLink != nil {
                guard let open = surface.openRemoteAgentLink else {
                    AgentLinkAlert.show(AgentLink.Failure.unavailable)
                    return false
                }
                open(url)
            } else {
                NSWorkspace.shared.open(url)
            }

        case .revealInFinder(let file):
            NSWorkspace.shared.activateFileViewerSelecting([file])

        case .openWithDefaultApp(let file):
            NSWorkspace.shared.open(file)

        case .openWithApp(let file, let app):
            let config = NSWorkspace.OpenConfiguration()
            config.promptsUserIfNeeded = false
            NSWorkspace.shared.open([file], withApplicationAt: app, configuration: config)
                { _, _ in }

        case .openInPane(let initialInput):
            guard let sourceID, let onOpenInEditorPane else {
                NSSound.beep()
                return false
            }
            onOpenInEditorPane(sourceID, initialInput)

        case .noOp:
            NSSound.beep()
            return false
        }
        return true
    }

    /// Path to the Graftty control socket, exposed to spawned shells via `GRAFTTY_SOCK`.
    let socketPath: String

    init(socketPath: String) {
        self.socketPath = socketPath
    }

    deinit {
        if let wakeupObserver {
            NotificationCenter.default.removeObserver(wakeupObserver)
        }
    }

    /// One-time setup: calls `ghostty_init`, builds the shared `ghostty_app_t`,
    /// and subscribes to wakeup notifications. Safe to call only once per instance.
    func initialize() {
        precondition(ghosttyApp == nil, "TerminalManager.initialize() called more than once")

        // Point libghostty at a resources directory BEFORE `ghostty_init`.
        // It reads `GHOSTTY_RESOURCES_DIR` to locate shell-integration
        // scripts (zsh hooks that emit OSC 7 for PWD changes, OSC 133 for
        // prompt marks, etc.). libghostty-spm doesn't ship these, so
        // Graftty vendors them in GrafttyKit's resource bundle
        // (CONFIG-2.5) and points the env at that copy unless the user
        // set an explicit override.
        Self.pointAtGhosttyResources()

        // ghostty_init must run before ghostty_config_new / ghostty_app_new.
        // We forward no CLI args.
        let rc = ghosttyInitWithoutArguments()
        if rc != 0 {
            fatalError("ghostty_init failed with code \(rc)")
        }

        let config = GhosttyConfig()
        self.ghosttyConfig = config

        let app = GhosttyApp(config: config) { [weak self] target, action in
            self?.receiveGhosttyAction(target: target, action: action)
            return true
        }
        self.ghosttyApp = app
        self.theme = app.theme

        wakeupObserver = GhosttyWakeupBridge.observe { [weak self] in
            self?.ghosttyApp?.tick()
        }

        if let config = ghosttyConfig?.config {
            self.keybindBridge = GhosttyKeybindBridge(
                resolver: GhosttyTriggerAdapter.resolver(config: config)
            )
        }
        readSplitPreserveZoomConfig()
    }

    /// Best-effort lookup of the inner shell's current working directory
    /// for `id`. Returns nil when the zmx launcher is unavailable, the
    /// session log doesn't yield a PID, or the kernel rejects the
    /// `proc_pidinfo` call (process gone). Drives the right-click "Move
    /// to current worktree" menu item — a stale or missing answer just
    /// disables that item, never breaks anything.
    func shellCwd(for id: PaneSlotID) -> String? {
        if let cached = cachedShellPIDs[id],
           let cwd = PIDCwdReader.cwd(ofPID: cached) {
            return cwd
        }
        cachedShellPIDs.removeValue(forKey: id)
        guard let pid = lookupShellPID(for: id) else { return nil }
        return PIDCwdReader.cwd(ofPID: pid)
    }

    /// Best-effort shell PID for a pane via the zmx daemon log. Returns
    /// nil for panes whose log hasn't been written yet — call sites
    /// should re-attempt later if needed. Caches successful lookups in
    /// `cachedShellPIDs` to amortize the log read across calls.
    func lookupShellPID(for id: PaneSlotID) -> pid_t? {
        if let cached = cachedShellPIDs[id] { return cached }
        guard let launcher = zmxLauncher, launcher.isAvailable else { return nil }
        guard let sessionName = zmxSessionName(for: id) else { return nil }
        guard let pid = shellPIDLogReader(launcher.logFile(forSession: sessionName), sessionName) else { return nil }
        guard obsoleteShellPIDs[id] != pid else { return nil }
        if obsoleteShellPIDs[id] != nil {
            portScanSessionQuery = nil
        }
        obsoleteShellPIDs[id] = nil
        cachedShellPIDs[id] = pid
        return pid
    }

    /// Resolve ports exclusively from the daemon's live shell PIDs. Historical
    /// logs can be large and can name dead shells, so never read them here.
    /// Consumers share detached work; cancelling one must not cancel the query.
    func lookupShellPIDForPortScan(for id: PaneSlotID) async -> pid_t? {
        await lookupShellPIDsForPortScan(for: [id])[id]
    }

    /// Batched variant of `lookupShellPIDForPortScan(for:)` so one scan tick
    /// resolves all due pending panes in a single main-actor pass and one shared
    /// `zmx list` query. Skips spawning `zmx list` when no requested pane maps
    /// to a live zmx session name.
    func lookupShellPIDsForPortScan(for ids: [PaneSlotID]) async -> [PaneSlotID: pid_t] {
        guard let launcher = zmxLauncher, !ids.isEmpty else { return [:] }
        let candidates: [(id: PaneSlotID, name: String, generation: UUID?, obsoletePID: Int32?)] = ids.compactMap { id in
            guard let name = zmxSessionName(for: id) else { return nil }
            return (id, name, portScanPaneGenerations[id], obsoleteShellPIDs[id])
        }
        guard !candidates.isEmpty else { return [:] }
        if portScanSessionQuery?.launcher !== launcher {
            let queryID = UUID()
            let task = Task.detached(priority: .utility) { try? launcher.listSessionInventory() }
            portScanSessionQuery = (queryID, launcher, task)
            Task { @MainActor [weak self] in
                _ = await task.value
                // Share results across concurrent/back-to-back callers within a
                // short window well below the 2s scan cadence so the next tick
                // always gets a fresh listing.
                try? await Task.sleep(for: .milliseconds(500))
                if self?.portScanSessionQuery?.id == queryID {
                    self?.portScanSessionQuery = nil
                }
            }
        }
        guard let query = portScanSessionQuery,
              let inventory = await query.task.value,
              !Task.isCancelled,
              portScanSessionQuery?.id == query.id,
              zmxLauncher === launcher else { return [:] }
        var resolved: [PaneSlotID: pid_t] = [:]
        for candidate in candidates {
            let id = candidate.id
            guard zmxSessionName(for: id) == candidate.name,
                  portScanPaneGenerations[id] == candidate.generation,
                  obsoleteShellPIDs[id] == candidate.obsoletePID else { continue }
            guard let pid = inventory.pids[candidate.name] else {
                // A busy daemon is listed without its PID; its shell is still running (ZMX-7.8).
                guard !inventory.sessions.contains(candidate.name) else { continue }
                if let previous = cachedShellPIDs[id] {
                    obsoleteShellPIDs[id] = previous
                }
                cachedShellPIDs[id] = nil
                continue
            }
            guard obsoleteShellPIDs[id] != pid else { continue }
            obsoleteShellPIDs[id] = nil
            cachedShellPIDs[id] = pid
            resolved[id] = pid
        }
        return resolved
    }

    private func invalidatePortScanResolution(for id: PaneSlotID) {
        portScanPaneGenerations[id] = UUID()
        // Drop the snapshot without cancelling work that other consumers await.
        portScanSessionQuery = nil
    }

    /// Rebuild the keybind bridge from the current config. Call after
    /// `ghostty_config_*` reload operations so menu shortcuts update to
    /// reflect any changes the user made to their Ghostty config.
    func rebuildKeybindBridge() {
        guard let config = ghosttyConfig?.config else { return }
        self.keybindBridge = GhosttyKeybindBridge(
            resolver: GhosttyTriggerAdapter.resolver(config: config)
        )
        readSplitPreserveZoomConfig()
    }

    /// Re-read the user's Ghostty config from disk and push it into the
    /// live app. Unlike `rebuildKeybindBridge` which only re-queries
    /// Graftty's bridge against the existing config pointer, this
    /// actually reloads the files (`GhosttyConfig.init` walks XDG +
    /// `com.mitchellh.ghostty` + recursive includes + finalize) and
    /// hands the result to `ghostty_app_update_config`. TERM-9.1.
    ///
    /// Ownership: the new `GhosttyConfig` transfers to the app on
    /// `ghostty_app_update_config`, mirroring `ghostty_app_new`. We
    /// mark `ownershipTransferred` so the wrapper's deinit doesn't
    /// double-free. The previous `ghosttyConfig` is replaced; its
    /// libghostty storage is freed internally by `update_config`.
    func reloadGhosttyConfig() {
        guard let app = ghosttyApp?.app else { return }
        let newConfig = GhosttyConfig()
        ghostty_app_update_config(app, newConfig.config)
        newConfig.ownershipTransferred = true
        self.ghosttyConfig = newConfig
        self.theme = GhosttyTheme(config: newConfig)
        rebuildKeybindBridge()
    }

    /// Read `split-preserve-zoom` from the live config and update
    /// `splitPreserveZoomOnNavigation`. Called after `initialize()` and
    /// after every `rebuildKeybindBridge()` so the flag tracks reloads.
    ///
    /// `ghostty_config_get` writes a `ghostty_string_s` (ptr + len) into
    /// the void* output when the key maps to a string-typed config value.
    /// Returns false when the key is unknown or not set, leaving the flag
    /// at its default (false / unzoom-on-navigate).
    private func readSplitPreserveZoomConfig() {
        guard let config = ghosttyConfig?.config else { return }
        var present = false
        "split-preserve-zoom".withCString { cstr in
            var result = ghostty_string_s()
            let ok = ghostty_config_get(config, &result, cstr, UInt(strlen(cstr)))
            if ok, let ptr = result.ptr {
                let value = String(cString: ptr)
                present = value.contains("navigation")
            }
        }
        self.splitPreserveZoomOnNavigation = present
    }

    /// Create surfaces for leaves in the given split tree that do not yet have
    /// a surface, optionally restricted to `slots` (while still recording pane
    /// sessions for the full tree). Fresh panes and confirmed launch snapshots
    /// can be used immediately. A rehydrated pane waits for its daemon check
    /// before any launch input is configured.
    func createSurfaces(
        for splitTree: SplitTree,
        slots: Set<PaneSlotID>? = nil,
        paneSessions: [PaneSlotID: PaneSessionID],
        worktreePath: String,
        extraInitialInput: String? = nil,
        confirmedLiveSessions: Set<String>? = nil,
        inheritedWindowSize: PtyProcess.WindowSize? = nil
    ) {
        guard wakeWorktree(worktreePath) else { return }
        recordPaneSessions(for: splitTree, paneSessions: paneSessions, worktreePath: worktreePath)
        guard ghosttyApp?.app != nil else { return }
        let leaves = splitTree.allLeaves.filter {
            (slots?.contains($0) ?? true)
                && surfaces[$0] == nil && surfaceRestores[$0] == nil && paneSessions[$0] != nil
        }
        guard !leaves.isEmpty else { return }

        func create(_ slots: [PaneSlotID], liveSessions: Set<String>?) {
            var input = extraInitialInput
            for slot in slots {
                guard surfaces[slot] == nil, let session = paneSessions[slot], paneSessionIDs[slot] == session, canAllocatePTY(for: slot),
                      clearRehydratedIfDaemonGone(slot, paneSessionID: session, liveSessions: liveSessions),
                      allocateSurface(terminalID: slot, paneSessionID: session, worktreePath: worktreePath,
                                      extraInitialInput: input, inheritedWindowSize: inheritedWindowSize) != nil
                else { continue }
                input = nil
            }
        }

        guard confirmedLiveSessions == nil, let launcher = zmxLauncher,
              leaves.contains(where: rehydratedSurfaces.contains) else {
            create(leaves, liveSessions: confirmedLiveSessions)
            if let focusedTerminalID, leaves.contains(focusedTerminalID) {
                surfaces[focusedTerminalID]?.setFocus(true)
            }
            return
        }

        let id = UUID()
        let task = Task { @MainActor in
            let live = try? await launcher.liveSessionNames()
            let current = leaves.filter { surfaceRestores[$0]?.id == id }
            var completed = zmxLauncher === launcher && current.count == leaves.count
            if zmxLauncher === launcher, !current.isEmpty {
                create(current, liveSessions: live)
                for slot in current {
                    if surfaceRestores[slot]?.startInBackground == true,
                       surfaces[slot]?.startForBackgroundLaunch() != true {
                        completed = false
                        NSLog("[Graftty] failed to start a background pane for %@", worktreePath)
                    }
                    if let visible = surfaceRestores[slot]?.visible { setVisible(visible, for: slot) }
                }
                if let focusedTerminalID, current.contains(focusedTerminalID),
                   surfaceRestores[focusedTerminalID]?.visible != false {
                    surfaces[focusedTerminalID]?.setFocus(true)
                }
                objectWillChange.send()
                surfaceBudget.scheduleTrim()
            }
            for slot in current where surfaceRestores[slot]?.id == id { surfaceRestores[slot] = nil }
            return completed
        }
        for slot in leaves { surfaceRestores[slot] = SurfaceRestore(id: id, task: task) }
    }

    /// The controlling client's grid takes precedence over a host follower's viewport.
    func initialWindowSizeForNewSession(inheritingFrom sourceID: PaneSlotID?) -> PtyProcess.WindowSize? {
        guard let sourceID else { return nil }
        if let session = zmxSessionName(for: sourceID), let displayOwnershipStore {
            let snapshot = displayOwnershipStore.snapshot(sessionName: session)
            if snapshot.ownerClientID != nil {
                return .init(cols: snapshot.grid.cols, rows: snapshot.grid.rows)
            }
        }
        guard let size = handle(for: sourceID)?.queryGridSize(), size.columns > 0, size.rows > 0 else { return nil }
        return .init(cols: size.columns, rows: size.rows,
            xpixel: UInt16(clamping: size.width_px), ypixel: UInt16(clamping: size.height_px))
    }

    /// Create a single surface, or return the existing one for this `PaneSlotID`.
    func createSurface(
        terminalID: PaneSlotID,
        paneSessionID: PaneSessionID,
        worktreePath: String,
        extraInitialInput: String? = nil,
        hostManagedBackend: SurfaceHandleZmxBackend? = nil,
        inheritingGridFrom sourceID: PaneSlotID? = nil
    ) -> SurfaceHandle? {
        guard hostManagedBackend != nil || wakeWorktree(worktreePath) else { return nil }
        recordPaneSession(
            paneSessionID,
            for: terminalID,
            worktreePath: worktreePath,
            hostOwned: hostManagedBackend == nil
        )
        if let existing = surfaces[terminalID] { return existing }
        guard hostManagedBackend != nil || canAllocatePTY(for: terminalID) else { return nil }
        return allocateSurface(terminalID: terminalID, paneSessionID: paneSessionID, worktreePath: worktreePath,
                               extraInitialInput: extraInitialInput, hostManagedBackend: hostManagedBackend,
                               sourceID: sourceID)
    }

    private func allocateSurface(
        terminalID: PaneSlotID, paneSessionID: PaneSessionID, worktreePath: String,
        extraInitialInput: String?, hostManagedBackend: SurfaceHandleZmxBackend? = nil,
        sourceID: PaneSlotID? = nil, inheritedWindowSize: PtyProcess.WindowSize? = nil
    ) -> SurfaceHandle? {
        guard let app = ghosttyApp?.app else { return nil }
        let isDirectHostManagedSurface = hostManagedBackend != nil
        let surfaceWorktreePath = isDirectHostManagedSurface
            ? FileManager.default.homeDirectoryForCurrentUser.path
            : worktreePath

        let zmxSpawnConfiguration = !isDirectHostManagedSurface
            ? resolveZmxSpawnConfiguration(
                for: terminalID,
                paneSessionID: paneSessionID,
                worktreePath: worktreePath,
                initialCommand: extraInitialInput?.trimmingCharacters(in: .newlines)
            )
            : nil
        let displayClientID = zmxSpawnConfiguration.map { _ in Self.makeMacDisplayClientID() }
        let waitsForShellReady = Self.shouldWaitForShellReady(
            extraInitialInput: extraInitialInput,
            configuration: zmxSpawnConfiguration
        )
        if extraInitialInput != nil {
            explicitInitialInputSurfaces.insert(terminalID)
        }
        // TERM-5.5: failable init returns nil on libghostty rejection;
        // propagate that to the caller instead of crashing.
        guard let handle = SurfaceHandle(
            terminalID: terminalID,
            app: app,
            worktreePath: surfaceWorktreePath,
            paneSessionID: paneSessionID,
            socketPath: socketPath,
            zmxSpawnConfiguration: zmxSpawnConfiguration,
            extraInitialInput: waitsForShellReady || zmxSpawnConfiguration?.runsInitialCommand == true ? nil : extraInitialInput,
            terminalManager: self,
            remoteAttachmentRegistry: remoteAttachmentRegistry,
            displayOwnershipStore: displayOwnershipStore,
            displayClientID: displayClientID,
            hostManagedBackend: hostManagedBackend,
            initialGridSize: consumeCachedGridSize(for: terminalID),
            inheritedWindowSize: isDirectHostManagedSurface || rehydratedSurfaces.contains(terminalID) ? nil
                : inheritedWindowSize ?? initialWindowSizeForNewSession(inheritingFrom: sourceID ?? focusedTerminalID)
        ) else {
            explicitInitialInputSurfaces.remove(terminalID)
            return nil
        }
        if waitsForShellReady, zmxSpawnConfiguration?.runsInitialCommand != true, let extraInitialInput {
            queueInitialInputUntilShellReady(extraInitialInput, for: terminalID)
        }
        didCreateSurface(for: terminalID)
        surfaces[terminalID] = handle
        registerForPortScan(terminalID)
        return handle
    }

    static func shouldWaitForShellReady(
        extraInitialInput: String?,
        configuration: ZmxSpawnConfiguration?
    ) -> Bool {
        extraInitialInput != nil
            && configuration?.shellReadySignalAvailable == true
    }

    /// PORTS-4.5: At pane-registration time the zmx daemon may not yet
    /// appear in the live session listing. Register as pending in that case so
    /// the scanner re-attempts resolution on each tick — otherwise the
    /// pane silently never gets scanned and chips never appear.
    func registerForPortScan(_ terminalID: PaneSlotID, resetting: Bool = false) {
        if resetting { invalidatePortScanResolution(for: terminalID) }
        guard let scanner = portScanner,
              let sessionName = zmxSessionName(for: terminalID) else { return }
        let launcher = zmxLauncher
        let generation = portScanPaneGenerations[terminalID]
        Task { @MainActor [weak self] in
            guard let self, self.zmxLauncher === launcher,
                  self.zmxSessionName(for: terminalID) == sessionName,
                  self.portScanPaneGenerations[terminalID] == generation else { return }
            if resetting { await scanner.unregisterPane(terminalID) }
            guard !Task.isCancelled, self.zmxLauncher === launcher,
                  self.zmxSessionName(for: terminalID) == sessionName,
                  self.portScanPaneGenerations[terminalID] == generation else { return }
            // The scanner validates its registration generation after awaiting
            // the resolver. Keep the pane pending even if that query is rejected.
            await scanner.registerPanePending(terminalID)
        }
    }

    private func canAllocatePTY(for terminalID: PaneSlotID) -> Bool {
        guard ptyDeviceAvailability() == .available else {
            NSLog("[Graftty] PTY allocation unavailable; skipping surface creation for %@", terminalID.id.uuidString)
            return false
        }
        return true
    }

    /// Cold-start session-loss check (ZMX-7.1): if a rehydrated pane's
    /// zmx daemon is gone, the imminent `zmx attach` will create a fresh
    /// daemon. Drop the old pane name and treat the pane as fresh so the
    /// queued launch command runs.
    /// A failed probe leaves the rehydration marker in place.
    private func clearRehydratedIfDaemonGone(
        _ terminalID: PaneSlotID,
        paneSessionID: PaneSessionID,
        liveSessions: Set<String>?
    ) -> Bool {
        guard rehydratedSurfaces.contains(terminalID), let liveSessions,
              let launcher = zmxLauncher else { return true }
        let name = launcher.sessionName(for: paneSessionID)
        guard !liveSessions.contains(name) else { return true }
        do { try managedSessionMissing?(terminalID) }
        catch {
            NSLog("[Graftty] Could not retain interrupted session: %@", error.localizedDescription)
            return false
        }
        if let receipt = shellStartupReceipts[terminalID],
           FileManager.default.fileExists(atPath: receipt.path) {
            shellStartupCommands.removeValue(forKey: terminalID)
            shellStartupReceipts.removeValue(forKey: terminalID)
            try? FileManager.default.removeItem(at: receipt)
            explicitInitialInputSurfaces.remove(terminalID)
        }
        // Prefer the newest spawn in the log over a possibly older cache.
        if let previousPID = ZmxPIDLookup.shellPID(
            logFile: launcher.logFile(forSession: name), sessionName: name
        ) ?? cachedShellPIDs[terminalID] {
            obsoleteShellPIDs[terminalID] = previousPID
        }
        cachedShellPIDs[terminalID] = nil
        shellReadyFired.remove(terminalID)
        clearRehydrated(terminalID)
        registerForPortScan(terminalID, resetting: true)
        titles.removeValue(forKey: terminalID)
        pwds.removeValue(forKey: terminalID)
        if renderedTitles.removeValue(forKey: terminalID) != nil {
            paneTitleInvalidations.schedule()
        }
        return true
    }

    /// Drop per-instantiation runtime state tied to the current libghostty
    /// surface and shell (title, shell-ready flag, PID cache). The
    /// lifecycle labels (firstPaneMarkers, rehydratedSurfaces) outlive
    /// this and are cleaned up separately in `forgetTrackingState`.
    private func forgetSurfaceRuntimeState(for terminalID: PaneSlotID) {
        invalidatePortScanResolution(for: terminalID)
        surfaces.removeValue(forKey: terminalID)
        titles.removeValue(forKey: terminalID)
        pwds.removeValue(forKey: terminalID)
        if renderedTitles.removeValue(forKey: terminalID) != nil {
            paneTitleInvalidations.schedule()
        }
        shellReadyFired.remove(terminalID)
        cachedShellPIDs.removeValue(forKey: terminalID)
        obsoleteShellPIDs.removeValue(forKey: terminalID)
        paneClosed?(terminalID, zmxSessionName(for: terminalID))
    }

    /// The rendered sidebar label for a pane. Chains in priority order:
    /// program-set title (already filtered at intake), PWD basename,
    /// then empty — callers render the "shell" fallback on empty per
    /// LAYOUT-2.9.
    func displayTitle(for terminalID: PaneSlotID) -> String {
        renderedTitles[terminalID] ?? ""
    }

    /// Record a sanitized program-set title and return whether the rendered
    /// sidebar title changed. Rejected titles preserve the previous title.
    @discardableResult
    func recordTitle(_ title: String, for terminalID: PaneSlotID) -> Bool {
        guard let sanitized = PaneTitle.sanitize(title) else { return false }
        titles[terminalID] = sanitized
        return updateRenderedTitle(for: terminalID)
    }

    /// Record the pane's latest PWD and return whether the rendered sidebar
    /// title changed. The raw PWD is retained even when the basename display
    /// is unchanged so relative editor-open handling stays accurate.
    @discardableResult
    func recordPWD(_ pwd: String, for terminalID: PaneSlotID) -> Bool {
        pwds[terminalID] = pwd
        return updateRenderedTitle(for: terminalID)
    }

    private func updateRenderedTitle(for terminalID: PaneSlotID) -> Bool {
        let old = renderedTitles[terminalID] ?? ""
        let new = PaneTitle.display(
            storedTitle: titles[terminalID],
            pwd: pwds[terminalID]
        )
        guard old != new else { return false }
        if new.isEmpty {
            renderedTitles.removeValue(forKey: terminalID)
        } else {
            renderedTitles[terminalID] = new
        }
        paneTitleInvalidations.schedule()
        return true
    }

    /// Look up the `NSView` hosting a given terminal's surface.
    func view(for terminalID: PaneSlotID) -> NSView? {
        surfaces[terminalID]?.view
    }

    /// Look up the `SurfaceHandle` for a given terminal.
    func handle(for terminalID: PaneSlotID) -> SurfaceHandle? {
        surfaces[terminalID]
    }

    /// A failed provider may have left its interactive shell running.
    /// Read only the exact retained session, without attaching or starting it.
    func recentAgentOutput(session: PaneSessionID) async -> String? {
        let name = ZmxLauncher.sessionName(for: session)
        if let decode = handle(forSessionName: name)?.captureScrollback(limit: 200),
           let text = await OffMainIO.run({ decode()?.rows.joined(separator: "\n") }),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
        guard let launcher = zmxLauncher else { return nil }
        return try? await ZmxRunner.offload {
            let text = try ZmxHistorySubprocessReader(launcher: launcher).history(sessionName: name)
            return ScrollbackTail.tail(text, lines: 200)
        }
    }

    func handle(forSessionName sessionName: String) -> SurfaceHandle? {
        guard let paneSlotID = paneSlotIDsBySessionName[sessionName] else { return nil }
        return surfaces[paneSlotID]
    }

    /// Reverse-lookup of the pane UUID whose current runtime mapping
    /// derives the given zmx session name. This intentionally consults
    /// the mapping rather than `surfaces`, so metadata tests and late
    /// hook gates can verify session replacement without a real Ghostty
    /// surface.
    func paneID(forSessionName sessionName: String) -> UUID? {
        paneSlotIDsBySessionName[sessionName]?.id
    }

    /// Every zmx session name currently mapped to a pane.
    var paneSessionNames: Set<String> {
        Set(paneSlotIDsBySessionName.keys)
    }

    /// The owning worktree captured when the session mapping was recorded.
    /// Remote attach can arrive before the local Ghostty surface completes
    /// its own zmx spawn, so it must use this path when it wins daemon
    /// creation.
    func worktreePath(forSessionName sessionName: String) -> String? {
        guard let slot = paneSlotIDsBySessionName[sessionName] else {
            return nil
        }
        return paneWorktreePaths[slot]
    }

    /// Current pane membership remains available after renderer eviction or reassignment.
    func worktreePath(for terminalID: PaneSlotID) -> String? {
        guard paneSessionIDs[terminalID] != nil else { return nil }
        return paneWorktreePaths[terminalID]
    }

    /// Test seam: read the captured grid size for a pane.
    func evictedGridSize(for terminalID: PaneSlotID) -> GridSize? {
        evictedGridSizes[terminalID]
    }

    /// Test seam: insert a surface handle for tests that exercise
    /// `evictSurface` without a live ghostty app. Production callers use
    /// `createSurface` / `createSurfaces` exclusively.
    func insertSurfaceForTesting(_ handle: SurfaceHandle, for terminalID: PaneSlotID) {
        surfaces[terminalID] = handle
    }

    /// Start host-managed backends for a worktree that became running without
    /// being selected in the local window. Ordinarily each backend starts
    /// after its AppKit view's first settled layout; an authenticated remote
    /// open deliberately leaves the owner's selection alone, so those views
    /// may never mount.
    @discardableResult
    func startSurfacesForBackgroundLaunch(
        in splitTree: SplitTree
    ) -> Bool {
        var allStarted = true
        for terminalID in splitTree.allLeaves {
            if surfaceRestores[terminalID] != nil {
                surfaceRestores[terminalID]?.startInBackground = true
                continue
            }
            guard let handle = surfaces[terminalID] else { continue }
            if !handle.startForBackgroundLaunch() {
                allStarted = false
            }
        }
        return allStarted
    }

    /// Wait until the first shell-ready signal causes an explicit launch
    /// command to be accepted by the pane backend. Direct-shell surfaces
    /// receive their `initial_input` during construction and return
    /// immediately; only zmx-backed launches enter the pending map.
    func waitForExplicitInitialInputDelivery(
        for terminalID: PaneSlotID,
        timeout: TimeInterval = 30
    ) async -> Bool {
        if let result = initialInputDeliveryResults[terminalID] {
            return result
        }
        guard let generation = pendingShellReadyInitialInput[terminalID]?.generation else { return true }

        return await withCheckedContinuation { continuation in
            pendingShellReadyInitialInput[terminalID]?.waiters.append(continuation)
            let nanoseconds = UInt64(max(0, timeout) * 1_000_000_000)
            Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(nanoseconds: nanoseconds)
                } catch {
                    return
                }
                guard self?.pendingShellReadyInitialInput[terminalID]?.generation == generation else { return }
                self?.completeInitialInputDelivery(for: terminalID, success: false)
            }
        }
    }

    private func queueInitialInputUntilShellReady(
        _ input: String,
        for terminalID: PaneSlotID
    ) {
        if pendingShellReadyInitialInput[terminalID] != nil {
            completeInitialInputDelivery(for: terminalID, success: false)
        }
        pendingShellReadyInitialInput[terminalID] = PendingInitialInput(text: input)
        initialInputDeliveryResults.removeValue(forKey: terminalID)
    }

    private func completeInitialInputDelivery(
        for terminalID: PaneSlotID,
        success: Bool
    ) {
        let waiters = pendingShellReadyInitialInput.removeValue(forKey: terminalID)?.waiters ?? []
        initialInputDeliveryResults[terminalID] = success
        for waiter in waiters {
            waiter.resume(returning: success)
        }
    }

    /// A failed creation relinquishes its staged prompt. Never reuse its
    /// loader or queued renderer input when the retained pane is reopened.
    func discardInitialInput(for terminalID: PaneSlotID) {
        if pendingShellReadyInitialInput[terminalID] != nil {
            completeInitialInputDelivery(for: terminalID, success: false)
        }
        shellStartupCommands.removeValue(forKey: terminalID)
        // Concurrent startup waiters may still need the receipt until pane teardown.
        explicitInitialInputSurfaces.remove(terminalID)
    }

    /// Shared by the Ghostty PWD action and tests. The first prompt commits
    /// any queued launch command.
    func shellBecameReady(for terminalID: PaneSlotID) {
        guard shellReadyFired.insert(terminalID).inserted else { return }
        // Readiness proves a new shell exists, even if its PID was reused.
        if obsoleteShellPIDs.removeValue(forKey: terminalID) != nil {
            cachedShellPIDs[terminalID] = nil
        }
        portScanSessionQuery = nil
        if let scanner = portScanner {
            Task { await scanner.resetPendingBackoff(for: terminalID) }
        }
        if let input = pendingShellReadyInitialInput[terminalID] {
            let accepted = surfaces[terminalID]?.writeText(
                input.text,
                claimEngagement: false
            ) ?? false
            completeInitialInputDelivery(for: terminalID, success: accepted)
        }
        onShellReady?(terminalID)
    }

    /// Test seam for the lifecycle queue without constructing TerminalManager's
    /// private Ghostty app wrapper.
    func queueInitialInputUntilShellReadyForTesting(
        _ input: String,
        for terminalID: PaneSlotID
    ) {
        explicitInitialInputSurfaces.insert(terminalID)
        queueInitialInputUntilShellReady(input, for: terminalID)
    }

    /// Drop and return the cached grid size for a pane, if any. Peek-then-
    /// consume rather than consume-then-spawn so a failable `SurfaceHandle`
    /// init can roll back and leave the cache available for the next retry.
    private func consumeCachedGridSize(for terminalID: PaneSlotID) -> ghostty_surface_size_s? {
        evictedGridSizes[terminalID]?.asGhosttySize
    }

    private func didCreateSurface(for terminalID: PaneSlotID) {
        attachmentFailures[terminalID] = nil
        evictedGridSizes.removeValue(forKey: terminalID)
    }

    /// Tell libghostty whether a surface is currently visible. When entering
    /// the visible set, reconcile the zmx PTY to the live grid (TERM-11.13 /
    /// TERM-11.17: a size can drift while a pane is occluded or starts in the
    /// background with no viewport callback to forward it, leaving the
    /// session's TUI rendering off-anchor). `ghostty_surface_set_occlusion(true)`
    /// already schedules a clean redraw, so no redundant `handle.refresh()` is
    /// issued on `false -> true` transitions.
    func setVisible(_ visible: Bool, for terminalID: PaneSlotID) {
        if visible && !wakePane(terminalID) { return }
        guard let handle = surfaces[terminalID] else {
            surfaceRestores[terminalID]?.visible = visible
            return
        }
        let wasVisible = handle.isVisible
        handle.setVisible(visible)
        if handle.isVisible == true, wasVisible != true {
            handle.resyncVisibleGrid()
        }
    }

    /// PERF-1.30: input reaches a pane on every key press. A pane already
    /// marked visible only needs waking; un-occluding and grid reconciliation
    /// in `setVisible` are for a pane becoming visible.
    func markVisibleForInput(_ terminalID: PaneSlotID) {
        if surfaces[terminalID]?.isVisible == true {
            _ = wakePane(terminalID)
            return
        }
        setVisible(true, for: terminalID)
    }

    @discardableResult
    func takeDisplayControl(for terminalID: PaneSlotID) -> Bool {
        guard wakePane(terminalID) else { return false }
        return surfaces[terminalID]?.takeDisplayControl() ?? false
    }

    /// Whether to show a "Take Control" affordance on a pane: true when its
    /// zmx session is currently owned by another display client. Recomputed
    /// on every ownership mutation via the store observer above.
    func canTakeDisplayControl(for terminalID: PaneSlotID) -> Bool {
        surfaces[terminalID]?.canTakeDisplayControl() ?? false
    }

    /// Force a full repaint for a visible or soon-to-be-visible surface.
    func refreshSurface(for terminalID: PaneSlotID) {
        surfaces[terminalID]?.refresh()
    }

    /// Returns the terminal's current text selection as a `String`, or
    /// `nil` when the surface is unknown or has no selection. Caps the
    /// title copy at 4 KB. For explanations preserve the end of long logs
    /// too, without copying a multi-megabyte scrollback selection.
    func readSelection(for terminalID: PaneSlotID, includeTail: Bool = false) -> String? {
        guard let handle = handle(for: terminalID) else { return nil }
        let surface = handle.surface
        var text = ghostty_text_s()
        guard ghostty_surface_read_selection(surface, &text) else { return nil }
        defer { ghostty_surface_free_text(surface, &text) }
        guard let ptr = text.text, text.text_len > 0 else { return nil }
        let bytes = UnsafeBufferPointer(
            start: UnsafeRawPointer(ptr).assumingMemoryBound(to: UInt8.self), count: Int(text.text_len))
        guard includeTail else { return String(decoding: bytes.prefix(4096), as: UTF8.self) }
        guard bytes.count > 32768 else { return String(decoding: bytes, as: UTF8.self) }
        return String(decoding: bytes.prefix(16384), as: UTF8.self) + "\n… middle omitted …\n"
            + String(decoding: bytes.suffix(16384), as: UTF8.self)
    }

    /// Retained results own presentation focus without a terminal input target.
    func clearFocus() {
        focusedTerminalID = nil
        for handle in surfaces.values { handle.setFocus(false) }
    }

    /// Focus exactly one surface (by ID); unfocus the rest.
    func setFocus(_ terminalID: PaneSlotID) {
        guard wakePane(terminalID) else { return }
        if let view = view(for: terminalID), let window = view.window, !window.isMainWindow,
           let keyWindow = NSApp?.keyWindow, keyWindow !== window {
            // Keep the background window's responder ready for its next
            // activation without clearing the foreground terminal's focus.
            window.makeFirstResponder(view)
            return
        }
        focusedTerminalID = terminalID
        for (id, handle) in surfaces {
            if id == terminalID {
                // Route through the single visibility chokepoint so the
                // focus-change re-show resyncs the zmx PTY to the live grid
                // (TERM-11.13) — the same reconciliation onAppear gets —
                // rather than un-occluding + refreshing without it.
                setVisible(true, for: id)
            }
            handle.setFocus(id == terminalID)
        }
    }

    /// Promote the terminal's backing `NSView` to the window's first
    /// responder so keyDown events route to libghostty. Dispatched async
    /// because the view may have just been created by `createSurfaces` and
    /// SwiftUI hasn't attached it to the window hierarchy yet — you can't
    /// `makeFirstResponder` a view that isn't in a window.
    func promoteToFirstResponder(
        _ terminalID: PaneSlotID,
        when shouldFocus: (() -> Bool)? = nil,
        onFocused: (() -> Void)? = nil
    ) {
        if let pending = pendingSurfaceRestore(for: terminalID) {
            Task {
                _ = await pending.value
                guard surfaces[terminalID] != nil else { return }
                promoteToFirstResponder(terminalID, when: shouldFocus, onFocused: onFocused)
            }
            return
        }
        attemptPromoteToFirstResponder(
            terminalID,
            when: shouldFocus,
            onFocused: onFocused,
            attemptsRemaining: 20
        )
    }

    /// SwiftUI can take more than one run-loop turn to mount a newly selected
    /// worktree's terminal. Retry for a bounded interval, and only force the
    /// deferred zmx attach after AppKit has supplied a real grid. The normal
    /// layout notifier usually wins; `startForBackgroundLaunch` is one-shot
    /// and acts as a fallback for the UI-add path that previously left a
    /// mounted pane with no live session.
    private func attemptPromoteToFirstResponder(
        _ terminalID: PaneSlotID,
        when shouldFocus: (() -> Bool)?,
        onFocused: (() -> Void)?,
        attemptsRemaining: Int
    ) {
        DispatchQueue.main.asyncAfter(deadline: attemptsRemaining == 20 ? .now() : .now() + 0.05) { [self] in
            guard !NSApp.isHidden, shouldFocus?() ?? true else { return }
            guard let view = view(for: terminalID),
                  let window = view.window,
                  view.bounds.width > 0,
                  view.bounds.height > 0 else {
                guard attemptsRemaining > 1 else { return }
                attemptPromoteToFirstResponder(
                    terminalID,
                    when: shouldFocus,
                    onFocused: onFocused,
                    attemptsRemaining: attemptsRemaining - 1
                )
                return
            }
            _ = handle(for: terminalID)?.startForBackgroundLaunch()
            setVisible(true, for: terminalID)
            guard window.makeFirstResponder(view) else { return }
            onFocused?()
        }
    }

    /// What a pane is running that closing it would end, or nil when idle.
    func runningWork(in terminalID: PaneSlotID) -> PaneRunningWork? {
        switch paneForegroundProcess(terminalID) {
        case .idle: nil
        case .running(let name): PaneRunningWork(name: name)
        case .unknown: needsConfirmQuit(terminalIDs: [terminalID]) ? PaneRunningWork(name: nil) : nil
        }
    }

    /// Whether any of the given terminals has a process that requires confirmation before quit.
    func needsConfirmQuit(terminalIDs: [PaneSlotID]) -> Bool {
        terminalIDs.contains { surfaces[$0]?.needsConfirmQuit == true }
    }

    /// Runs `cleanup` once when `terminalID` is destroyed.
    func trackStagedLaunch(for terminalID: PaneSlotID, cleanup: @escaping () -> Void) {
        stagedLaunchCleanups[terminalID] = cleanup
    }

    /// Request close on each named surface and drop our reference. The surface itself
    /// is freed when the last strong reference to the `SurfaceHandle` drops.
    /// `endingProcesses` is for a worktree that is going away: processes that a closed
    /// pane may leave running would have nothing left to belong to.
    func destroySurfaces(terminalIDs: [PaneSlotID], endingProcesses: Bool = false) {
        for id in terminalIDs {
            destroySurface(terminalID: id, endingProcesses: endingProcesses)
        }
    }

    func destroySurface(terminalID: PaneSlotID) {
        destroySurface(terminalID: terminalID, endingProcesses: false)
    }

    private func destroySurface(terminalID: PaneSlotID, endingProcesses: Bool) {
        ImagePreviewStore.shared.dismiss(terminalID)
        if let scanner = portScanner {
            Task { await scanner.unregisterPane(terminalID) }
        }
        surfaces[terminalID]?.requestClose()
        forgetSurfaceRuntimeState(for: terminalID)
        killZmxSession(for: terminalID, endingProcesses: endingProcesses)
        forgetTrackingState(for: terminalID)
        hostManagedPaneCommandHandlers[terminalID] = nil
        remoteAgentTabs[terminalID] = nil
        if focusedTerminalID == terminalID {
            focusedTerminalID = nil
        }
    }

    func registerAgentTab(_ tab: AgentTabKey, for terminalID: PaneSlotID) {
        remoteAgentTabs[terminalID] = tab
    }

    /// The user typed, pasted, dictated or dropped into this pane's terminal.
    func noteUserInput(in terminalID: PaneSlotID) {
        // Typing matters only to a visit, and those exist only in Chat mode.
        guard agentViews.state.mode == .chat else { return }
        if let tab = remoteAgentTabs[terminalID] {
            agentViews.typed(in: tab)
        } else if let path = paneWorktreePaths[terminalID], !remoteViewerPaneSlots.contains(terminalID) {
            agentViews.typed(in: AgentTabKey(worktreePath: path, slot: terminalID))
        }
    }

    func registerHostManagedPaneCommandHandler(
        for terminalID: PaneSlotID,
        handler: @escaping (HostManagedPaneCommand) -> Void
    ) {
        hostManagedPaneCommandHandlers[terminalID] = handler
    }

    func unregisterHostManagedPaneCommandHandler(for terminalID: PaneSlotID) {
        hostManagedPaneCommandHandlers[terminalID] = nil
    }

    @discardableResult
    func routeHostManagedPaneCommand(
        _ command: HostManagedPaneCommand,
        for terminalID: PaneSlotID
    ) -> Bool {
        guard let handler = hostManagedPaneCommandHandlers[terminalID] else {
            return false
        }
        handler(command)
        return true
    }

    /// Delivers a pane command: a host-managed pane's handler claims it
    /// first (REMOTE-13.15); otherwise the matching local `on*` callback
    /// runs. Surface-originated commands (libghostty actions, the surface
    /// context menu, `close_surface_cb`) go through here, so callers must
    /// not invoke those `on*` callbacks directly. Menu-bar commands route
    /// the focused pane separately in `GrafttyApp+MenuActions`.
    func dispatchPaneCommand(_ command: HostManagedPaneCommand, for terminalID: PaneSlotID) {
        if routeHostManagedPaneCommand(command, for: terminalID) { return }
        switch command {
        case .split(let split): onSplitRequest?(terminalID, split)
        case .close: onCloseRequest?(terminalID)
        case .surfaceClosed: onSurfaceClosed?(terminalID)
        case .focus(let direction): onGotoSplit?(terminalID, direction)
        case .focusOrder(let forward): onGotoSplitOrder?(terminalID, forward)
        case .toggleZoom: onToggleZoom?(terminalID)
        case let .resize(direction, amount): onResizeSplit?(terminalID, direction, amount)
        case .equalize: onEqualizeSplits?(terminalID)
        }
    }

    func recordAttachmentFailure(_ message: TerminalFailure, for handle: SurfaceHandle) {
        guard handle.zmxSessionName != nil, surfaces[handle.terminalID] === handle else { return }
        if message.isShellFailure { discardInitialInput(for: handle.terminalID) }
        attachmentFailures[handle.terminalID] = message
    }

    /// libghostty reports a shell exit and its own `close_surface` key through the
    /// same callback. Only the key leaves the process running, so only it may ask.
    func receiveCloseCallback(_ box: SurfaceUserdataBox) {
        guard let handle = surfaces[box.terminalID], handle.ownsUserdata(box) else { return }
        receiveSurfaceClosed(box, processExited: ghostty_surface_process_exited(handle.surface))
    }

    func receiveSurfaceClosed(_ box: SurfaceUserdataBox, processExited: Bool = true) {
        // A delayed close from the old attachment must not remove its retry.
        guard surfaces[box.terminalID]?.ownsUserdata(box) == true else { return }
        dispatchPaneCommand(processExited ? .surfaceClosed : .close, for: box.terminalID)
    }

    @discardableResult
    func retryAttachment(for terminalID: PaneSlotID) async -> Bool {
        guard attachmentFailures[terminalID] != nil,
              let sessionID = paneSessionIDs[terminalID],
              let path = paneWorktreePaths[terminalID] ?? surfaces[terminalID]?.worktreePath else { return false }
        if let pending = pendingSurfaceRestore(for: terminalID) {
            _ = await pending.value
            return surfaces[terminalID] != nil
        }
        // A reconnect can race daemon disappearance. Never inject a staged
        // command into a replacement shell on the user's behalf.
        discardInitialInput(for: terminalID)
        evictSurface(terminalID: terminalID, forRetry: true)
        createSurfaces(for: SplitTree(root: .leaf(terminalID)), paneSessions: [terminalID: sessionID], worktreePath: path)
        if let pending = pendingSurfaceRestore(for: terminalID) {
            _ = await pending.value
        } else if focusedTerminalID == terminalID, surfaces[terminalID] != nil {
            setFocus(terminalID)
        }
        return paneSessionIDs[terminalID] == sessionID && surfaces[terminalID] != nil
    }

    /// Soft destroy. Releases the libghostty surface (freeing scrollback
    /// + Metal layers via `SurfaceHandle.deinit`) and marks the leaf as
    /// rehydrated so a future surface creation re-attaches to the zmx
    /// session rather than repeating the launch command. Unlike
    /// `destroySurface`, this preserves titles, PWDs, the
    /// pane→session map, and the `shellReadyFired` / `firstPaneMarkers`
    /// labels, and does NOT call `killZmxSession` or fire `paneClosed`.
    func evictSurface(terminalID: PaneSlotID, forRetry: Bool = false) {
        surfaceRestores[terminalID] = nil
        if let handle = surfaces.removeValue(forKey: terminalID) {
            let size = GridSize(handle.queryGridSize())
            if size.cols > 0 && size.rows > 0 {
                evictedGridSizes[terminalID] = size
            }
            if forRetry { handle.disconnectAttachment() }
            else { handle.requestClose() }
        }
        rehydratedSurfaces.insert(terminalID)
        // The zmx shell and its processes survive renderer eviction.
        // Keep discovery attached until the pane session is destroyed.
    }

    /// Mark a terminal as the primary pane of its worktree.
    func markFirstPane(_ terminalID: PaneSlotID) {
        firstPaneMarkers.insert(terminalID)
    }

    /// Remove primary-pane eligibility when a pane changes ownership.
    /// Destruction does this through `forgetTrackingState`; pane moves
    /// need an explicit update because their surface remains alive.
    func unmarkFirstPane(_ terminalID: PaneSlotID) {
        firstPaneMarkers.remove(terminalID)
    }

    /// Mark a terminal as rehydrated from on-disk state at launch, rather
    /// than freshly opened by the user. Rehydrated panes never auto-run
    /// a launch command — the command is presumed already running under
    /// zmx from the previous session. Called by
    /// `GrafttyApp.restoreRunningWorktrees` before creating surfaces.
    func markRehydrated(_ terminalID: PaneSlotID) {
        rehydratedSurfaces.insert(terminalID)
    }

    /// Drop the rehydration label so startup handling treats a
    /// pane as fresh. Called by `clearRehydratedIfDaemonGone`.
    func clearRehydrated(_ terminalID: PaneSlotID) {
        if rehydratedSurfaces.remove(terminalID) != nil {
            invalidatePortScanResolution(for: terminalID)
        }
    }

    /// Whether a terminal was marked as the first pane of its worktree.
    func isFirstPane(_ terminalID: PaneSlotID) -> Bool {
        firstPaneMarkers.contains(terminalID)
    }

    /// Whether a terminal was marked as rehydrated rather than user-opened.
    func wasRehydrated(_ terminalID: PaneSlotID) -> Bool {
        rehydratedSurfaces.contains(terminalID)
    }

    /// One-shot gate consumed by the shell-ready callback. The marker is set
    /// before surface creation because shell integration can report readiness
    /// immediately after the PTY starts.
    func consumeExplicitInitialInputMarker(_ terminalID: PaneSlotID) -> Bool {
        explicitInitialInputSurfaces.remove(terminalID) != nil
    }

    /// Clear per-terminal tracking state on destroy. Keeps the three
    /// tracking sets in sync with live surfaces so destroyed IDs don't
    /// leak memory or cause stale answers from the marker queries.
    private func forgetTrackingState(for terminalID: PaneSlotID) {
        obsoleteShellPIDs[terminalID] = nil
        attachmentFailures[terminalID] = nil
        if pendingShellReadyInitialInput[terminalID] != nil {
            completeInitialInputDelivery(for: terminalID, success: false)
        }
        initialInputDeliveryResults.removeValue(forKey: terminalID)
        rememberedPositions = rememberedPositions.filter { $0.key.terminalID != terminalID }
        shellReadyFired.remove(terminalID)
        explicitInitialInputSurfaces.remove(terminalID)
        firstPaneMarkers.remove(terminalID)
        shellStartupCommands.removeValue(forKey: terminalID)
        if let receipt = shellStartupReceipts.removeValue(forKey: terminalID) {
            try? FileManager.default.removeItem(at: receipt)
        }
        stagedLaunchCleanups.removeValue(forKey: terminalID)?()
        rehydratedSurfaces.remove(terminalID)
        evictedGridSizes.removeValue(forKey: terminalID)
        forgetPaneSession(for: terminalID)
    }

    /// Resolve the per-surface zmx spawn parameters for a terminal pane.
    /// Returns nil when no launcher is configured or the binary is
    /// missing — in which case `SurfaceHandle` falls back to libghostty's
    /// default `$SHELL` spawn (existing pre-zmx behavior).
    func resolveZmxSpawnConfiguration(
        for terminalID: PaneSlotID,
        paneSessionID: PaneSessionID,
        worktreePath: String,
        initialCommand: String? = nil,
        defaults: UserDefaults = .standard
    ) -> ZmxSpawnConfiguration? {
        guard let launcher = zmxLauncher, launcher.isAvailable else {
            return nil
        }
        let processEnv = spawnEnvironmentForTesting ?? ProcessInfo.processInfo.environment
        // A receipt proves the old loader was consumed. Keep it until pane
        // teardown for any concurrent startup waiter, but never replay that
        // loader when a later remote attachment has to recreate the daemon.
        if let receipt = shellStartupReceipts[terminalID],
           FileManager.default.fileExists(atPath: receipt.path) {
            shellStartupCommands.removeValue(forKey: terminalID)
        }
        let command = initialCommand ?? (wasRehydrated(terminalID) ? nil : shellStartupCommands[terminalID])
        let configuration = ZmxSpawnConfiguration.make(
            launcher: launcher,
            paneSessionID: paneSessionID,
            worktreePath: worktreePath,
            socketPath: socketPath,
            processEnv: processEnv,
            bundleURL: Bundle.main.bundleURL,
            ghosttyResourcesDir: processEnv["GHOSTTY_RESOURCES_DIR"],
            agentHooksDisabled: processEnv["GRAFTTY_DISABLE_AGENT_HOOKS"] == "1",
            agentHooksRoot: AgentHookInstaller.rootDirectory(),
            initialCommand: command,
            startupReceipt: command.map { _ in
                shellStartupReceipts[terminalID]
                    ?? FileManager.default.temporaryDirectory.appendingPathComponent("graftty-startup-\(UUID().uuidString)")
            }
        )
        if configuration.runsInitialCommand {
            shellStartupCommands[terminalID] = configuration.env["GRAFTTY_INITIAL_COMMAND"]
            shellStartupReceipts[terminalID] = configuration.startupReceipt
            explicitInitialInputSurfaces.insert(terminalID)
        }
        return configuration
    }

    /// The first remote attach may create the daemon before any Mac renderer.
    /// Keep the command on the session's spawn configuration so reattachment
    /// can retry a failed spawn, while zmx runs it only when creating a shell.
    func remoteSpawnConfiguration(
        forSessionName sessionName: String,
        defaults: UserDefaults = .standard
    ) async throws -> ZmxSpawnConfiguration? {
        guard ZmxAttachEngine.isValidSessionName(sessionName),
              let id = paneSlotIDsBySessionName[sessionName], let sessionID = paneSessionIDs[id],
              paneWorktreePaths[id] != nil else { throw HostRuntimeError.notFound("pane session is missing") }
        // The first remote attach can create the daemon. It needs the same
        // decision about replaying a pending startup command as the Mac pane.
        while let restore = pendingSurfaceRestore(for: id) { _ = await restore.value }
        guard paneSessionIDs[id] == sessionID, paneSlotIDsBySessionName[sessionName] == id,
              let path = paneWorktreePaths[id] else { throw CancellationError() }
        return resolveZmxSpawnConfiguration(
            for: id, paneSessionID: sessionID, worktreePath: path, defaults: defaults
        )
    }

    /// Fire-off the `zmx kill` for a terminal's session. Dispatched off
    /// the main thread because subprocess wait can take tens of ms; we
    /// don't want to block UI. Result is intentionally ignored — kill of
    /// an already-gone session is the success outcome.
    private func killZmxSession(for terminalID: PaneSlotID, endingProcesses: Bool) {
        guard let launcher = zmxLauncher, launcher.isAvailable else { return }
        guard let name = zmxSessionName(for: terminalID) else { return }
        if endingProcesses {
            Task.detached(priority: .utility) { await launcher.killEndingProcesses(sessionName: name) }
            return
        }
        DispatchQueue.global(qos: .utility).async {
            launcher.kill(sessionName: name)
        }
    }

    func recordPaneSession(
        _ paneSessionID: PaneSessionID,
        for terminalID: PaneSlotID,
        worktreePath: String? = nil,
        hostOwned: Bool = true
    ) {
        if paneWorktreePaths[terminalID] != worktreePath || !hostOwned {
            surfaceRestores[terminalID] = nil
        }
        let previousSession = paneSessionIDs[terminalID]
        if previousSession != paneSessionID {
            forgetPaneSession(for: terminalID)
            cachedShellPIDs[terminalID] = nil
            obsoleteShellPIDs[terminalID] = nil
            invalidatePortScanResolution(for: terminalID)
        }
        remoteViewerPaneSlots.remove(terminalID)
        paneSessionIDs[terminalID] = paneSessionID
        paneSlotIDsBySessionName[ZmxLauncher.sessionName(for: paneSessionID)] = terminalID
        paneWorktreePaths[terminalID] = worktreePath
        if let view = surfaces[terminalID]?.view as? SurfaceNSView,
           view.agentCompletion.currentWorktreePath != worktreePath {
            view.agentCompletion.invalidateBoundary()
            view.agentCompletion.currentWorktreePath = worktreePath
        }
        if !hostOwned { remoteViewerPaneSlots.insert(terminalID) }
        if hostOwned, let worktreePath {
            let name = ZmxLauncher.sessionName(for: paneSessionID)
            displayOwnershipStore?.register(sessionName: name, worktreePath: worktreePath)
            autoSleep.register(session: name, path: worktreePath)
        }
    }

    func recordPaneSessions(
        for splitTree: SplitTree,
        paneSessions: [PaneSlotID: PaneSessionID],
        worktreePath: String
    ) {
        for terminalID in splitTree.allLeaves {
            guard let session = paneSessions[terminalID] else { continue }
            recordPaneSession(
                session,
                for: terminalID,
                worktreePath: worktreePath
            )
        }
    }

    /// Records open panes under their worktree's new path. A pane still waiting
    /// for its daemon check would start in the old folder, so it starts over.
    func relocatePanes(of worktree: WorktreeEntry) {
        let slots = Set(worktree.splitTree.allLeaves)
        let restoring = surfaceRestores.filter { slots.contains($0.key) }
        recordPaneSessions(for: worktree.splitTree, paneSessions: worktree.paneSessions, worktreePath: worktree.path)
        guard !restoring.isEmpty else { return }
        createSurfaces(for: worktree.splitTree, slots: Set(restoring.keys), paneSessions: worktree.paneSessions,
                       worktreePath: worktree.path)
        for (slot, restore) in restoring {
            surfaceRestores[slot]?.visible = restore.visible
            surfaceRestores[slot]?.startInBackground = restore.startInBackground
        }
    }

    /// Drop metadata for a pane whose owning AppState mutation was rolled
    /// back before the pane became authoritative. Ordinary failable surface
    /// creation retains metadata so remote attach can still target restored
    /// panes; callers use this only when the pane itself was discarded.
    func discardPaneSessionMetadata(for terminalID: PaneSlotID) {
        forgetTrackingState(for: terminalID)
    }

    func zmxSessionName(for terminalID: PaneSlotID) -> String? {
        guard let sessionID = paneSessionIDs[terminalID] else { return nil }
        return ZmxLauncher.sessionName(for: sessionID)
    }

    /// TERM-11.4: the last remote client detached from `sessionName`; give
    /// any still-silent pane on that session the chance to sync its PTY to
    /// the current grid.
    ///
    /// Deliberately scans `handle.zmxSessionName` (the session each
    /// backend is actually attached to) rather than reusing
    /// `handle(forSessionName:)` — `paneSlotIDsBySessionName` is pruned by
    /// `forgetPaneSession` and can drift from a still-live handle.
    func remoteClientsDetached(fromSession sessionName: String) {
        for handle in surfaces.values where handle.zmxSessionName == sessionName {
            handle.remoteClientsDidDetach()
        }
    }

    private func forgetPaneSession(for terminalID: PaneSlotID) {
        surfaceRestores[terminalID] = nil
        portScanPaneGenerations[terminalID] = nil
        portScanSessionQuery = nil
        remoteViewerPaneSlots.remove(terminalID)
        paneWorktreePaths.removeValue(forKey: terminalID)
        guard let sessionID = paneSessionIDs.removeValue(forKey: terminalID)
        else { return }
        paneSlotIDsBySessionName.removeValue(
            forKey: ZmxLauncher.sessionName(for: sessionID)
        )
    }

    private static func makeMacDisplayClientID() -> DisplayClientID {
        DisplayClientID("mac-\(UUID().uuidString)")
    }

    /// Resolve `GHOSTTY_RESOURCES_DIR` before `ghostty_init` (CONFIG-2.x).
    /// A valid explicit env setting wins (CONFIG-2.2); otherwise point at the
    /// copy vendored in GrafttyKit's resource bundle (CONFIG-2.3/2.5) so
    /// shell integration never depends on a separately installed
    /// Ghostty.app. libghostty reads the variable to locate its
    /// shell-integration scripts; `resolveZmxSpawnConfiguration` and `WebSession`
    /// read it when constructing spawn environments.
    private static func pointAtGhosttyResources() {
        switch GhosttyRuntimeResources.resolve(
            processEnv: ProcessInfo.processInfo.environment,
            bundledDir: GhosttyRuntimeResources.bundledResourcesDir()
        ) {
        case .environmentOverride:
            break
        case .bundled(let dir):
            setenv("GHOSTTY_RESOURCES_DIR", dir, 1)
        case .unavailable:
            // A stale inherited path must not send zsh to a missing .zshenv.
            // With no Ghostty payload, spawn uses Graftty's own init shim.
            unsetenv("GHOSTTY_RESOURCES_DIR")
            // CONFIG-2.4: warn visibly (not today's silent skip) and
            // degrade gracefully — shells still work, OSC 7/133-driven
            // features go quiet, TERM falls back per ZMX-6.5.
            NSLog("[Graftty] vendored ghostty resources missing from GrafttyKit bundle; shell integration disabled")
        }
    }

    /// Snapshot the given leaf's position inside a worktree's tree so we
    /// can restore it later. Called just before removing the leaf.
    func rememberPosition(
        terminalID: PaneSlotID,
        worktreePath: String,
        in tree: SplitTree
    ) {
        guard let position = tree.position(of: terminalID) else { return }
        rememberedPositions[PaneHistoryKey(terminalID: terminalID, worktreePath: worktreePath)] = position
    }

    /// Retrieve a previously-remembered position, if any. Does not consume —
    /// if the pane fails to rejoin for any reason, the breadcrumb stays
    /// available for the next attempt.
    func rememberedPosition(
        terminalID: PaneSlotID,
        worktreePath: String
    ) -> SplitTree.LeafPosition? {
        rememberedPositions[PaneHistoryKey(terminalID: terminalID, worktreePath: worktreePath)]
    }

    /// Drop the breadcrumb (optional cleanup on successful rejoin — keeps
    /// the map from growing unboundedly if a pane bounces a lot).
    func forgetPosition(terminalID: PaneSlotID, worktreePath: String) {
        rememberedPositions.removeValue(forKey: PaneHistoryKey(terminalID: terminalID, worktreePath: worktreePath))
    }

    nonisolated func receiveGhosttyAction(target: ghostty_target_s, action: ghostty_action_s) {
        ghosttyActions.receive(target: target, action: action) { [weak self] target, action in
            self?.handleAction(target: target, action: action)
        }
    }

    /// Only stable Swift identities and owned payloads reach this handler.
    /// An evicted handle may still be retained elsewhere; require the exact
    /// current generation, not just a live allocation or a matching pane ID.
    private func handleAction(target: GhosttyActionBridge.Target, action: GhosttyOwnedAction) {
        let terminalID: PaneSlotID?
        switch target {
        case .app:
            terminalID = nil
        case .surface(let identity):
            guard surfaces[identity.terminalID]?.actionIdentity == identity
                    || ghosttyActions.isCreating(identity) else { return }
            terminalID = identity.terminalID
        }

        switch action {
        case .scrollbar(let scrollbar):
            guard let terminalID else { return }
            guard let handle = surfaces[terminalID] else { return }
            let oldRows = handle.followerScrollbar.total
            handle.updateFollowerScrollbar(scrollbar)
            if handle.isVisible == false, scrollbar.total / 1024 > oldRows / 1024 {
                surfaceBudget.scheduleTrim()
            }
        case .setTitle(let title):
            guard let terminalID else { return }
            recordTitle(title, for: terminalID)
        case .pwd(let pwd):
            guard let terminalID else { return }
            recordPWD(pwd, for: terminalID)
            shellBecameReady(for: terminalID)
        case .ringBell:
            NSSound.beep()
        case .openURL(let url):
            openURL(url, from: terminalID)
        case .mouseShape(let shape):
            guard let terminalID, let view = surfaces[terminalID]?.view as? SurfaceNSView else { return }
            view.applyCursor(Self.nsCursor(for: shape))
        case .mouseHidden(let hidden):
            guard let terminalID, let view = surfaces[terminalID]?.view as? SurfaceNSView else { return }
            view.setCursorHidden(hidden)
        case let .desktopNotification(title, body):
            Self.postDesktopNotification(title: title, body: body)
        case .commandFinished(let finished):
            guard let terminalID else { return }
            onCommandFinished?(terminalID, finished.exit_code, finished.duration)
        case .paneCommand(let command):
            guard let terminalID else { return }
            dispatchPaneCommand(command, for: terminalID)
        case .reloadConfig:
            onReloadConfig?()
        case .openConfig:
            onOpenConfig?()
        }
    }

    /// Map libghostty's mouse shape enum to the closest `NSCursor`. Shapes
    /// without a macOS counterpart fall back to the text I-beam — the
    /// default over terminal cells — which matches Ghostty upstream's
    /// behavior of "show something reasonable if nothing fits exactly."
    private static func nsCursor(for shape: ghostty_action_mouse_shape_e) -> NSCursor {
        switch shape {
        case GHOSTTY_MOUSE_SHAPE_DEFAULT:         return .arrow
        case GHOSTTY_MOUSE_SHAPE_POINTER:         return .pointingHand
        case GHOSTTY_MOUSE_SHAPE_TEXT:            return .iBeam
        case GHOSTTY_MOUSE_SHAPE_VERTICAL_TEXT:   return .iBeamCursorForVerticalLayout
        case GHOSTTY_MOUSE_SHAPE_CROSSHAIR:       return .crosshair
        case GHOSTTY_MOUSE_SHAPE_NOT_ALLOWED,
             GHOSTTY_MOUSE_SHAPE_NO_DROP:         return .operationNotAllowed
        case GHOSTTY_MOUSE_SHAPE_GRAB:            return .openHand
        case GHOSTTY_MOUSE_SHAPE_GRABBING:        return .closedHand
        case GHOSTTY_MOUSE_SHAPE_COL_RESIZE,
             GHOSTTY_MOUSE_SHAPE_E_RESIZE,
             GHOSTTY_MOUSE_SHAPE_W_RESIZE,
             GHOSTTY_MOUSE_SHAPE_EW_RESIZE:       return .resizeLeftRight
        case GHOSTTY_MOUSE_SHAPE_ROW_RESIZE,
             GHOSTTY_MOUSE_SHAPE_N_RESIZE,
             GHOSTTY_MOUSE_SHAPE_S_RESIZE,
             GHOSTTY_MOUSE_SHAPE_NS_RESIZE:       return .resizeUpDown
        case GHOSTTY_MOUSE_SHAPE_CELL:            return .iBeam
        default:                                  return .iBeam
        }
    }

    /// Post a libghostty-initiated desktop notification through
    /// `UNUserNotificationCenter`. Silently skips if the user has
    /// declined authorization — macOS will log but not crash, and the
    /// terminal behavior is "notification didn't show" rather than
    /// "Graftty broken."
    private static func postDesktopNotification(title: String, body: String) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            let post = {
                let content = UNMutableNotificationContent()
                content.title = title
                content.body = body
                content.sound = .default
                let request = UNNotificationRequest(
                    identifier: UUID().uuidString,
                    content: content,
                    trigger: nil
                )
                center.add(request)
            }
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                post()
            case .notDetermined:
                center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                    if granted { post() }
                }
            default:
                break
            }
        }
    }
}

struct TerminalFailure: Sendable {
    let message: String
    var isShellFailure = false
}
