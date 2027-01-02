import AppKit
import GhosttyKit
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient
import Observation
import GrafttyCommandUI
import IOKit.hidsystem
import os

/// Wraps a single `ghostty_surface_t` and its backing `NSView`.
///
/// # Ownership
/// - Owns the `ghostty_surface_t` — freed in `deinit`.
/// - The backing `SurfaceNSView` is retained directly on `view`.
/// - The `userdata` pointer passed to libghostty is a retained
///   `SurfaceUserdataBox`; the surface is freed before the box is released.
/// - All C strings passed through the config (working directory, env var key/value)
///   are freed immediately after `ghostty_surface_new` returns, since libghostty
///   copies the config contents.
/// Small reference object we pass to libghostty as the surface's `userdata`.
/// Lets `close_surface_cb` (and other surface-scoped libghostty callbacks)
/// recover the Graftty-side `PaneSlotID` without having to scan the
/// `TerminalManager.surfaces` map.
///
/// Memory management: `SurfaceHandle` retains an `Unmanaged` reference to
/// the box via `passRetained`, hands the opaque pointer to libghostty, and
/// releases the box in `deinit` — so the box outlives the surface. The
/// `terminalManager` reference is weak to avoid a retain cycle (the manager
/// owns the handle, which owns the box).
final class SurfaceUserdataBox {
    let terminalID: PaneSlotID
    weak var terminalManager: TerminalManager?
    private let clipboardLock = NSLock()
    // Nil after retirement starts. Tokens keep a late completion from
    // consuming a new request that reused the same native address.
    private var clipboardRequests: [UUID: UnsafeMutableRawPointer]? = [:]

    init(terminalID: PaneSlotID, terminalManager: TerminalManager?) {
        self.terminalID = terminalID
        self.terminalManager = terminalManager
    }

    func registerClipboardRequest(_ state: UnsafeMutableRawPointer) -> UUID? {
        clipboardLock.withLock {
            guard clipboardRequests != nil else { return nil }
            let id = UUID()
            clipboardRequests?[id] = state
            return id
        }
    }

    func takeClipboardRequest(_ id: UUID) -> UnsafeMutableRawPointer? {
        clipboardLock.withLock { clipboardRequests?.removeValue(forKey: id) }
    }

    func retireClipboardRequests() -> [UnsafeMutableRawPointer] {
        clipboardLock.withLock {
            guard let clipboardRequests else { return [] }
            self.clipboardRequests = nil
            return Array(clipboardRequests.values)
        }
    }
}

@Observable @MainActor
final class MacPagedHistoryPresentation {
    var coordinator: PagedTerminalCoordinator?
}

@Observable @MainActor
final class MacDisplayControlPresentation {
    var canTakeControl = false
}

protocol SurfaceHandleZmxBackend: AnyObject {
    func setRendererVisible(_ visible: Bool)
    @MainActor func bindPagedHistory(_ handler: @escaping (PagedTerminalCoordinator?) -> Void)
    @MainActor func historyViewportDidChange(requestHistory: Bool)
    func bindOwnershipLoss(_ handler: @escaping () -> Void)
    func waitForStartup() async -> Bool
    func bindAttachmentFailure(_ handler: @escaping (TerminalFailure) -> Void)
    /// Main-thread presentation updates during snapshot import or remote following.
    func bindAttachmentGrid(_ prepareGrid: @escaping (DisplayGrid?) -> Void)
    /// Committed in-band parser dimensions, delivered on the main thread.
    /// Nil releases paged presentation before legacy fallback.
    func bindSourceGrid(_ handler: @escaping (DisplayGrid?) -> Void)
    func configure(_ config: inout ghostty_surface_config_s)
    func start(surface: ghostty_surface_t) throws
    func start(surface: ghostty_surface_t, initialWindowSize: PtyProcess.WindowSize?) throws
    func write(_ data: Data) throws
    func write(_ data: Data, claimEngagement: Bool) throws
    /// Returns false when ownership or another backend policy rejected the
    /// bytes without throwing.
    func writeWithDeliveryResult(_ data: Data, claimEngagement: Bool) throws -> Bool
    /// Runs `body` while flagging that any bytes libghostty pushes back
    /// through the receive callback are automation, not user input.
    /// Display ownership still decides whether those bytes reach the PTY.
    func withProgrammaticInput(_ body: () -> Void)
    /// Runs `body` while flagging that a real user key dispatch is in
    /// flight. The view wraps `ghostty_surface_key` for `keyDown`/`keyUp`
    /// events in this scope; display ownership still decides PTY writes.
    func withUserInput(_ body: () -> Void)
    /// Binds closures that let the backend query the live window size and
    /// request a repaint without linking against libghostty (TERM-11.3).
    func bindSurfaceSync(
        currentWindowSize: @escaping () -> PtyProcess.WindowSize?,
        requestRefresh: @escaping () -> Void
    )
    /// The owning NSView received its first nonzero frame (TERM-11.1).
    func markLayoutSettled()
    /// The last remote client detached from this pane's session (TERM-11.4).
    func remoteClientsDidDetach()
    /// The pane entered the visible set; reconcile the PTY to the live grid
    /// by forwarding it (TERM-11.13 / TERM-11.17), unless libghostty's own
    /// report of that grid is still to come (TERM-11.29). This
    /// includes first visibility after an explicit background start, before
    /// any layout callback. NOT a drift-gated no-op: a same-size forward is a
    /// kernel no-op (no SIGWINCH), and forwarding regardless corrects a
    /// divergence that a previously-failed/ignored resize left behind —
    /// which an in-sync check against the optimistic last-forwarded record
    /// would hide.
    func resyncVisibleGrid()
    func takeControl() -> Bool
    var canTakeDisplayControl: Bool { get }
    var followerDisplayGrid: DisplayGrid? { get }
    @MainActor func deferUserInputUntilOwned(reclaim: Bool, _ completion: @escaping @MainActor (Bool) -> Void) -> Bool
    func synchronizeFollowerGrid()
    func close()
    func surfaceWasFreed()
}

extension SurfaceHandleZmxBackend {
    func setRendererVisible(_ visible: Bool) {}
    func start(surface: ghostty_surface_t, initialWindowSize: PtyProcess.WindowSize?) throws {
        try start(surface: surface)
    }
    @MainActor func bindPagedHistory(_ handler: @escaping (PagedTerminalCoordinator?) -> Void) {}
    @MainActor func historyViewportDidChange(requestHistory: Bool) {}
    func bindOwnershipLoss(_ handler: @escaping () -> Void) {}
    func waitForStartup() async -> Bool { true }
    func bindAttachmentFailure(_ handler: @escaping (TerminalFailure) -> Void) {}
    func bindAttachmentGrid(_ prepareGrid: @escaping (DisplayGrid?) -> Void) {}
    func bindSourceGrid(_ handler: @escaping (DisplayGrid?) -> Void) {}
    var canTakeDisplayControl: Bool { false }
    var followerDisplayGrid: DisplayGrid? { nil }
    @MainActor func deferUserInputUntilOwned(reclaim: Bool, _ completion: @escaping @MainActor (Bool) -> Void) -> Bool { false }
    func synchronizeFollowerGrid() {}
    func writeWithDeliveryResult(_ data: Data, claimEngagement: Bool) throws -> Bool {
        try write(data, claimEngagement: claimEngagement)
        return true
    }
}

extension HostManagedZmxBackend: SurfaceHandleZmxBackend {
    // Protocol witness for `write(_:)`. The backend's storage method
    // takes a defaulted `claimEngagement` parameter, but Swift doesn't
    // synthesize protocol conformance from defaulted-argument
    // overloads — this thin shim forwards with the default
    // (`claimEngagement: true`) so legacy input classification remains
    // intact while ownership decides whether the write reaches the PTY.
    func write(_ data: Data) throws {
        try write(data, claimEngagement: true)
    }

    // Protocol witness for `withProgrammaticInput`. The protocol
    // requires a void-in/void-out shape; the storage method on
    // `HostManagedZmxBackend` (`withProgrammaticInputScope`) is
    // generic + rethrows. Forwarding through a distinct name avoids
    // the same-name overload ambiguity that turns the witness into
    // infinite recursion.
    func withProgrammaticInput(_ body: () -> Void) {
        withProgrammaticInputScope(body)
    }

    // Protocol witness for `withUserInput` — same forwarding shape as
    // `withProgrammaticInput` above.
    func withUserInput(_ body: () -> Void) {
        withUserInputScope(body)
    }

    func surfaceWasFreed() {
        releaseReceiveUserdataAfterSurfaceFree()
    }
}

struct SurfaceHandleGhosttySurfaceFactory {
    var create: (ghostty_app_t, UnsafeMutablePointer<ghostty_surface_config_s>) -> ghostty_surface_t?
    var free: (ghostty_surface_t) -> Void
    var text: (ghostty_surface_t, UnsafePointer<CChar>, UInt) -> Void
    var writeBuffer: (ghostty_surface_t, UnsafePointer<UInt8>, UInt) -> Void
    var processExit: (ghostty_surface_t, UInt32, UInt64) -> Void
    var size: (ghostty_surface_t) -> ghostty_surface_size_s
    var setSize: (ghostty_surface_t, UInt32, UInt32) -> Void
    var setOcclusion: (ghostty_surface_t, Bool) -> Void
    var refresh: (ghostty_surface_t) -> Void
    var setFocus: (ghostty_surface_t, Bool) -> Void
    var noteUserInput: ((ghostty_surface_t) -> Void)? = nil
    var requestClose: (ghostty_surface_t) -> Void

    static let live = SurfaceHandleGhosttySurfaceFactory(
        create: { app, config in ghostty_surface_new(app, config) },
        free: { surface in ghostty_surface_free(surface) },
        text: { surface, ptr, count in ghostty_surface_text(surface, ptr, count) },
        writeBuffer: { surface, ptr, count in ghostty_surface_write_buffer(surface, ptr, count) },
        processExit: { surface, exitCode, runtimeMilliseconds in
            ghostty_surface_process_exit(surface, exitCode, runtimeMilliseconds)
        },
        size: { surface in ghostty_surface_size(surface) },
        setSize: { surface, w, h in ghostty_surface_set_size(surface, w, h) },
        setOcclusion: { surface, visible in ghostty_surface_set_occlusion(surface, visible) },
        refresh: { surface in ghostty_surface_refresh(surface) },
        setFocus: { surface, focused in ghostty_surface_set_focus(surface, focused) },
        noteUserInput: { surface in ghostty_surface_note_user_input(surface) },
        requestClose: { surface in ghostty_surface_request_close(surface) }
    )
}

final class SurfaceHandle {
    let terminalID: PaneSlotID
    let surface: ghostty_surface_t
    private var scrollbackReader: MacPagedSurface?
    func readerForScrollback() -> MacPagedSurface {
        if let scrollbackReader { return scrollbackReader }
        let reader = MacPagedSurface(surface)
        scrollbackReader = reader
        return reader
    }
    let actionIdentity: GhosttyActionBridge.SurfaceIdentity
    private let actionBridge: GhosttyActionBridge?
    private let app: ghostty_app_t
    let view: NSView
    let worktreePath: String
    weak var followerPresentation: MacFollowerTerminalView?
    private var attachmentGrid: DisplayGrid?
    private var lastPagedGrid: DisplayGrid?
    private(set) var followerScrollbar = ghostty_action_scrollbar_s()
    /// Where timeline messages sit in this pane's scrollback, for the agent pane's overlay.
    @MainActor private(set) lazy var scrollbackMapModel = ScrollbackMapModel(terminal: self)
    /// zmx session this pane is attached to, nil for direct-shell panes.
    /// Used by TerminalManager to route last-remote-detach syncs (TERM-11.4).
    let zmxSessionName: String?

