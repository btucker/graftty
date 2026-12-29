import Foundation
import GhosttyKit
import GrafttyKit
import GrafttyProtocol
import os

protocol HostManagedZmxSession: AnyObject {
    func setRendererVisible(_ visible: Bool)
    func waitForStartup() async -> Bool
    func bindAttachmentFailure(_ handler: @escaping (TerminalFailure) -> Void)
    func bindAttachmentGrid(_ prepareGrid: @escaping (DisplayGrid?) -> Void)
    func bindSourceGrid(_ handler: @escaping (DisplayGrid?) -> Void)
    func start() throws
    func write(_ data: Data) throws
    func resize(cols: UInt16, rows: UInt16) throws
    func resize(windowSize: PtyProcess.WindowSize) throws
    func close()
}

extension HostManagedZmxSession {
    func setRendererVisible(_ visible: Bool) {}
    func waitForStartup() async -> Bool { true }
    func bindAttachmentFailure(_ handler: @escaping (TerminalFailure) -> Void) {}
    func bindAttachmentGrid(_ prepareGrid: @escaping (DisplayGrid?) -> Void) {}
    func bindSourceGrid(_ handler: @escaping (DisplayGrid?) -> Void) {}
    func resize(windowSize: PtyProcess.WindowSize) throws {
        try resize(cols: windowSize.cols, rows: windowSize.rows)
    }
}

extension NativePtySession: HostManagedZmxSession {}

/// Render-desync diagnostic trail (TERM-11.x): every PTY-resize decision
/// the host-managed backend makes, with the inputs that drove it.
/// `log stream --predicate 'subsystem == "com.graftty.app" AND
/// category == "resize-trace"'`.
enum ResizeTrace {
    static let log = Logger(subsystem: "com.graftty.app", category: "resize-trace")
}

struct HostManagedZmxOwnership {
    let clientID: DisplayClientID
    let kind: DisplayClientKind

    private let snapshotImpl: (DisplayGrid) -> DisplayOwnershipSnapshot
    private let attachImpl: (Bool, DisplayGrid) -> DisplayOwnershipSnapshot
    private let claimImpl: (DisplayGrid) -> SessionDisplayOwnershipClaimResult
    private let claimIfOwnerlessOrCurrentImpl: (DisplayGrid) -> SessionDisplayOwnershipClaimResult
    private let ownerResizeImpl: (UInt64, DisplayGrid) -> SessionDisplayOwnershipResizeResult
    private let releaseImpl: (DisplayGrid) -> DisplayOwnershipSnapshot
    private let restoreFailedClaimImpl: (UInt64, DisplayOwnershipSnapshot, DisplayGrid) -> DisplayOwnershipSnapshot
    private let detachImpl: (DisplayGrid) -> DisplayOwnershipSnapshot

    init(
        clientID: DisplayClientID,
        kind: DisplayClientKind = .mac,
        snapshot: @escaping (DisplayGrid) -> DisplayOwnershipSnapshot,
        attach: @escaping (Bool, DisplayGrid) -> DisplayOwnershipSnapshot,
        claim: @escaping (DisplayGrid) -> SessionDisplayOwnershipClaimResult,
        claimIfOwnerlessOrCurrent: @escaping (DisplayGrid) -> SessionDisplayOwnershipClaimResult,
        ownerResize: @escaping (UInt64, DisplayGrid) -> SessionDisplayOwnershipResizeResult,
        release: @escaping (DisplayGrid) -> DisplayOwnershipSnapshot,
        restoreFailedClaim: @escaping (UInt64, DisplayOwnershipSnapshot, DisplayGrid) -> DisplayOwnershipSnapshot,
        detach: @escaping (DisplayGrid) -> DisplayOwnershipSnapshot
    ) {
        self.clientID = clientID
        self.kind = kind
        self.snapshotImpl = snapshot
        self.attachImpl = attach
        self.claimImpl = claim
        self.claimIfOwnerlessOrCurrentImpl = claimIfOwnerlessOrCurrent
        self.ownerResizeImpl = ownerResize
        self.releaseImpl = release
        self.restoreFailedClaimImpl = restoreFailedClaim
        self.detachImpl = detach
    }

    init(
        store: SessionDisplayOwnershipStore,
        sessionName: String,
        clientID: DisplayClientID,
        kind: DisplayClientKind = .mac
    ) {
        self.init(
            clientID: clientID,
            kind: kind,
            snapshot: { fallbackGrid in
                store.snapshot(sessionName: sessionName, fallbackGrid: fallbackGrid)
            },
            attach: { visible, grid in
                store.attachClient(
                    sessionName: sessionName,
                    clientID: clientID,
                    kind: kind,
                    role: .interactive,
                    visible: visible,
                    grid: grid
                )
            },
            claim: { grid in
                store.claimOwner(
                    sessionName: sessionName,
                    clientID: clientID,
                    kind: kind,
                    grid: grid
                )
            },
            claimIfOwnerlessOrCurrent: { grid in
                store.claimOwnerIfOwnerlessOrCurrent(
                    sessionName: sessionName,
                    clientID: clientID,
                    kind: kind,
                    grid: grid
                )
            },
            ownerResize: { epoch, grid in
                store.ownerResize(
                    sessionName: sessionName,
                    clientID: clientID,
                    epoch: epoch,
                    grid: grid
                )
            },
            release: { fallbackGrid in
                store.releaseOwner(
                    sessionName: sessionName,
                    clientID: clientID,
                    fallbackGrid: fallbackGrid
                )
            },
            restoreFailedClaim: { failedEpoch, previousSnapshot, fallbackGrid in
                store.restoreOwnerAfterFailedClaim(
                    sessionName: sessionName,
                    failedClientID: clientID,
                    failedKind: kind,
                    failedEpoch: failedEpoch,
                    previousOwnerClientID: previousSnapshot.ownerClientID,
                    previousOwnerKind: previousSnapshot.ownerKind,
                    previousGrid: previousSnapshot.grid,
                    previousOwnerIdentity: previousSnapshot.ownerIdentity,
                    previousRevision: previousSnapshot.revision,
                    fallbackGrid: fallbackGrid
                )
            },
            detach: { fallbackGrid in
                store.detachClient(
                    sessionName: sessionName,
                    clientID: clientID,
                    fallbackGrid: fallbackGrid
                )
            }
        )
    }

