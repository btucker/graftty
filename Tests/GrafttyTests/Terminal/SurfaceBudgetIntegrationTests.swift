import AppKit
import Foundation
import GhosttyKit
import GrafttyProtocol
import Testing
@testable import Graftty
@testable import GrafttyKit

@MainActor
@Suite("Surface budget integration (MEM-1.1 / MEM-1.3 / MEM-1.4)")
struct SurfaceBudgetIntegrationTests {

    /// Helper: build an AppState with N running worktrees, one leaf each,
    /// and return the leaf IDs by path so the test can assert against them.
    private func makeRunningState(paths: [String]) -> (AppState, [String: PaneSlotID]) {
        var leavesByPath: [String: PaneSlotID] = [:]
        let worktrees: [WorktreeEntry] = paths.map { path in
            let leaf = PaneSlotID()
            leavesByPath[path] = leaf
            var wt = WorktreeEntry(
                path: path,
                branch: (path as NSString).lastPathComponent,
                state: .running
            )
            wt.splitTree = SplitTree(root: .leaf(leaf))
            return wt
        }
        let state = AppState(
            repos: [RepoEntry(path: "/repo", displayName: "repo", worktrees: worktrees)],
            selectedWorktreePath: paths.first
        )
        return (state, leavesByPath)
    }

    @Test("""
@spec MEM-1.1: While more than 4 worktrees have live surfaces, the application shall evict the least-recently-selected worktree outside the open windows. A background-created worktree that has never been selected enters as least recent.
""")
    func fifthSelectionEvictsFirstWorktree() {
        let paths = ["/a", "/b", "/c", "/d", "/e"]
        let (state, leaves) = makeRunningState(paths: paths)
        let manager = TerminalManager(socketPath: "/tmp/graftty-budget-test.sock")

        // Seed each leaf with metadata so we can verify preservation later.
        for (path, leaf) in leaves {
            manager.recordPaneSession(PaneSessionID(), for: leaf)
            _ = manager.recordTitle("title-\(path)", for: leaf)
        }

        for path in paths {
            manager.surfaceBudget.noteSelected(
                worktreePath: path,
                splitTreesByPath: state.runningSplitTreesByPath()
            )
        }

        // /a was the oldest — its leaf should be marked rehydrated.
        #expect(manager.wasRehydrated(leaves["/a"]!))
        // Others should not be marked rehydrated by the budget.
        for path in ["/b", "/c", "/d", "/e"] {
            #expect(!manager.wasRehydrated(leaves[path]!), "\(path) should not be rehydrated")
        }
    }

    @Test("""
@spec MEM-1.4: When a worktree whose surfaces were evicted is re-selected, the application shall re-create its surfaces via the same rehydration path used at cold launch.
""")
    func evictedWorktreePreservesMetadataForRehydration() {
        let paths = ["/a", "/b", "/c", "/d", "/e"]
        let (state, leaves) = makeRunningState(paths: paths)
        let manager = TerminalManager(socketPath: "/tmp/graftty-budget-test.sock")
        for (_, leaf) in leaves {
            manager.recordPaneSession(PaneSessionID(), for: leaf)
        }
        _ = manager.recordTitle("survives-eviction", for: leaves["/a"]!)
        _ = manager.recordPWD("/a/cwd", for: leaves["/a"]!)

        for path in paths {
            manager.surfaceBudget.noteSelected(
                worktreePath: path,
                splitTreesByPath: state.runningSplitTreesByPath()
            )
        }

        // After eviction, the metadata required for re-attach is still there.
        #expect(manager.wasRehydrated(leaves["/a"]!))
        #expect(manager.titles[leaves["/a"]!] == "survives-eviction")
        #expect(manager.pwds[leaves["/a"]!] == "/a/cwd")
        #expect(manager.zmxSessionName(for: leaves["/a"]!) != nil)
    }

    @Test("""
@spec MEM-1.3: When a worktree is stopped, removed, has its repo removed, or transitions to stale, the application shall drop it from the LRU budget.
""")
    func stoppedWorktreeIsPrunedOnNextNoteSelected() {
        let paths = ["/a", "/b", "/c", "/d"]
        var (state, _) = makeRunningState(paths: paths)
        let manager = TerminalManager(socketPath: "/tmp/graftty-budget-test.sock")

        // Fill the budget with four running worktrees.
        for path in paths {
            manager.surfaceBudget.noteSelected(
                worktreePath: path,
                splitTreesByPath: state.runningSplitTreesByPath()
            )
        }
        #expect(manager.surfaceBudget.lru == ["/d", "/c", "/b", "/a"])

        // Stop /a (transition to .closed) — it leaves the running set.
        state.repos[0].worktrees[0].state = .closed

        // Select a fifth running worktree. /a should be pruned out (not
        // counted) and /e should fit alongside /b /c /d without evicting
        // anyone — the running map only has four entries now.
        var newState = state
        let eLeaf = PaneSlotID()
        var eWt = WorktreeEntry(path: "/e", branch: "e", state: .running)
        eWt.splitTree = SplitTree(root: .leaf(eLeaf))
        newState.repos[0].worktrees.append(eWt)

        manager.surfaceBudget.noteSelected(
            worktreePath: "/e",
            splitTreesByPath: newState.runningSplitTreesByPath()
        )
        // /a is pruned; /e is head; /b /c /d remain. No evictions fired.
        #expect(manager.surfaceBudget.lru == ["/e", "/d", "/c", "/b"])
    }