    /// Shared display-ownership store + this pane's Mac display client ID,
    /// retained so `canTakeDisplayControl()` can report whether another
    /// client currently owns the pane. Both nil for direct-shell panes.
    private let displayOwnershipStore: SessionDisplayOwnershipStore?
    private let displayClientID: DisplayClientID?

    /// Retained pointer to the userdata box; released in `deinit`. libghostty
    /// keeps a copy of the pointer in its surface struct and passes it back
    /// through callbacks that want per-surface identity.
    private let userdataPointer: UnsafeMutableRawPointer
    private let surfaceFactory: SurfaceHandleGhosttySurfaceFactory
    @MainActor let pagedHistory = MacPagedHistoryPresentation()
    @MainActor let displayControlPresentation = MacDisplayControlPresentation()
    var openRemoteAgentLink: ((URL) -> Void)?
    private let zmxBackend: SurfaceHandleZmxBackend?
    private var wakeBeforeInput: () -> Bool = { true }
    private var wakeBeforeInteraction: () -> Bool = { true }

    /// Failable because `ghostty_surface_new` can return null — e.g. under
    /// resource exhaustion or internal libghostty state the app can't
    /// recover from. Returning nil instead of trapping lets the caller
    /// surface an error (a socket `.error("...")`, a logged warning) and
    /// keep the rest of the app alive. Previously a `fatalError` here
    /// brought down Graftty mid-`graftty pane add` (`TERM-5.5`).
    init?(
        terminalID: PaneSlotID,
        app: ghostty_app_t,
        worktreePath: String,
        paneSessionID: PaneSessionID? = nil,
        socketPath: String,
        zmxSpawnConfiguration: ZmxSpawnConfiguration? = nil,
        extraInitialInput: String? = nil,
        terminalManager: TerminalManager? = nil,
        remoteAttachmentRegistry: RemoteAttachmentRegistry? = nil,
        displayOwnershipStore: SessionDisplayOwnershipStore? = nil,
        displayClientID: DisplayClientID? = nil,
        surfaceFactory: SurfaceHandleGhosttySurfaceFactory = .live,
        hostManagedBackend: SurfaceHandleZmxBackend? = nil,
        zmxBackendFactory: (
            ZmxSpawnConfiguration,
            PtyProcess.WindowSize?,
            @escaping () -> Bool,
            HostManagedZmxOwnership?
        ) -> SurfaceHandleZmxBackend = { spawn, initialSize, hasRemoteClient, ownership in
            HostManagedZmxBackend(
                spawnConfiguration: spawn,
                initialSize: initialSize,
                hasRemoteClient: hasRemoteClient,
                ownership: ownership
            )
        },
        initialGridSize: ghostty_surface_size_s? = nil,
        inheritedWindowSize: PtyProcess.WindowSize? = nil
    ) {
        self.terminalID = terminalID
        self.actionIdentity = GhosttyActionBridge.SurfaceIdentity(terminalID: terminalID)
        self.actionBridge = terminalManager?.ghosttyActions
        self.app = app
        self.worktreePath = worktreePath
        self.zmxSessionName = zmxSpawnConfiguration?.sessionName
        self.displayOwnershipStore = displayOwnershipStore
        self.displayClientID = displayClientID
        self.surfaceFactory = surfaceFactory

        let userdataBox = SurfaceUserdataBox(
            terminalID: terminalID,
            terminalManager: terminalManager
        )
        let userdataPtr = Unmanaged.passRetained(userdataBox).toOpaque()
        self.userdataPointer = userdataPtr
        // Strong capture of the registry is fine: it's app-lifetime and
        // holds no reference back to the backend.
        let zmxOwnership = zmxSpawnConfiguration.flatMap { spawn -> HostManagedZmxOwnership? in
            guard let displayOwnershipStore, let displayClientID else { return nil }
            return HostManagedZmxOwnership(
                store: displayOwnershipStore,
                sessionName: spawn.sessionName,
                clientID: displayClientID,
                kind: .mac
            )
        }
        let backend = hostManagedBackend ?? zmxSpawnConfiguration.map { spawn in
            zmxBackendFactory(
                spawn,
                initialGridSize.map {
                    PtyProcess.WindowSize(
                        cols: $0.columns,
                        rows: $0.rows,
                        xpixel: UInt16(clamping: $0.width_px),
                        ypixel: UInt16(clamping: $0.height_px)
                    )
                },
                { remoteAttachmentRegistry?.isRemoteAttached(sessionName: spawn.sessionName) ?? false },
                zmxOwnership
            )
        }
        self.zmxBackend = backend
        if let spawn = zmxSpawnConfiguration, let terminalManager {
            let coordinator = MainActor.assumeIsolated { terminalManager.autoSleep.coordinator }
            wakeBeforeInput = { coordinator.wakeForInput(session: spawn.sessionName) }
            wakeBeforeInteraction = { coordinator.wake(session: spawn.sessionName) }
        }

        let surfaceView = SurfaceNSView()
        self.view = surfaceView
        surfaceView.terminalID = terminalID
        surfaceView.terminalManager = terminalManager
        surfaceView.userInputNotifier = { [weak terminalManager] in
            MainActor.assumeIsolated { terminalManager?.noteUserInput(in: terminalID) }
        }
        surfaceView.historyScrollChords = { [weak terminalManager] in
            MainActor.assumeIsolated { terminalManager?.cachedHistoryScrollChords ?? [] }
        }
        surfaceView.configureAgentCompletion(currentWorktreePath: worktreePath, updates: { [weak terminalManager, weak surfaceView] update in
            await terminalManager?.agentCompletionLoader?(surfaceView?.agentCompletion.currentWorktreePath, update) ?? []
        }) { [weak terminalManager, weak surfaceView] in
            await terminalManager?.agentCompletionLoader?(surfaceView?.agentCompletion.currentWorktreePath, nil) ?? []
        }
        if let backend {
            let historyPresentation = pagedHistory
            MainActor.assumeIsolated {
                backend.bindPagedHistory { [weak historyPresentation] in historyPresentation?.coordinator = $0 }
            }
            surfaceView.historyScrollNotifier = { [weak backend] in
                MainActor.assumeIsolated { backend?.historyViewportDidChange(requestHistory: true) }
            }
            let wake = wakeBeforeInput
            let admitInteraction = wakeBeforeInteraction
            let noteUserInput = surfaceFactory.noteUserInput
            surfaceView.hostManagedInputWriter = { [weak backend, weak surfaceView] data in
                guard wake() else { return }
                if let surface = surfaceView?.surface {
                    noteUserInput?(surface)
                }
                try? backend?.write(data)
            }
            backend.bindOwnershipLoss { [weak surfaceView] in
                Task { @MainActor in surfaceView?.agentCompletion.cancel(preserveLiteral: false) }
            }
            // TERM-11.8: real key events run inside the backend's
            // user-input scope so the bytes libghostty emits for them
            // remain distinguishable from auto-emitted bytes.
            surfaceView.hostManagedUserInputScope = { [weak backend] body in
                guard wake() else { return }
                if let backend {
                    backend.withUserInput(body)
                } else {
                    body()
                }
            }
            surfaceView.hostManagedReleaseInputScope = { [weak backend] body in
                guard admitInteraction() else { return }
                if let backend { backend.withUserInput(body) } else { body() }
            }
        }
        // NB: the original impl used a `defer` here to bind
        // `surfaceView.surface = self.surface` after all exit paths. That
        // was fine for a non-failable init, but failable-init's nil-return
        // path runs defer before `self.surface` is assigned — which the
        // compiler rejects. Inline the bind after the success assignment
        // (line below the `guard let newSurface`).

        // Allocate C strings up front so we can free them deterministically.
        let cwdCStr = strdup(worktreePath)

        let directShellInitialInput = backend == nil ? extraInitialInput : nil
        let initialInputCStr: UnsafeMutablePointer<CChar>?
        if let directShellInitialInput, !directShellInitialInput.isEmpty {
            initialInputCStr = strdup(directShellInitialInput)
        } else {
            initialInputCStr = nil
        }

        let envPairs: [(key: String, value: String)]
        if backend == nil {
            // PATH is overridden to dodge the case-insensitive `Graftty` /
            // `graftty` collision — libghostty's bundle-self-locating logic
            // puts `Contents/MacOS` (where the GUI binary lives) on PATH; on
            // macOS APFS that hijacks `which graftty` to the GUI binary, which
            // silently exits 0. `BundlePathSanitizer` strips it and prepends
            // `Contents/Helpers` (where the CLI actually lives).
            let sanitizedPath = BundlePathSanitizer.sanitized(
                currentPath: ProcessInfo.processInfo.environment["PATH"] ?? "",
                bundleURL: Bundle.main.bundleURL
            )
            envPairs = Self.directShellEnvironment(
                socketPath: socketPath,
                sanitizedPath: sanitizedPath,
                agentHookBin: Self.agentHookPathPrefix(),
                zshInitDirectory: AgentHookInstaller
                    .zshInitDirectory(rootDirectory: AgentHookInstaller.rootDirectory())
                    .path,
                paneSessionID: paneSessionID
            )
        } else {
            envPairs = []
        }
        // ghostty_env_var_s holds non-null strings; strdup fails only when out of memory.
        let envCStrings = envPairs.map { pair -> (UnsafeMutablePointer<CChar>, UnsafeMutablePointer<CChar>) in
            guard let key = strdup(pair.key), let value = strdup(pair.value) else {
                fatalError("strdup failed: out of memory")
            }
            return (key, value)
        }
        let envCount = envCStrings.count

        // env_vars needs a stable pointer during ghostty_surface_new; libghostty
        // copies the contents before returning.
        let envVarsPtr: UnsafeMutablePointer<ghostty_env_var_s>?
        if envCount > 0 {
            let ptr = UnsafeMutablePointer<ghostty_env_var_s>.allocate(capacity: envCount)
            for (i, (key, value)) in envCStrings.enumerated() {
                ptr.advanced(by: i).initialize(
                    to: ghostty_env_var_s(key: key, value: value)
                )
            }
            envVarsPtr = ptr
        } else {
            envVarsPtr = nil
        }

        func freeCreateInputs() {
            if let envVarsPtr {
                envVarsPtr.deinitialize(count: envCount)
                envVarsPtr.deallocate()
            }
            free(cwdCStr)
            for (k, v) in envCStrings { free(k); free(v) }
            if let initialInputCStr { free(initialInputCStr) }
        }

        func releaseSurfaceUserdata() {
            Unmanaged<SurfaceUserdataBox>.fromOpaque(userdataPtr).release()
        }

        var config = ghostty_surface_config_new()
        config.platform_tag = GHOSTTY_PLATFORM_MACOS
        config.platform.macos.nsview = Unmanaged.passUnretained(surfaceView).toOpaque()
        config.userdata = userdataPtr
        config.scale_factor = Double(NSScreen.main?.backingScaleFactor ?? 2.0)
        config.working_directory = UnsafePointer(cwdCStr)
        if let initialInputCStr {
            config.initial_input = UnsafePointer(initialInputCStr)
        }
        config.env_vars = envVarsPtr
        config.env_var_count = envCount
        config.context = GHOSTTY_SURFACE_CONTEXT_WINDOW
        backend?.configure(&config)

        let createdSurface: ghostty_surface_t?
        if let actionBridge {
            createdSurface = actionBridge.withSurfaceCreation(actionIdentity) {
                surfaceFactory.create(app, &config)
            }
        } else {
            createdSurface = surfaceFactory.create(app, &config)
        }
        guard let newSurface = createdSurface else {
            // Free everything we allocated, then fail gracefully. `self`
            // is not yet fully initialized, so `deinit` won't run —
            // release owned allocations explicitly before returning nil.
            // `TERM-5.5`: previous behavior was `fatalError`, which
            // crashed the entire app mid-`graftty pane add` when
            // libghostty rejected the config for any reason.
            backend?.close()
            backend?.surfaceWasFreed()
            freeCreateInputs()
            releaseSurfaceUserdata()
            return nil
        }

        self.surface = newSurface
        backend?.bindSourceGrid { [weak self] grid in
            guard let self else { return }
            self.lastPagedGrid = grid
            self.applyFollowerPresentation(forceLayout: false)
        }
        backend?.bindAttachmentGrid { [weak self] grid in
            guard let self else { return }
            self.attachmentGrid = grid
            self.updateDisplayControlPresentation()
            self.applyFollowerPresentation(forceLayout: grid == nil)
        }
        // Bind the surface to the view now that ghostty_surface_new succeeded.
        // The view weakly references the surface via this unmanaged handle;
        // it forwards keystrokes/mouse events back into libghostty.
        surfaceView.surface = newSurface
        surfaceView.windowVisibilityChanged = { [weak self] in self?.windowVisibilityChanged($0) }

        if let backend {
            backend.bindAttachmentFailure { [weak self] message in
                DispatchQueue.main.async { [weak self] in
                    self?.reportAttachmentFailure(message)
                }
            }
            // TERM-11.3: let the backend query the live window and request
            // repaints without linking libghostty. These closures run on
            // whatever thread triggers a flush (libghostty IO, IPC, main) —
            // see bindSurfaceSync's contract. Weak self (legal here: every
            // stored property is initialized) avoids a handle→backend→
            // closure→handle cycle and turns any flush racing deinit into
            // a no-op; the backend's closed-lifecycle gate already covers
            // the surface pointer's validity.
            backend.bindSurfaceSync(
                currentWindowSize: { [weak self] in
                    guard let self else { return nil }
                    let size = self.queryGridSize()
                    guard size.columns > 0, size.rows > 0 else { return nil }
                    return PtyProcess.WindowSize(
                        cols: size.columns,
                        rows: size.rows,
                        xpixel: UInt16(clamping: size.width_px),
                        ypixel: UInt16(clamping: size.height_px)
                    )
                },
                requestRefresh: { [weak self] in
                    self?.refresh()
                }
            )
            // TERM-11.1 / TERM-11.10: first nonzero frame on the view =
            // layout settled. The deferred attach starts FIRST so the
            // zmx replay parses into a grid already at its settled size
            // (the pre-layout placeholder grid mangled the replay and
            // stranded the TUI's render anchor mid-window); the settle
            // signal then syncs the PTY as before.
            surfaceView.hostManagedLayoutNotifier = { [weak self, weak backend] in
                self?.startZmxBackendIfNeeded()
                backend?.markLayoutSettled()
            }
            surfaceView.deferUserInputUntilOwned = { [weak backend] reclaim, body in
                MainActor.assumeIsolated { backend?.deferUserInputUntilOwned(reclaim: reclaim, body) ?? false }
            }
            surfaceView.takeDisplayControlNotifier = { [weak self] in
                self?.takeDisplayControl() ?? false
            }
            // OWN-2.2: consulted by the keyDown reclaim — see
            // `reclaimDisplayControlForUserInputIfNeeded` for the rationale.
            surfaceView.canTakeDisplayControlNotifier = { [weak self] in
                self?.canTakeDisplayControl() ?? false
            }
            // TERM-11.10: spawn-time injection rides along with the
            // deferred start.
            pendingZmxStart = PendingZmxStart(extraInitialInput: extraInitialInput, inheritedWindowSize: inheritedWindowSize)
        }

        if let initialGridSize, initialGridSize.width_px > 0, initialGridSize.height_px > 0 {
            surfaceFactory.setSize(newSurface, initialGridSize.width_px, initialGridSize.height_px)
        }

        // Free the C strings now that libghostty has copied them internally.
        freeCreateInputs()
    }

