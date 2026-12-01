import Foundation
import GrafttyKit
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
