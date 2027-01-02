import Foundation
import GrafttyProtocol
import GrafttyRemoteClient
import Testing
@testable import GrafttyMobileKit

@MainActor
@Suite("Phase4MobileSession")
struct Phase4MobileSessionTests {
    private final class VisibilitySpyClient: PanePreviewClienting {
        let sessionName: String
        var visibilities: [TerminalVisibility] = []
        var started = 0
        var suspended = 0
        var resumed = 0
        var stopped = 0

        init(sessionName: String) {
            self.sessionName = sessionName
        }

        func start() { started += 1 }
        func suspend() { suspended += 1 }
        func resume() { resumed += 1 }
        func stop() { stopped += 1 }
        func setVisibility(_ visibility: TerminalVisibility) {
            visibilities.append(visibility)
        }
    }

    @Test("@spec OWN-1.17: While mobile chat covers a retained terminal, the application shall keep the terminal hidden unless another view displays it.")
    func chatKeepsTerminalHidden() {
        let pool = RetainedPaneClientPool<VisibilitySpyClient>()
        let key = RetainedPaneClientPool<VisibilitySpyClient>.Key(hostID: UUID(), sessionName: "chat")
        let owner = UUID()
        pool.attach(key, owner: owner, visible: false)
        let client = pool.acquire(key) { VisibilitySpyClient(sessionName: key.sessionName) }
        #expect(client.visibilities == [.hidden])
        pool.attach(key, owner: owner)
        #expect(client.visibilities.last == .visible)
        let second = UUID()
        pool.attach(key, owner: second, visible: false)
        #expect(client.visibilities.last == .visible)
        pool.detach(key, owner: owner)
        #expect(client.visibilities.last == .hidden)
    }

    @Test("""
    @spec IOS-7.11: When a retained pane is detached into the background cache or retained offscreen in a workspace, the mobile application shall report `hidden` visibility so live PTY streaming pauses; when attached on screen it shall report `visible`; and multi-pane preview tiles shall report `preview` while active and `hidden` when suspended.
    """)
    func poolsReportVisibilityTransitions() {
        let hostID = UUID()
        let retained = RetainedPaneClientPool<VisibilitySpyClient>(capacity: 4)
        let keyA = RetainedPaneClientPool<VisibilitySpyClient>.Key(hostID: hostID, sessionName: "pane-a")
        let keyB = RetainedPaneClientPool<VisibilitySpyClient>.Key(hostID: hostID, sessionName: "pane-b")
        let mountOwner = UUID()
        let workspaceOwner = UUID()

        retained.attach(keyA, owner: mountOwner)
        let clientA = retained.acquire(keyA) { VisibilitySpyClient(sessionName: "pane-a") }
        #expect(clientA.visibilities.last == .visible)

        // Detaching into background cache marks pane-a hidden without stopping it.
        retained.detach(keyA, owner: mountOwner)
        #expect(clientA.visibilities.last == .hidden)
        #expect(clientA.stopped == 0)

        // Retaining workspace keeps unmounted tabs hidden.
        let clientB = retained.acquire(keyB) { VisibilitySpyClient(sessionName: "pane-b") }
        retained.retainWorkspace([keyA, keyB], owner: workspaceOwner)
        #expect(clientA.visibilities.last == .hidden)
        #expect(clientB.visibilities.last == .hidden)

        // Re-attaching pane-a restores visible.
        retained.attach(keyA, owner: mountOwner)
        #expect(clientA.visibilities.last == .visible)

        // Preview pool reports .preview while live and .hidden when suspended.
        let previews = PanePreviewClientPool<VisibilitySpyClient> { VisibilitySpyClient(sessionName: $0) }
        previews.update(sessions: ["tile-1", "tile-2"])
        #expect(previews.clients["tile-1"]?.visibilities.last == .preview)
        #expect(previews.clients["tile-2"]?.visibilities.last == .preview)
        previews.suspendAll()
        #expect(previews.clients["tile-1"]?.visibilities.last == .hidden)
        previews.resumeAll()
        #expect(previews.clients["tile-1"]?.visibilities.last == .preview)
    }