    /// TERM-11.10 deferred attach. One-shot: consumed on the first
    /// settled layout regardless of outcome, so later frame events can't
    /// double-start or replay the spawn-time injection.
    private struct PendingZmxStart {
        let extraInitialInput: String?
        let inheritedWindowSize: PtyProcess.WindowSize?
    }

    private var pendingZmxStart: PendingZmxStart?

    /// Start a fresh zmx surface without waiting for AppKit to mount its view.
    /// CLI-created worktrees run in the background, so their view may never
    /// receive the layout callback that normally starts zmx. This applies even
    /// when no explicit command was supplied: `graftty worktree add <name>`
    /// promises a live shell. Rehydrated and ordinary panes keep the deferred
    /// TERM-11.10 path.
    @discardableResult
    func startForBackgroundLaunch() -> Bool {
        if view.window == nil { setVisible(false) }
        guard zmxBackend != nil else { return true }
        return startZmxBackendIfNeeded(useInheritedSize: view.window == nil)
    }

    func waitForBackendStartup() async -> Bool {
        guard let zmxBackend else { return true }
        return await zmxBackend.waitForStartup()
    }

    @discardableResult
    private func startZmxBackendIfNeeded(useInheritedSize: Bool = false) -> Bool {
        guard let backend = zmxBackend, let pending = pendingZmxStart else { return true }
        pendingZmxStart = nil
        do {
            try backend.start(surface: surface, initialWindowSize: useInheritedSize ? pending.inheritedWindowSize : nil)
            if let extraInitialInput = pending.extraInitialInput,
               let data = extraInitialInput.data(using: .utf8) {
                // extraInitialInput is programmatic spawn-time
                // injection (e.g., `graftty pane split --command`).
                // It is NOT a user keystroke; ownership decides whether
                // the injected bytes are allowed to reach the PTY.
                let accepted = try backend.writeWithDeliveryResult(
                    data,
                    claimEngagement: false
                )
                guard accepted else {
                    throw NSError(
                        domain: "SurfaceHandle",
                        code: 1,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "initial pane input was not accepted",
                        ]
                    )
                }
            }
            return true
        } catch {
            backend.close()
            reportZmxBackendStartFailure(error, surface: surface)
            return false
        }
    }

    private func reportZmxBackendStartFailure(_ error: Error, surface: ghostty_surface_t) {
        let message = "[Graftty] zmx attach failed: \(error)\r\n"
        Data(message.utf8).withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return
            }
            surfaceFactory.writeBuffer(surface, base, UInt(buffer.count))
        }
        DispatchQueue.main.async { [weak self] in
            self?.reportAttachmentFailure(.init(message: "Could not connect to the terminal. Retry to reconnect."))
        }
    }

    @MainActor
    private func reportAttachmentFailure(_ message: TerminalFailure) {
        let box = Unmanaged<SurfaceUserdataBox>.fromOpaque(userdataPointer).takeUnretainedValue()
        box.terminalManager?.recordAttachmentFailure(message, for: self)
    }

    func ownsUserdata(_ box: SurfaceUserdataBox) -> Bool {
        Unmanaged<SurfaceUserdataBox>.fromOpaque(userdataPointer).takeUnretainedValue() === box
    }

    /// The environment a direct (non-zmx) shell gets on top of the app's own.
    static func directShellEnvironment(
        socketPath: String,
        sanitizedPath: String,
        agentHookBin: String?,
        zshInitDirectory: @autoclosure () -> String,
        paneSessionID: PaneSessionID? = nil
    ) -> [(key: String, value: String)] {
        let path = agentHookBin.map { "\($0):\(sanitizedPath)" } ?? sanitizedPath
        var pairs: [(key: String, value: String)] = [
            ("GRAFTTY_SOCK", socketPath),
            ("PATH", path),
            // AGENT-6.60: like zmx-spawned shells, render Claude Code inline so
            // its transcript reaches scrollback.
            ("CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN", "1"),
            // AGENT-6.165: always save Claude's session, so a pane's agent can be resumed.
            ("CLAUDE_CODE_FORCE_SESSION_PERSISTENCE", "1"),
        ]
        if let paneSessionID {
            pairs.append(("GRAFTTY_DIRECT_PANE_SESSION", ZmxLauncher.sessionName(for: paneSessionID)))
        }
        // Hand the wrapper bin path to the user's shell init via env so
        // the ZDOTDIR shim's `.zshrc` can re-prepend it AFTER the user's
        // own PATH manipulations run. Without this, .zshrc lines like
        // `export PATH="$BUN_INSTALL/bin:$PATH"` push graftty's surface-
        // env-injected prepend behind the user's claude / codex
        // installations and the wrapper never gets invoked.
        if let agentHookBin {
            pairs.append(("GRAFTTY_AGENT_HOOKS_BIN", agentHookBin))
            pairs.append(("ZDOTDIR", zshInitDirectory()))
        }
        return pairs
    }

    private static func agentHookPathPrefix() -> String? {
        guard ProcessInfo.processInfo.environment["GRAFTTY_DISABLE_AGENT_HOOKS"] != "1" else {
            return nil
        }
        return AgentHookInstaller
            .binDirectory(rootDirectory: AgentHookInstaller.rootDirectory())
            .path
    }

    deinit {
        // Nil the view's surface pointer BEFORE freeing: the `NSView` can
        // still be in the window hierarchy at this moment (SwiftUI hasn't
        // yet processed the model change that removed this pane), and any
        // AppKit-driven callback that fires in the window between here and
        // the view's removal — `resignFirstResponder`, `setFrameSize`,
        // `mouseUp` for an in-progress drag — would otherwise dereference
        // freed memory and crash libghostty's os_unfair_lock. Every
        // NSView override on `SurfaceNSView` already guards on the
        // optional surface, so nil-ing it turns those callbacks into
        // safe no-ops.
        if let surfaceView = view as? SurfaceNSView {
            // Undo any lingering `NSCursor.hide()` so the destroyed pane
            // doesn't leave the mouse invisible for the rest of the app.
            surfaceView.setCursorHidden(false)
            surfaceView.surface = nil
        }
        actionBridge?.unregister(surface, identity: actionIdentity)
        let userdata = Unmanaged<SurfaceUserdataBox>.fromOpaque(userdataPointer)
        let pendingClipboardRequests = userdata.takeUnretainedValue().retireClipboardRequests()
        scrollbackReader?.close()
        zmxBackend?.close()
        for state in pendingClipboardRequests { ghostty_surface_deny_clipboard_request(surface, state) }
        surfaceFactory.free(surface)
        zmxBackend?.surfaceWasFreed()
        // Surface is gone, so libghostty won't fire further callbacks against
        // our userdata pointer — safe to release the box.
        userdata.release()
    }

    func setFocus(_ focused: Bool) {
        surfaceFactory.setFocus(surface, focused)
        // `setFocus(true)` is an authoritative "claim AppKit first
        // responder" — claim even if another SurfaceNSView already
        // holds it, which is exactly the case a split produces. Fresh
        // and restored surfaces sit outside the view hierarchy until
        // SwiftUI mounts them, which can take many run-loop turns, so
        // the view keeps the claim and makes it on mount. TERM-7.7.
        guard let surfaceView = view as? SurfaceNSView else { return }
        surfaceView.isFocusTarget = focused
        if focused { surfaceView.window?.makeFirstResponder(surfaceView) }
    }

    func setSize(width: UInt32, height: UInt32) {
        ghostty_surface_set_size(surface, width, height)
    }

    func queryGridSize() -> ghostty_surface_size_s {
        surfaceFactory.size(surface)
    }

    /// Approximate resident renderer bytes used to rank memory pressure against
    /// the warm cache budget. Hidden surfaces release their Metal swapchain and
    /// retain compressed scrollback, so they charge zero GPU pixel bytes and a
    /// compressed cell estimate.
    var estimatedRendererBytes: Int {
        let grid = queryGridSize()
        let rows = min(followerScrollbar.total, UInt64(UInt32.max))
        let cells = UInt64(grid.columns) * rows
        if isVisible == false {
            return Int(clamping: cells * 2)
        }
        let pixels = UInt64(grid.width_px) * UInt64(grid.height_px)
        return Int(clamping: min(pixels, UInt64(UInt32.max)) * 4 + cells * 8)
    }

    /// The visibility last applied with `setVisible`, nil before the first.
    private(set) var isVisible: Bool?
    private var requestedVisible = true
    private var windowExposed = true

    func windowVisibilityChanged(_ exposed: Bool) {
        guard windowExposed != exposed else { return }
        windowExposed = exposed
        setVisible(requestedVisible)
        if isVisible == true {
            resyncVisibleGrid()
            refresh()
        }
    }

    /// Tell libghostty whether this surface is currently visible. Despite
    /// the C symbol's name, the boolean is `visible`, not `occluded`.
    func setVisible(_ visible: Bool) {
        requestedVisible = visible
        let effective = visible && windowExposed
        guard isVisible != effective else { return }
        isVisible = effective
        surfaceFactory.setOcclusion(surface, effective)
        zmxBackend?.setRendererVisible(effective)
    }

    /// Force a full repaint on libghostty's next draw cycle.
    func refresh() {
        surfaceFactory.refresh(surface)
    }

    /// TERM-11.13 / TERM-11.17: the pane entered the visible set. Ask the
    /// host-managed backend to reconcile the zmx PTY to the live grid by
    /// forwarding it (no-op for non-zmx surfaces), including first visibility
    /// after a background start. It waits only for a grid libghostty has yet
    /// to report (TERM-11.29). The backend does NOT skip
    /// an apparently-in-sync grid: a same-size forward is a kernel no-op (no
    /// SIGWINCH), and forwarding regardless corrects a divergence a
    /// previously-failed/ignored resize left behind.
    func resyncVisibleGrid() {
        zmxBackend?.resyncVisibleGrid()
    }

    /// TERM-11.4: forwarded by TerminalManager when the last remote client
    /// detaches from this pane's zmx session.
    func remoteClientsDidDetach() {
        zmxBackend?.remoteClientsDidDetach()
    }

    @discardableResult
    func takeDisplayControl() -> Bool {
        guard wakeBeforeInteraction() else { return false }
        // Restore native Mac geometry before the backend reads its new grid.
        followerPresentation?.showsFollowerChrome = false
        followerPresentation?.followerGrid = nil
        followerPresentation?.layout()
        let accepted = zmxBackend?.takeControl() ?? false
        synchronizeDisplayOwnership()
        return accepted
    }

    var followerDisplayGrid: DisplayGrid? {
        if let ownership = localFollowerOwnership {
            return lastPagedGrid ?? ownership.grid
        }
        return zmxBackend?.followerDisplayGrid
    }

    var presentationGrid: DisplayGrid? { attachmentGrid ?? followerDisplayGrid }

    /// Only remote-owned follower panes enable follower scrollers and secondary
    /// history surfaces; transient local checkpoint attachment does not.
    var showsFollowerChrome: Bool { followerDisplayGrid != nil }

    private func applyFollowerPresentation(forceLayout: Bool) {
        guard let presentation = followerPresentation else { return }
        let nextGrid = presentationGrid
        let nextChrome = showsFollowerChrome
        let changed = presentation.followerGrid != nextGrid || presentation.showsFollowerChrome != nextChrome
        let needsForcedLayout = forceLayout && nextGrid == nil && (
            presentation.terminalView.followerPixelSize != nil
                || presentation.scrollView.hasVerticalScroller
                || presentation.scrollView.hasHorizontalScroller
        )
        guard changed || needsForcedLayout else { return }
        if changed {
            presentation.showsFollowerChrome = nextChrome
            presentation.followerGrid = nextGrid
        }
        if needsForcedLayout {
            presentation.layout()
        }
    }

    private func updateDisplayControlPresentation() {
        MainActor.assumeIsolated {
            let canTakeControl = canTakeDisplayControl()
            if displayControlPresentation.canTakeControl != canTakeControl {
                displayControlPresentation.canTakeControl = canTakeControl
            }
        }
    }

    func synchronizeDisplayOwnership() {
        updateDisplayControlPresentation()
        applyFollowerPresentation(forceLayout: presentationGrid == nil)
        zmxBackend?.synchronizeFollowerGrid()
    }

    func makeFollowerHistorySurface(in view: NSView, scale: CGFloat) -> ghostty_surface_t? {
        var config = ghostty_surface_config_new()
        config.context = GHOSTTY_SURFACE_CONTEXT_SPLIT
        #if GRAFTTY_PAGED_HISTORY
        // A read-only mirror must match runtime zoom even when the user has
        // disabled font inheritance for newly created interactive surfaces.
        config.font_size = ghostty_surface_font_size(surface)
        #endif
        config.platform_tag = GHOSTTY_PLATFORM_MACOS
        config.platform.macos.nsview = Unmanaged.passUnretained(view).toOpaque()
        config.scale_factor = Double(scale)
        config.userdata = nil
        config.backend = GHOSTTY_SURFACE_IO_BACKEND_HOST_MANAGED
        config.receive_userdata = nil
        config.receive_buffer = { _, _, _ in }
        config.receive_resize = { _, _, _, _, _ in }
        config.command = nil
        config.initial_input = nil
        return ghostty_surface_new(app, &config)
    }

    @MainActor func updateFollowerScrollbar(_ value: ghostty_action_scrollbar_s) {
        zmxBackend?.historyViewportDidChange(requestHistory: false)
        followerScrollbar = value
        followerPresentation?.updateScrollbar(value)
        scrollbackMapModel.update(viewport: ScrollbackViewport(
            offset: Int(clamping: value.offset), length: Int(clamping: value.len), total: Int(clamping: value.total)))
    }

    @MainActor func requestViewportHistory() {
        zmxBackend?.historyViewportDidChange(requestHistory: true)
    }

    /// @spec OWN-2.1
    /// While a zmx-backed Mac pane follows another display or is ownerless
    /// after a previous ownership change or another device's explicit worktree
    /// takeover, the application shall offer Take Control and otherwise hide it.
    func canTakeDisplayControl() -> Bool {
        if let displayOwnershipStore, let displayClientID, let zmxSessionName {
            let snapshot = displayOwnershipStore.snapshot(sessionName: zmxSessionName)
            if snapshot.ownerClientID == displayClientID { return false }
            return !snapshot.isOwnerless || snapshot.epoch > 0
                || displayOwnershipStore.requiresLocalTakeover(sessionName: zmxSessionName)
        }
        return zmxBackend?.canTakeDisplayControl == true
    }

    private var localFollowerOwnership: DisplayOwnershipSnapshot? {
        guard let displayOwnershipStore, let displayClientID, let zmxSessionName else { return nil }
        let snapshot = displayOwnershipStore.snapshot(sessionName: zmxSessionName)
        guard snapshot.ownerClientID != displayClientID,
              !snapshot.isOwnerless || snapshot.epoch > 0 else { return nil }
        return snapshot
    }

    /// @spec OWN-2.3
    /// Reclaim display ownership at paste delivery. Every Mac paste path
    /// (Cmd+V and the context menu's Paste both trigger libghostty's
    /// `paste_from_clipboard` binding) completes through the bridge's
    /// `read_clipboard_cb`, which hops to the main queue before calling
    /// `ghostty_surface_complete_clipboard_request` — so the paste bytes
    /// are emitted after the triggering event, outside any user-input
    /// scope, and neither the OWN-2.2 key-event reclaim (Cmd chords are
    /// excluded) nor the emitted-bytes classification can claim for them.
    /// A paste is always an intentional input event, so it may claim.
    ///
    /// The bridge uses the native dispatch scope to identify explicit paste.
    /// Clipboard reads from terminal output stay passive.
    @discardableResult func reclaimDisplayControlForPasteIfNeeded() -> Bool {
        guard (view as? SurfaceNSView)?.isReadonly != true, wakeBeforeInput() else { return false }
        guard canTakeDisplayControl() else { return true }
        return takeDisplayControl()
    }

    @MainActor
    func prepareClipboardPaste(_ completion: @escaping @MainActor (Bool) -> Void) {
        guard (view as? SurfaceNSView)?.isReadonly != true else {
            completion(false)
            return
        }
        if zmxBackend?.deferUserInputUntilOwned(reclaim: true, completion) == true { return }
        completion(reclaimDisplayControlForPasteIfNeeded())
    }

    var needsConfirmQuit: Bool {
        ghostty_surface_needs_confirm_quit(surface)
    }

    /// Programmatically inject text into the surface's PTY, as if the user
    /// had typed it. Routed through libghostty's `ghostty_surface_text`,
    /// which writes raw UTF-8 bytes directly into the PTY. Passing
    /// `"claude\r"` behaves identically to typing "claude" and pressing
    /// Return — it enters shell history, supports ↑ recall, and its
    /// child process lives and dies inside the surrounding shell.
    /// (Regular key events flow through `ghostty_surface_key` via
    /// `sendKeyEvent` instead; `ghostty_surface_text` is the text-input
    /// sibling used for non-key-event writes.)
    ///
    /// - Parameter claimEngagement: Legacy classification flag for
    ///   distinguishing user-originated writes from automation. The
    ///   zmx backend's display ownership gate decides whether the bytes
    ///   reach the PTY.
    func typeText(_ text: String, claimEngagement: Bool = true) {
        _ = writeText(text, claimEngagement: claimEngagement)
    }

    /// Programmatic input path with an acknowledgement for lifecycle callers
    /// that must not report success until the backend accepted the bytes.
    @discardableResult
    func writeText(_ text: String, claimEngagement: Bool = true) -> Bool {
        guard wakeBeforeInput() else { return false }
        guard let data = text.data(using: .utf8) else { return false }
        if let zmxBackend {
            if claimEngagement {
                surfaceFactory.noteUserInput?(surface)
            }
            do {
                return try zmxBackend.writeWithDeliveryResult(
                    data,
                    claimEngagement: claimEngagement
                )
            } catch {
                return false
            }
        }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            let ptr = base.assumingMemoryBound(to: CChar.self)
            surfaceFactory.text(surface, ptr, UInt(raw.count))
        }
        return true
    }

    /// Synthesize a Return keypress (press + release) via
    /// `ghostty_surface_key`, mirroring what `SurfaceNSView.keyDown`
    /// does for a real Enter key event but constructed without an
    /// `NSEvent`. Used by send-pane IPC to commit typed-in messages:
    /// `typeText` alone leaves a `\r` byte in the PTY that TUI receivers
    /// (Codex / Claude in raw mode) don't treat as a submit trigger.
    ///
    /// - Parameter claimEngagement: When `true` (default), the bytes
    ///   libghostty emits for the synthesized key are classified like a
    ///   human Return keypress. Automation paths such as split-with-command
    ///   and send-pane IPC pass `false`; display ownership still decides
    ///   whether zmx receives the bytes.
    @MainActor
    func pressReturn(claimEngagement: Bool = true) {
        guard wakeBeforeInput() else { return }
        if claimEngagement,
           zmxBackend?.deferUserInputUntilOwned(reclaim: true, { [weak self] owned in
               guard owned, let self, (self.view as? SurfaceNSView)?.isReadonly != true else { return }
               self.pressReturn()
           }) == true { return }
        guard let zmxBackend else {
            performPressReturn()
            return
        }
        // The blocks run synchronously and return before the scope
        // call does, so a strong self capture is safe — self outlives
        // the call site. TERM-11.8: a user-equivalent Return enters the
        // user-input scope so callback bytes are classified correctly.
        if claimEngagement {
            zmxBackend.withUserInput {
                self.performPressReturn()
            }
        } else {
            zmxBackend.withProgrammaticInput {
                self.performPressReturn()
            }
        }
    }

    private func performPressReturn() {
        var keyEvent = ghostty_input_key_s()
        keyEvent.mods = GHOSTTY_MODS_NONE
        keyEvent.consumed_mods = GHOSTTY_MODS_NONE
        keyEvent.keycode = 36  // kVK_Return
        keyEvent.unshifted_codepoint = 0x0D  // CR — control char, lets libghostty encode
        keyEvent.composing = false
        keyEvent.text = nil

        keyEvent.action = GHOSTTY_ACTION_PRESS
        let pressHandled = ghostty_surface_key(surface, keyEvent)

        keyEvent.action = GHOSTTY_ACTION_RELEASE
        let releaseHandled = ghostty_surface_key(surface, keyEvent)

        NSLog(
            "[Graftty] pressReturn fired: press=%@ release=%@",
            pressHandled ? "handled" : "unhandled",
            releaseHandled ? "handled" : "unhandled"
        )
    }

    func disconnectAttachment() {
        (view as? SurfaceNSView)?.isFocusTarget = false
        zmxBackend?.close()
    }

    func requestClose() {
        (view as? SurfaceNSView)?.isFocusTarget = false
        surfaceFactory.requestClose(surface)
    }
}

