import Foundation
import GhosttyKit
import Testing
@testable import Graftty
@testable import GrafttyKit

@MainActor
@Suite("WorktreeSurfaceBudget — LRU semantics")
struct WorktreeSurfaceBudgetTests {

    /// Helper: build a `[String: SplitTree]` snapshot with one leaf per path.
    private func singleLeafTrees(_ paths: [String]) -> ([String: SplitTree], [String: PaneSlotID]) {
        var trees: [String: SplitTree] = [:]
        var leaves: [String: PaneSlotID] = [:]
        for path in paths {
            let leaf = PaneSlotID()
            leaves[path] = leaf
            trees[path] = SplitTree(root: .leaf(leaf))
        }
        return (trees, leaves)
    }

    @Test("@spec PERF-1.42: When warm terminal panes exceed the pane budget, the Mac shall evict the least recently used worktree outside open windows.")
    func paneBudgetEvictsBeforeWorktreeBudget() {
        var evicted: [PaneSlotID] = []
        let budget = WorktreeSurfaceBudget(capacity: 4, paneCapacity: 1) { evicted.append($0) }
        let (trees, leaves) = singleLeafTrees(["/a", "/b"])
        budget.noteSelected(worktreePath: "/a", splitTreesByPath: trees)
        budget.noteSelected(worktreePath: "/b", splitTreesByPath: trees)
        #expect(evicted == [leaves["/a"]])
    }

    @Test("@spec PERF-1.46: When estimated background renderer bytes exceed the warm cache budget or macOS signals memory pressure, the Mac shall evict background surfaces while protecting presented worktrees.")
    func largeHiddenRendererAndMemoryPressure() {
        let (trees, leaves) = singleLeafTrees(["shown", "large", "small"])
        var evicted: [PaneSlotID] = []
        let budget = WorktreeSurfaceBudget(byteCapacity: 100, retainedBytes: { $0 == leaves["large"] ? 101 : 10 }) {
            evicted.append($0)
        }
        budget.isPresented = { $0 == "shown" }
        budget.noteSelected(worktreePath: "shown", splitTreesByPath: trees)
        budget.noteCreated(worktreePath: "large", splitTreesByPath: trees)
        budget.noteCreated(worktreePath: "small", splitTreesByPath: trees)
        #expect(evicted == [leaves["large"]])
        budget.trimForMemoryPressure(using: trees)
        #expect(evicted == [leaves["large"], leaves["small"]])
        #expect(budget.lru == ["shown"])
    }

    @Test func freshBudgetEmitsNothingOnFirstSelection() {
        var evicted: [PaneSlotID] = []
        let budget = WorktreeSurfaceBudget(capacity: 4) { evicted.append($0) }
        let (trees, _) = singleLeafTrees(["/a"])
        budget.noteSelected(worktreePath: "/a", splitTreesByPath: trees)
        #expect(evicted.isEmpty)
    }

    @Test func fourDistinctSelectionsEvictNothing() {
        var evicted: [PaneSlotID] = []
        let budget = WorktreeSurfaceBudget(capacity: 4) { evicted.append($0) }
        let (trees, _) = singleLeafTrees(["/a", "/b", "/c", "/d"])
        for path in ["/a", "/b", "/c", "/d"] {
            budget.noteSelected(worktreePath: path, splitTreesByPath: trees)
        }
        #expect(evicted.isEmpty)
    }

    @Test func backgroundCreationEntersAtTailWithoutReorderingSelections() {
        var evicted: [PaneSlotID] = []
        let budget = WorktreeSurfaceBudget(capacity: 4) { evicted.append($0) }
        let (trees, _) = singleLeafTrees(["/a", "/b", "/c", "/d"])
        for path in ["/a", "/b", "/c"] {
            budget.noteSelected(worktreePath: path, splitTreesByPath: trees)
        }

        budget.noteCreated(worktreePath: "/d", splitTreesByPath: trees)

        #expect(budget.lru == ["/c", "/b", "/a", "/d"])
        #expect(evicted.isEmpty)
    }

    @Test func backgroundCreationAtCapacityEvictsItsOwnNeverSelectedSurface() {
        var evicted: [PaneSlotID] = []
        let budget = WorktreeSurfaceBudget(capacity: 4) { evicted.append($0) }
        let (trees, leaves) = singleLeafTrees(["/a", "/b", "/c", "/d", "/e"])
        for path in ["/a", "/b", "/c", "/d"] {
            budget.noteSelected(worktreePath: path, splitTreesByPath: trees)
        }

        budget.noteCreated(worktreePath: "/e", splitTreesByPath: trees)

        #expect(budget.lru == ["/d", "/c", "/b", "/a"])
        #expect(evicted == [leaves["/e"]])
    }