    @Test("ChromeTabViewerModel applies server-pushed binary JPEG frames with zero polling requests")
    func chromeTabViewerConsumesServerPushWithoutPolling() async throws {
        final class PushMockDriver: ChromeTabChannelDriver, @unchecked Sendable {
            let stream: AsyncStream<ChromeTabFrame>
            let continuation: AsyncStream<ChromeTabFrame>.Continuation
            private let lock = NSLock()
            private var _actions: [ChromeTabAction] = []
            var actions: [ChromeTabAction] { lock.withLock { _actions } }
            var pushedFrames: AsyncStream<ChromeTabFrame>? { stream }

            init() {
                let (s, c) = AsyncStream<ChromeTabFrame>.makeStream()
                stream = s
                continuation = c
            }

            func open() async throws {}
            func close() { continuation.finish() }
            func send(_ request: ChromeTabRequest) async throws -> ChromeTabResponse {
                lock.withLock { _actions.append(request.action) }
                let tab = ChromeTab(id: "tab-1", title: "Docs", url: "https://example.com")
                return ChromeTabResponse(state: ChromeTabState(
                    tabs: [tab],
                    selectedTabID: "tab-1",
                    frame: nil,
                    width: ChromeTabFrame.viewportWidth,
                    height: ChromeTabFrame.viewportHeight,
                    viewportID: 1
                ))
            }
        }

        let driver = PushMockDriver()
        let model = ChromeTabViewerModel()
        let runTask = Task {
            await model.run(target: "pane-1", initialLaunch: nil, onLaunch: {}, makeDriver: { driver })
        }
        defer {
            driver.close()
            model.close()
            runTask.cancel()
        }

        // Wait until initial list + select complete.
        try await boundedWait { model.state.selectedTabID == "tab-1" }

        // Push a frame directly from CDP arrival and verify it lands immediately without any .frame poll.
        let pushed = ChromeTabFrame(
            tabID: "tab-1",
            jpeg: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            sequence: 7,
            width: ChromeTabFrame.viewportWidth,
            height: ChromeTabFrame.viewportHeight,
            viewportID: 1
        )
        driver.continuation.yield(pushed)
        try await boundedWait { model.state.frame?.sequence == 7 }
        // Sleep past the legacy 250ms poll interval and verify ZERO .frame polls were sent!
        try await Task.sleep(for: .milliseconds(320))
        let sawFramePoll = driver.actions.contains { action in
            if case .frame = action { return true }
            return false
        }
        #expect(!sawFramePoll)

        driver.close()
        model.close()
        await runTask.value
    }

    private final class FlushingSpyClient: PauseFlushingRetainedClient {
        let sessionName: String
        var suspended = 0
        var flushed = 0
        let flushDelay: Duration
        var hasPendingPauseFlush: Bool { suspended > flushed }

        init(sessionName: String, flushDelay: Duration) {
            self.sessionName = sessionName
            self.flushDelay = flushDelay
        }

        func start() {}
        func suspend() { suspended += 1 }
        func resume() {}
        func stop() {}
        func waitForPendingPauseFlush(timeout: Duration) async {
            let start = ContinuousClock.now
            let sleepDuration = flushDelay < timeout ? flushDelay : timeout
            try? await Task.sleep(for: sleepDuration)
            if ContinuousClock.now - start >= flushDelay {
                flushed += 1
            }
        }
    }