struct SurfaceNSViewGhosttySurfaceOperations {
    var setSize: (ghostty_surface_t, UInt32, UInt32) -> Void
    var size: (ghostty_surface_t) -> ghostty_surface_size_s
    var refresh: (ghostty_surface_t) -> Void
    var setContentScale: ((ghostty_surface_t, Double, Double) -> Void)? = nil
    var setDisplayID: ((ghostty_surface_t, UInt32) -> Void)? = nil
    var readScrollbar: (ghostty_surface_t) -> ghostty_action_scrollbar_s? = { _ in nil }
    var text: (ghostty_surface_t, String) -> Void = { surface, text in
        text.withCString { ghostty_surface_text(surface, $0, UInt(text.utf8.count)) }
    }
    var preedit: (ghostty_surface_t, String) -> Void = { surface, text in
        text.withCString { ghostty_surface_preedit(surface, $0, UInt(text.utf8.count)) }
    }
    var imeRect: (ghostty_surface_t) -> NSRect = { surface in
        var x = 0.0, y = 0.0, width = 0.0, height = 0.0
        ghostty_surface_ime_point(surface, &x, &y, &width, &height)
        return NSRect(x: x, y: y, width: width, height: height)
    }
    var interpretComposition: @MainActor (SurfaceNSView, NSEvent) -> Void = { view, event in
        view.interpretKeyEvents([event])
    }
    var key: (ghostty_surface_t, ghostty_input_key_s) -> Bool = { surface, event in
        GhosttyClipboardRead.withUserInput { ghostty_surface_key(surface, event) }
    }
    var mousePosition: (ghostty_surface_t, Double, Double, ghostty_input_mods_e) -> Void = { surface, x, y, mods in
        ghostty_surface_mouse_pos(surface, x, y, mods)
    }
    var mouseButton: (ghostty_surface_t, ghostty_input_mouse_state_e, ghostty_input_mouse_button_e, ghostty_input_mods_e) -> Void = { surface, state, button, mods in
        _ = ghostty_surface_mouse_button(surface, state, button, mods)
    }
    var bindingAction: (ghostty_surface_t, String) -> Bool = { surface, action in
        GhosttyClipboardRead.withUserInput {
            action.withCString { ghostty_surface_binding_action(surface, $0, UInt(action.utf8.count)) }
        }
    }
    var setFocus: (ghostty_surface_t, Bool) -> Void = { ghostty_surface_set_focus($0, $1) }