    func snapshot(fallbackGrid: DisplayGrid) -> DisplayOwnershipSnapshot {
        snapshotImpl(fallbackGrid)
    }

    func attach(visible: Bool, grid: DisplayGrid) -> DisplayOwnershipSnapshot {
        attachImpl(visible, grid)
    }

    func claim(grid: DisplayGrid) -> SessionDisplayOwnershipClaimResult {
        claimImpl(grid)
    }

    func claimIfOwnerlessOrCurrent(grid: DisplayGrid) -> SessionDisplayOwnershipClaimResult {
        claimIfOwnerlessOrCurrentImpl(grid)
    }

    func ownerResize(epoch: UInt64, grid: DisplayGrid) -> SessionDisplayOwnershipResizeResult {
        ownerResizeImpl(epoch, grid)
    }

    func release(fallbackGrid: DisplayGrid) -> DisplayOwnershipSnapshot {
        releaseImpl(fallbackGrid)
    }

    func restoreFailedClaim(
        failedEpoch: UInt64,
        previousSnapshot: DisplayOwnershipSnapshot,
        fallbackGrid: DisplayGrid
    ) -> DisplayOwnershipSnapshot {
        restoreFailedClaimImpl(failedEpoch, previousSnapshot, fallbackGrid)
    }

    func detach(fallbackGrid: DisplayGrid) -> DisplayOwnershipSnapshot {
        detachImpl(fallbackGrid)
    }
}

final class HostManagedZmxBackend {
    private static var trace: Logger { ResizeTrace.log }

    typealias SessionFactory = (
        _ surface: ghostty_surface_t,
        _ spawnConfiguration: ZmxSpawnConfiguration,
        _ initialSize: PtyProcess.WindowSize?
    ) -> HostManagedZmxSession

    enum Error: Swift.Error {
        case alreadyStarted
        case closed
        case notStarted
    }

    private enum Lifecycle {
        case idle
        case starting
        case running
        case closed
    }

    private typealias PendingResize = PtyProcess.WindowSize

    private struct AuthorizedResize {
        let resize: PendingResize
        let epoch: UInt64
    }

    /// Schedules `fire` after `delay` seconds and returns a cancel
    /// closure. Seam for TERM-11.9's trailing-edge resize coalescing —
    /// production uses GCD (`defaultResizeCoalescingScheduler`); tests
    /// inject a manual recorder for deterministic window expiry.
    typealias ResizeCoalescingScheduler = (
        _ delay: TimeInterval,
        _ fire: @escaping () -> Void
    ) -> (() -> Void)

    static let defaultResizeCoalescingScheduler: ResizeCoalescingScheduler = { delay, fire in
        let item = DispatchWorkItem(block: fire)
        DispatchQueue.global(qos: .userInteractive)
            .asyncAfter(deadline: .now() + delay, execute: item)
        return { item.cancel() }
    }

    /// TERM-11.9 quiet window. A divider drag emits viewport callbacks
    /// every frame (~8ms); 75ms collapses a drag into ≲13 SIGWINCHes/s
    /// through zmx instead of ~120, while a lone resize still lands
    /// instantly on the leading edge.
    private static let resizeCoalesceDelay: TimeInterval = 0.075

    static let receiveBufferCallback: ghostty_surface_receive_buffer_cb = { userdata, ptr, len in
        guard let userdata, let ptr, len > 0 else { return }
        guard let backend = HostManagedZmxBackend.backend(from: userdata) else { return }

        let data = Data(bytes: ptr, count: len)
        // Host-managed input that arrives before the PTY session is running is
        // intentionally dropped. SurfaceHandle sends explicit extraInitialInput
        // with write(_:) after start succeeds.
        //
        // The user/programmatic scope flag is preserved for callers that
        // still annotate libghostty-emitted bytes, but display ownership
        // alone decides whether PTY-bound bytes are forwarded.
        try? backend.write(data, claimEngagement: backend.emittedBytesClaimEngagement)
    }

    static let receiveResizeCallback: ghostty_surface_receive_resize_cb = { userdata, cols, rows, widthPx, heightPx in
        guard let userdata else { return }
        guard let backend = HostManagedZmxBackend.backend(from: userdata) else { return }

        backend.receiveResize(
            PtyProcess.WindowSize(
                cols: cols,
                rows: rows,
                xpixel: UInt16(clamping: widthPx),
                ypixel: UInt16(clamping: heightPx)
            )
        )
    }

