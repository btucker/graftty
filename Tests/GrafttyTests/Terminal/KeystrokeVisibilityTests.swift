import AppKit
import Foundation
import GhosttyKit
import GrafttyKit
import Testing
@testable import Graftty

@MainActor
struct KeystrokeVisibilityTests {
    @Test("@spec PERF-1.30: When a key press or click reaches a pane that is already visible, the application shall neither resynchronize the pane's grid nor force a full repaint; it shall do both only when input reaches a pane not yet marked visible.")
    func inputOnVisiblePaneSkipsResyncAndRepaint() throws {
        let backend = FakeSurfaceHandleZmxBackend()
        let harness = SurfaceHandleTestHarness(surface: fakeSurface())
        let terminalID = PaneSlotID(id: UUID())
        let handle = try #require(SurfaceHandle(terminalID: terminalID, app: fakeApp(),
            worktreePath: "/tmp/worktree", socketPath: "/tmp/graftty.sock",
            zmxSpawnConfiguration: testSurfaceHandleSpawnConfiguration(),
            surfaceFactory: harness.factory, zmxBackendFactory: { _, _, _, _ in backend }))
        let terminalManager = TerminalManager(socketPath: "/tmp/graftty-test.sock")
        terminalManager.insertSurfaceForTesting(handle, for: terminalID)

        terminalManager.setVisible(true, for: terminalID)
        let resyncs = backend.resyncVisibleGridCount
        let refreshes = harness.refreshCalls
        for _ in 0..<20 { terminalManager.markVisibleForInput(terminalID) }
        #expect(backend.resyncVisibleGridCount == resyncs)
        #expect(harness.refreshCalls == refreshes)

        // The fallback survives: input on a pane marked hidden shows it again.
        terminalManager.setVisible(false, for: terminalID)
        terminalManager.markVisibleForInput(terminalID)
        #expect(backend.resyncVisibleGridCount == resyncs + 1)
        #expect(harness.refreshCalls > refreshes)
        #expect(harness.setOcclusionCalls.last == true)
    }
}