    static let live = SurfaceNSViewGhosttySurfaceOperations(
        setSize: { surface, width, height in
            ghostty_surface_set_size(surface, width, height)
        },
        size: { surface in
            ghostty_surface_size(surface)
        },
        refresh: { surface in
            ghostty_surface_refresh(surface)
        },
        setContentScale: { surface, x, y in
            ghostty_surface_set_content_scale(surface, x, y)
        },
        setDisplayID: { surface, displayID in
            ghostty_surface_set_display_id(surface, displayID)
        },
        readScrollbar: { surface in
            #if GRAFTTY_PAGED_HISTORY
            var scrollbar = ghostty_action_scrollbar_s()
            ghostty_surface_read_scrollbar(surface, &scrollbar)
            return scrollbar
            #else
            return nil
            #endif
        }
    )
}

/// `NSView` subclass used as the ghostty surface's host view.
///
/// Hardware keys retain Ghostty's terminal key handling. AppKit's text input
/// client receives native Dictation separately and keeps provisional text out
/// of the PTY until the input method commits it.
///
/// `SurfaceHandle` sets `surface` after `ghostty_surface_new` returns.
/// Mouse-down focuses the view so subsequent keystrokes route here.
final class SurfaceNSView: NSView {
    /// Weak-ish reference to the libghostty surface for input forwarding.
    /// Set by `SurfaceHandle` after construction; cleared when the handle
    /// is freed (the surface pointer is only valid while the handle owns it).
    var surface: ghostty_surface_t? {
        didSet {
            if surface == nil { agentCompletion.cancel(preserveLiteral: false); voiceInputInterrupted?(); showVoicePreview(""); cancelTextComposition() }
        }
    }
    /// Whether this is the terminal the app last focused. It takes the keyboard
    /// from another terminal when it mounts; any other terminal yields.
    var isFocusTarget = false
    let agentCompletion = AgentCompletionModel()
    var agentCompletionPresentation: MacAgentCompletionPresentation?
    var agentCompletionKeyCodes = Set<UInt16>()
    var agentCompletionShortcutKeyCode: UInt16?
    var voiceInputInterrupted: (() -> Void)?
    private var voicePreview: VoiceDictationPreview?

    func showVoicePreview(_ text: String) {
        guard !text.isEmpty else {
            voicePreview?.removeFromSuperview()
            voicePreview = nil
            return
        }
        let preview = voicePreview ?? VoiceDictationPreview(frame: .zero)
        if voicePreview == nil {
            voicePreview = preview
            addSubview(preview)
        }
        preview.update(text, in: bounds, cursorRect: voicePreviewCursorRect)
    }

    private var voicePreviewCursorRect: NSRect {
        guard let surface else { return .zero }
        var rect = surfaceOperations.imeRect(surface)
        rect.origin.y = bounds.height - rect.origin.y
        return rect
    }
    var markedText = NSAttributedString(string: "")
    var markedSelection = NSRange(location: 0, length: 0)
    var interpretingComposition = false
    var acceptsCompositionCallbacks = true
    private var compositionKeyCodes = Set<UInt16>()
    var surfaceOperations: SurfaceNSViewGhosttySurfaceOperations = .live
    var followerPixelSize: CGSize?
    var followerScrollHandler: ((NSEvent) -> Bool)?

    /// The terminal ID this view represents, and a weak reference to the
    /// terminal manager. Both are set by `SurfaceHandle` during init so
    /// the context menu and other UI paths can request actions (splits,
    /// close, etc.) that need model-layer cooperation.
    var terminalID: PaneSlotID? {
        didSet {
            // Pre-rendered for the resize-trace line: setFrameSize fires
            // continuously during window drags and String(describing:) /
            // uuidString allocate eagerly even with lazy log interpolation.
            terminalIDTraceLabel = terminalID.map { String(describing: $0.id) } ?? "?"
        }
    }
    private var terminalIDTraceLabel = "?"
    weak var terminalManager: TerminalManager?

    /// Mirror of libghostty's `toggle_readonly` state. Maintained from the
    /// context-menu action so the checkmark reflects the current mode.
    /// libghostty owns authoritative state; this is our UI shadow.
    var isReadonly: Bool = false {
        didSet {
            if isReadonly { agentCompletion.cancel(preserveLiteral: false); voiceInputInterrupted?(); showVoicePreview(""); cancelTextComposition() }
        }
    }

    /// Direct PTY-input path for host-managed backends. Ghostty's own
    /// host-managed AppKit frontend bypasses `ghostty_surface_key` for
    /// hardware control keys (Backspace, arrows, etc.) and writes their byte
    /// sequences directly to the session; zmx-backed native panes need the
    /// same path.
    var hostManagedInputWriter: ((Data) -> Void)?
    var terminalHostID: RemoteDeviceID?
    var remoteImagePaste: (() -> Bool)?
    private var imagePasteKeyCode: UInt16?

    /// Wraps real key-event dispatch so the zmx backend can flag the
    /// emitted bytes as engaging user input (TERM-11.8). Nil for
    /// non-zmx surfaces — the dispatch runs bare.
    var hostManagedUserInputScope: (((() -> Void)) -> Void)?
    var hostManagedReleaseInputScope: (((() -> Void)) -> Void)?
    private var hostManagedDirectInputKeyCodes = Set<UInt16>()

    /// Fired on every accepted (nonzero, surface-bound) frame change; the
    /// backend's one-shot makes it the TERM-11.1 layout-settled signal.
    var hostManagedLayoutNotifier: (() -> Void)?
    var windowVisibilityChanged: ((Bool) -> Void)?
    var visibleForInputNotifier: (() -> Void)?
    var userInteractionNotifier: (() -> Void)?
    /// Fired for text and keys the user sends to this terminal, and never for
    /// text the application sends, so an agent's terminal stays in place only
    /// for someone typing in it (AGENT-6.483).
    var userInputNotifier: (() -> Void)?
    var historyScrollChords: () -> [ShortcutChord] = { [] }
    var historyScrollNotifier: (() -> Void)?
    var takeDisplayControlNotifier: (() -> Bool)?
    var deferUserInputUntilOwned: ((Bool, @escaping @MainActor (Bool) -> Void) -> Bool)?
    /// Whether this pane's session can currently be reclaimed for the Mac —
    /// see `reclaimDisplayControlForUserInputIfNeeded` (OWN-2.2).
    var canTakeDisplayControlNotifier: (() -> Bool)?

    /// Cursor to display when the mouse is over this surface. libghostty
    /// drives this via `GHOSTTY_ACTION_MOUSE_SHAPE` (e.g., pointer when
    /// over a link, text beam over normal cells). Defaults to the text
    /// I-beam — standard for terminal-cell hit areas.
    var desiredCursor: NSCursor = .iBeam

    /// Counter matching our outstanding `NSCursor.hide()` calls; needed
    /// because `hide()`/`unhide()` are *counted*, and libghostty may fire
    /// repeated HIDDEN actions (e.g., while the user types). We only
    /// forward the first → hide, and on VISIBLE we unhide once.
    private var cursorHidden: Bool = false
    private var hasSynchronizedOnScreen = false

