import Foundation
import GhosttyKit
import GrafttyProtocol
import GrafttyRemoteClient
import Testing
@testable import Graftty

@MainActor
struct MacPagedSurfaceTests {
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _events: [String] = []
        private var _mainHops = 0
        private var _setSourceGridCalls: [(UInt16, UInt16)] = []
        private var _clearSourceGridCalls = 0
        private var _snapshotReadyCalls = 0
        private var _deferredMainBlocks: [@Sendable () -> Void] = []
        private var _passThroughMain = false

        var mainHops: Int { lock.withLock { _mainHops } }
        var setSourceGridCalls: [(UInt16, UInt16)] { lock.withLock { _setSourceGridCalls } }
        var clearSourceGridCalls: Int { lock.withLock { _clearSourceGridCalls } }
        var snapshotReadyCalls: Int { lock.withLock { _snapshotReadyCalls } }

        func record(_ event: String) { lock.withLock { _events.append(event) } }
        func snapshotEvents() -> [String] { lock.withLock { _events } }
        func recordMainHop() { lock.withLock { _mainHops += 1 } }
        func recordSetSourceGrid(_ cols: UInt16, _ rows: UInt16) {
            lock.withLock { _setSourceGridCalls.append((cols, rows)) }
        }
        func recordClearSourceGrid() { lock.withLock { _clearSourceGridCalls += 1 } }
        func recordSnapshotReady() { lock.withLock { _snapshotReadyCalls += 1 } }
        func enqueueDeferredMain(_ block: @escaping @Sendable () -> Void) {
            let runNow: Bool = lock.withLock {
                if _passThroughMain { return true }
                _deferredMainBlocks.append(block)
                return false
            }
            if runNow { block() }
        }
        func takeDeferredMain() -> [@Sendable () -> Void] {
            lock.withLock {
                let copy = _deferredMainBlocks
                _deferredMainBlocks.removeAll()
                return copy
            }
        }
        func releaseAndPassThrough() {
            let pending: [@Sendable () -> Void] = lock.withLock {
                _passThroughMain = true
                let copy = _deferredMainBlocks
                _deferredMainBlocks.removeAll()
                return copy
            }
            for block in pending { block() }
        }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(condition())
    }

    @Test("MacPagedSurface preserves strict FIFO ordering across background and main operations without blocking on a semaphore")
    func fifoOrderingWithoutSemaphoreBlocking() async throws {
        let recorder = Recorder()
        let surface = MacPagedSurface(
            fakeSurface(),
            writeBuffer: { _, data in
                #expect(!Thread.isMainThread)
                recorder.record("write:\(String(decoding: data, as: UTF8.self))")
            },
            scheduleOnMain: { work in
                recorder.recordMainHop()
                recorder.enqueueDeferredMain {
                    DispatchQueue.main.async(execute: work)
                }
            }
        )
        var cancelTasks: [() -> Void] = []
        defer {
            for cancel in cancelTasks { cancel() }
            recorder.releaseAndPassThrough()
            surface.close()
        }

        let t1 = Task { await surface.perform(onMainThread: true) { _ in
            #expect(Thread.isMainThread)
            recorder.record("main:1")
            return 1
        } }
        cancelTasks.append { t1.cancel() }
        // Wait until t1 has scheduled its main block (held by recorder, NOT blocking any worker thread).
        try await waitUntil { recorder.mainHops == 1 }

        // Sequence enqueueing deterministically while t1 is held on main.
        let t2 = Task { try await surface.writeAndWait(Data("a".utf8)) }
        cancelTasks.append { t2.cancel() }
        try await waitUntil { surface.pendingCountForTesting == 1 }
        let t3 = Task { await surface.perform(onMainThread: true) { _ in
            #expect(Thread.isMainThread)
            recorder.record("main:2")
            return 2
        } }
        cancelTasks.append { t3.cancel() }
        try await waitUntil { surface.pendingCountForTesting == 2 }
        let t4 = Task { try await surface.writeAndWait(Data("b".utf8)) }
        cancelTasks.append { t4.cancel() }
        try await waitUntil { surface.pendingCountForTesting == 3 }

        // None of the queued operations may run ahead of t1.
        #expect(recorder.snapshotEvents().isEmpty)

        // Release main:1; write:a runs on background, then main:2 schedules.
        for block in recorder.takeDeferredMain() { block() }
        let r1 = await t1.value
        #expect(r1 == 1)

        try await waitUntil { recorder.mainHops == 2 }
        #expect(recorder.snapshotEvents() == ["main:1", "write:a"])

        // Release main:2; write:b runs afterward.
        for block in recorder.takeDeferredMain() { block() }
        try await t2.value
        let r3 = await t3.value
        #expect(r3 == 2)
        try await t4.value
        #expect(recorder.snapshotEvents() == ["main:1", "write:a", "main:2", "write:b"])
    }

    @Test("MacPagedTerminalRenderer.install coalesces setSourceGrid and snapshot_ready into one main-thread hop and skips redundant setSourceGrid calls")
    func installCoalescesIntoOneHopAndGuardsRedundantSourceGrid() async throws {
        let recorder = Recorder()
        let surface = MacPagedSurface(
            fakeSurface(),
            scheduleOnMain: { work in
                recorder.recordMainHop()
                DispatchQueue.main.async(execute: work)
            },
            setSourceGrid: { _, cols, rows in
                #expect(Thread.isMainThread)
                recorder.recordSetSourceGrid(cols, rows)
                return true
            },
            clearSourceGrid: { _ in
                #expect(Thread.isMainThread)
                recorder.recordClearSourceGrid()
                return true
            },
            snapshotReady: { _, _, _, _ in
                #expect(Thread.isMainThread)
                recorder.recordSnapshotReady()
                return true
            }
        )
        defer { surface.close() }

        var prepared: [DisplayGrid?] = []
        let renderer = MacPagedTerminalRenderer(surface: surface, prepareGrid: { prepared.append($0) })
        let checkpoint = PagedTerminalCheckpoint(
            incarnation: 1, id: 1, cols: 80, rows: 24,
            ready: Data([1, 2, 3, 4]), hasPrimaryHistory: false, hasAlternateHistory: false
        )

        try await renderer.install(checkpoint, generation: 1)
        #expect(recorder.mainHops == 1)
        #expect(recorder.setSourceGridCalls.count == 1)
        #expect(recorder.setSourceGridCalls.first?.0 == 80)
        #expect(recorder.setSourceGridCalls.first?.1 == 24)
        #expect(recorder.snapshotReadyCalls == 1)
        #expect(prepared == [try DisplayGrid(cols: 80, rows: 24)])

        // Redundant setSourceGrid with identical dimensions makes ZERO C calls and ZERO main hops.
        try await renderer.setSourceGrid(cols: 80, rows: 24)
        #expect(recorder.mainHops == 1)
        #expect(recorder.setSourceGridCalls.count == 1)

        // Changing dimensions invokes setSourceGrid once.
        try await renderer.setSourceGrid(cols: 120, rows: 40)
        #expect(recorder.mainHops == 2)
        #expect(recorder.setSourceGridCalls.count == 2)
        #expect(recorder.setSourceGridCalls.last?.0 == 120)
        #expect(recorder.setSourceGridCalls.last?.1 == 40)

        // Releasing source grid resets pinned state so re-applying (120, 40) calls C again.
        try await renderer.releaseSourceGrid()
        #expect(recorder.clearSourceGridCalls == 1)
        try await renderer.setSourceGrid(cols: 120, rows: 40)
        #expect(recorder.setSourceGridCalls.count == 3)
    }
}