    private let spawnConfiguration: ZmxSpawnConfiguration
    private let initialSize: PtyProcess.WindowSize?
    private let scheduleCoalescedResize: ResizeCoalescingScheduler
    private let sessionFactory: SessionFactory
    private let lock = NSLock()
    // Serializes PTY resize transactions. Acquire before the state lock and
    // release before calling into Ghostty or refreshing the surface.
    private let resizeLock = NSLock()
    private var attachmentFailure: (TerminalFailure) -> Void = { _ in }

    private var lifecycle: Lifecycle = .idle
    private var rendererVisible = true
    func setRendererVisible(_ visible: Bool) {
        lock.withLock {
            let changed = rendererVisible != visible
            rendererVisible = visible
            session?.setRendererVisible(visible)
            if changed, attachedToOwnership, let ownership {
                ownershipSnapshot = ownership.attach(visible: visible, grid: fallbackDisplayGridLocked())
            }
        }
    }

    private var session: HostManagedZmxSession?
    private var pendingResize: PendingResize?

    /// TERM-11.12: writes arriving before the session starts (e.g.
    /// `pane add --command` typing before the pane's first layout under
    /// TERM-11.10's deferred attach). Delivered in order by `start()`,
    /// after any queued resize, and only when this attachment is allowed
    /// to write by the display ownership gate.
    private var pendingWrites: [(data: Data, claimEngagement: Bool)] = []
    private var lastWithheldResize: PendingResize?
    private var latestReportedResize: PendingResize?
    /// The cells libghostty last reported, even while the backend ignores
    /// the report. A live grid that differs has a report still to come.
    private var latestReportedCells: (cols: UInt16, rows: UInt16)?
    private var resizeReportGeneration: UInt64 = 0
    private var userdataPointer: UnsafeMutableRawPointer!

    /// TERM-11.9 coalescing state. `coalesceCancel != nil` means the
    /// quiet window is open: forwarded resizes opened it, and any resize
    /// arriving while it's open parks in `pendingCoalescedResize`
    /// (latest wins) until the window expires. `lastForwardedResize`
    /// suppresses redundant trailing SIGWINCHes.
    ///
    /// Dual-purpose, and the second role matters for TERM-11.15: it is
    /// advanced ONLY after a confirmed-successful `resize`, and CLEARED
    /// (set to nil) on a swallowed `resize` failure. A nil therefore means
    /// "the PTY's adopted size is unknown / not what we last attempted" —
    /// it is the failure sentinel that keeps the coalescer's `pending ==
    /// lastForwardedResize` dedup from suppressing a re-forward of a size
    /// the PTY never actually adopted.
    private var coalesceGeneration: UInt64 = 0
    private var coalesceCancel: (() -> Void)?
    private var pendingCoalescedResize: PendingResize?
    private var lastForwardedResize: PendingResize?
    private var latestPixelSize: (xpixel: UInt16, ypixel: UInt16)

    /// Reentrant counter tracking active `withProgrammaticInput` scopes.
    /// While > 0, `receiveBufferCallback` treats the inbound bytes as
    /// automation and passes `claimEngagement: false` to `write`. The
    /// flag no longer grants resize/input authority; ownership does.
    private var programmaticInputDepth: Int = 0

    /// Reentrant counter tracking active `withUserInputScope` bodies.
    /// TERM-11.8 compatibility scope for real key dispatches. Bytes
    /// emitted inside this scope are still tagged as user-originated for
    /// legacy call sites, but they do not claim resize/input authority.
    private var userInputDepth: Int = 0

    /// Task 4 ownership gate. When nil, this backend behaves like a
    /// standalone host-managed surface and forwards local writes/resizes.
    private let ownership: HostManagedZmxOwnership?
    private var ownershipSnapshot: DisplayOwnershipSnapshot?
    private var attachedToOwnership = false

    /// The surface-sync closures are bound by SurfaceHandle after
    /// ghostty_surface_new succeeds, before start(surface:).
    private var currentWindowSize: () -> PendingResize? = { nil }
    /// Grid-only compatibility seam retained for focused backend tests.
    /// Production SurfaceHandle binds `currentWindowSize`, keeping cell
    /// and pixel dimensions in one atomic libghostty snapshot.
    private var currentGridSize: () -> (cols: UInt16, rows: UInt16)? = { nil }
    private var requestRefresh: () -> Void = {}
    private var attachmentGrid: DisplayGrid?
    private var prepareAttachmentGrid: (DisplayGrid?) -> Void = { _ in }
    private var sourceGridHandler: (DisplayGrid?) -> Void = { _ in }

    func bindAttachmentGrid(_ prepareGrid: @escaping (DisplayGrid?) -> Void) {
        lock.withLock { prepareAttachmentGrid = prepareGrid }
    }

    func bindSourceGrid(_ handler: @escaping (DisplayGrid?) -> Void) {
        lock.withLock { sourceGridHandler = handler }
    }

    /// Flips true (once) when the owning NSView first receives a nonzero
    /// frame. Pre-settle viewport callbacks are never forwarded; they are
    /// libghostty pre-layout noise (the original PR #201 bug; TERM-11.7).
    private var layoutSettled = false

