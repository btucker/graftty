import Foundation
import Testing
@testable import GrafttyKit
import GrafttyTestSupport

/// Engine-level tests for the PTY-backed attach engine shared by `/ws`
/// (via the `WebSession` adapter) and the SSH-over-WebRTC `terminal`
/// channel (directly, as a `TerminalByteStream`). `WebSessionTests`
/// covers the callback-based surface end-to-end through the adapter;
/// these tests exercise the engine directly, with emphasis on the
/// `TerminalByteStream` conformance the SSH path now relies on.
@Suite("ZmxAttachEngine")
struct ZmxAttachEngineTests {
    @Test("Both terminal streams advertise a clipboard only on Mac and file uploads only for shared paths", arguments: [false, true])
    func pasteCapabilities(shared: Bool) {
        let root = FileManager.default.temporaryDirectory
        var spawn = ZmxSpawnConfiguration(sessionName: "test", argv: [], env: [:],
            workingDirectory: root, shellReadySignalAvailable: false)
        spawn.sharesHostFileSystem = shared
        let config = ZmxAttachEngine.Config(zmxExecutable: root.appendingPathComponent("zmx"),
            zmxDir: root, sessionName: "test", spawnConfiguration: spawn)
        let streams: [any TerminalIO] = [ZmxAttachEngine(config: config), PagedZmxAttachEngine(config: config)]
        for stream in streams {
            #if os(macOS)
            #expect(stream.usesHostClipboard)
            #else
            #expect(!stream.usesHostClipboard)
            #endif
            #expect(stream.sharesHostFileSystem == shared)
        }
    }

    @Test("@spec REMOTE-13.82: When opening an SSH terminal, the host shall require a nonempty single-component session name without whitespace, NUL, a leading dash or a dot-directory name.")
    func sessionNameValidation() {
        for name in ["", ".", "..", "a/b", "a\0b", "-option", "a b", "a\nb", "a\u{a0}b"] {
            #expect(!ZmxAttachEngine.isValidSessionName(name))
        }
        #expect(ZmxAttachEngine.isValidSessionName("project-pane.2"))
    }


    @Test("@spec ZMX-9.11: When a terminal attachment starts a new zmx session with a known controlling-client size, the application shall apply that size before executing zmx so the session's first terminal-size read sees the client's rows and columns.", .timeLimit(.minutes(1)))
    func initialSizeIsAppliedBeforeZmxExecutes() throws {
        let dir = try makeTempDir(prefix: "zmx-initial-size")
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("zmx")
        let measured = dir.appendingPathComponent("size")
        try Self.writeScript("#!/bin/sh\nstty size > \(PTYFixtureTestSupport.shellQuoted(measured.path + ".tmp")); mv \(PTYFixtureTestSupport.shellQuoted(measured.path + ".tmp")) \(PTYFixtureTestSupport.shellQuoted(measured.path))\nsleep 5\n", to: script)
        let engine = ZmxAttachEngine(config: .init(zmxExecutable: script, zmxDir: dir, sessionName: "startup",
            initialWindowSize: .init(cols: 117, rows: 43)))
        try engine.start()
        defer { engine.close() }
        try #require(PTYFixtureTestSupport.waitForFile(measured))
        #expect(try String(contentsOf: measured, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == "43 117")
    }

    #if os(macOS)
    @Test("A newly created zmx shell sees the controlling grid in its first command", .timeLimit(.minutes(1)))
    func newZmxShellStartsAtControllingGrid() throws {
        try ZmxSurvivalIntegrationTests.withScopedZmxDir { launcher in
            let name = launcher.sessionName(for: UUID())
            defer { launcher.kill(sessionName: name) }
            let measured = launcher.zmxDir.appendingPathComponent("size")
            let spawn = ZmxSpawnConfiguration(sessionName: name,
                argv: [launcher.executable.path, "attach", name, "/bin/sh", "-c",
                       "stty size > \(PTYFixtureTestSupport.shellQuoted(measured.path + ".tmp")); mv \(PTYFixtureTestSupport.shellQuoted(measured.path + ".tmp")) \(PTYFixtureTestSupport.shellQuoted(measured.path)); sleep 5"],
                env: launcher.subprocessEnv(from: ProcessInfo.processInfo.environment),
                workingDirectory: launcher.zmxDir, shellReadySignalAvailable: false)
            let engine = ZmxAttachEngine(config: .init(zmxExecutable: launcher.executable, zmxDir: launcher.zmxDir,
                sessionName: name, spawnConfiguration: spawn, initialWindowSize: .init(cols: 117, rows: 43)))
            try engine.start()
            defer { engine.close() }
            try #require(PTYFixtureTestSupport.waitForFile(measured))
            #expect(try String(contentsOf: measured, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == "43 117")
        }
    }
    #endif

