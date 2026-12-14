import Foundation
import os
import GhosttyKit
import GrafttyKit
import GrafttyProtocol

/// Tries screen-first attachment to an existing daemon. A new shell or an old
/// daemon still uses the normal PTY spawn, before any snapshot is installed.
final class MacPagedZmxSession: HostManagedZmxSession, @unchecked Sendable {
    private typealias Command = PagedCommandPump.Command
    private let lock = NSLock()
    private let surface: MacPagedSurface
    private let configuration: ZmxSpawnConfiguration
    private var activeStartupReceipt: URL?
    private let initialSize: PtyProcess.WindowSize?
    private let commands: AsyncStream<Command>
    private let commandSink: AsyncStream<Command>.Continuation
    /// What carries the terminal's bytes.
    private enum Transport {
        /// `run()` has not attached yet.
        case none
        /// Screen-first attachment. Resizes wait until the checkpoint is `restored`.
        case paged(PagedZmxAttachEngine, restored: Bool)
        /// The plain PTY attach used for a new shell or an old daemon.
        case legacy(NativePtySession)
    }
    private enum Lifecycle {
        case created
        case running(Task<Void, Never>, Transport)
        /// A failure was reported and input is refused. The task and
        /// transport stay until `close()` releases them.
        case failed(Task<Void, Never>, Transport)
        case closed
    }
    /// Whether the launch command was accepted, for `waitForStartup()`.
    private enum Startup {
        case notStarted
        case pending(deadline: ContinuousClock.Instant)
        case finished(Bool)
    }
    // Protected by lock.
    private var lifecycle = Lifecycle.created
    private var startup = Startup.notStarted
    private var startedAt = ProcessInfo.processInfo.systemUptime
    private let startupTimeout: Duration
    private var attachmentFailure: (TerminalFailure) -> Void = { _ in }
    private var rendererVisible = true
    @MainActor private weak var pagedAttachment: MacPagedAttachment?

    func setRendererVisible(_ visible: Bool) {
        lock.withLock { rendererVisible = visible }
        Task { @MainActor [weak self] in self?.pagedAttachment?.schedulePrefetch() }
    }

    private var prepareGrid: (DisplayGrid?) -> Void = { _ in }
    private var sourceGridHandler: (DisplayGrid?) -> Void = { _ in }

    init(surface: ghostty_surface_t, configuration: ZmxSpawnConfiguration, initialSize: PtyProcess.WindowSize?, startupTimeout: Duration? = nil) {
        self.surface = MacPagedSurface(surface)
        self.configuration = configuration
        self.activeStartupReceipt = configuration.startupReceipt
        self.initialSize = initialSize
        self.startupTimeout = startupTimeout ?? .seconds(configuration.startupReceipt == nil ? 20 : 300)
        let pair = AsyncStream<Command>.makeStream(bufferingPolicy: .bufferingOldest(1024))
        commands = pair.stream
        commandSink = pair.continuation
        if let initialSize { commandSink.yield(.resize(initialSize)) }
    }