    init(
        spawnConfiguration: ZmxSpawnConfiguration,
        initialSize: PtyProcess.WindowSize? = nil,
        hasRemoteClient: @escaping () -> Bool = { false },
        ownership: HostManagedZmxOwnership? = nil,
        scheduleCoalescedResize: @escaping ResizeCoalescingScheduler = HostManagedZmxBackend.defaultResizeCoalescingScheduler,
        sessionFactory: @escaping SessionFactory = { surface, configuration, initialSize in
            MacPagedZmxSession(surface: surface, configuration: configuration, initialSize: initialSize)
        }
    ) {
        self.spawnConfiguration = spawnConfiguration
        self.initialSize = initialSize
        self.latestPixelSize = (
            xpixel: initialSize?.xpixel ?? 0,
            ypixel: initialSize?.ypixel ?? 0
        )
        _ = hasRemoteClient
        self.ownership = ownership
        self.scheduleCoalescedResize = scheduleCoalescedResize
        self.sessionFactory = sessionFactory

        let userdata = HostManagedZmxBackendUserdata(backend: self)
        self.userdataPointer = Unmanaged.passRetained(userdata).toOpaque()
    }

    deinit {
        close()
        if let userdataPointer {
            fputs(
                "HostManagedZmxBackend receive userdata was not released after ghostty_surface_free\n",
                stderr
            )
            Unmanaged<HostManagedZmxBackendUserdata>
                .fromOpaque(userdataPointer)
                .release()
        }
    }

    func configure(_ config: inout ghostty_surface_config_s) {
        config.backend = GHOSTTY_SURFACE_IO_BACKEND_HOST_MANAGED
        config.receive_userdata = userdataPointer
        config.receive_buffer = Self.receiveBufferCallback
        config.receive_resize = Self.receiveResizeCallback
    }

    func start(surface: ghostty_surface_t) throws {
        try start(surface: surface, initialWindowSize: nil)
    }

    func start(surface: ghostty_surface_t, initialWindowSize: PtyProcess.WindowSize?) throws {
        lock.lock()
        switch lifecycle {
        case .idle:
            lastWithheldResize = nil
            lifecycle = .starting
            lock.unlock()
        case .starting, .running:
            lock.unlock()
            throw Error.alreadyStarted
        case .closed:
            lock.unlock()
            throw Error.closed
        }

        // TERM-11.10: spawn at the live window size when the surface-sync
        // provider is bound (it is, before any deferred start) — the
        // construction-time initialSize is the eviction-cache fallback
        // and can be stale relative to the settled layout.
        let spawnSize = initialWindowSize ?? sampleLiveWindowSize().size ?? initialSize
        attachToOwnershipIfNeeded(
            grid: spawnSize.flatMap { Self.displayGrid(from: $0) } ?? .daemonFallback
        )
        let newSession = sessionFactory(surface, spawnConfiguration, spawnSize)
        newSession.bindAttachmentFailure { [weak self] message in
            guard let self else { return }
            let handler = self.lock.withLock { self.attachmentFailure }
            handler(message)
        }
        newSession.bindSourceGrid { [weak self] grid in
            guard let self else { return }
            let handler = self.lock.withLock { self.sourceGridHandler }
            handler(grid)
        }
        newSession.bindAttachmentGrid { [weak self] grid in
            guard let self else { return }
            let prepare = self.lock.withLock {
                self.attachmentGrid = grid
                return self.prepareAttachmentGrid
            }
            prepare(grid)
        }

        lock.lock()
        if case .closed = lifecycle {
            lock.unlock()
            newSession.close()
            throw Error.closed
        }
        // Teardown can now close the native session even during start or
        // startup writes. Normal input and resize callbacks still queue.
        session = newSession
        newSession.setRendererVisible(rendererVisible)
        lock.unlock()

        do {
            try newSession.start()
        } catch {
            close()
            throw error
        }

        while true {
            lock.lock()
            switch lifecycle {
            case .closed:
                lock.unlock()
                throw Error.closed
            case .starting:
                if let resize = pendingResize {
                    pendingResize = nil
                    lock.unlock()
                    resizeLock.withLock {
                        guard let authorized = lock.withLock({ authorizeOwnerResizeLocked(resize) }) else { return }
                        _ = applyResize(authorized, to: newSession)
                    }
                    continue
                }
                // TERM-11.12: drain queued pre-start writes (after any
                // queued resize, before flipping `.running` so a racing
                // direct write can't jump ahead of the queue).
                if !pendingWrites.isEmpty {
                    let queued = pendingWrites
                    pendingWrites = []
                    lock.unlock()
                    for entry in queued {
                        guard lock.withLock({ lifecycle == .starting }) else { break }
                        let canWrite = writeAllowed(programmatic: !entry.claimEngagement) || (entry.claimEngagement
                            && takeControl(whileStarting: true, fallbackSize: spawnSize)
                            && writeAllowed())
                        if canWrite { try? newSession.write(entry.data) }
                    }
                    continue
                }
                lifecycle = .running
                lock.unlock()
                return
            case .idle, .running:
                lock.unlock()
                newSession.close()
                throw Error.alreadyStarted
            }
        }
    }

    func waitForStartup() async -> Bool {
        guard let current = lock.withLock({ lifecycle == .running ? session : nil }) else { return false }
        return await current.waitForStartup()
    }