    @Test func fifthDistinctSelectionEvictsOldest() {
        var evicted: [PaneSlotID] = []
        let budget = WorktreeSurfaceBudget(capacity: 4) { evicted.append($0) }
        let (trees, leaves) = singleLeafTrees(["/a", "/b", "/c", "/d", "/e"])
        for path in ["/a", "/b", "/c", "/d", "/e"] {
            budget.noteSelected(worktreePath: path, splitTreesByPath: trees)
        }
        #expect(evicted == [leaves["/a"]])
    }

    @Test("@spec MEM-1.10: While a worktree is displayed in any open macOS window, the application shall keep its terminal surfaces even when the number of open worktrees exceeds the surface budget.")
    func displayedWorktreesSurviveUntilTheirWindowsReleaseThem() {
        var evicted: [PaneSlotID] = []
        let budget = WorktreeSurfaceBudget(capacity: 2) { evicted.append($0) }
        let (trees, leaves) = singleLeafTrees(["/a", "/b", "/c", "/background"])
        var presented: Set<String> = ["/a", "/b", "/c"]
        budget.isPresented = { presented.contains($0) }
        for path in ["/a", "/b", "/c"] {
            budget.noteSelected(worktreePath: path, splitTreesByPath: trees)
        }

        #expect(evicted.isEmpty)
        budget.noteCreated(worktreePath: "/background", splitTreesByPath: trees)
        #expect(evicted == [leaves["/background"]])

        presented.remove("/a")
        budget.trim(using: trees)
        #expect(evicted == [leaves["/background"], leaves["/a"]])
    }

    @Test func reselectingHeadDoesNotEvict() {
        var evicted: [PaneSlotID] = []
        let budget = WorktreeSurfaceBudget(capacity: 4) { evicted.append($0) }
        let (trees, _) = singleLeafTrees(["/a", "/b", "/c", "/d"])
        for path in ["/a", "/b", "/c", "/d", "/a"] {
            budget.noteSelected(worktreePath: path, splitTreesByPath: trees)
        }
        #expect(evicted.isEmpty)
    }

    @Test func reselectingMovesPathToHead_thenFifthEvictsTrueOldest() {
        // Sequence A B C D A E: after A reselect, order is A D C B (head→tail).
        // Selecting E pushes B (the tail) out.
        var evicted: [PaneSlotID] = []
        let budget = WorktreeSurfaceBudget(capacity: 4) { evicted.append($0) }
        let (trees, leaves) = singleLeafTrees(["/a", "/b", "/c", "/d", "/e"])
        for path in ["/a", "/b", "/c", "/d", "/a", "/e"] {
            budget.noteSelected(worktreePath: path, splitTreesByPath: trees)
        }
        #expect(evicted == [leaves["/b"]])
    }

    @Test func selfPruneDropsHeadWhenMissingFromSnapshot() {
        var evicted: [PaneSlotID] = []
        let budget = WorktreeSurfaceBudget(capacity: 4) { evicted.append($0) }
        let (allTrees, _) = singleLeafTrees(["/a", "/b", "/c", "/d", "/e"])
        // Fill to 4 with all paths present
        for path in ["/a", "/b", "/c", "/d"] {
            budget.noteSelected(worktreePath: path, splitTreesByPath: allTrees)
        }
        // Now /a is no longer running — emulate via a snapshot missing /a.
        var without_a = allTrees
        without_a.removeValue(forKey: "/a")
        budget.noteSelected(worktreePath: "/e", splitTreesByPath: without_a)
        // /a was pruned (not evicted) so no callback fired for it; /b /c /d /e fit in 4.
        #expect(evicted.isEmpty)
    }

    @Test func selfPruneDropsTailWhenMissingFromSnapshot() {
        var evicted: [PaneSlotID] = []
        let budget = WorktreeSurfaceBudget(capacity: 4) { evicted.append($0) }
        let (allTrees, _) = singleLeafTrees(["/a", "/b", "/c", "/d", "/e"])
        for path in ["/a", "/b", "/c", "/d"] {
            budget.noteSelected(worktreePath: path, splitTreesByPath: allTrees)
        }
        var without_d = allTrees
        without_d.removeValue(forKey: "/d")
        budget.noteSelected(worktreePath: "/e", splitTreesByPath: without_d)
        #expect(evicted.isEmpty)
    }

