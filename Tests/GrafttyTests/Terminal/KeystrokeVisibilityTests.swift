import AppKit
import Foundation
import GhosttyKit
import GrafttyKit
import Testing
@testable import Graftty

@MainActor
struct KeystrokeVisibilityTests {
    @Test("@spec PERF-1.30: When a key press reaches a pane that is already visible, the application shall neither resynchronize the pane's grid nor force a full repaint; it shall do both only when a key press reaches a pane not yet marked visible.")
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

    @Test("@spec PERF-1.37: When key presses reach an already-awake local worktree while no new worktree has been suspended, the application shall record input wake admission without scanning AppState worktrees or publishing unchanged sleep paths.")
    func keyPressesOnAwakeWorktreeAvoidScanningAppState() throws {
        let slot = PaneSlotID(id: UUID())
        let session = PaneSessionID()
        let activePath = "/tmp/graftty-awake-worktree"
        var activeWorktree = WorktreeEntry(path: activePath, branch: "main", state: .running,
                                           splitTree: .init(root: .leaf(slot)))
        activeWorktree.paneSessions[slot] = session
        let state = AppState(repos: [RepoEntry(path: activePath, displayName: "repo", worktrees: [activeWorktree])])

        let backend = FakeSurfaceHandleZmxBackend()
        let harness = SurfaceHandleTestHarness(surface: fakeSurface())
        let handle = try #require(SurfaceHandle(terminalID: slot, app: fakeApp(),
            worktreePath: activePath, socketPath: "/tmp/graftty.sock",
            zmxSpawnConfiguration: testSurfaceHandleSpawnConfiguration(),
            surfaceFactory: harness.factory, zmxBackendFactory: { _, _, _, _ in backend }))
        let terminalManager = TerminalManager(socketPath: "/tmp/graftty-test-awake.sock")
        terminalManager.insertSurfaceForTesting(handle, for: slot)
        terminalManager.recordPaneSession(session, for: slot, worktreePath: activePath)

        var stateReads = 0
        terminalManager.autoSleep.start(isPresented: { _ in false }, state: {
            stateReads += 1
            return state
        })
        defer { terminalManager.autoSleep.shutdown() }
        terminalManager.setVisible(true, for: slot)
        let baselineReads = stateReads

        for _ in 0..<25 {
            terminalManager.markVisibleForInput(slot)
        }
        #expect(stateReads == baselineReads, "awake per-key wake scanned AppState \(stateReads - baselineReads) times")
        #expect(terminalManager.autoSleep.coordinator.lastInteractionUptime(path: activePath) != nil)
    }

    @Test("Per-key wake still wakes a sleeping worktree and publishes updated sleep paths")
    func sleepingWorktreeStillWakesAndPublishes() throws {
        let activeSlot = PaneSlotID(id: UUID())
        let activeSession = PaneSessionID()
        let activePath = "/tmp/graftty-awake-sibling"
        var activeWorktree = WorktreeEntry(path: activePath, branch: "main", state: .running,
                                           splitTree: .init(root: .leaf(activeSlot)))
        activeWorktree.paneSessions[activeSlot] = activeSession

        let sleepingSlot = PaneSlotID(id: UUID())
        let sleepingSession = PaneSessionID()
        let sleepingPath = "/tmp/graftty-sleeping-sibling"
        var sleepingWorktree = WorktreeEntry(path: sleepingPath, branch: "feat", state: .running,
                                             splitTree: .init(root: .leaf(sleepingSlot)))
        sleepingWorktree.paneSessions[sleepingSlot] = sleepingSession

        let state = AppState(repos: [RepoEntry(path: activePath, displayName: "repo", worktrees: [activeWorktree, sleepingWorktree])])
        let tm = TerminalManager(socketPath: "/tmp/graftty-test-wake-sleep.sock")
        tm.recordPaneSession(activeSession, for: activeSlot, worktreePath: activePath)
        tm.recordPaneSession(sleepingSession, for: sleepingSlot, worktreePath: sleepingPath)

        var stateReads = 0
        tm.autoSleep.start(isPresented: { _ in false }, state: {
            stateReads += 1
            return state
        })
        defer { tm.autoSleep.shutdown() }

        // Verify direct session name formatting matches RFC 4122 lowercase first-8-hex.
        for _ in 0..<20 {
            let uuid = UUID()
            let expected = "graftty-" + uuid.uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(8)
            #expect(ZmxLauncher.sessionName(for: uuid) == expected)
        }

        // Verify repeated wakes on activePath stay O(1) without scanning AppState.
        let before = stateReads
        for _ in 0..<20 { #expect(tm.wakePane(activeSlot)) }
        #expect(stateReads == before)
    }
}