    /// Forward bytes to the zmx PTY.
    ///
    /// - Parameter claimEngagement: Legacy annotation from the previous
    ///   silent-gate model. It is retained so existing call sites can keep
    ///   distinguishing programmatic bytes from real key dispatches, but
    ///   display ownership is now the only write authority.
    func write(_ data: Data, claimEngagement: Bool = true) throws {
        _ = try writeWithDeliveryResult(data, claimEngagement: claimEngagement)
    }

    /// Forward bytes and report whether they were accepted for delivery.
    /// A follower-side ownership rejection is deliberately non-throwing for
    /// interactive input, but lifecycle callers need to distinguish it from
    /// a successful write before reporting that a prompt was delivered.
    func writeWithDeliveryResult(
        _ data: Data,
        claimEngagement: Bool = true
    ) throws -> Bool {
        guard !data.isEmpty else { return true }

        // TERM-11.12: queue instead of throwing while the session hasn't
        // started — under the deferred attach (TERM-11.10), `pane add
        // --command` types before the pane's first layout, and dropping
        // those bytes loses the command. `start()` drains the queue.
        lock.lock()
        switch lifecycle {
        case .closed:
            lock.unlock()
            throw Error.closed
        case .idle, .starting:
            pendingWrites.append((data, claimEngagement))
            lock.unlock()
            Self.trace.notice("write \(self.spawnConfiguration.sessionName, privacy: .public) \(data.count) bytes QUEUED (pre-start)")
            return true
        case .running:
            lock.unlock()
        }

        // One snapshot on the steady-state owner path; re-check only after an
        // actual takeControl() flips ownership. `writeAllowed()` takes a store
        // snapshot under lock, so calling it twice unconditionally would double
        // that cost on every byte chunk libghostty emits.
        var allowed = writeAllowed(programmatic: !claimEngagement)
        if !allowed, claimEngagement {
            _ = takeControl()
            allowed = writeAllowed()
        }
        guard allowed else {
            Self.trace.notice("write \(self.spawnConfiguration.sessionName, privacy: .public) \(data.count) bytes BLOCKED (follower)")
            return false
        }
        let currentSession = try activeSession()
        try currentSession.write(data)
        return true
    }

    /// Runs `body` with the programmatic-input flag raised. Any bytes that
    /// libghostty emits through `receiveBufferCallback` during `body` are
    /// treated as automation (synthesized keys, programmatic clipboard
    /// pastes, etc.). Ownership still decides whether those bytes reach
    /// the PTY. Reentrant via a depth counter.
    ///
    /// Named `…Scope` (not `withProgrammaticInput`) so the protocol
    /// witness in `SurfaceHandle.swift` can forward to it without
    /// colliding with its own name.
    func withProgrammaticInputScope<T>(_ body: () throws -> T) rethrows -> T {
        try withDepthScope(\.programmaticInputDepth, body)
    }

    /// Shared lock/increment/decrement shape for the two reentrant input
    /// scopes (`withProgrammaticInputScope` / `withUserInputScope`).
    private func withDepthScope<T>(
        _ depth: ReferenceWritableKeyPath<HostManagedZmxBackend, Int>,
        _ body: () throws -> T
    ) rethrows -> T {
        lock.lock()
        self[keyPath: depth] += 1
        lock.unlock()
        defer {
            lock.lock()
            self[keyPath: depth] -= 1
            lock.unlock()
        }
        return try body()
    }

    func bindAttachmentFailure(_ handler: @escaping (TerminalFailure) -> Void) {
        lock.withLock { attachmentFailure = handler }
    }

    /// Surface queries and refreshes can run on any caller's thread.
    /// Both execute outside the backend locks.
    func bindSurfaceSync(
        currentWindowSize: @escaping () -> PtyProcess.WindowSize?,
        requestRefresh: @escaping () -> Void
    ) {
        lock.lock()
        self.currentWindowSize = currentWindowSize
        self.currentGridSize = { nil }
        self.requestRefresh = requestRefresh
        lock.unlock()
    }

    /// Grid-only compatibility seam for backend-focused tests. Production
    /// callers must bind the full window-size overload above so a live cell
    /// grid is never paired with stale pixel dimensions.
    func bindSurfaceSync(
        currentGridSize: @escaping () -> (cols: UInt16, rows: UInt16)?,
        requestRefresh: @escaping () -> Void
    ) {
        lock.lock()
        self.currentWindowSize = { nil }
        self.currentGridSize = currentGridSize
        self.requestRefresh = requestRefresh
        lock.unlock()
    }

    /// TERM-11.1 / TERM-11.6: the owning NSView received its first
    /// nonzero frame. One-shot: owners sync the PTY to the current grid
    /// through the ownership store; followers only settle local
    /// presentation. Pre-settle callbacks remain withheld because
    /// libghostty can report placeholder grids before AppKit has laid out.
    func markLayoutSettled() {
        let settledNow = lock.withLock {
            guard !layoutSettled else { return false }
            layoutSettled = true
            return true
        }
        // The view already requests a refresh on the same layout event.
        if settledNow { _ = flushSizeToPty(reason: "layoutSettled") }
    }