    /// Integration coverage for `MEM-1.6` and `MEM-1.7`: drives the
    /// full `WorktreeSurfaceBudget` → `TerminalManager.evictSurface`
    /// capture path with a live `SurfaceHandle`, so that the unit-level
    /// guarantees in `TerminalManagerEvictionTests.swift` and
    /// `SurfaceHandleHostManagedTests.swift` are observed end-to-end.
    @Test func evictThenRecreatePropagatesCachedSize() throws {
        let paths = ["/a", "/b", "/c", "/d", "/e"]
        let (state, leaves) = makeRunningState(paths: paths)
        let manager = TerminalManager(socketPath: "/tmp/graftty-cache-rt-test.sock")
        for (_, leaf) in leaves {
            manager.recordPaneSession(PaneSessionID(), for: leaf)
        }

        // Stand up a live SurfaceHandle for /a so the budget's eviction
        // tick can capture its grid size. The other four worktrees don't
        // need surfaces — they're only there to push /a out of the LRU.
        let leafA = leaves["/a"]!
        let backend = FakeSurfaceHandleZmxBackend()
        let harness = SurfaceHandleTestHarness(surface: fakeSurface())
        harness.sizeStub = ghostty_surface_size_s(
            columns: 144, rows: 50, width_px: 1728, height_px: 800,
            cell_width_px: 12, cell_height_px: 16
        )
        let handle = try #require(SurfaceHandle(
            terminalID: leafA,
            app: fakeApp(),
            worktreePath: "/a",
            socketPath: "/tmp/graftty-cache-rt-test.sock",
            zmxSpawnConfiguration: testSurfaceHandleSpawnConfiguration(),
            surfaceFactory: harness.factory,
            zmxBackendFactory: { _, _, _, _ in backend }
        ))
        manager.insertSurfaceForTesting(handle, for: leafA)

        for path in paths {
            manager.surfaceBudget.noteSelected(
                worktreePath: path,
                splitTreesByPath: state.runningSplitTreesByPath()
            )
        }

        let cached = try #require(manager.evictedGridSize(for: leafA))
        #expect(cached.cols == 144)
        #expect(cached.rows == 50)
        #expect(cached.widthPx == 1728)
        #expect(cached.heightPx == 800)
    }

    @Test("Lazy surface creation allocates only visiblePaneSlots while recording pane sessions for all leaves")
    func createSurfacesRespectsVisibleSlotsFilter() throws {
        _ = NSApplication.shared
        let manager = TerminalManager(socketPath: "/tmp/graftty-lazy-slots-test.sock")
        manager.initialize()
        let stageSlot = PaneSlotID()
        let offStageSlot = PaneSlotID()
        let drawerSlot = PaneSlotID()
        let tree = SplitTree(root: .leaf(stageSlot))
            .inserting(offStageSlot, at: stageSlot, direction: .horizontal)
            .inserting(drawerSlot, at: offStageSlot, direction: .vertical)
        let sessions: [PaneSlotID: PaneSessionID] = [
            stageSlot: PaneSessionID(),
            offStageSlot: PaneSessionID(),
            drawerSlot: PaneSessionID(),
        ]
        var wt = WorktreeEntry(path: "/tmp/lazy-wt", branch: "lazy", state: .running, splitTree: tree)
        wt.paneSessions = sessions
        var layout = WorkspaceLayout<PaneSlotID>()
        layout.addAgent(stageSlot)
        layout.addAgent(offStageSlot)
        layout.stage(stageSlot)
        layout.addTerminal(drawerSlot)
        _ = layout.hideDrawer()
        wt.workspaceLayout = layout

        defer {
            for slot in tree.allLeaves { manager.evictSurface(terminalID: slot, forRetry: true) }
        }

        // Only stageSlot is visible; offStageSlot is in gallery and drawerSlot is in closed drawer.
        #expect(wt.visiblePaneSlots == [stageSlot])
        manager.createSurfaces(
            for: wt.splitTree,
            slots: wt.visiblePaneSlots,
            paneSessions: wt.paneSessions,
            worktreePath: wt.path
        )

        #expect(manager.handle(for: stageSlot) != nil)
        #expect(manager.handle(for: offStageSlot) == nil)
        #expect(manager.handle(for: drawerSlot) == nil)
        // Session metadata is still recorded for every leaf in the split tree.
        #expect(manager.zmxSessionName(for: offStageSlot) != nil)
        #expect(manager.zmxSessionName(for: drawerSlot) != nil)

        // Opening the drawer makes drawerSlot visible and creates its surface on demand.
        _ = wt.workspaceLayout?.openDrawer()
        #expect(wt.visiblePaneSlots == [stageSlot, drawerSlot])
        manager.createSurfaces(
            for: wt.splitTree,
            slots: wt.visiblePaneSlots,
            paneSessions: wt.paneSessions,
            worktreePath: wt.path
        )
        #expect(manager.handle(for: stageSlot) != nil)
        #expect(manager.handle(for: drawerSlot) != nil)
        #expect(manager.handle(for: offStageSlot) == nil)
    }
}