    @Test("@spec REMOTE-10.2: While a legacy SSH terminal consumer is stalled, the application shall bound queued output and backpressure its attach reader without losing bytes, and shall release queued output when the attachment closes.", .timeLimit(.minutes(1)))
    func stalledConsumerBackpressuresAndCloseDiscardsQueuedOutput() async throws {
        let dir = try makeTempDir(prefix: "zmx-output-backpressure")
        defer { try? FileManager.default.removeItem(at: dir) }
        let started = dir.appendingPathComponent("started")
        let completed = dir.appendingPathComponent("completed")
        let script = dir.appendingPathComponent("zmx")
        try Self.writeScript("""
        #!/usr/bin/python3
        import os, time
        open(\(String(reflecting: started.path)), 'w').close()
        chunk = bytes(65536)
        for _ in range(64):
            remaining = memoryview(chunk)
            while remaining:
                remaining = remaining[os.write(1, remaining):]
        open(\(String(reflecting: completed.path)), 'w').close()
        time.sleep(20)
        """, to: script)
        let engine = Self.makeEngine(zmxExecutable: script, zmxDir: dir, sessionName: "bounded")
        try engine.start()
        defer { engine.close() }
        try #require(PTYFixtureTestSupport.waitForFile(started))
        #expect(!PTYFixtureTestSupport.waitForFile(completed, timeout: 1))
        await engine.close()
        var iterator = engine.inboundBytes.makeAsyncIterator()
        #expect(await iterator.next() == nil)
    }