    override var acceptsFirstResponder: Bool { true }

    // The full-size content view extends beneath the transparent titlebar.
    // AppKit lets nonopaque views move the window by default, which steals
    // selection drags from the first terminal row near the titlebar edge.
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        registerForDraggedTypes([.fileURL, WorktreeReferenceDragView.marker]
            + WorktreeDragPasteboardWriter.pasteboardTypes + RemoteWorktreeDragPasteboardWriter.pasteboardTypes)
    }

    /// When this surface view joins a window (app launch, worktree switch,
    /// split created), grab keyboard focus so the user can start typing
    /// immediately — unless another terminal view already has focus, in
    /// which case we respect that. Without this, the window's first
    /// responder stays the content view / sidebar button and keystrokes
    /// never reach libghostty until the user clicks into the terminal.
    private var isWindowExposed: Bool {
        window?.isExposedForTerminalRendering == true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didMiniaturizeNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didDeminiaturizeNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeScreenNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(updateWindowVisibility(_:)),
                                                  name: NSWindow.didChangeOcclusionStateNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(updateWindowVisibility(_:)),
                                                  name: NSWindow.didMiniaturizeNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(updateWindowVisibility(_:)),
                                                  name: NSWindow.didDeminiaturizeNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(screenDidChange(_:)),
                                                  name: NSWindow.didChangeScreenNotification, object: window)
            // A screen can reconnect without changing the window's screen
            // identity or backing scale.
            NotificationCenter.default.addObserver(self, selector: #selector(screenDidChange(_:)),
                                                  name: NSApplication.didChangeScreenParametersNotification, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(windowLostTextInputFocus(_:)),
                                                  name: NSWindow.didResignKeyNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(windowGainedTextInputFocus(_:)),
                                                  name: NSWindow.didBecomeKeyNotification, object: window)
            if surface != nil {
                // Sync display ID and backing pixel size BEFORE exposing the
                // surface so DisplayLink binds to the new screen and the
                // first show-time grid resync uses the settled window size.
                synchronizeDisplayID()
                synchronizeSurfaceSize(frame.size)
            }
            windowVisibilityChanged?(isWindowExposed)
        } else {
            windowVisibilityChanged?(false)
            agentCompletion.cancel(preserveLiteral: true)
            cancelTextComposition()
        }
        guard let window, surface != nil else { return }
        markVisibleForLayout()
        if isFocusTarget || !(window.firstResponder is SurfaceNSView) {
            window.makeFirstResponder(self)
        }
    }

    @objc private func updateWindowVisibility(_ notification: Notification) {
        windowVisibilityChanged?(isWindowExposed)
    }

    private func synchronizeDisplayID() {
        guard let surface,
              let screenNumber = window?.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return
        }
        surfaceOperations.setDisplayID?(surface, screenNumber.uint32Value)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard window != nil else { return }
        synchronizeSurfaceSize(frame.size)
    }

    /// @spec TERM-4.5
    /// Resynchronizes now and again a runloop turn later: the window's new
    /// scale and AppKit's layout can settle only after the notification.
    @objc private func screenDidChange(_ notification: Notification) {
        guard window != nil else { return }
        synchronizeDisplayID()
        synchronizeSurfaceSize(frame.size)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window != nil else { return }
            self.synchronizeDisplayID()
            self.synchronizeSurfaceSize(self.frame.size)
        }
    }

    /// Maintain a single full-bounds tracking area so AppKit routes
    /// `cursorUpdate(_:)` and mouse-move events to us. Rebuilt on each
    /// layout change so it tracks the current frame.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        let options: NSTrackingArea.Options = [
            .activeInKeyWindow,
            .mouseEnteredAndExited,
            .mouseMoved,
            .inVisibleRect,
            .cursorUpdate,
        ]
        addTrackingArea(NSTrackingArea(rect: .zero, options: options, owner: self, userInfo: nil))
    }

    /// AppKit calls this whenever the cursor crosses the tracking area or
    /// needs refreshing. Using `set()` on the desired cursor is the
    /// idiomatic way to apply a per-view cursor without coordinating with
    /// `resetCursorRects`.
    override func cursorUpdate(with event: NSEvent) {
        desiredCursor.set()
    }

    /// Called by `TerminalManager` when libghostty requests a new cursor
    /// shape. Updates our stored cursor and — if the mouse is currently
    /// over this view — applies it immediately so the user doesn't have
    /// to jiggle to see the change.
    func applyCursor(_ cursor: NSCursor) {
        desiredCursor = cursor
        if let window, window.firstResponder is SurfaceNSView,
           let mouseLoc = window.mouseLocationOutsideOfEventStream as NSPoint?,
           bounds.contains(convert(mouseLoc, from: nil)) {
            cursor.set()
        }
    }

    /// Called by `TerminalManager` for `GHOSTTY_ACTION_MOUSE_VISIBILITY`.
    /// `NSCursor.hide()` / `unhide()` are counted, so we guard against
    /// mismatched pairs that would either leave the cursor permanently
    /// hidden or trigger an unhide-past-zero.
    func setCursorHidden(_ hidden: Bool) {
        if hidden, !cursorHidden {
            NSCursor.hide()
            cursorHidden = true
        } else if !hidden, cursorHidden {
            NSCursor.unhide()
            cursorHidden = false
        }
    }

    /// Forward frame changes to libghostty so the terminal's cell grid and
    /// render target track the view's on-screen size. Fires for both
    /// user-driven resizes (divider drag) and programmatic ones (SwiftUI
    /// rerendering after a split is added/removed).
    ///
    /// `convertToBacking(_:)` turns points → backing-store pixels, which is
    /// what `ghostty_surface_set_size` expects. Synchronize content scale
    /// first so libghostty computes its grid with the current window scale.
    override func setFrameSize(_ newSize: NSSize) {
        let compositionContext = hasMarkedText() ? inputContext : nil
        compositionContext?.textInputClientWillStartScrollingOrZooming()
        defer { compositionContext?.textInputClientDidEndScrollingOrZooming() }
        super.setFrameSize(newSize)
        agentCompletionPresentation?.layout()
        voicePreview?.fit(in: bounds, cursorRect: voicePreviewCursorRect)
        guard synchronizeSurfaceSize(newSize) else { return }
        markVisibleForLayout()
    }

    @discardableResult
    private func synchronizeSurfaceSize(_ size: NSSize) -> Bool {
        guard let surface else { return false }
        // A window between screens reports a temporary 1x scale. Preserve
        // an existing grid, but allow the first layout to start the backend
        // and followers to apply dimensions already supplied in pixels.
        let betweenScreens = window != nil && window?.screen == nil
        if betweenScreens && hasSynchronizedOnScreen && followerPixelSize == nil { return false }
        let pixels = followerPixelSize ?? convertToBacking(size)
        guard let proposed = SurfacePixelDimension.resizeProposal(
            width: pixels.width,
            height: pixels.height
        ) else {
            return false
        }
        if !betweenScreens {
            if window != nil { hasSynchronizedOnScreen = true }
            let scale = Double(window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
            surfaceOperations.setContentScale?(surface, scale, scale)
        }
        surfaceOperations.setSize(
            surface,
            proposed.width,
            proposed.height
        )
        let grid = surfaceOperations.size(surface)
        ResizeTrace.log.notice("syncSurfaceSize pane=\(self.terminalIDTraceLabel, privacy: .public) \(proposed.width)x\(proposed.height)px grid=\(grid.columns)x\(grid.rows)")
        surfaceOperations.refresh(surface)
        hostManagedLayoutNotifier?()
        return true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) not implemented")
    }

    override func mouseDown(with event: NSEvent) {
        agentCompletion.invalidateBoundary()
        userInteractionNotifier?()
        // Grab keyboard focus so subsequent keystrokes route to this view.
        // A click also repairs a pane whose display went stale (#101).
        markVisibleForLayout()
        window?.makeFirstResponder(self)
        guard let surface else { return }
        // Tell libghostty where the cursor is (so selection anchor is
        // correct) before the press event — same order as Ghostty upstream.
        sendMousePos(event, to: surface)
        surfaceOperations.mouseButton(
            surface,
            GHOSTTY_MOUSE_PRESS,
            GHOSTTY_MOUSE_LEFT,
            Self.ghosttyMods(from: event.modifierFlags)
        )
    }

    /// A frame or window change may be the pane's first visible layout, and
    /// a click or drop can repair a stale display, so these always reconcile
    /// the grid and repaint.
    private func markVisibleForLayout() {
        if let visibleForInputNotifier {
            visibleForInputNotifier()
            return
        }
        guard let terminalID else { return }
        terminalManager?.setVisible(true, for: terminalID)
    }

    /// PERF-1.30: this runs on every key press, so a pane that is already
    /// visible skips the grid reconcile and full repaint.
    private func markVisibleForInput() {
        if let visibleForInputNotifier {
            visibleForInputNotifier()
            return
        }
        guard let terminalID else { return }
        terminalManager?.markVisibleForInput(terminalID)
    }

    override func mouseUp(with event: NSEvent) {
        guard let surface else {
            super.mouseUp(with: event)
            return
        }
        sendMousePos(event, to: surface)
        surfaceOperations.mouseButton(
            surface,
            GHOSTTY_MOUSE_RELEASE,
            GHOSTTY_MOUSE_LEFT,
            Self.ghosttyMods(from: event.modifierFlags)
        )
    }

    override func mouseDragged(with event: NSEvent) {
        guard let surface else { return }
        sendMousePos(event, to: surface)
    }

    override func mouseMoved(with event: NSEvent) {
        guard let surface else { return }
        sendMousePos(event, to: surface)
    }

    /// Reset libghostty's cached cursor position on re-entry — mouseExited
    /// set it to the (-1,-1) out-of-viewport sentinel, and mouse-report /
    /// link logic needs an in-viewport position again (upstream parity).
    override func mouseEntered(with event: NSEvent) {
        guard let surface else { return }
        sendMousePos(event, to: surface)
    }

    /// Report an out-of-viewport position so libghostty clears link hover
    /// state (ported from Ghostty upstream). Without this, a modifier
    /// press (`flagsChanged`, KEY-1.4) refreshes hover at the stale last
    /// in-pane position while the pointer is actually elsewhere.
    override func mouseExited(with event: NSEvent) {
        guard let surface else { return }
        // Mid-drag we still receive mouseDragged outside the viewport, so
        // don't clear the position while a button is held (upstream parity).
        if NSEvent.pressedMouseButtons != 0 { return }
        ghostty_surface_mouse_pos(
            surface,
            -1,
            -1,
            Self.ghosttyMods(from: event.modifierFlags)
        )
    }

    override func otherMouseDown(with event: NSEvent) {
        userInteractionNotifier?()
        window?.makeFirstResponder(self)
        guard let surface else { return }
        GhosttyClipboardRead.withUserInput {
            _ = ghostty_surface_mouse_button(
                surface,
                GHOSTTY_MOUSE_PRESS,
                GHOSTTY_MOUSE_MIDDLE,
                Self.ghosttyMods(from: event.modifierFlags)
            )
        }
    }

    override func otherMouseUp(with event: NSEvent) {
        guard let surface else { return }
        _ = ghostty_surface_mouse_button(
            surface,
            GHOSTTY_MOUSE_RELEASE,
            GHOSTTY_MOUSE_MIDDLE,
            Self.ghosttyMods(from: event.modifierFlags)
        )
    }

    /// Forward the event's cursor position to libghostty.
    /// Converts AppKit's bottom-left-origin coords to ghostty's
    /// top-left-origin coords with `frame.height - pos.y`.
    private func sendMousePos(_ event: NSEvent, to surface: ghostty_surface_t) {
        let pos = convert(event.locationInWindow, from: nil)
        surfaceOperations.mousePosition(
            surface,
            pos.x,
            frame.height - pos.y,
            Self.ghosttyMods(from: event.modifierFlags)
        )
    }

    /// Forward trackpad/mouse-wheel scroll to libghostty so scrollback and
    /// mouse-reporting applications (less, vim, etc.) work. Ported from
    /// Ghostty's upstream `SurfaceView_AppKit.scrollWheel`.
    ///
    /// The mods parameter is a packed int (see ghostty.h):
    ///   bit 0      = precision scroll (trackpad / Magic Mouse)
    ///   bits 1..3  = momentum phase enum (NONE..MAY_BEGIN)
    ///
    /// For precision scrolling Ghostty doubles the delta: "subjective, it
    /// 'feels' better." Replicated here.
    override func scrollWheel(with event: NSEvent) {
        defer { historyScrollNotifier?() }
        let compositionContext = hasMarkedText() ? inputContext : nil
        compositionContext?.textInputClientWillStartScrollingOrZooming()
        defer { compositionContext?.textInputClientDidEndScrollingOrZooming() }
        if followerScrollHandler?(event) == true { return }
        guard let surface else {
            super.scrollWheel(with: event)
            return
        }

        var x = event.scrollingDeltaX
        var y = event.scrollingDeltaY
        let precision = event.hasPreciseScrollingDeltas
        if precision {
            x *= 2
            y *= 2
        }

        var mods: Int32 = 0
        if precision { mods |= 1 }
        let momentum = Self.momentumPhase(event.momentumPhase)
        mods |= (Int32(momentum.rawValue) & 0x7) << 1

        ghostty_surface_mouse_scroll(surface, x, y, mods)
    }

    private static func momentumPhase(_ phase: NSEvent.Phase) -> ghostty_input_mouse_momentum_e {
        // NSEvent.Phase is a bitmask. Match the first matching bit in the
        // order upstream Ghostty uses.
        if phase.contains(.began)       { return GHOSTTY_MOUSE_MOMENTUM_BEGAN }
        if phase.contains(.stationary)  { return GHOSTTY_MOUSE_MOMENTUM_STATIONARY }
        if phase.contains(.changed)     { return GHOSTTY_MOUSE_MOMENTUM_CHANGED }
        if phase.contains(.ended)       { return GHOSTTY_MOUSE_MOMENTUM_ENDED }
        if phase.contains(.cancelled)   { return GHOSTTY_MOUSE_MOMENTUM_CANCELLED }
        if phase.contains(.mayBegin)    { return GHOSTTY_MOUSE_MOMENTUM_MAY_BEGIN }
        return GHOSTTY_MOUSE_MOMENTUM_NONE
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              window?.firstResponder === self,
              surface != nil,
              event.modifierFlags.contains(.control),
              event.keyCode == 36 || event.keyCode == 76 else {
            return super.performKeyEquivalent(with: event)
        }
        // KEY-1.11: AppKit reserves Control+Return for context menus. Dispatch
        // it here before AppKit intercepts it, retaining the normal input path
        // for composition, display ownership, and Ghostty's key encoding.
        keyDown(with: event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        userInteractionNotifier?()
        if imagePasteKeyCode == event.keyCode {
            if event.isARepeat { return }
            imagePasteKeyCode = nil
        }
        if agentCompletionShortcutKeyCode == event.keyCode {
            if event.isARepeat { return }
            agentCompletionShortcutKeyCode = nil
        }
        if event.isARepeat {
            if agentCompletionKeyCodes.contains(event.keyCode),
               !agentCompletion.isActive || [36, 76, 48].contains(event.keyCode) { return }
            // A key that committed composition stays consumed until release,
            // even though the marked text has already disappeared.
            if !hasMarkedText(), compositionKeyCodes.contains(event.keyCode) { return }
        } else {
            // A prior release may have gone to another window after a focus
            // change. A new physical press begins a new key lifecycle.
            compositionKeyCodes.remove(event.keyCode)
            agentCompletionKeyCodes.remove(event.keyCode)
        }
        guard surface != nil else {
            super.keyDown(with: event)
            return
        }
        markVisibleForInput()
        if hasMarkedText() {
            compositionKeyCodes.insert(event.keyCode)
            interpretingComposition = true
            defer { interpretingComposition = false }
            surfaceOperations.interpretComposition(self, event)
            return
        }
        noteUserInput(for: event)
        if handleAgentCompletionKey(event) { return }
        if let remoteImagePaste, !isReadonly, !event.isARepeat, event.modifierFlags.contains(.control),
           GhosttyTriggerAdapter.chord(from: event) == ShortcutChord(key: "v", modifiers: .control),
           remoteImagePaste() {
            imagePasteKeyCode = event.keyCode
            return
        }
        if !isReadonly, !event.modifierFlags.contains(.command),
           deferUserInputUntilOwned?(!event.isARepeat, { [weak self] owned in
               guard owned, let self, self.surface != nil, !self.isReadonly else { return }
               self.dispatchTerminalKeyDown(event, deferred: true)
           }) == true { return }
        reclaimDisplayControlForUserInputIfNeeded(event)
        dispatchTerminalKeyDown(event)
    }

    /// A shortcut, or a chord that only scrolls the history, types nothing.
    private func noteUserInput(for event: NSEvent) {
        guard !isReadonly, !event.modifierFlags.contains(.command),
              GhosttyTriggerAdapter.chord(from: event).map(historyScrollChords().contains) != true else { return }
        userInputNotifier?()
    }

    private func dispatchTerminalKeyDown(_ event: NSEvent, deferred: Bool = false) {
        if !deferred, !isReadonly, let directInput = Self.hostManagedDirectInput(
            forKeyCode: event.keyCode,
            modifierFlags: event.modifierFlags
        ), let hostManagedInputWriter {
            if !event.isARepeat {
                hostManagedDirectInputKeyCodes.insert(event.keyCode)
            }
            hostManagedInputWriter(directInput)
            return
        }
        // Forward ALL keys to libghostty — including Cmd-modified ones —
        // so its default keybinds (Cmd+C → copy, Cmd+V → paste, Cmd+A →
        // select all, etc.) fire. App-level menu shortcuts (Cmd+D split,
        // Cmd+W close pane, Cmd+Shift+O add repo, …) don't reach this method:
        // AppKit's menu-keyEquivalent interception runs before keyDown
        // dispatch, so the menu fires first and libghostty never sees
        // them. If libghostty returns "not handled", bubble up the
        // responder chain so unhandled shortcuts still have a chance.
        // Once Ghostty sees this key, it needs the release even if a later
        // repeat switches back to direct input after a modifier changes.
        hostManagedDirectInputKeyCodes.remove(event.keyCode)
        let handled = sendKeyEvent(
            event,
            action: event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS
        )
        if !handled, !deferred {
            super.keyDown(with: event)
        }
    }

    /// @spec OWN-2.2
    /// Reclaim display ownership on a real (non-command) key press when the
    /// pane is a follower or its session is ownerless. This runs on the main
    /// thread inside the key event, BEFORE the key is dispatched, so the
    /// resulting bytes are written as the owner. It cannot be left to the
    /// emitted-bytes `claimEngagement` path: libghostty's host-managed
    /// backend emits key bytes on its IO thread after `ghostty_surface_key`
    /// returns (resize-trace shows the write callbacks on a non-main
    /// thread), so the TERM-11.8 user-input scope has already exited and
    /// those bytes always arrive classified as non-engaging.
    ///
    /// Key repeats are skipped: a repeat can never be the ownership-
    /// transition press (its initiating non-repeat keyDown already
    /// reclaimed), so gating on it keeps the per-event store snapshot off
    /// the highest-frequency key events.
    ///
    /// Command-modified chords (Cmd+C copy, Cmd+V paste, …) are excluded:
    /// like KEY-1.4's modifier-only transitions, an app-level shortcut must
    /// not steal display ownership from a remote owner. Paste reclaims at
    /// clipboard delivery instead — see
    /// `reclaimDisplayControlForPasteIfNeeded` (OWN-2.3).
    func reclaimDisplayControlForUserInputIfNeeded(_ event: NSEvent) {
        guard !isReadonly, !event.isARepeat,
              !event.modifierFlags.contains(.command),
              canTakeDisplayControlNotifier?() == true else { return }
        _ = takeDisplayControlNotifier?()
    }

    func suppressCompositionKeyRelease(_ keyCode: UInt16) {
        compositionKeyCodes.insert(keyCode)
    }

    override func keyUp(with event: NSEvent) {
        if imagePasteKeyCode == event.keyCode {
            imagePasteKeyCode = nil
            return
        }
        if agentCompletionShortcutKeyCode == event.keyCode {
            agentCompletionShortcutKeyCode = nil
            return
        }
        if agentCompletionKeyCodes.remove(event.keyCode) != nil { return }
        if compositionKeyCodes.remove(event.keyCode) != nil { return }
        guard surface != nil else {
            super.keyUp(with: event)
            return
        }
        if !isReadonly, !event.modifierFlags.contains(.command),
           deferUserInputUntilOwned?(false, { [weak self] owned in
               guard owned, let self, !self.isReadonly else { return }
               self.dispatchTerminalKeyUp(event)
           }) == true { return }
        dispatchTerminalKeyUp(event)
    }

    private func dispatchTerminalKeyUp(_ event: NSEvent) {
        if hostManagedDirectInputKeyCodes.remove(event.keyCode) != nil { return }
        _ = sendKeyEvent(event, action: GHOSTTY_ACTION_RELEASE)
    }

    /// KEY-1.4: forward modifier-only key transitions to libghostty.
    ///
    /// libghostty recomputes link hover state (`mouse.over_link`) only on
    /// mouse movement or a modifier change delivered via
    /// `ghostty_surface_key` — and its click handler opens a link only if
    /// `over_link` is already true. Without this override, pressing ⌘ over
    /// an already-hovered file path is invisible to libghostty (the click's
    /// own mouse-pos event is deduped by cell), so cmd+click silently does
    /// nothing unless the mouse crosses a cell boundary with ⌘ held.
    /// Ported from Ghostty upstream `SurfaceView_AppKit.flagsChanged`.
    override func flagsChanged(with event: NSEvent) {
        guard surface != nil,
              let action = Self.modifierKeyAction(
                  keyCode: event.keyCode,
                  modifierFlags: event.modifierFlags
              )
        else {
            super.flagsChanged(with: event)
            return
        }
        // claimEngagement: false — a bare modifier press is often the
        // prelude to an app-level shortcut (⌘W, ⌘Tab) and must not steal
        // zmx display ownership from a remote owner. Under kitty
        // report-all-keys the emitted modifier-report bytes still reach
        // owner panes; follower panes drop them until a real keystroke
        // or click claims engagement.
        _ = sendKeyEvent(event, action: action, claimEngagement: false)
    }

    /// Classify a `flagsChanged` event as a modifier press or release.
    /// Returns nil for non-modifier keycodes.
    ///
    /// A set modifier bit alone doesn't mean "press": releasing right-⌘
    /// while left-⌘ is still held keeps `.command` set. For right-side
    /// keycodes, the device-side bits in `modifierFlags.rawValue` (IOKit
    /// `NX_DEVICER*KEYMASK`) disambiguate which physical key changed;
    /// left-side keycodes default to press, matching Ghostty upstream
    /// (synthetic events from remapping/accessibility tools often lack
    /// device-side bits, and press is the safe default for them).
    static func modifierKeyAction(
        keyCode: UInt16,
        modifierFlags flags: NSEvent.ModifierFlags
    ) -> ghostty_input_action_e? {
        // Each modifier keycode's facts in one row: the flag reporting it
        // active, plus — for right-side keys — the device bit separating
        // "this side pressed" from "other side still held".
        let mod: NSEvent.ModifierFlags
        let rightSideMask: UInt?
        switch keyCode {
        case 0x39: (mod, rightSideMask) = (.capsLock, nil)
        case 0x38: (mod, rightSideMask) = (.shift, nil)
        case 0x3C: (mod, rightSideMask) = (.shift, UInt(NX_DEVICERSHIFTKEYMASK))
        case 0x3B: (mod, rightSideMask) = (.control, nil)
        case 0x3E: (mod, rightSideMask) = (.control, UInt(NX_DEVICERCTLKEYMASK))
        case 0x3A: (mod, rightSideMask) = (.option, nil)
        case 0x3D: (mod, rightSideMask) = (.option, UInt(NX_DEVICERALTKEYMASK))
        case 0x37: (mod, rightSideMask) = (.command, nil)
        case 0x36: (mod, rightSideMask) = (.command, UInt(NX_DEVICERCMDKEYMASK))
        default: return nil
        }

        guard flags.contains(mod) else { return GHOSTTY_ACTION_RELEASE }
        guard let rightSideMask else { return GHOSTTY_ACTION_PRESS }
        return flags.rawValue & rightSideMask != 0
            ? GHOSTTY_ACTION_PRESS
            : GHOSTTY_ACTION_RELEASE
    }

    /// Build a `ghostty_input_key_s` from an NSEvent and dispatch it.
    ///
    /// Text-field rules (ported from Ghostty's upstream macOS frontend —
    /// `NSEvent.ghosttyCharacters` + `SurfaceView_AppKit.keyAction`):
    ///
    /// - If `event.characters` is a single control byte (< 0x20), pass
    ///   `text = NULL`. libghostty's key encoder handles control-char
    ///   emission based on keycode+mods (e.g. Ctrl+Enter vs Enter).
    /// - If `event.characters` starts with a macOS function-key PUA char
    ///   (0xF700..=0xF8FF — arrow keys, F-keys, Home/End, etc.), pass
    ///   `text = NULL`. Those chars mean nothing to a PTY; libghostty
    ///   emits the right CSI sequence from the keycode.
    /// - Otherwise (regular typed characters), pass the UTF-8 bytes.
    ///
    /// `keycode` is the raw macOS virtual keycode. libghostty's Zig code
    /// maps it to its internal key representation; don't translate here.
    ///
    /// `consumed_mods` heuristic: control and command never contribute
    /// to text translation; everything else (shift, option, capsLock) did.
    ///
    /// `claimEngagement`: when false, the dispatch skips the zmx backend's
    /// user-input scope so any bytes libghostty emits cannot claim display
    /// ownership (KEY-1.4 modifier-only transitions). Real keystrokes keep
    /// the default `true` (TERM-11.8 classification).
    @discardableResult
    private func sendKeyEvent(
        _ event: NSEvent,
        action: ghostty_input_action_e,
        claimEngagement: Bool = true
    ) -> Bool {
        guard let surface else { return false }

        let flags = event.modifierFlags
        let mods = Self.ghosttyMods(from: flags)
        let consumedMods = Self.ghosttyMods(
            from: flags.subtracting([.control, .command])
        )

        // Compute unshifted_codepoint — first scalar of the characters
        // with NO modifiers applied. Ghostty uses byApplyingModifiers: []
        // rather than charactersIgnoringModifiers because the latter
        // changes behavior under ctrl and we don't want that.
        var unshiftedCodepoint: UInt32 = 0
        if event.type == .keyDown || event.type == .keyUp {
            if let chars = event.characters(byApplyingModifiers: []),
               let first = chars.unicodeScalars.first {
                unshiftedCodepoint = first.value
            }
        }

        var keyEvent = ghostty_input_key_s()
        keyEvent.action = action
        keyEvent.mods = mods
        keyEvent.consumed_mods = consumedMods
        keyEvent.keycode = UInt32(event.keyCode)
        keyEvent.unshifted_codepoint = unshiftedCodepoint
        keyEvent.composing = false

        // TERM-11.8: dispatch inside the backend's user-input scope so
        // bytes emitted during the dispatch are classified as real user
        // input. NOTE: with the real libghostty the emission is queued to
        // its IO thread and usually lands after this scope exits (the
        // resize-trace shows write callbacks on a non-main thread), so the
        // scope is a best-effort legacy annotation — it must not carry
        // ownership decisions. Ownership reclaim happens at the key event
        // itself (OWN-2.2) and at paste delivery (OWN-2.3).
        var handled = false
        let textForPTY = Self.ghosttyTextField(for: event)
        let dispatch: () -> Void
        if let text = textForPTY, !text.isEmpty {
            dispatch = {
                text.withCString { cstr in
                    keyEvent.text = cstr
                    handled = self.surfaceOperations.key(surface, keyEvent)
                }
            }
        } else {
            keyEvent.text = nil
            dispatch = { handled = self.surfaceOperations.key(surface, keyEvent) }
        }
        if claimEngagement, action == GHOSTTY_ACTION_RELEASE, let hostManagedReleaseInputScope {
            hostManagedReleaseInputScope(dispatch)
        } else if claimEngagement, let hostManagedUserInputScope {
            hostManagedUserInputScope(dispatch)
        } else {
            dispatch()
        }
        if action != GHOSTTY_ACTION_RELEASE, handled,
           let chord = GhosttyTriggerAdapter.chord(from: event), historyScrollChords().contains(chord) {
            // The native IO thread may update the viewport after this returns.
            // Arm demand now; its later scrollbar callback rechecks near-top.
            historyScrollNotifier?()
        }
        return handled
    }

    /// Compute the `text` field for `ghostty_input_key_s` following
    /// Ghostty's upstream `ghosttyCharacters` rules — returns nil for
    /// events that should be encoded from keycode alone (control chars,
    /// arrow/function PUA range).
    static func ghosttyTextField(for event: NSEvent) -> String? {
        // `NSEvent.characters` throws an ObjC exception for non-key events
        // (e.g. the flagsChanged events KEY-1.4 routes through here);
        // modifier transitions carry no text anyway.
        guard event.type == .keyDown || event.type == .keyUp else { return nil }
        guard let chars = event.characters, !chars.isEmpty else { return nil }
        if chars.count == 1, let scalar = chars.unicodeScalars.first {
            let v = scalar.value
            // Control characters: let libghostty encode.
            if v < 0x20 { return nil }
            // macOS private-use range for function keys (arrows, F1-F12,
            // Home/End/PageUp/PageDown, etc.). These chars mean nothing
            // to a shell; libghostty emits the right CSI sequence.
            if v >= 0xF700 && v <= 0xF8FF { return nil }
        }
        return chars
    }

    static func hostManagedDirectInput(
        forKeyCode keyCode: UInt16,
        modifierFlags flags: NSEvent.ModifierFlags
    ) -> Data? {
        // These fixed sequences encode unmodified keys only. Let libghostty
        // preserve modifiers and apply terminal keybindings for modified keys.
        guard flags.intersection([.command, .control, .option, .shift]).isEmpty else {
            return nil
        }
        switch keyCode {
        case 0x33: return Data([0x7F])
        case 0x75: return Data("\u{1B}[3~".utf8)
        case 0x73: return Data("\u{1B}[H".utf8)
        case 0x77: return Data("\u{1B}[F".utf8)
        case 0x74: return Data("\u{1B}[5~".utf8)
        case 0x79: return Data("\u{1B}[6~".utf8)
        case 0x7B: return Data("\u{1B}[D".utf8)
        case 0x7C: return Data("\u{1B}[C".utf8)
        case 0x7D: return Data("\u{1B}[B".utf8)
        case 0x7E: return Data("\u{1B}[A".utf8)
        default: return nil
        }
    }

    /// Translate an NSEvent modifier mask into libghostty's mod bitfield.
    static func ghosttyMods(from flags: NSEvent.ModifierFlags) -> ghostty_input_mods_e {
        var raw: UInt32 = 0
        if flags.contains(.shift)   { raw |= GHOSTTY_MODS_SHIFT.rawValue }
        if flags.contains(.control) { raw |= GHOSTTY_MODS_CTRL.rawValue }
        if flags.contains(.option)  { raw |= GHOSTTY_MODS_ALT.rawValue }
        if flags.contains(.command) { raw |= GHOSTTY_MODS_SUPER.rawValue }
        if flags.contains(.capsLock) { raw |= GHOSTTY_MODS_CAPS.rawValue }
        return ghostty_input_mods_e(raw)
    }

    override func becomeFirstResponder() -> Bool {
        acceptsCompositionCallbacks = true
        if let surface { surfaceOperations.setFocus(surface, true) }
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        agentCompletion.cancel(preserveLiteral: true)
        voiceInputInterrupted?()
        showVoicePreview("")
        acceptsCompositionCallbacks = false
        cancelTextComposition()
        if let surface { surfaceOperations.setFocus(surface, false) }
        return super.resignFirstResponder()
    }

    override func doCommand(by selector: Selector) {
        if interpretingComposition || hasMarkedText() {
            if selector == #selector(cancelOperation(_:)) { cancelTextComposition() }
            // Return and editing keys consumed during composition must not
            // become shell commands. AppKit delivers committed text separately.
            return
        }
        super.doCommand(by: selector)
    }

    @objc private func windowLostTextInputFocus(_ notification: Notification) {
        agentCompletion.cancel(preserveLiteral: true)
        voiceInputInterrupted?()
        showVoicePreview("")
        acceptsCompositionCallbacks = false
        cancelTextComposition()
    }

    @objc private func windowGainedTextInputFocus(_ notification: Notification) {
        acceptsCompositionCallbacks = window?.firstResponder === self
    }

    // MARK: - File and worktree drops

    /// `.urlReadingFileURLsOnly` filters Safari/web link drags out so we
    /// never type `https://…` into the shell on a tab drop.
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if let source = sender.draggingSource as? WorktreeReferenceDragView {
            guard !isReadonly, surface != nil, !hasMarkedText(), source.draggedReference != nil else { return [] }
            return .copy
        }
        return !isReadonly && !fileURLs(from: sender).isEmpty ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard !isReadonly else { return false }
        if let source = sender.draggingSource as? WorktreeReferenceDragView {
            guard let reference = source.draggedReference else { return false }
            return insertWorktreeDrop(reference)
        }
        let urls = fileURLs(from: sender)
        guard !urls.isEmpty,
              let terminalID,
              let handle = terminalManager?.handle(for: terminalID)
        else { return false }
        agentCompletion.invalidateBoundary()
        markVisibleForLayout()
        userInputNotifier?()
        handle.typeText(FileDropFormatter.format(paths: urls.map(\.path)))
        return true
    }

    private func fileURLs(from sender: NSDraggingInfo) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true
        ]
        return sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: options
        ) as? [URL] ?? []
    }
}

extension NSWindow {
    var isExposedForTerminalRendering: Bool {
        isVisible && !isMiniaturized && occlusionState.contains(.visible)
    }
}
