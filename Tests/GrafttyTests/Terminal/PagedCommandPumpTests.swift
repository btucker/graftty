import AppKit
import Foundation
import GhosttyKit
@testable import GrafttyKit
import GrafttyProtocol
import Testing
@testable import Graftty

/// Blocks the calling thread, up to two seconds, until `semaphore` is signaled.
private func blockCallingThread(until semaphore: DispatchSemaphore) -> Bool {
    semaphore.wait(timeout: .now() + 2) == .success
}

@MainActor
struct PagedCommandPumpTests {
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [String] = []
        let delivered = DispatchSemaphore(value: 0)
        func record(_ event: String) {
            lock.withLock { events.append(event) }
            delivered.signal()
        }
        var recorded: [String] { lock.withLock { events } }
    }

    @Test("@spec PERF-1.31: While the main thread is busy, the application shall still forward a paged terminal's typed input to its zmx stream, so keystrokes never wait for a main-thread turn.")
    func inputIsDeliveredWhileMainThreadIsBlocked() async throws {
        let recorder = Recorder()
        let (commands, sink) = AsyncStream<PagedCommandPump.Command>.makeStream()
        let pump = PagedCommandPump.start(commands: commands, isRestored: { true },
            send: { recorder.record("input:\(String(decoding: $0, as: UTF8.self))") },
            resize: { recorder.record("resize:\($0.cols)x\($0.rows)") },
            failed: { _ in })
        defer { pump.cancel(); sink.finish() }

        sink.yield(.input(Data("a".utf8)))
        // Block the main thread, as a long SwiftUI layout pass does.
        let delivered = blockCallingThread(until: recorder.delivered)
        #expect(delivered, "input waited for the main thread")
    }

    @Test("@spec PERF-1.36: While the main thread is busy, a local terminal using the legacy PTY fallback shall still forward typed input to its PTY in order without waiting for a main-thread turn.", .timeLimit(.minutes(1)))
    func legacyFallbackDeliversInputWhileMainThreadIsBlocked() async throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let zmxBin = repoRoot.appendingPathComponent(".deps/zmx/zmx")
        try #require(FileManager.default.isExecutableFile(atPath: zmxBin.path))
        let zmxDir = URL(fileURLWithPath: "/tmp/gt-leg-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: zmxDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: zmxDir) }

        _ = NSApplication.shared
        #expect(ghosttyInitWithoutArguments() == 0)
        let app = GhosttyApp(config: GhosttyConfig()) { _, _ in true }
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = NSView(frame: window.contentView!.bounds)
        window.contentView = view
        var cfg = ghostty_surface_config_new()
        cfg.platform_tag = GHOSTTY_PLATFORM_MACOS
        cfg.platform.macos.nsview = Unmanaged.passUnretained(view).toOpaque()
        cfg.scale_factor = Double(window.backingScaleFactor)
        cfg.backend = GHOSTTY_SURFACE_IO_BACKEND_HOST_MANAGED
        cfg.receive_buffer = { _, _, _ in }
        cfg.receive_resize = { _, _, _, _, _ in }
        let surface = try #require(ghostty_surface_new(app.app, &cfg))
        window.orderBack(nil)
        defer {
            ghostty_surface_free(surface)
            window.close()
            withExtendedLifetime(app) {}
        }

        let launcher = ZmxLauncher(executable: zmxBin, zmxDir: zmxDir)
        let sessionName = "leg-main-block"
        let env = launcher.subprocessEnv(from: ProcessInfo.processInfo.environment)
        let session = MacPagedZmxSession(
            surface: surface,
            configuration: .init(
                sessionName: sessionName,
                argv: [zmxBin.path, "attach", sessionName, "/bin/sh", "-c", "stty -echo; while IFS= read -r v; do printf 'GOT:%s\\n' \"$v\"; done"],
                env: env,
                workingDirectory: zmxDir,
                shellReadySignalAvailable: false
            ),
            initialSize: .init(cols: 80, rows: 24)
        )
        try session.start()
        defer {
            session.close()
            launcher.kill(sessionName: sessionName)
        }
        #expect(await session.waitForStartup())

        let observer = PagedZmxAttachEngine(config: .init(zmxExecutable: zmxBin, zmxDir: zmxDir, sessionName: sessionName, workingDirectory: zmxDir))
        try await observer.start()
        defer { observer.close() }
        let arrived = DispatchSemaphore(value: 0)
        final class OutputBox: @unchecked Sendable {
            private let lock = NSLock()
            private var text = ""
            func append(_ data: Data) -> String {
                lock.withLock {
                    text += String(decoding: data, as: UTF8.self)
                    return text
                }
            }
            var value: String { lock.withLock { text } }
        }
        let output = OutputBox()
        let readerTask = Task.detached {
            for await event in observer.events {
                if case .output(let data) = event {
                    let text = output.append(data)
                    if text.contains("GOT:one") && text.contains("GOT:two") {
                        arrived.signal()
                        break
                    }
                }
            }
        }
        defer { readerTask.cancel() }
        try await Task.sleep(for: .milliseconds(100))

        try session.write(Data("one\n".utf8))
        try session.write(Data("two\n".utf8))
        // Block the main thread as a SwiftUI layout pass does; input must still reach the PTY in order.
        #expect(blockCallingThread(until: arrived), "legacy fallback input waited for the main thread")
        let captured = output.value
        let first = try #require(captured.range(of: "GOT:one"))
        let second = try #require(captured.range(of: "GOT:two"))
        #expect(first.lowerBound < second.lowerBound)
    }
}

@MainActor
struct PagedEventPumpTests {
    @Test("@spec PERF-1.33: While the main thread is busy, the application shall keep parsing a paged terminal's live output, so echo of typed input never waits for a main-thread turn.")
    func outputIsParsedWhileMainThreadIsBlocked() async throws {
        let written = DispatchSemaphore(value: 0)
        let (events, sink) = AsyncStream<PagedTerminalEvent>.makeStream()
        let pump = Task { @MainActor in
            await PagedEventPump.run(events.makeAsyncIterator(),
                writeOutput: { _ in written.signal() }, handle: { _ in })
        }
        defer { pump.cancel(); sink.finish() }
        // Let the pump reach its first await before main blocks.
        try await Task.sleep(for: .milliseconds(50))

        sink.yield(.output(Data("echo".utf8)))
        // Block the main thread, as a long SwiftUI layout pass does.
        #expect(blockCallingThread(until: written), "output waited for the main thread")
    }
}