    /// TERM-11.4: the last remote client detached from this session. A
    /// previous native sizing gate used this as a resize authority signal.
    /// Ownership is now explicit, so remote attachment accounting must not
    /// resize the PTY or claim display authority.
    func remoteClientsDidDetach() {
        Self.trace.notice("remoteClientsDidDetach \(self.spawnConfiguration.sessionName, privacy: .public) NO-SYNC ownership-gated")
    }

    @discardableResult
    func takeControl() -> Bool {
        takeControl(whileStarting: false, fallbackSize: nil)
    }

    private func takeControl(whileStarting: Bool, fallbackSize: PendingResize?) -> Bool {
        guard let ownership else { return false }
        let live = sampleLiveWindowSize()
        let refresh = resizeLock.withLock { () -> (() -> Void)? in
            lock.lock()
            guard lifecycle == .running || (whileStarting && lifecycle == .starting),
                  attachedToOwnership, let currentSession = session,
                  let target = currentSampleLocked(live) ?? lastWithheldResize ?? fallbackSize,
                  let grid = Self.displayGrid(from: target) else {
                lock.unlock()
                return nil
            }
            let previous = ownership.snapshot(fallbackGrid: grid)
            let claim = ownership.claim(grid: previous.grid)
            ownershipSnapshot = claim.snapshot
            guard claim.accepted else {
                lock.unlock()
                return nil
            }
            cancelCoalesceWindowLocked()
            let refresh = requestRefresh
            lock.unlock()

            let result = applyResize(AuthorizedResize(resize: target, epoch: claim.snapshot.epoch), to: currentSession)
            if result == .failed {
                lock.withLock {
                    ownershipSnapshot = ownership.restoreFailedClaim(
                        failedEpoch: claim.snapshot.epoch, previousSnapshot: previous, fallbackGrid: previous.grid
                    )
                }
            }
            return result == .applied ? refresh : nil
        }
        refresh?()
        return refresh != nil
    }

    /// Keep an existing zmx resize leader at the new owner's grid, even
    /// before that owner writes a byte to take over the attach PTY.
    func synchronizeFollowerGrid() {
        guard let ownership else { return }
        resizeLock.withLock {
            let follower = lock.withLock { () -> (HostManagedZmxSession, DisplayOwnershipSnapshot)? in
                guard case .running = lifecycle, let session else { return nil }
                let snapshot = ownership.snapshot(fallbackGrid: fallbackDisplayGridLocked())
                guard !snapshot.isOwnerless, snapshot.ownerClientID != ownership.clientID else { return nil }
                cancelCoalesceWindowLocked()
                return (session, snapshot)
            }
            guard let (session, snapshot) = follower else { return }
            repairSession(session, to: snapshot)
            // Repair again if a different owner won during the ioctl.
            let latest = ownership.snapshot(fallbackGrid: snapshot.grid)
            if latest.revision != snapshot.revision { repairSession(session, to: latest) }
        }
    }

    /// A show event reasserts the full live window size, including pixels.
    /// The PTY may still have an older grid even when the viewport did not move.
    func resyncVisibleGrid() {
        guard lock.withLock({ if case .running = lifecycle { return true }; return false }) else { return }
        let refresh = flushSizeToPty(reason: "showResync")
        refresh?()
    }

    /// Single-lock snapshot of whether bytes arriving via
    /// `receiveBufferCallback` were emitted during a real user key
    /// dispatch. This is a compatibility annotation; it does not decide
    /// ownership.
    fileprivate var emittedBytesClaimEngagement: Bool {
        lock.lock()
        defer { lock.unlock() }
        return userInputDepth > 0 && programmaticInputDepth == 0
    }

    /// Runs `body` with the user-input flag raised. The view wraps real
    /// key-event dispatch (`ghostty_surface_key` from `keyDown` / `keyUp`)
    /// in this scope. Ownership still decides whether resulting bytes
    /// reach the PTY. TERM-11.8. Reentrant via a depth counter.
    func withUserInputScope<T>(_ body: () throws -> T) rethrows -> T {
        try withDepthScope(\.userInputDepth, body)
    }

    func close() {
        lock.lock()
        if case .closed = lifecycle {
            lock.unlock()
            return
        }
        lifecycle = .closed
        let currentSession = session
        session = nil
        pendingResize = nil
        pendingWrites = []
        cancelCoalesceWindowLocked()
        let shouldDetach = attachedToOwnership
        attachedToOwnership = false
        let detachFallback = fallbackDisplayGridLocked()
        lock.unlock()

        if shouldDetach, let ownership {
            _ = ownership.detach(fallbackGrid: detachFallback)
        }
        currentSession?.close()
    }

    /// Releases the retained callback userdata after the owning surface has
    /// been freed. `receive_userdata` must not be used by libghostty after this
    /// point; callbacks are only valid until the caller completes
    /// `ghostty_surface_free`.
    func releaseReceiveUserdataAfterSurfaceFree() {
        lock.lock()
        guard let pointer = userdataPointer else {
            lock.unlock()
            return
        }
        userdataPointer = nil
        lock.unlock()

        Unmanaged<HostManagedZmxBackendUserdata>
            .fromOpaque(pointer)
            .release()
    }

    var userdataForTesting: UnsafeMutableRawPointer? {
        lock.lock()
        defer { lock.unlock() }
        return userdataPointer
    }

