import AppKit
import Foundation
import GhosttyKit
import GrafttyKit
import GrafttyProtocol
import Testing
@testable import Graftty

@MainActor
struct KeystrokeVisibilityTests {
    @Test("@spec PERF-1.30: When a key press reaches a pane that is already visible, the application shall neither resynchronize the pane's grid nor un-occlude or repaint it; when a key press reaches a pane not yet marked visible, it shall un-occlude the surface and resynchronize the pane's grid without a redundant full repaint.")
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
        #expect(refreshes == 0)
        // Repeated setVisible(true) while already visible skips resync and refresh.
        for _ in 0..<5 { terminalManager.setVisible(true, for: terminalID) }
        #expect(backend.resyncVisibleGridCount == resyncs)
        #expect(harness.refreshCalls == refreshes)
        for _ in 0..<20 { terminalManager.markVisibleForInput(terminalID) }
        #expect(backend.resyncVisibleGridCount == resyncs)
        #expect(harness.refreshCalls == refreshes)

        // The fallback survives: input on a pane marked hidden shows it again without a redundant refresh.
        terminalManager.setVisible(false, for: terminalID)
        terminalManager.markVisibleForInput(terminalID)
        #expect(backend.resyncVisibleGridCount == resyncs + 1)
        #expect(harness.refreshCalls == refreshes)
        #expect(harness.setOcclusionCalls.last == true)
    }

    @Test("@spec PERF-1.45: While a Mac terminal window is occluded, the application shall keep its renderer hidden through focus and layout changes and repaint a selected pane when the window is exposed.")
    func occlusionSurvivesFocusRepair() throws {
        let harness = SurfaceHandleTestHarness(surface: fakeSurface())
        let slot = PaneSlotID()
        let handle = try #require(SurfaceHandle(terminalID: slot, app: fakeApp(),
            worktreePath: "/repo", socketPath: "/tmp/graftty-test.sock", surfaceFactory: harness.factory))
        handle.setVisible(true)
        handle.windowVisibilityChanged(false)
        handle.setVisible(true)
        #expect(handle.isVisible == false)
        let refreshes = harness.refreshCalls
        handle.windowVisibilityChanged(true)
        #expect(handle.isVisible == true)
        #expect(harness.refreshCalls == refreshes + 1)
        handle.setVisible(false)
        handle.windowVisibilityChanged(false)
        handle.windowVisibilityChanged(true)
        #expect(handle.isVisible == false)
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

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("graftty-keystroke-sleep-\(UUID())")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let backend = FakeSurfaceHandleZmxBackend()
        let harness = SurfaceHandleTestHarness(surface: fakeSurface())
        let handle = try #require(SurfaceHandle(terminalID: slot, app: fakeApp(),
            worktreePath: activePath, socketPath: "/tmp/graftty.sock",
            zmxSpawnConfiguration: testSurfaceHandleSpawnConfiguration(),
            surfaceFactory: harness.factory, zmxBackendFactory: { _, _, _, _ in backend }))
        let terminalManager = TerminalManager(socketPath: "/tmp/graftty-test-awake.sock")
        let fakeCoordinator = WorktreeSleepCoordinator(
            read: { _ in nil }, signal: { _, _ in true }, persist: { _ in true }, recoveryReady: { true }
        )
        terminalManager.autoSleep = WorktreeAutoSleepController(
            terminalManager: terminalManager, directory: tempDir, coordinator: fakeCoordinator
        )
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
        #expect(terminalManager.autoSleep.verifiedAwakeGeneration.isEmpty)
        #expect(stateReads == baselineReads, "awake per-key wake scanned AppState \(stateReads - baselineReads) times")
        #expect(terminalManager.autoSleep.coordinator.lastInteractionUptime(path: activePath) != nil)
    }

    @Test("Per-key wake wakes sleeping worktrees, refreshes published sleep paths after N->M wakes, and skips scans while steady")
    func sleepingWorktreeStillWakesAndPublishes() throws {
        let activeSlot = PaneSlotID(id: UUID())
        let activeSession = PaneSessionID()
        let activePath = "/tmp/graftty-awake-sibling"
        var activeWorktree = WorktreeEntry(path: activePath, branch: "main", state: .running,
                                           splitTree: .init(root: .leaf(activeSlot)))
        activeWorktree.paneSessions[activeSlot] = activeSession

        let sleepingSlotB = PaneSlotID(id: UUID())
        let sleepingSessionB = PaneSessionID()
        let sleepingPathB = "/tmp/graftty-sleeping-b"
        var sleepingWorktreeB = WorktreeEntry(path: sleepingPathB, branch: "feat-b", state: .running,
                                              splitTree: .init(root: .leaf(sleepingSlotB)))
        sleepingWorktreeB.paneSessions[sleepingSlotB] = sleepingSessionB

        let sleepingSlotC = PaneSlotID(id: UUID())
        let sleepingSessionC = PaneSessionID()
        let sleepingPathC = "/tmp/graftty-sleeping-c"
        var sleepingWorktreeC = WorktreeEntry(path: sleepingPathC, branch: "feat-c", state: .running,
                                              splitTree: .init(root: .leaf(sleepingSlotC)))
        sleepingWorktreeC.paneSessions[sleepingSlotC] = sleepingSessionC

        let state = AppState(repos: [RepoEntry(path: activePath, displayName: "repo",
                                               worktrees: [activeWorktree, sleepingWorktreeB, sleepingWorktreeC])])

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("graftty-sleep-publish-\(UUID())")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var samples = [
            SleepProcessSample(identity: .init(pid: 4001, startTime: 100), cpuNanoseconds: 0, diskBytes: 0, isStopped: false),
            SleepProcessSample(identity: .init(pid: 4002, startTime: 100), cpuNanoseconds: 0, diskBytes: 0, isStopped: false),
        ]
        let coordinator = WorktreeSleepCoordinator(
            read: { identity in samples.first { $0.identity == identity } },
            signal: { identity, stop in
                if let idx = samples.firstIndex(where: { $0.identity == identity }) {
                    samples[idx].isStopped = stop
                }
                return true
            },
            persist: { _ in true },
            recoveryReady: { true },
            identityExists: { identity in samples.contains { $0.identity == identity } }
        )

        let tm = TerminalManager(socketPath: "/tmp/graftty-test-wake-sleep.sock")
        tm.autoSleep = WorktreeAutoSleepController(terminalManager: tm, directory: tempDir, coordinator: coordinator)
        tm.recordPaneSession(activeSession, for: activeSlot, worktreePath: activePath)
        tm.recordPaneSession(sleepingSessionB, for: sleepingSlotB, worktreePath: sleepingPathB)
        tm.recordPaneSession(sleepingSessionC, for: sleepingSlotC, worktreePath: sleepingPathC)

        var stateReads = 0
        tm.autoSleep.start(isPresented: { _ in false }, state: {
            stateReads += 1
            return state
        })
        defer { tm.autoSleep.shutdown() }

        // Suspend /b and /c; first wake on awake /a verifies sessions and publishes both sleeping paths.
        #expect(coordinator.suspend(path: sleepingPathB, processes: [samples[0]], recheck: { true }))
        #expect(coordinator.suspend(path: sleepingPathC, processes: [samples[1]], recheck: { true }))
        #expect(tm.wakePane(activeSlot))
        #expect(tm.sleepingWorktreePaths == [sleepingPathB, sleepingPathC])

        // Steady-state keystrokes on awake /a skip AppState scans even while /b and /c sleep.
        let steadyBaseline = stateReads
        for _ in 0..<20 { #expect(tm.wakePane(activeSlot)) }
        #expect(stateReads == steadyBaseline)
        #expect(tm.autoSleep.verifiedAwakeGeneration[activePath] != nil)

        // Direct off-main coordinator wake of /b (2 -> 1) bumps recordsGeneration so next wake on /a refreshes published paths.
        #expect(coordinator.wake(path: sleepingPathB))
        #expect(tm.wakePane(activeSlot))
        #expect(tm.sleepingWorktreePaths == [sleepingPathC])

        // Waking sleeping /c resumes it and clears sleepingWorktreePaths.
        #expect(tm.wakePane(sleepingSlotC))
        #expect(!coordinator.isSleeping(path: sleepingPathC))
        #expect(tm.sleepingWorktreePaths.isEmpty)
        #expect(tm.autoSleep.verifiedAwakeGeneration.isEmpty)

        // Verify direct session name formatting matches RFC 4122 lowercase first-8-hex.
        for _ in 0..<20 {
            let uuid = UUID()
            let expected = "graftty-" + uuid.uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(8)
            #expect(ZmxLauncher.sessionName(for: uuid) == expected)
        }
    }

    @Test("@spec AGENT-6.479: While the application is in Chat mode, the Mac application shall draw a terminal on screen only for a shell, an agent without Chat, or an agent whose terminal the user is visiting.")
    func chatModeDrawsOnlyShellsAndVisitedAgents() {
        let agents = [PaneSlotID(), PaneSlotID()], shell = PaneSlotID()
        var layout = WorkspaceLayout<PaneSlotID>()
        for slot in agents { layout.addAgent(slot) }
        if let group = layout.groups.first?.id { layout.split(agents[1], beside: group, edge: .right) }
        layout.addTerminal(shell)
        var worktree = WorktreeEntry(path: "/repo/visit", branch: "visit", state: .running,
            splitTree: SplitTree(root: .leaf(agents[0])).inserting(agents[1], at: agents[0], direction: .horizontal)
                .inserting(shell, at: agents[0], direction: .vertical))
        worktree.workspaceLayout = layout
        worktree.agents = agents.map { slot in
            var agent = ManagedAgent(name: "Agent", provider: .codex, parent: nil)
            agent.paneSlotID = slot
            agent.providerSessionID = "thread-\(slot.id)"
            return agent
        }

        var views = AgentViewState(mode: .chat)
        #expect(worktree.visibleTerminalSlots(views: views) == [shell])
        views.visit(worktree.agentTab(agents[1]), reason: .prompt)
        #expect(worktree.visibleTerminalSlots(views: views) == [agents[1], shell])
        #expect(worktree.chatSlotsOnStage(views: views) == [agents[0]])
        worktree.agents[0].providerSessionID = nil
        #expect(worktree.visibleTerminalSlots(views: views) == [agents[0], agents[1], shell])
    }

    @Test("@spec PERF-1.96: When Mac worktrees present hidden tabs, zoomed-out splits, Chat tabs, or minimized or occluded windows, the application shall exclude hidden and non-terminal slots from visible terminal rendering and suppress minimized or occluded window renderers while keeping unfocused visible splits rendering.")
    func hiddenTabsChatZoomedSplitsAndMinimizedWindowsSuppressRendering() throws {
        // 1. visibleTerminalSlots includes unfocused visible splits, but excludes
        //    hidden tabs, closed drawer terminals, zoomed-out splits, and Chat tabs.
        let leftFocused = PaneSlotID()
        let leftHiddenTab = PaneSlotID()
        let rightUnfocused = PaneSlotID()
        let drawerSlot = PaneSlotID()
        let splitTree = SplitTree(root: .split(.init(
            direction: .horizontal,
            ratio: 0.5,
            left: .split(.init(direction: .vertical, ratio: 0.5, left: .leaf(leftFocused), right: .leaf(leftHiddenTab))),
            right: .split(.init(direction: .vertical, ratio: 0.5, left: .leaf(rightUnfocused), right: .leaf(drawerSlot)))
        )))
        var worktree = WorktreeEntry(path: "/repo/vis", branch: "vis", state: .running, splitTree: splitTree)
        var chatAgent = ManagedAgent(name: "Agent", provider: .codex, parent: nil)
        chatAgent.paneSlotID = leftFocused
        chatAgent.providerSessionID = "thread-vis"
        worktree.agents = [chatAgent]
        for slot in splitTree.allLeaves {
            worktree.paneSessions[slot] = PaneSessionID()
        }
        let leftGroup = WorkspaceLayout<PaneSlotID>.Group(sessions: [leftFocused, leftHiddenTab], selected: leftFocused)
        let rightGroup = WorkspaceLayout<PaneSlotID>.Group(sessions: [rightUnfocused], selected: rightUnfocused)
        var layout = WorkspaceLayout(
            root: .split(vertical: false, ratio: 0.5, first: .group(leftGroup.id), second: .group(rightGroup.id)),
            groups: [leftGroup, rightGroup]
        )
        layout.addTerminal(drawerSlot)
        _ = layout.hideDrawer()
        worktree.workspaceLayout = layout
        worktree.focusedPaneSlotID = leftFocused

        // Both focused and unfocused visible splits are included; hidden tab and closed drawer excluded.
        let terminals = AgentViewState(mode: .terminal), chats = AgentViewState(mode: .chat)
        #expect(worktree.visibleTerminalSlots(views: terminals) == [leftFocused, rightUnfocused])

        // Zooming leftFocused hides the unfocused sibling split.
        worktree.splitTree = worktree.splitTree.withZoom(leftFocused)
        #expect(worktree.visibleTerminalSlots(views: terminals) == [leftFocused])
        worktree.splitTree = worktree.splitTree.withZoom(nil)

        // Chat mode excludes leftFocused's agent while keeping the unfocused shell split visible.
        #expect(worktree.visibleTerminalSlots(views: chats) == [rightUnfocused])

        // 2. Minimized and occluded NSWindows suppress SurfaceNSView visibility;
        //    deminiaturize/expose restores it, and display ID syncs on window attach.
        final class FakeVisibilityWindow: NSWindow {
            var fakeVisible = true
            var fakeMiniaturized = false
            var fakeOccluded = false
            override var isVisible: Bool { fakeVisible }
            override var isMiniaturized: Bool { fakeMiniaturized }
            override var occlusionState: NSWindow.OcclusionState { fakeOccluded ? [] : [.visible] }
        }
        let window = FakeVisibilityWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let harness = SurfaceHandleTestHarness(surface: fakeSurface())
        let slot = PaneSlotID()
        let handle = try #require(SurfaceHandle(
            terminalID: slot,
            app: fakeApp(),
            worktreePath: "/repo/vis",
            socketPath: "/tmp/graftty-test.sock",
            surfaceFactory: harness.factory
        ))
        let surfaceView = try #require(handle.view as? SurfaceNSView)
        var reportedDisplayIDs: [UInt32] = []
        surfaceView.surfaceOperations.setDisplayID = { _, id in reportedDisplayIDs.append(id) }
        surfaceView.surfaceOperations.setContentScale = { _, _, _ in }
        surfaceView.surfaceOperations.setFocus = { _, _ in }
        surfaceView.surfaceOperations.setSize = { _, _, _ in }
        surfaceView.surfaceOperations.size = { _ in
            ghostty_surface_size_s(columns: 80, rows: 24, width_px: 800, height_px: 600, cell_width_px: 10, cell_height_px: 25)
        }
        surfaceView.surfaceOperations.refresh = { _ in }

        window.contentView = surfaceView
        handle.setVisible(true)
        #expect(handle.isVisible == true)
        #expect(!reportedDisplayIDs.isEmpty)

        // Minimize suppresses rendering immediately.
        window.fakeMiniaturized = true
        NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: window)
        #expect(handle.isVisible == false)
        #expect(harness.setOcclusionCalls.last == false)

        // Deminiaturize restores rendering promptly.
        window.fakeMiniaturized = false
        NotificationCenter.default.post(name: NSWindow.didDeminiaturizeNotification, object: window)
        #expect(handle.isVisible == true)
        #expect(harness.setOcclusionCalls.last == true)

        // Occlusion suppresses rendering; detachment also suppresses rendering.
        window.fakeOccluded = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        #expect(handle.isVisible == false)
        window.fakeOccluded = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        #expect(handle.isVisible == true)
        window.contentView = nil
        #expect(handle.isVisible == false)
    }
}