    @Test func selfPruneCascadesAllStaleEntries() {
        var evicted: [PaneSlotID] = []
        let budget = WorktreeSurfaceBudget(capacity: 4) { evicted.append($0) }
        let (allTrees, _) = singleLeafTrees(["/a", "/b", "/c", "/d", "/e"])
        for path in ["/a", "/b", "/c", "/d"] {
            budget.noteSelected(worktreePath: path, splitTreesByPath: allTrees)
        }
        let onlyE: [String: SplitTree] = ["/e": allTrees["/e"]!]
        budget.noteSelected(worktreePath: "/e", splitTreesByPath: onlyE)
        #expect(evicted.isEmpty)
    }

    @Test func multiLeafWorktreeEvictsEveryLeaf() {
        let leaf1 = PaneSlotID()
        let leaf2 = PaneSlotID()
        let leaf3 = PaneSlotID()
        let aTree = SplitTree(root: .split(
            SplitTree.Node.Split(
                direction: .horizontal,
                ratio: 0.5,
                left: .leaf(leaf1),
                right: .split(
                    SplitTree.Node.Split(
                        direction: .vertical,
                        ratio: 0.5,
                        left: .leaf(leaf2),
                        right: .leaf(leaf3)
                    )
                )
            )
        ))
        let (otherTrees, _) = singleLeafTrees(["/b", "/c", "/d", "/e"])
        var trees = otherTrees
        trees["/a"] = aTree

        var evicted: [PaneSlotID] = []
        let budget = WorktreeSurfaceBudget(capacity: 4) { evicted.append($0) }
        for path in ["/a", "/b", "/c", "/d", "/e"] {
            budget.noteSelected(worktreePath: path, splitTreesByPath: trees)
        }
        #expect(Set(evicted) == Set([leaf1, leaf2, leaf3]))
    }