    private func makeLegacySession(env: [String: String], initialSize: PtyProcess.WindowSize?) -> NativePtySession {
        NativePtySession(argv: configuration.argv, env: env,
            workingDirectory: configuration.workingDirectory, initialSize: initialSize,
            writeToSurface: { [weak self] in self?.surface.write($0) },
            processExited: { [weak self] _, status in
                // close() drains this callback before releasing the surface.
                // Query the daemon separately so it cannot delay pane teardown.
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    self?.legacyAttachmentExited(status: status)
                }
            },
            spawnFailed: { [weak self] in self?.reportFailure("Could not attach to the terminal: \($0)") })
    }

    func bindAttachmentFailure(_ handler: @escaping (TerminalFailure) -> Void) {
        lock.withLock { attachmentFailure = handler }
    }

    func bindSourceGrid(_ handler: @escaping (DisplayGrid?) -> Void) {
        lock.withLock { sourceGridHandler = handler }
    }

    func bindAttachmentGrid(_ prepareGrid: @escaping (DisplayGrid?) -> Void) {
        lock.withLock { self.prepareGrid = prepareGrid }
    }

    func start() throws {
        try lock.withLock {
            switch lifecycle {
            case .created: break
            case .closed: throw NativePtySession.Error.closed
            case .running, .failed: throw NativePtySession.Error.alreadyStarted
            }
            startedAt = ProcessInfo.processInfo.systemUptime
            startup = .pending(deadline: ContinuousClock.now + startupTimeout)
            lifecycle = .running(Task { @MainActor [weak self] in await self?.run() }, .none)
        }
    }

    func waitForStartup() async -> Bool {
        while !Task.isCancelled {
            switch lock.withLock({ startup }) {
            case .finished(let result):
                return result
            case .notStarted:
                return false
            case .pending(let deadline):
                guard ContinuousClock.now < deadline else {
                    reportFailure("Terminal startup timed out. Reconnect to resume the session.", onlyDuringStartup: true)
                    return lock.withLock { if case .finished(let result) = startup { result } else { false } }
                }
            }
            do { try await Task.sleep(for: .milliseconds(20)) }
            catch { return false }
        }
        return false
    }

    private func completeStartup(_ result: Bool) {
        lock.withLock { completeStartupLocked(result) }
    }

    private func completeStartupLocked(_ result: Bool) {
        if case .finished = startup { return }
        startup = .finished(result)
    }

    private var isClosed: Bool {
        lock.withLock { if case .closed = lifecycle { true } else { false } }
    }

    /// Started, and neither failed nor closed.
    private var isRunning: Bool {
        lock.withLock { if case .running = lifecycle { true } else { false } }
    }

    /// Records the transport so `close()` can release it. Returns false,
    /// leaving it unrecorded, once the session is closed, or failed when
    /// `evenIfFailed` is false.
    private func adopt(_ transport: Transport, evenIfFailed: Bool) -> Bool {
        lock.withLock {
            switch lifecycle {
            case .running(let task, _):
                lifecycle = .running(task, transport)
                return true
            case .failed(let task, _) where evenIfFailed:
                lifecycle = .failed(task, transport)
                return true
            case .created, .failed, .closed:
                return false
            }
        }
    }

    /// The checkpoint is installed, so queued resizes may go out. Returns
    /// false once the session is closed.
    private func markRestored() -> Bool {
        lock.withLock {
            switch lifecycle {
            case .running(let task, .paged(let engine, _)): lifecycle = .running(task, .paged(engine, restored: true))
            case .failed(let task, .paged(let engine, _)): lifecycle = .failed(task, .paged(engine, restored: true))
            case .closed: return false
            case .created, .running, .failed: break
            }
            return true
        }
    }

    private var isRestored: Bool {
        lock.withLock {
            switch lifecycle {
            case .running(_, .paged(_, let restored)), .failed(_, .paged(_, let restored)): restored
            default: false
            }
        }
    }

    @MainActor
    private func run() async {
        defer { commandSink.finish() }
        guard !isClosed else { return }
        guard MacPagedTerminalRenderer.isSupported else {
            await runLegacy()
            return
        }
        let config = configuration
        let stream = PagedZmxAttachEngine(config: .init(
            zmxExecutable: URL(fileURLWithPath: config.argv[0]),
            zmxDir: URL(fileURLWithPath: config.env["ZMX_DIR"] ?? ""),
            sessionName: config.sessionName, workingDirectory: config.workingDirectory
        ), reportShellSignal: true)
        guard adopt(.paged(stream, restored: false), evenIfFailed: true) else { return }
        do { try await stream.start() }
        catch {
            guard !Task.isCancelled, !isClosed else { return }
            // Negotiation failed before any bytes reached the renderer.
            await stream.close()
            _ = adopt(.none, evenIfFailed: true)
            await runLegacy()
            return
        }
        guard !Task.isCancelled else { await stream.close(); return }

        let prepare: (DisplayGrid?) -> Void = { [weak self] grid in
            guard let self else { return }
            let handler = self.isClosed ? nil : self.lock.withLock { self.prepareGrid }
            handler?(grid)
        }
        let renderer = MacPagedTerminalRenderer(surface: surface, prepareGrid: prepare)
        let sourceGrid: (DisplayGrid?) -> Void = { [weak self] grid in
            guard let self else { return }
            let handler = self.isClosed ? nil : self.lock.withLock { self.sourceGridHandler }
            handler?(grid)
        }
        let attachment = MacPagedAttachment(renderer: renderer, shouldPrefetch: { [weak self] in
            guard let self else { return false }
            return self.lock.withLock { self.rendererVisible }
        }, sourceGrid: sourceGrid, finishGrid: { [weak self] in
            guard let self else { return }
            prepare(nil)
            // Completion is durable even when startup input fills the queue.
            // The marker only wakes an otherwise idle sender.
            if self.markRestored() { self.commandSink.yield(.restored) }
        }) { request in
            switch request {
            case .history(let page): try await stream.requestHistory(page)
            case .checkpoint: try await stream.requestCheckpoint()
            }
        }
        pagedAttachment = attachment
        defer { attachment.close() }
        var events = stream.events.makeAsyncIterator()
        do {
            guard let first = await events.next(), case .checkpoint = first else {
                throw MacPagedTerminalRenderer.Error.invalidSnapshot
            }
            try await attachment.handle(first)
        } catch {
            attachment.close()
            await stream.close()
            guard !Task.isCancelled, !isClosed else { return }
            sourceGrid(nil)
            prepare(nil)
            do { try await renderer.releaseSourceGrid() }
            catch { reportFailure("Terminal restoration failed: \(error)"); return }
            _ = adopt(.none, evenIfFailed: true)
            await runLegacy()
            return
        }
        // Paging attaches only to an existing daemon. Its checkpoint proves
        // attachment; that shell cannot consume this renderer's new receipt.
        let startupCheck: Task<Void, Never>?
        if configuration.runsInitialCommand {
            startupCheck = Task { @MainActor [weak self] in
                guard let self else { return }
                if await self.acceptExistingStartupCommand() { self.completeStartup(true) }
                else { await stream.close() }
            }
        } else {
            completeStartup(true)
            startupCheck = nil
        }
        defer { startupCheck?.cancel() }
        // PERF-1.31: the pump runs off the main actor, so typed input reaches
        // the socket even while SwiftUI holds the main thread.
        let sender = PagedCommandPump.start(
            commands: commands,
            isRestored: { [weak self] in self?.isRestored ?? false },
            send: { try await stream.send($0) },
            resize: { try stream.resize(windowSize: $0) },
            failed: { [weak self] error in
                self?.reportFailure("Terminal connection failed: \(error)")
                await stream.close()
            }
        )
        defer { sender.cancel() }
        // PERF-1.33: output is parsed without a main-actor turn per chunk;
        // only checkpoints, grids and pages hop to main.
        let outcome = await PagedEventPump.run(events,
            writeOutput: { [surface] in try await surface.writeAndWait($0) },
            handle: { try await attachment.handle($0) })
        switch outcome {
        case .ended(let status):
            await reportExit(status: status)
        case .failed(let error):
            // Never mix a legacy replay into an installed checkpoint.
            if !Task.isCancelled { reportFailure("Terminal restoration failed: \(error)") }
        case .interrupted:
            if !Task.isCancelled { reportFailure("Terminal connection was interrupted.") }
        }
        await stream.close()
    }

    func write(_ data: Data) throws { try enqueue(.input(data)) }
    func resize(cols: UInt16, rows: UInt16) throws {
        try resize(windowSize: .init(cols: cols, rows: rows))
    }
    func resize(windowSize: PtyProcess.WindowSize) throws { try enqueue(.resize(windowSize)) }

    private func enqueue(_ command: Command) throws {
        try lock.withLock {
            switch lifecycle {
            case .closed: throw NativePtySession.Error.closed
            case .failed: throw NativePtySession.Error.notStarted
            case .created, .running: break
            }
            switch commandSink.yield(command) {
            case .enqueued: break
            case .dropped, .terminated: throw NativePtySession.Error.notStarted
            @unknown default: throw NativePtySession.Error.notStarted
            }
        }
    }

    @MainActor
    private func runLegacy() async {
        do {
            // Old daemons cannot negotiate paging, but still accept attach.
            // Confirm existence before spawning so a fresh shell must prove
            // acceptance with its receipt rather than mere daemon presence.
            let launcher = ZmxLauncher(executable: URL(fileURLWithPath: configuration.argv[0]),
                zmxDir: URL(fileURLWithPath: configuration.env["ZMX_DIR"] ?? ""))
            let name = configuration.sessionName
            let existing = try await launcher.liveSessionNames().contains(name)
            guard !Task.isCancelled, isRunning else { return }
            if !existing, let failure = configuration.shellLaunchFailure {
                reportFailure(failure, shell: true)
                return
            }
            if existing, !(await acceptExistingStartupCommand()) { return }
            var env = configuration.env
            env["GRAFTTY_REPORT_SHELL_SIGNAL"] = "1"
            if existing || configuration.startupReceipt.map({ FileManager.default.fileExists(atPath: $0.path) }) == true {
                // If the daemon exits before attach, its replacement must not
                // replay a command already accepted by the previous shell.
                env.removeValue(forKey: "GRAFTTY_INITIAL_COMMAND")
                env.removeValue(forKey: "GRAFTTY_STARTUP_RECEIPT")
            }
            let fallback = makeLegacySession(env: env, initialSize: initialSize)
            guard adopt(.legacy(fallback), evenIfFailed: false) else { fallback.close(); return }
            lock.withLock {
                activeStartupReceipt = env["GRAFTTY_STARTUP_RECEIPT"].map { URL(fileURLWithPath: $0) }
                startedAt = ProcessInfo.processInfo.systemUptime
            }
            try fallback.start()
            let requiresReceipt = env["GRAFTTY_STARTUP_RECEIPT"] != nil
            let startupAck = Task { @MainActor [weak self] in await self?.acknowledgeLegacyStartup(requiresReceipt: requiresReceipt) }
            defer { startupAck.cancel() }
            // PERF-1.36: pump legacy PTY writes and resizes off the main actor,
            // matching the paged command pump (PERF-1.31) so fresh local shells
            // never wait for a main-thread turn or block main on PTY I/O.
            let sender = PagedCommandPump.start(
                commands: commands,
                isRestored: { true },
                send: { [weak self] data in
                    guard self?.isRunning == true else { return }
                    try fallback.write(data)
                },
                resize: { [weak self] size in
                    guard self?.isRunning == true else { return }
                    try fallback.resize(windowSize: size)
                },
                failed: { [weak self] error in
                    self?.reportFailure("Terminal connection failed: \(error). Reconnect to resume the session.")
                }
            )
            defer { sender.cancel() }
            await withTaskCancellationHandler {
                await sender.value
            } onCancel: {
                sender.cancel()
            }
        } catch { reportFailure("Terminal connection failed: \(error). Reconnect to resume the session.") }
    }

    /// Attaching cannot deliver a new shell-init command to an existing
    /// daemon. A prior receipt proves that command was already consumed.
    @MainActor
    private func acceptExistingStartupCommand() async -> Bool {
        guard configuration.runsInitialCommand else { return true }
        let deadline = min(pendingStartupDeadline ?? ContinuousClock.now, ContinuousClock.now + .seconds(5))
        while !Task.isCancelled, isRunning {
            if let receipt = configuration.startupReceipt,
               FileManager.default.fileExists(atPath: receipt.path) { return true }
            guard ContinuousClock.now < deadline else { break }
            do { try await Task.sleep(for: .milliseconds(20)) }
            catch { return false }
        }
        reportFailure("Existing terminal has not accepted the launch command. Reconnect to resume its session.", onlyDuringStartup: true)
        return false
    }

    @MainActor
    private func acknowledgeLegacyStartup(requiresReceipt: Bool) async {
        let socket = URL(fileURLWithPath: configuration.env["ZMX_DIR"] ?? "")
            .appendingPathComponent(configuration.sessionName).path
        guard let deadline = pendingStartupDeadline else { return }
        while isRunning, pendingStartupDeadline != nil {
            let accepted: Bool
            if requiresReceipt, let receipt = configuration.startupReceipt {
                accepted = FileManager.default.fileExists(atPath: receipt.path)
            } else if FileManager.default.fileExists(atPath: socket) {
                let launcher = ZmxLauncher(executable: URL(fileURLWithPath: configuration.argv[0]),
                    zmxDir: URL(fileURLWithPath: configuration.env["ZMX_DIR"] ?? ""))
                let name = configuration.sessionName
                accepted = (try? await launcher.liveSessionNames().contains(name)) == true
            } else {
                accepted = false
            }
            if accepted {
                completeStartup(true)
                return
            }
            guard ContinuousClock.now < deadline else {
                reportFailure("Terminal startup timed out. Reconnect to resume the session.", onlyDuringStartup: true)
                return
            }
            do { try await Task.sleep(for: .milliseconds(20)) }
            catch { completeStartup(false); return }
        }
    }

    private var pendingStartupDeadline: ContinuousClock.Instant? {
        lock.withLock { if case .pending(let deadline) = startup { deadline } else { nil } }
    }

    private func legacyAttachmentExited(status: Int32?) {
        guard !isClosed else { return }
        // The short-lived attach process can exit while the daemon and shell
        // are still running. Only a confirmed missing daemon is a shell exit.
        let launcher = ZmxLauncher(executable: URL(fileURLWithPath: configuration.argv[0]),
            zmxDir: URL(fileURLWithPath: configuration.env["ZMX_DIR"] ?? ""))
        // Legacy zmx attach returns success for a completed shell, including
        // a shell that exits nonzero. A failed attach can leave no daemon too.
        // NativePtySession supplies raw waitpid status. Only our opted-in
        // attach client reserves exit 200 for a signaled PTY child.
        if status == (200 << 8) {
            reportFailure("Shell terminated by a signal. Restart opens a fresh shell.", shell: true)
        } else if status == 0, launcher.isSessionMissing(configuration.sessionName) {
            Task { await self.reportExit(status: 0) }
        } else {
            reportFailure("Terminal attachment ended. Reconnect to resume the session.")
        }
    }

    private func reportFailure(_ message: String, onlyDuringStartup: Bool = false, shell: Bool = false) {
        let handler = lock.withLock { () -> ((TerminalFailure) -> Void)? in
            guard case .running(let task, let transport) = lifecycle else { return nil }
            if onlyDuringStartup, case .finished = startup { return nil }
            completeStartupLocked(false)
            lifecycle = .failed(task, transport)
            return attachmentFailure
        }
        guard let handler else { return }
        commandSink.finish()
        Logger(subsystem: "com.graftty.app", category: "terminal-attachment")
            .error("\(self.configuration.sessionName, privacy: .public): \(message, privacy: .public)")
        handler(TerminalFailure(message: message, isShellFailure: shell))
    }

    private func reportExit(status: Int32) async {
        // A short command may exit before the receipt poll gets scheduled.
        // Establish acceptance before pane teardown removes the receipt.
        completeStartup(lock.withLock { activeStartupReceipt }.map {
            FileManager.default.fileExists(atPath: $0.path)
        } ?? false)
        if requiresShellRecovery(status: status) {
            reportFailure("Shell terminated by signal \(-status). Restart opens a fresh shell.", shell: true)
            return
        }
        let elapsed = lock.withLock { ProcessInfo.processInfo.systemUptime - startedAt }
        let milliseconds = UInt64(max(0, elapsed) * 1_000)
        _ = await surface.perform { ghostty_surface_process_exit($0, UInt32(clamping: status), milliseconds) }
    }

    func close() {
        let ended = lock.withLock { () -> (Task<Void, Never>, Transport)? in
            completeStartupLocked(false)
            commandSink.finish()
            defer { lifecycle = .closed }
            switch lifecycle {
            case .running(let task, let transport), .failed(let task, let transport): return (task, transport)
            case .created, .closed: return nil
            }
        }
        ended?.0.cancel()
        surface.close()
        switch ended?.1 {
        case .paged(let engine, _): engine.close()
        case .legacy(let fallback): fallback.close()
        case .some(.none), nil: break
        }
    }

    deinit { close() }
}