    @Test("a legacy SSH consumer drains all output before EOF", .timeLimit(.minutes(1)))
    func streamDeliversAllBytesBeforeEOF() async throws {
        let dir = try makeTempDir(prefix: "zmx-output-drain")
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("zmx")
        try Self.writeScript("""
        #!/usr/bin/python3
        import os
        chunk = bytes(65536)
        for _ in range(64):
            remaining = memoryview(chunk)
            while remaining:
                remaining = remaining[os.write(1, remaining):]
        """, to: script)
        let engine = Self.makeEngine(zmxExecutable: script, zmxDir: dir, sessionName: "drain")
        try engine.start()
        defer { engine.close() }
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { await engine.close() }
        }
        defer { watchdog.cancel() }
        var count = 0
        for await chunk in engine.inboundBytes {
            #expect(chunk.allSatisfy { $0 == 0 })
            count += chunk.count
        }
        #expect(count == 4 * 1024 * 1024)
    }

    @Test("canceling an idle SSH consumer closes its attach reader", .timeLimit(.minutes(1)))
    func cancelingStreamConsumerClosesEngine() async throws {
        let dir = try makeTempDir(prefix: "zmx-output-cancel")
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("zmx")
        try Self.writeScript("#!/bin/sh\nexec sleep 20\n", to: script)
        let engine = Self.makeEngine(zmxExecutable: script, zmxDir: dir, sessionName: "cancel")
        let registry = RemoteAttachmentRegistry()
        engine.attachmentRegistry = registry
        try engine.start()
        #expect(registry.isRemoteAttached(sessionName: "cancel"))
        defer { engine.close() }
        let consumer = Task { for await _ in engine.inboundBytes {} }
        consumer.cancel()
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { Issue.record("Consumer cancellation stalled"); await engine.close() }
        }
        defer { watchdog.cancel() }
        await consumer.value
        // Cancellation must detach and close the PTY, not merely stop iteration.
        #expect(!registry.isRemoteAttached(sessionName: "cancel"))
        var iterator = engine.inboundBytes.makeAsyncIterator()
        #expect(await iterator.next() == nil)
    }

    private static func writeScript(_ body: String, to url: URL) throws {
        try body.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    /// Fake "zmx" whose `attach` subcommand just execs `cat`, echoing
    /// whatever it reads on the PTY back out. Stands in for the real
    /// `zmx attach` for round-trip tests that don't care about session
    /// semantics, only PTY plumbing.
    private static func makeEchoZmx(in dir: URL) throws -> URL {
        let script = dir.appendingPathComponent("zmx")
        try writeScript("#!/bin/sh\nexec cat\n", to: script)
        return script
    }

    /// Fake "zmx" that reports the PTY's winsize (via `stty size`, which
    /// reads `TIOCGWINSZ` on its controlling terminal) after a short
    /// delay, then stays alive so the parent has time to resize before
    /// the read. Used to prove `resize` reaches the real PTY master.
    private static func makeSizeReportingZmx(in dir: URL) throws -> URL {
        let script = dir.appendingPathComponent("zmx")
        try writeScript("#!/bin/sh\nsleep 0.2; stty size; sleep 1\n", to: script)
        return script
    }

    /// Fake "zmx" that exits immediately — the "instantly-dying child"
    /// case TERM-11.5's registry balance must survive.
    private static func makeInstantExitZmx(in dir: URL) throws -> URL {
        let script = dir.appendingPathComponent("zmx")
        try writeScript("#!/bin/sh\nexit 0\n", to: script)
        return script
    }

    /// Fake "zmx" that traps SIGTERM and records receipt, then sleeps —
    /// mirrors `WebSessionTests.makeFakeZmx` for the SIGTERM-on-close
    /// assertion. Writes `startedFile` before installing the trap so a
    /// caller can wait for the trap to be armed before sending SIGTERM —
    /// without that handshake, a SIGTERM delivered mid-exec (before the
    /// shell has reached the `trap` builtin) terminates the process under
    /// the default disposition and the trap body never runs.
    private static func makeSleepingZmx(in dir: URL, startedFile: URL, termFile: URL) throws -> URL {
        let script = dir.appendingPathComponent("zmx")
        try writeScript("""
        #!/bin/sh
        trap 'printf TERM > \(PTYFixtureTestSupport.shellQuoted(termFile.path)); exit 0' TERM
        printf started > \(PTYFixtureTestSupport.shellQuoted(startedFile.path))
        while :; do sleep 0.05; done
        """, to: script)
        return script
    }

    private static func makeEngine(zmxExecutable: URL, zmxDir: URL, sessionName: String) -> ZmxAttachEngine {
        ZmxAttachEngine(config: ZmxAttachEngine.Config(
            zmxExecutable: zmxExecutable,
            zmxDir: zmxDir,
            sessionName: sessionName
        ))
    }

    // MARK: - TerminalByteStream round trip

    @Test("@spec ZMX-9.8: When the legacy attach client decodes a snapshot, the application shall report its source grid before delivering replay bytes, preserve those bytes, and never substitute the outer PTY's requested grid.")
    func snapshotGridPrecedesReplay() throws {
        let dir = try makeTempDir(prefix: "zmx-replay-grid")
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("zmx")
        try Self.writeScript("""
        #!/bin/sh
        stty raw -echo
        printf GFTGR
        sleep 0.05
        printf 'ID1\\120\\000\\030\\000\\033[Hreplay\\000\\377\\n'
        sleep 1
        """, to: script)
        let engine = Self.makeEngine(zmxExecutable: script, zmxDir: dir, sessionName: "fixture")
        let lock = NSLock()
        var grids: [String] = []
        var bytes = Data()
        var gridAtFirstByte: String?
        let received = DispatchSemaphore(value: 0)
        engine.onPTYSize = { cols, rows in lock.withLock { grids.append("\(cols)x\(rows)") } }
        engine.onPTYData = { chunk in
            lock.withLock {
                if bytes.isEmpty { gridAtFirstByte = grids.last }
                bytes.append(chunk)
            }
            if chunk.contains(0xff) { received.signal() }
        }
        try engine.start()
        defer { engine.close() }
        engine.resize(cols: UInt16(40), rows: UInt16(40))
        #expect(received.wait(timeout: .now() + 3) == .success)
        Thread.sleep(forTimeInterval: 0.3)
        lock.withLock {
            #expect(grids == ["80x24"])
            #expect(gridAtFirstByte == "80x24")
            #expect(bytes == Data(Array("\u{1b}[Hreplay".utf8) + [0, 255, 10]))
        }
        var lateGrid: String?
        engine.onPTYSize = { cols, rows in lateGrid = "\(cols)x\(rows)" }
        #expect(lateGrid == "80x24")
        #expect(!engine.sizePollerStartedForTesting)
    }

    @Test(.timeLimit(.minutes(1)))
    func realZmxReplayReportsLeaderGridBeforeBytes() throws {
        try ZmxNativeHostManagedIntegrationTests.withScopedZmxDir { launcher in
            let leader = try ZmxNativeHostManagedIntegrationTests.spawnHostManagedAttach(
                launcher: launcher, sessionName: "source-grid")
            defer { leader.terminate() }
            try ZmxNativeHostManagedIntegrationTests.waitForAttachReady(leader)
            let row = "LEFT" + String(repeating: ".", count: 71) + "RIGHT"
            try leader.write("stty -echo; printf '%s\\r\\n' '\(row)'\n")
            let live = ZmxNativeHostManagedIntegrationTests.readUntil(
                marker: row, from: leader, deadline: 5)
            try #require(live.contains(row))

            let engine = Self.makeEngine(zmxExecutable: launcher.executable,
                                         zmxDir: launcher.zmxDir, sessionName: "source-grid")
            let lock = NSLock()
            var grid: String?
            var initialGrid: String?
            var replay = Data()
            let received = DispatchSemaphore(value: 0)
            engine.onPTYSize = { cols, rows in lock.withLock { grid = "\(cols)x\(rows)" } }
            engine.onPTYData = { chunk in
                lock.withLock {
                    if replay.isEmpty { initialGrid = grid }
                    replay.append(chunk)
                    if String(decoding: replay, as: UTF8.self).contains(row) { received.signal() }
                }
            }
            try engine.start()
            defer { engine.close() }
            engine.resize(cols: UInt16(40), rows: UInt16(40))
            #expect(received.wait(timeout: .now() + 5) == .success)
            lock.withLock {
                #expect(initialGrid == "80x24")
                #expect(grid == "80x24")
                #expect(!replay.starts(with: Data("GFTGRID1".utf8)))
            }
        }
    }

    @Test func spawnAndEchoRoundTripThroughTerminalByteStream() async throws {
        let dir = try makeTempDir(prefix: "zmx-attach-engine")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fakeZmx = try Self.makeEchoZmx(in: dir)
        let zmxDir = dir.appendingPathComponent("zmx-state", isDirectory: true)
        try FileManager.default.createDirectory(at: zmxDir, withIntermediateDirectories: true)

        let engine = Self.makeEngine(zmxExecutable: fakeZmx, zmxDir: zmxDir, sessionName: "echo-test")
        try engine.start()
        defer { engine.close() }

        // Exercise the TerminalByteStream surface (not the WebSession
        // callback surface) — this is what the SSH `terminal` channel uses.
        try await engine.send(Data("hi\n".utf8))

        var iterator = engine.inboundBytes.makeAsyncIterator()
        var collected = Data()
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, !String(data: collected, encoding: .utf8)!.contains("hi") {
            guard let chunk = await iterator.next() else { break }
            collected.append(chunk)
        }
        #expect(String(data: collected, encoding: .utf8)?.contains("hi") == true,
                "expected echoed 'hi' on inboundBytes; got \(collected.count) bytes")
    }

    // MARK: - Close semantics

    @Test func closeSendsSIGTERMAndFinishesInboundBytes() async throws {
        let dir = try makeTempDir(prefix: "zmx-attach-engine")
        defer { try? FileManager.default.removeItem(at: dir) }
        let startedFile = dir.appendingPathComponent("started.txt")
        let termFile = dir.appendingPathComponent("term.txt")
        let fakeZmx = try Self.makeSleepingZmx(in: dir, startedFile: startedFile, termFile: termFile)
        let zmxDir = dir.appendingPathComponent("zmx-state", isDirectory: true)
        try FileManager.default.createDirectory(at: zmxDir, withIntermediateDirectories: true)

        let engine = Self.makeEngine(zmxExecutable: fakeZmx, zmxDir: zmxDir, sessionName: "close-test")
        try engine.start()
        // Wait for the trap to be armed (see makeSleepingZmx) before
        // sending SIGTERM, or the signal can arrive during exec and kill
        // the child under the default disposition before it ever runs.
        #expect(PTYFixtureTestSupport.waitForFile(startedFile))

        await engine.close()

        #expect(PTYFixtureTestSupport.waitForFile(termFile), "expected SIGTERM to reach the attach child")
        let termText = try String(contentsOf: termFile, encoding: .utf8)
        #expect(termText == "TERM")

        // TerminalByteStream.close() contract: inboundBytes must finish
        // synchronously with close() returning, so a `for await` consumer
        // (the SSH `terminal` channel) exits its loop rather than hanging.
        var iterator = engine.inboundBytes.makeAsyncIterator()
        let next = await iterator.next()
        #expect(next == nil)
    }

    // MARK: - Resize reaches the real PTY (the headline upgrade over ZmxAttachStream's ENOTTY no-op)

    @Test func resizeChangesRealPTYWinsize() async throws {
        let dir = try makeTempDir(prefix: "zmx-attach-engine")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fakeZmx = try Self.makeSizeReportingZmx(in: dir)
        let zmxDir = dir.appendingPathComponent("zmx-state", isDirectory: true)
        try FileManager.default.createDirectory(at: zmxDir, withIntermediateDirectories: true)

        let engine = Self.makeEngine(zmxExecutable: fakeZmx, zmxDir: zmxDir, sessionName: "resize-test")
        try engine.start()
        defer { engine.close() }

        // Exercise the TerminalByteStream resize(cols:rows:) async entry
        // point — the one SSH's `window-change` handling drives. Before
        // this engine existed, ZmxAttachStream's equivalent ioctl'd a
        // pipe fd and silently no-op'd (ENOTTY); here it must reach the
        // real PTY master before the child's `stty size` reads it.
        await engine.resize(cols: 42, rows: 13)

        var iterator = engine.inboundBytes.makeAsyncIterator()
        var collected = Data()
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, !(String(data: collected, encoding: .utf8) ?? "").contains("13 42") {
            guard let chunk = await iterator.next() else { break }
            collected.append(chunk)
        }
        #expect(String(data: collected, encoding: .utf8)?.contains("13 42") == true,
                "expected 'stty size' to report the resized dimensions; got \(collected.count) bytes: \(String(data: collected, encoding: .utf8) ?? "<non-utf8>")")
    }

    /// Start an engine whose fake zmx prints `rows cols xpixel ypixel` via
    /// `TIOCGWINSZ` after a short delay (perl ships with macOS; `stty size`
    /// cannot show pixels), apply `resizes`, and return the reported line.
    private static func reportedWinsize(
        after resizes: (TerminalSyncResizing) throws -> Void
    ) async throws -> String {
        let dir = try makeTempDir(prefix: "zmx-attach-engine")
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("zmx")
        try writeScript("""
        #!/bin/sh
        sleep 0.2
        /usr/bin/perl -e 'my $w = "\\0" x 8; ioctl(STDIN, 0x40087468, $w) or die "ioctl"; printf("ws=%d %d %d %d\\n", unpack("S4", $w));'
        sleep 1
        """, to: script)
        let zmxDir = dir.appendingPathComponent("zmx-state", isDirectory: true)
        try FileManager.default.createDirectory(at: zmxDir, withIntermediateDirectories: true)

        let engine = makeEngine(zmxExecutable: script, zmxDir: zmxDir, sessionName: "pixel-test")
        try engine.start()
        defer { engine.close() }

        try resizes(engine)

        var iterator = engine.inboundBytes.makeAsyncIterator()
        var collected = Data()
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, !(String(data: collected, encoding: .utf8) ?? "").contains("\n") {
            guard let chunk = await iterator.next() else { break }
            collected.append(chunk)
        }
        return String(data: collected, encoding: .utf8) ?? ""
    }

    /// REMOTE-9.12: an owner resize's pixel size must reach the attach
    /// PTY's winsize so `zmx attach` forwards it to the session.
    @Test func windowSizeResizeSetsPixelWinsize() async throws {
        let output = try await Self.reportedWinsize { engine in
            try engine.resize(windowSize: PtyProcess.WindowSize(cols: 50, rows: 40, xpixel: 1150, ypixel: 1880))
        }
        #expect(output.contains("ws=40 50 1150 1880"), "got \(output)")
    }

    /// REMOTE-9.12: zero pixels mean unspecified. A grid-only resize to the
    /// current grid (a takeControl after a pixel-carrying owner resize)
    /// must keep the pixel size: XNU raises SIGWINCH on any winsize field
    /// change, so bouncing the pixels through zero would make `zmx attach`
    /// repaint the session twice for an unchanged grid.
    @Test func gridOnlyResizeToCurrentGridKeepsPixelWinsize() async throws {
        let output = try await Self.reportedWinsize { engine in
            try engine.resize(windowSize: PtyProcess.WindowSize(cols: 50, rows: 40, xpixel: 1150, ypixel: 1880))
            try engine.resize(windowSize: PtyProcess.WindowSize(cols: 50, rows: 40))
            engine.resize(cols: 50, rows: 40)
        }
        #expect(output.contains("ws=40 50 1150 1880"), "got \(output)")
    }

    // MARK: - Delivery-surface selection (C1 fix): the unselected surface
    // must not buffer.

    @Test("""
    @spec REMOTE-10.1: When an engine's callback surface (`onPTYData`) is \
    installed before `start()`, the application shall not yield PTY output \
    chunks into `inboundBytes` — the unselected delivery surface must not \
    retain bytes nobody will ever drain.
    """)
    func callbackModeDoesNotBufferIntoInboundBytes() throws {
        let dir = try makeTempDir(prefix: "zmx-attach-engine-callback-mode")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fakeZmx = try Self.makeEchoZmx(in: dir)
        let zmxDir = dir.appendingPathComponent("zmx-state", isDirectory: true)
        try FileManager.default.createDirectory(at: zmxDir, withIntermediateDirectories: true)

        let engine = Self.makeEngine(zmxExecutable: fakeZmx, zmxDir: zmxDir, sessionName: "callback-mode-test")
        let received = DispatchSemaphore(value: 0)
        var collected = Data()
        let collectedLock = NSLock()
        // Mirrors WebSession/WebServer: onPTYData installed BEFORE start(),
        // never touching inboundBytes — this is the "callback surface
        // selected" precondition the C1 fix keys off of.
        engine.onPTYData = { chunk in
            collectedLock.lock()
            collected.append(chunk)
            let done = String(data: collected, encoding: .utf8)?.contains("hi") == true
            collectedLock.unlock()
            if done { received.signal() }
        }
        try engine.start()
        defer { engine.close() }

        engine.write(Data("hi\n".utf8))
        #expect(received.wait(timeout: .now() + 3) == .success, "expected onPTYData to observe echoed 'hi'")

        #expect(engine.streamYieldCountForTesting == 0,
                "callback-mode engine must not yield PTY chunks into inboundBytes")
    }

    /// The missing direction of the C1 fix above: a STREAM-mode engine
    /// (no `onPTYData` installed before `start()` — `TerminalSessionHandler`'s
    /// SSH path never installs one at all) whose `onPTYData` is assigned
    /// LATE, after `start()` already locked in the stream surface. Before
    /// the fix, `dispatchPTYData` called `cb?(data)` unconditionally
    /// alongside the surface-gated `continuation.yield(data)`, so a
    /// late-assigned callback on a stream-mode engine would ALSO fire —
    /// double-delivering every chunk.
    @Test func lateAssignedCallbackNeverFiresOnStreamModeEngine() async throws {
        let dir = try makeTempDir(prefix: "zmx-attach-engine-late-callback")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fakeZmx = try Self.makeEchoZmx(in: dir)
        let zmxDir = dir.appendingPathComponent("zmx-state", isDirectory: true)
        try FileManager.default.createDirectory(at: zmxDir, withIntermediateDirectories: true)

        let engine = Self.makeEngine(zmxExecutable: fakeZmx, zmxDir: zmxDir, sessionName: "late-callback-test")
        // No onPTYData installed before start() — this engine locks into
        // stream mode.
        try engine.start()
        defer { engine.close() }

        let callbackLock = NSLock()
        var didFireCallback = false
        // Assigned AFTER start() already picked the stream surface.
        engine.onPTYData = { _ in
            callbackLock.withLock { didFireCallback = true }
        }

        try await engine.send(Data("hi\n".utf8))

        var iterator = engine.inboundBytes.makeAsyncIterator()
        var collected = Data()
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, !(String(data: collected, encoding: .utf8) ?? "").contains("hi") {
            guard let chunk = await iterator.next() else { break }
            collected.append(chunk)
        }
        #expect(String(data: collected, encoding: .utf8)?.contains("hi") == true,
                "expected the stream surface to still receive all bytes; got \(collected.count) bytes")

        let fired = callbackLock.withLock { didFireCallback }
        #expect(!fired, "a callback assigned after start() on a stream-mode engine must never fire")
    }

    // MARK: - Registry attach/detach balance (TERM-11.5), ported from the
    // deleted ZmxAttachStreamRegistryTests.

    @Test func registersAttachOnStartAndDetachesExactlyOnceOnClose() throws {
        let dir = try makeTempDir(prefix: "zmx-attach-engine-registry")
        defer { try? FileManager.default.removeItem(at: dir) }
        let startedFile = dir.appendingPathComponent("started.txt")
        let termFile = dir.appendingPathComponent("term.txt")
        let fakeZmx = try Self.makeSleepingZmx(in: dir, startedFile: startedFile, termFile: termFile)
        let zmxDir = dir.appendingPathComponent("zmx-state", isDirectory: true)
        try FileManager.default.createDirectory(at: zmxDir, withIntermediateDirectories: true)

        let registry = RemoteAttachmentRegistry()
        let engine = Self.makeEngine(zmxExecutable: fakeZmx, zmxDir: zmxDir, sessionName: "reg-test")
        engine.attachmentRegistry = registry

        try engine.start()
        #expect(registry.isRemoteAttached(sessionName: "reg-test"))

        engine.close()
        #expect(!registry.isRemoteAttached(sessionName: "reg-test"))

        // close() is idempotent — a second call must not double-detach.
        // An extra attach stands in for another remote client; a
        // double-detach would wrongly drop the count to zero.
        registry.attach(sessionName: "reg-test")
        engine.close()
        #expect(registry.isRemoteAttached(sessionName: "reg-test"))
    }

    /// TERM-11.5's instantly-dying-child case. `ZmxAttachStream`
    /// (Process+Pipe) raced its registry `attach()` against the async
    /// GCD readability handler's EOF-triggered `close()`, since `attach()`
    /// ran *after* `process.run()` returned while the handler could already
    /// be firing on another thread. `ZmxAttachEngine.start()` calls
    /// `attachmentRegistry?.attach(...)` immediately after a successful
    /// `PtyProcess.spawn` and strictly *before* the reader thread is
    /// created (`startReaderThread()` runs after), so the reader can never
    /// observe EOF before the attach is registered — this test pins that
    /// ordering so a future refactor can't reintroduce the race.
    @Test func instantlyDyingChildStillBalancesRegistryAttachDetach() throws {
        let dir = try makeTempDir(prefix: "zmx-attach-engine-instant-death")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fakeZmx = try Self.makeInstantExitZmx(in: dir)
        let zmxDir = dir.appendingPathComponent("zmx-state", isDirectory: true)
        try FileManager.default.createDirectory(at: zmxDir, withIntermediateDirectories: true)

        let registry = RemoteAttachmentRegistry()
        let engine = Self.makeEngine(zmxExecutable: fakeZmx, zmxDir: zmxDir, sessionName: "instant-death-test")
        engine.attachmentRegistry = registry

        let exited = DispatchSemaphore(value: 0)
        engine.onExit = { exited.signal() }

        try engine.start()
        // A successful spawn always registers, regardless of how fast the
        // child dies afterward.
        #expect(registry.isRemoteAttached(sessionName: "instant-death-test"))

        // Let the reader thread observe EOF from the already-dead child.
        #expect(exited.wait(timeout: .now() + 2) == .success)
        // Still attached: onExit alone does not detach — only close() does.
        #expect(registry.isRemoteAttached(sessionName: "instant-death-test"))

        engine.close()
        #expect(!registry.isRemoteAttached(sessionName: "instant-death-test"))

        // Idempotent close, same double-attach probe as above.
        registry.attach(sessionName: "instant-death-test")
        engine.close()
        #expect(registry.isRemoteAttached(sessionName: "instant-death-test"))
    }
}