    @Test("Hidden surfaces charge zero GPU pixel bytes and compressed scrollback cells so warm Retina panes do not false-evict")
    func hiddenSurfaceEstimatedBytesExcludesSwapchainAndUsesCompressedCells() throws {
        let harness = SurfaceHandleTestHarness(surface: fakeSurface())
        // 3600x2000 Retina pane (28.8 MB swapchain) with 200 cols x 15,000 rows scrollback (24 MB uncompressed).
        harness.sizeStub = ghostty_surface_size_s(
            columns: 200, rows: 60, width_px: 3600, height_px: 2000,
            cell_width_px: 18, cell_height_px: 33
        )
        let slotA = PaneSlotID()
        let slotB = PaneSlotID()
        let handleA = try #require(SurfaceHandle(
            terminalID: slotA, app: fakeApp(), worktreePath: "/a",
            socketPath: "/tmp/graftty-bytes-test.sock", surfaceFactory: harness.factory
        ))
        let handleB = try #require(SurfaceHandle(
            terminalID: slotB, app: fakeApp(), worktreePath: "/b",
            socketPath: "/tmp/graftty-bytes-test.sock", surfaceFactory: harness.factory
        ))
        let scrollbar = ghostty_action_scrollbar_s(total: 15_000, offset: 14_940, len: 60)
        handleA.updateFollowerScrollbar(scrollbar)
        handleB.updateFollowerScrollbar(scrollbar)

        // Visible: BGRA backing buffer (3600*2000*4 = 28.8 MB) + 200*15000*8 (24 MB) = 52.8 MB.
        handleA.setVisible(true)
        #expect(handleA.estimatedRendererBytes == 3600 * 2000 * 4 + 200 * 15_000 * 8)

        // Hidden: 0 GPU pixel bytes + compressed cells (200*15000*2 = 6 MB).
        handleA.setVisible(false)
        handleB.setVisible(false)
        #expect(handleA.estimatedRendererBytes == 200 * 15_000 * 2)
        #expect(handleB.estimatedRendererBytes == 200 * 15_000 * 2)

        // Two hidden Retina panes (~12 MB total) stay far below the 96 MB warm cache budget.
        let (trees, _) = singleLeafTrees(["/shown"])
        var allTrees = trees
        allTrees["/a"] = SplitTree(root: .leaf(slotA))
        allTrees["/b"] = SplitTree(root: .leaf(slotB))
        let handles: [PaneSlotID: SurfaceHandle] = [slotA: handleA, slotB: handleB]
        var evicted: [PaneSlotID] = []
        let budget = WorktreeSurfaceBudget(retainedBytes: { handles[$0]?.estimatedRendererBytes }) {
            evicted.append($0)
        }
        budget.isPresented = { $0 == "/shown" }
        budget.noteSelected(worktreePath: "/a", splitTreesByPath: allTrees)
        budget.noteSelected(worktreePath: "/b", splitTreesByPath: allTrees)
        budget.noteSelected(worktreePath: "/shown", splitTreesByPath: allTrees)
        #expect(evicted.isEmpty)
    }

    @Test("Deferred selection eviction skips synchronous eviction, staggers at most one surface per turn, and cancels on reselect")
    func deferredEvictionStaggersAndRespectsReselect() async throws {
        let leafA1 = PaneSlotID()
        let leafA2 = PaneSlotID()
        let leafA3 = PaneSlotID()
        let treeA = SplitTree(root: .split(.init(
            direction: .horizontal, ratio: 0.5,
            left: .leaf(leafA1),
            right: .split(.init(direction: .vertical, ratio: 0.5, left: .leaf(leafA2), right: .leaf(leafA3)))
        )))
        let (otherTrees, _) = singleLeafTrees(["/b", "/c"])
        var trees = otherTrees
        trees["/a"] = treeA

        var evicted: [PaneSlotID] = []
        var firstEvictedContinuation: CheckedContinuation<Void, Never>?
        var presented: Set<String> = ["/c"]
        let budget = WorktreeSurfaceBudget(
            capacity: 2,
            evictionGracePeriod: .milliseconds(30),
            evictionStaggerDelay: .milliseconds(150),
            retainedBytes: { _ in 1024 },
            onEvict: { leaf in
                evicted.append(leaf)
                if let cont = firstEvictedContinuation {
                    firstEvictedContinuation = nil
                    cont.resume()
                }
            }
        )
        budget.isPresented = { presented.contains($0) }
        budget.noteSelected(worktreePath: "/a", splitTreesByPath: trees, deferEviction: true)
        budget.noteSelected(worktreePath: "/b", splitTreesByPath: trees, deferEviction: true)
        budget.noteSelected(worktreePath: "/c", splitTreesByPath: trees, deferEviction: true)

        // Immediately after selection, LRU is updated and NO surfaces were evicted synchronously.
        #expect(budget.lru == ["/c", "/b", "/a"])
        #expect(evicted.isEmpty)

        // Wake immediately on the first eviction and verify at most one leaf evicted on that turn.
        await withCheckedContinuation { cont in
            if !evicted.isEmpty { cont.resume() } else { firstEvictedContinuation = cont }
        }
        #expect(evicted.count == 1)

        // Reselect /a mid-stagger: remaining leaves of /a must NOT be evicted
        // (even though /b may be evicted after the grace period to satisfy capacity: 2).
        let leavesOfA: Set<PaneSlotID> = [leafA1, leafA2, leafA3]
        presented = ["/a"]
        budget.noteSelected(worktreePath: "/a", splitTreesByPath: trees, deferEviction: true)
        try await Task.sleep(for: .milliseconds(200))
        #expect(evicted.filter { leavesOfA.contains($0) }.count == 1)
        #expect(budget.lru.first == "/a")

        // Now move /a back to background behind /b and /c and let staggered eviction finish all leaves of /a.
        presented = ["/c"]
        budget.noteSelected(worktreePath: "/b", splitTreesByPath: trees, deferEviction: true)
        budget.noteSelected(worktreePath: "/c", splitTreesByPath: trees, deferEviction: true)
        let finishDeadline = ContinuousClock.now + .seconds(3)
        while budget.lru.contains("/a"), ContinuousClock.now < finishDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!budget.lru.contains("/a"))
        #expect(Set([leafA1, leafA2, leafA3]).isSubset(of: Set(evicted)))
    }

    @Test("Memory pressure cancels deferred grace period and evicts synchronously")
    func memoryPressureOverridesDeferredGracePeriod() {
        let (trees, leaves) = singleLeafTrees(["/a", "/b", "/c"])
        var evicted: [PaneSlotID] = []
        let budget = WorktreeSurfaceBudget(
            capacity: 2,
            evictionGracePeriod: .seconds(60),
            onEvict: { evicted.append($0) }
        )
        budget.isPresented = { $0 == "/c" }
        budget.noteSelected(worktreePath: "/a", splitTreesByPath: trees, deferEviction: true)
        budget.noteSelected(worktreePath: "/b", splitTreesByPath: trees, deferEviction: true)
        budget.noteSelected(worktreePath: "/c", splitTreesByPath: trees, deferEviction: true)
        #expect(evicted.isEmpty)

        budget.trimForMemoryPressure(using: trees)
        #expect(Set(evicted) == Set([leaves["/a"]!, leaves["/b"]!]))
        #expect(budget.lru == ["/c"])
    }
}