    private func receiveResize(_ reported: PendingResize) {
        // TERM-11.20: when cells match, use the same pixel convention as
        // layout and show. The callback reports the bare cell-grid area.
        let windowQuery = lock.withLock {
            latestReportedCells = (reported.cols, reported.rows)
            return lifecycle != .closed && attachmentGrid == nil ? currentWindowSize : nil
        }
        guard let windowQuery else { return }
        let live = windowQuery()
        let resize = live.flatMap { $0.cols == reported.cols && $0.rows == reported.rows ? $0 : nil } ?? reported

        resizeLock.withLock {
            let work = lock.withLock { () -> (HostManagedZmxSession, AuthorizedResize)? in
                guard lifecycle != .closed, attachmentGrid == nil else { return nil }
                resizeReportGeneration &+= 1
                latestReportedResize = resize
                latestPixelSize = (xpixel: resize.xpixel, ypixel: resize.ypixel)
                guard layoutSettled else {
                    lastWithheldResize = resize
                    return nil
                }
                guard let authorized = authorizeOwnerResizeLocked(resize) else { return nil }
                lastWithheldResize = nil
                guard lifecycle == .running, let session else {
                    pendingResize = resize
                    return nil
                }
                if coalesceCancel != nil {
                    pendingCoalescedResize = resize
                    return nil
                }
                openCoalesceWindowLocked()
                return (session, authorized)
            }
            if let (session, resize) = work { _ = applyResize(resize, to: session) }
        }
    }

    // The scheduler only enqueues the fire. A canceled fire may already be
    // running, so validate its generation before consuming the next window.
    private func openCoalesceWindowLocked() {
        coalesceGeneration &+= 1
        let generation = coalesceGeneration
        coalesceCancel = scheduleCoalescedResize(Self.resizeCoalesceDelay) { [weak self] in
            self?.coalesceWindowExpired(generation: generation)
        }
    }

    private func cancelCoalesceWindowLocked() {
        coalesceGeneration &+= 1
        coalesceCancel?()
        coalesceCancel = nil
        pendingCoalescedResize = nil
    }

    private func coalesceWindowExpired(generation: UInt64) {
        resizeLock.withLock {
            let work = lock.withLock { () -> (HostManagedZmxSession, AuthorizedResize)? in
                guard generation == coalesceGeneration else { return nil }
                coalesceCancel = nil
                let pending = pendingCoalescedResize
                pendingCoalescedResize = nil
                guard let session, let pending, pending != lastForwardedResize,
                      let authorized = authorizeOwnerResizeLocked(pending) else { return nil }
                openCoalesceWindowLocked()
                return (session, authorized)
            }
            if let (session, resize) = work { _ = applyResize(resize, to: session) }
        }
    }

    private struct WindowSizeSample {
        let size: PendingResize?
        let reportGeneration: UInt64
    }

    private func sampleLiveWindowSize() -> WindowSizeSample {
        let queries = lock.withLock {
            lifecycle == .closed ? nil : (currentWindowSize, currentGridSize, latestPixelSize, resizeReportGeneration)
        }
        guard let (window, grid, pixels, generation) = queries else {
            return WindowSizeSample(size: nil, reportGeneration: 0)
        }
        let size = window() ?? grid().map {
            PendingResize(cols: $0.cols, rows: $0.rows, xpixel: pixels.xpixel, ypixel: pixels.ypixel)
        }
        return WindowSizeSample(size: size, reportGeneration: generation)
    }

    private func currentSampleLocked(_ sample: WindowSizeSample) -> PendingResize? {
        // A native callback may have completed while the live query was away
        // from the state lock. Its later resize must win.
        sample.reportGeneration == resizeReportGeneration ? sample.size : latestReportedResize
    }

    private func flushSizeToPty(reason: StaticString) -> (() -> Void)? {
        let live = sampleLiveWindowSize()
        return resizeLock.withLock {
            let work = lock.withLock { () -> (HostManagedZmxSession, AuthorizedResize?, () -> Void)? in
                let target = currentSampleLocked(live) ?? lastWithheldResize
                lastWithheldResize = nil
                guard let target, let authorized = authorizeOwnerResizeLocked(target) else {
                    Self.trace.notice("flush(\(reason, privacy: .public)) \(self.spawnConfiguration.sessionName, privacy: .public) NO AUTHORIZED TARGET")
                    return nil
                }
                guard lifecycle == .running, let session else {
                    pendingResize = target
                    return nil
                }
                cancelCoalesceWindowLocked()
                // TERM-11.29: libghostty changes its grid up to 25 ms after
                // the size is set, and erases the prompt then. It reports the
                // change under the lock that parsing takes, so a resize sent
                // from that report is redrawn after the erase, never before.
                if layoutSettled, let cells = latestReportedCells, cells != (target.cols, target.rows) {
                    return (session, nil, requestRefresh)
                }
                return (session, authorized, requestRefresh)
            }
            guard let (session, resize, refresh) = work else { return nil }
            guard let resize else { return refresh }
            return applyResize(resize, to: session) == .rejected ? nil : refresh
        }
    }

    private enum ResizeResult {
        case applied
        case failed
        case rejected
    }