    @Test("""
    @spec IOS-7.13: When mobile backgrounds or locks with retained panes, `RetainedPaneClientPool.suspendAllAndFlush(timeout:)` shall synchronously suspend every pane and await their `.pause` flush completions within the bounded timeout before parent SSH transports close.
    """, .timeLimit(.minutes(1)))
    func retainedPoolSuspendAllAndFlushAwaitsBoundedFlushConcurrently() async {
        let pool = RetainedPaneClientPool<FlushingSpyClient>(capacity: 4)
        let hostID = UUID()
        let keyA = RetainedPaneClientPool<FlushingSpyClient>.Key(hostID: hostID, sessionName: "pane-a")
        let keyB = RetainedPaneClientPool<FlushingSpyClient>.Key(hostID: hostID, sessionName: "pane-b")
        let fastA = pool.acquire(keyA) { FlushingSpyClient(sessionName: "pane-a", flushDelay: .milliseconds(30)) }
        let fastB = pool.acquire(keyB) { FlushingSpyClient(sessionName: "pane-b", flushDelay: .milliseconds(30)) }

        await pool.suspendAllAndFlush(timeout: .milliseconds(250))
        #expect(fastA.suspended == 1 && fastA.flushed == 1)
        #expect(fastB.suspended == 1 && fastB.flushed == 1)

        // A stalled transport flush is bounded by the timeout rather than hanging teardown.
        let keySlow = RetainedPaneClientPool<FlushingSpyClient>.Key(hostID: hostID, sessionName: "pane-slow")
        let slow = pool.acquire(keySlow) { FlushingSpyClient(sessionName: "pane-slow", flushDelay: .seconds(5)) }
        let started = ContinuousClock.now
        await pool.suspendAllAndFlush(timeout: .milliseconds(80))
        let elapsed = started.duration(to: .now)
        #expect(slow.suspended == 1)
        #expect(elapsed < .milliseconds(500))
    }
}

@MainActor
@Suite("Mobile adaptive output pump")
struct MobileAdaptivePacingTests {
    @Test func pumpReportsParseTimingOnCompletionAndNilOnCheckpointDiscard() async throws {
        var gates: [CheckedContinuation<Void, Never>] = []
        var completions: [(bytes: Int, elapsed: UInt64?)] = []
        let pump = PagedBinaryOutputPump(
            waitForParserBacklog: {},
            applyOutput: { data, _ in
                await withCheckedContinuation { continuation in
                    gates.append(continuation)
                }
                return UInt64(data.count) * 10
            },
            afterApply: {}
        )

        let first = Data(repeating: 0x41, count: 64)
        let second = Data(repeating: 0x42, count: 128)
        await pump.enqueue(first) { elapsed in completions.append((first.count, elapsed)) }
        await pump.enqueue(second) { elapsed in completions.append((second.count, elapsed)) }

        try await boundedWait { !gates.isEmpty }
        #expect(gates.count == 1)
        #expect(completions.isEmpty)

        pump.noteCursorSync()
        #expect(pump.hasUnappliedPreSyncOutput)

        // Reset (e.g. replacement checkpoint) discards queued second chunk with nil timing immediately.
        pump.reset()
        #expect(completions.count == 1)
        #expect(completions[0].bytes == second.count)
        #expect(completions[0].elapsed == nil)

        // Enqueue a new chunk on the fresh generation and sync cursor while it is in flight;
        // finishing the superseded generation's first chunk must NOT clear the new generation's flag.
        let third = Data(repeating: 0x43, count: 32)
        await pump.enqueue(third) { elapsed in completions.append((third.count, elapsed)) }
        try await boundedWait { gates.count >= 2 }
        #expect(gates.count == 2)
        pump.noteCursorSync()
        #expect(pump.hasUnappliedPreSyncOutput)

        gates[0].resume()
        try await boundedWait { completions.count >= 2 }
        #expect(completions.count == 2)
        #expect(completions[1].bytes == first.count)
        #expect(completions[1].elapsed == 640)
        // New generation's in-flight chunk is still pre-sync!
        #expect(pump.hasUnappliedPreSyncOutput)

        gates[1].resume()
        await pump.drain()
        #expect(completions.count == 3)
        #expect(completions[2].bytes == third.count)
        #expect(completions[2].elapsed == 320)
        #expect(!pump.hasUnappliedPreSyncOutput)
    }
}

/// Gives a busy Mac both ten seconds and a thousand turns, then fails at the caller's line.
@MainActor
func boundedWait(sourceLocation: SourceLocation = #_sourceLocation, until condition: () -> Bool) async throws {
    let start = ContinuousClock.now
    var turns = 0
    while !condition() {
        let hasTimeLeft = turns < 1000 || ContinuousClock.now - start < .seconds(10)
        try #require(hasTimeLeft && !Task.isCancelled, "The wait ended first", sourceLocation: sourceLocation)
        turns += 1
        await Task.yield()
    }
}