    /// All native PTY resize paths share this transaction. The resize lock
    /// remains held while the state lock is released for the session call.
    private func applyResize(_ resize: AuthorizedResize, to session: HostManagedZmxSession) -> ResizeResult {
        guard (try? session.resize(windowSize: resize.resize)) != nil else {
            lock.withLock { lastForwardedResize = nil }
            return .failed
        }
        let result = lock.withLock { () -> (accepted: Bool, snapshot: DisplayOwnershipSnapshot?) in
            guard lifecycle != .closed else { return (false, nil) }
            let result = commitOwnerResizeLocked(resize)
            lastForwardedResize = result.accepted ? resize.resize : nil
            return result
        }
        if result.accepted { return .applied }
        if let snapshot = result.snapshot { repairSession(session, to: snapshot) }
        return .rejected
    }

    private func activeSession() throws -> HostManagedZmxSession {
        lock.lock()
        defer { lock.unlock() }

        if case .closed = lifecycle {
            throw Error.closed
        }
        guard case .running = lifecycle, let session else {
            throw Error.notStarted
        }
        return session
    }

    private func attachToOwnershipIfNeeded(grid: DisplayGrid) {
        guard let ownership else { return }
        lock.lock()
        if case .closed = lifecycle {
            lock.unlock()
            return
        }
        guard !attachedToOwnership else {
            lock.unlock()
            return
        }
        attachedToOwnership = true
        ownershipSnapshot = ownership.attach(visible: rendererVisible, grid: grid)
        if rendererVisible {
            ownershipSnapshot = ownership.claimIfOwnerlessOrCurrent(grid: grid).snapshot
        }
        lock.unlock()
    }

    private func writeAllowed(programmatic: Bool = false) -> Bool {
        guard let ownership else { return true }
        // One store snapshot, not two: derive the write gate from the same
        // snapshot we cache. This runs on every PTY byte chunk libghostty
        // emits, so taking a second snapshot just to recompute ownership was
        // pure waste (an extra lock acquisition + allocation) on the hottest
        // input path.
        let snapshot = ownership.snapshot(fallbackGrid: .daemonFallback)
        let allowed = snapshot.ownerClientID == ownership.clientID
            && snapshot.ownerKind == ownership.kind
        lock.lock()
        ownershipSnapshot = snapshot
        // A CLI-created shell can receive launch input before its first
        // display opens. This grants neither grid authority nor a takeover.
        let backgroundLaunch = programmatic && !rendererVisible && snapshot.isOwnerless && snapshot.epoch == 0
        lock.unlock()
        return allowed || backgroundLaunch
    }

    private func authorizeOwnerResizeLocked(_ resize: PendingResize) -> AuthorizedResize? {
        guard lifecycle != .closed, attachmentGrid == nil else { return nil }
        guard let ownership else { return AuthorizedResize(resize: resize, epoch: 0) }
        guard Self.displayGrid(from: resize) != nil else { return nil }
        let fallback = fallbackDisplayGridLocked()
        let snapshot = ownership.snapshot(fallbackGrid: fallback)
        ownershipSnapshot = snapshot
        guard snapshot.ownerClientID == ownership.clientID,
              snapshot.ownerKind == ownership.kind else {
            return nil
        }
        return AuthorizedResize(resize: resize, epoch: snapshot.epoch)
    }

    private func commitOwnerResizeLocked(
        _ authorized: AuthorizedResize
    ) -> (accepted: Bool, snapshot: DisplayOwnershipSnapshot?) {
        guard let ownership else { return (true, nil) }
        guard let grid = Self.displayGrid(from: authorized.resize) else { return (false, ownershipSnapshot) }
        let result = ownership.ownerResize(epoch: authorized.epoch, grid: grid)
        ownershipSnapshot = result.snapshot
        return (result.accepted, result.snapshot)
    }

    private func repairSession(_ session: HostManagedZmxSession, to snapshot: DisplayOwnershipSnapshot) {
        // Ownership snapshots currently carry only the authoritative grid.
        // Do not attach this follower's local pixel dimensions to another
        // client's repair; zero preserves the grid-only semantics used by
        // web/iOS owners until ownership itself becomes pixel-aware.
        try? session.resize(windowSize: Self.gridOnlyWindowSize(snapshot.grid))
    }

    private static func gridOnlyWindowSize(_ grid: DisplayGrid) -> PendingResize {
        PendingResize(cols: grid.cols, rows: grid.rows)
    }

    private func fallbackDisplayGridLocked() -> DisplayGrid {
        if let lastWithheldResize,
           let grid = Self.displayGrid(from: lastWithheldResize) {
            return grid
        }
        if let pendingResize,
           let grid = Self.displayGrid(from: pendingResize) {
            return grid
        }
        return ownershipSnapshot?.grid ?? initialSize.flatMap(Self.displayGrid(from:)) ?? .daemonFallback
    }

    private static func displayGrid(from resize: PendingResize) -> DisplayGrid? {
        try? DisplayGrid(cols: resize.cols, rows: resize.rows)
    }

    private static func backend(from userdata: UnsafeMutableRawPointer) -> HostManagedZmxBackend? {
        Unmanaged<HostManagedZmxBackendUserdata>
            .fromOpaque(userdata)
            .takeUnretainedValue()
            .backend
    }
}

private final class HostManagedZmxBackendUserdata {
    weak var backend: HostManagedZmxBackend?

    init(backend: HostManagedZmxBackend) {
        self.backend = backend
    }
}
