import AppKit
import Combine
import CoreGraphics
import Foundation
import GrafttyProtocol
import GrafttyRemoteClient
import GrafttyTestSupport
import SwiftUI
import Testing

@testable import Graftty
@testable import GrafttyKit

@Suite("Remote worktree viewer mutation queue")
@MainActor
struct RemoteWorktreeViewerControllerTests {
    @Test("@spec REMOTE-24.17: If a remote terminal surface cannot be created, then the viewer shall close the newly opened socket before scheduling a retry.")
    func rejectedSurfaceClosesItsSocket() async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"), failingCreates: 1)
        let socket = try #require(viewer.model.sockets.first)
        #expect(socket.didClose)
        #expect(viewer.clock.requested.contains(.milliseconds(750)))
        viewer.clock.fire(.milliseconds(750))
        await viewer.settle()
        #expect(viewer.surfaces.liveTerminal(forSession: "a") != nil)
    }

    @Test("@spec PORTS-5.94: While this Mac controls attached panes of a directly connected Mac, the application shall count each of them, hidden or visible, with its current turn as controlled, and shall stop counting it when another display takes control or the pane closes.")
    func reportsControlledPanes() async throws {
        let surfaces = FakeViewerSurfaces()
        surfaces.runsBackends = true
        let viewer = try await ViewerHarness.opened(layout: .split(.leaf("a"), .leaf("b")), surfaces: surfaces)
        defer { surfaces.backends.values.forEach { $0.close(); $0.surfaceWasFreed() } }
        let clientIDs = surfaces.createdDisplayClientIDs
        let sockets = viewer.model.sockets
        #expect(viewer.controller.controlledPanes.isEmpty)
        func deliver(_ index: Int, owner: DisplayClientID, epoch: UInt64) async throws {
            let reports = viewer.model.controlReports.count
            sockets[index].deliver(.text(WebControlEnvelope.ownership(try DisplayOwnershipSnapshot(
                sessionName: sockets[index].sessionName, ownerClientID: owner, ownerKind: .mac,
                grid: DisplayGrid(cols: 80, rows: 24), epoch: epoch, revision: epoch
            )).encoded()))
            for _ in 0..<400 where viewer.model.controlReports.count == reports { try await Task.sleep(for: .milliseconds(5)) }
            #expect(viewer.model.controlReports.count == reports + 1)
        }
        func pane(_ index: Int, _ epoch: UInt64) -> ControlledPane {
            ControlledPane(worktree: ViewerHarness.path, session: sockets[index].sessionName, epoch: epoch)
        }
        try await deliver(0, owner: clientIDs[0], epoch: 4)
        #expect(viewer.controller.controlledPanes == [viewer.identity: [pane(0, 4)]])
        try await deliver(1, owner: clientIDs[1], epoch: 9)
        #expect(viewer.model.controlReports.last == [viewer.identity: [pane(0, 4), pane(1, 9)]])
        surfaces.backends[sockets[0].sessionName]?.setRendererVisible(false)
        #expect(viewer.controller.controlledPanes == [viewer.identity: [pane(0, 4), pane(1, 9)]])
        try await deliver(0, owner: DisplayClientID("other"), epoch: 5)
        #expect(viewer.controller.controlledPanes == [viewer.identity: [pane(1, 9)]])
        surfaces.backends[sockets[1].sessionName]?.close()
        #expect(viewer.controller.controlledPanes.isEmpty)
    }

    @Test("@spec PORTS-5.95: While a pane reaches this Mac through another Mac, the application shall not list offers for it.")
    func relayedPanesAreNotCounted() async throws {
        let surfaces = FakeViewerSurfaces()
        surfaces.runsBackends = true
        let origin = WorktreeOrigin(deviceID: .init(value: "worker"), deviceLabel: "Worker", relayDepth: 1)
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"), surfaces: surfaces, origin: origin)
        defer { surfaces.backends.values.forEach { $0.close(); $0.surfaceWasFreed() } }
        let backend = try #require(surfaces.backends["a"])
        try #require(viewer.model.sockets.first).deliver(.text(WebControlEnvelope.ownership(try DisplayOwnershipSnapshot(
            sessionName: "a", ownerClientID: surfaces.createdDisplayClientIDs[0], ownerKind: .mac,
            grid: DisplayGrid(cols: 80, rows: 24), epoch: 1, revision: 1
        )).encoded()))
        for _ in 0..<400 where backend.controlEpoch == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(backend.controlEpoch == 1)
        #expect(viewer.controller.controlledPanes.isEmpty)
    }

    @Test("@spec REMOTE-33.47: When the saved host a window is showing is removed, the application shall clear that window's remote selection and return it to local content.")
    func removedHostClearsSelection() async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"))
        #expect(viewer.controller.selectedRemoteIdentity == viewer.identity)
        #expect(viewer.controller.selectedRemoteWorktreePath == ViewerHarness.path)
        #expect(viewer.surfaces.liveTerminal(forSession: "a") != nil)
        viewer.model.savedRemoteMacs = []
        #expect(viewer.controller.selectedRemoteIdentity == nil)
        #expect(viewer.controller.selectedRemoteWorktreePath == nil)
        #expect(viewer.surfaces.liveTerminal(forSession: "a") == nil)
    }

    @Test("A saved-host list change that leaves the selected host saved does not publish")
    func unrelatedSavedListChangeDoesNotPublish() async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"))
        var publishes = 0
        let sub = viewer.controller.objectWillChange.sink { publishes += 1 }
        let other = RemoteMac(
            id: RemoteDeviceID(value: "other-mac"), label: "Other Mac",
            fingerprint: try RemoteIdentityFingerprint(rawBytes: Data(repeating: 0x33, count: 32)),
            lastKnownBaseURL: nil, addedAt: Date(timeIntervalSince1970: 1_700_000_000))
        viewer.model.savedRemoteMacs = [viewer.mac, other]
        #expect(publishes == 0)
        #expect(viewer.controller.selectedRemoteIdentity == viewer.identity)
        _ = sub
    }

    @Test("@spec REMOTE-24.18: While a legacy split waits for a pane snapshot, the viewer shall continue sending pane mutations for other worktrees.")
    func legacySplitDoesNotBlockAnotherWorktree() async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"))
        let row = try #require(viewer.model.worktreePanesByRemote[viewer.identity]?.first)
        let other = row.with(path: "/repo/other", layout: Layout.leaf("b").node)
        viewer.model.worktreePanesByRemote = [viewer.identity: [row, other]]
        viewer.surfaces.send(.split(.right), from: try viewer.terminal("a"))
        try await viewer.answer(0, .ok)
        viewer.controller.selectRemoteWorktree(viewer.mac, worktreePath: other.path, acknowledging: false)
        await viewer.settle()
        viewer.surfaces.send(.close, from: try viewer.terminal("b"))
        await viewer.settle()
        #expect(viewer.model.requests == [.split(target: "a", direction: .right), .close(target: "b", confirmIfRunning: true)])
        if viewer.model.requests.count == 2 { try await viewer.answer(1, .ok) }
        viewer.clock.fire(.seconds(10))
        await viewer.settle()
    }

    @Test("@spec REMOTE-24.19: When a remote workspace disappears after another worktree registers its pane commands, the viewer shall retain the newer worktree's command handler.")
    func lateDisappearanceKeepsTheNewWorkspaceHandler() async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"))
        let row = try #require(viewer.model.worktreePanesByRemote[viewer.identity]?.first)
        let other = row.with(path: "/repo/other", layout: Layout.leaf("b").node)
        viewer.model.worktreePanesByRemote = [viewer.identity: [row, other]]
        let originalKey = RemoteWorktreeViewerController.WorktreeKey(identity: viewer.identity, worktreePath: row.path)
        let otherKey = RemoteWorktreeViewerController.WorktreeKey(identity: viewer.identity, worktreePath: other.path)
        viewer.controller.setWorkspaceCommandHandler(for: originalKey) { _, _ in false }
        viewer.controller.selectRemoteWorktree(viewer.mac, worktreePath: other.path, acknowledging: false)
        await viewer.settle()
        var handled = false
        viewer.controller.setWorkspaceCommandHandler(for: otherKey) { _, _ in handled = true; return true }
        viewer.controller.clearWorkspaceCommandHandler(for: originalKey)
        viewer.surfaces.send(.equalize, from: try viewer.terminal("b"))
        #expect(handled)
    }

    @Test("@spec REMOTE-24.20: When the Mac viewer tears down its surfaces, the application shall cancel outstanding pane RPCs and their deadlines.")
    func tearingDownCancelsPaneRequests() async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"))
        viewer.surfaces.send(.split(.right), from: try viewer.terminal("a"))
        try await viewer.until("pane-control request is sent") { viewer.model.requests.count == 1 }
        viewer.controller.destroyAllRemoteSurfaces()
        viewer.clock.fire(.seconds(30))
        await viewer.settle()
        #expect(viewer.model.operationTasks[0].isCancelled)
        #expect(viewer.errors.messages.isEmpty)
        try await viewer.answer(0, .error(code: "conflict", message: "stale"))
        #expect(viewer.errors.messages.isEmpty)
    }

    @Test("@spec LAYOUT-2.280: If a remote resize update describes different pane leaves or positions, then the viewer shall retain the device-local geometry.")
    func resizeRequiresMatchingPanePositions() {
        let first = UUID(), second = UUID(), a = PaneSlotID(), b = PaneSlotID()
        let old = WorkspaceLayout<String>.Node.split(vertical: false, ratio: 0.5, first: .group(first), second: .group(second))
        let slots = [first: a, second: b]
        let matching = SplitTree.Node.split(.init(direction: .horizontal, ratio: 0.65, left: .leaf(a), right: .leaf(b)))
        let swapped = SplitTree.Node.split(.init(direction: .horizontal, ratio: 0.65, left: .leaf(b), right: .leaf(a)))
        let replaced = SplitTree.Node.split(.init(direction: .horizontal, ratio: 0.65, left: .leaf(a), right: .leaf(PaneSlotID())))
        #expect(RemoteWorkspaceContentView.resizedNode(old, matching: matching, slots: slots)
            == .split(vertical: false, ratio: 0.65, first: .group(first), second: .group(second)))
        #expect(RemoteWorkspaceContentView.resizedNode(old, matching: swapped, slots: slots) == nil)
        #expect(RemoteWorkspaceContentView.resizedNode(old, matching: replaced, slots: slots) == nil)
    }

    @Test("@spec LAYOUT-2.281: When a remote Mac restores focus to a tab showing Chat, the viewer shall keep terminal input away from that tab and shall focus a different terminal when it becomes visible and selected.")
    func focusesOnlyTheSelectedVisibleTerminal() async throws {
        let viewer = try await ViewerHarness.opened(layout: .split(.leaf("a"), .leaf("b")))
        let a = try viewer.terminal("a"), b = try viewer.terminal("b")
        let key = RemoteWorktreeViewerController.WorktreeKey(identity: viewer.identity, worktreePath: ViewerHarness.path)
        viewer.controller.focusWorkspaceContent("a", for: key)
        viewer.controller.setWorkspaceVisibleSessions([], identity: key.identity, worktreePath: key.worktreePath)
        viewer.surfaces.focused = nil
        viewer.publish(.split(.leaf("a"), .leaf("b")))
        await viewer.settle()
        #expect(viewer.controller.selectedRemotePaneSessionName == "a")
        #expect(viewer.surfaces.focused == nil)

        viewer.controller.focusTerminal(b)
        #expect(viewer.surfaces.focused == nil)
        viewer.controller.setWorkspaceVisibleSessions(["b"], identity: key.identity, worktreePath: key.worktreePath)
        await viewer.settle()
        #expect(viewer.surfaces.focused == b)
        #expect(viewer.surfaces.visibility[a] == false)
    }

    @Test("@spec REMOTE-24.24: If a terminal open finishes after its viewer is released, then the application shall close the socket without retaining the viewer or creating a surface.")
    func terminalOpenDoesNotKeepTheViewerAlive() async throws {
        var harness: ViewerHarness? = try await ViewerHarness.opened(layout: .leaf("a"))
        let model = try #require(harness?.model)
        let surfaces = try #require(harness?.surfaces)
        weak var released: RemoteWorktreeViewerController?
        released = harness?.controller
        model.holdNextTerminalOpen = true
        harness?.controller.destroyAllRemoteSurfaces()
        harness?.publish(.leaf("a"))
        try await harness?.until("terminal open is suspended") { model.heldTerminalOpen != nil }
        harness = nil
        #expect(released == nil)
        model.heldTerminalOpen?.resume()
        model.heldTerminalOpen = nil
        for _ in 0..<2_000 where model.sockets.last?.didClose != true { await Task.yield() }
        #expect(model.sockets.count == 2)
        #expect(model.sockets.last?.didClose == true)
        #expect(surfaces.live.isEmpty)
    }

    @Test("A Mac viewer forwards the controlling source grid before opening the remote terminal")
    func forwardsStartupGridBeforeCreatingRemoteSurface() async throws {
        let surfaces = FakeViewerSurfaces()
        let expected = try DisplayGrid(cols: 117, rows: 43)
        surfaces.startupGrid = expected
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"), surfaces: surfaces)
        #expect(viewer.model.startupGrids == [expected])
        #expect(surfaces.live.count == 1)
    }
    @Test("@spec REMOTE-24.16: When the viewer returns to a remote worktree without naming a pane, it shall focus the session last selected in that worktree's workspace rather than the worktree's first pane.")
    func returningToWorktreeRestoresLastSelectedSession() async throws {
        let viewer = try await ViewerHarness.opened(layout: .split(.leaf("a"), .leaf("b")))
        let row = try #require(viewer.model.worktreePanesByRemote[viewer.identity]?.first)
        var layout = viewer.controller.workspaceLayout(identity: viewer.identity, worktree: row)
        layout.select("b")
        viewer.controller.saveWorkspaceLayout(layout, identity: viewer.identity, worktreePath: row.path)
        let other = row.with(path: "/repo/other", layout: Layout.split(.leaf("c"), .leaf("d")).node)
        viewer.model.worktreePanesByRemote = [viewer.identity: [row, other]]
        viewer.controller.reconcile(worktreePanesByRemote: viewer.model.worktreePanesByRemote)
        viewer.controller.selectRemoteWorktree(viewer.mac, worktreePath: other.path, acknowledging: false)
        await viewer.settle()
        #expect(viewer.controller.selectedRemotePaneSessionName == "c")
        viewer.controller.selectRemoteWorktree(viewer.mac, worktreePath: row.path, acknowledging: false)
        await viewer.settle()
        #expect(viewer.controller.selectedRemotePaneSessionName == "b")
        #expect(viewer.controller.focusedTerminalID == viewer.surfaces.liveTerminal(forSession: "b"))
    }

    @Test("@spec REMOTE-13.54: When a Mac selects a worktree relayed by its paired intermediary, the viewer shall display its terminal layout and send pane commands using that intermediary's session identifiers.")
    func downstreamWorktreeOpensThroughIntermediary() async throws {
        let downstream = WorktreeOrigin(deviceID: .init(value: "worker"), deviceLabel: "Worker", relayDepth: 1)
        let viewer = try await ViewerHarness.opened(layout: .leaf("relayed-pane"), origin: downstream)
        #expect(viewer.controller.selectedWorktreeSnapshot?.origin == downstream)
        let terminal = try viewer.terminal("relayed-pane")
        viewer.surfaces.send(.close, from: terminal)
        await viewer.settle()
        #expect(viewer.model.requests == [.close(target: "relayed-pane", confirmIfRunning: true)])
        try await viewer.answer(0, .ok)
    }

    @Test func sidebarReadDoesNotSuppressPersistingNewlyDiscoveredTabs() async throws {
        let viewer = try await ViewerHarness.opened(layout: .split(.leaf("a"), .leaf("b")))
        let defaults = try #require(UserDefaults(suiteName: "RemoteWorkspaceReadSave-\(UUID())"))
        let original = try #require(viewer.model.worktreePanesByRemote[viewer.identity]?.first)
        let row = original.with(agents: [
            .init(id: "a", name: "A", provider: "codex", status: "running", sessionName: "a"),
            .init(id: "b", name: "B", provider: "codex", status: "running", sessionName: "b")
        ])
        let controller = RemoteWorktreeViewerController(model: viewer.model, surfaces: viewer.surfaces,
            workspaceDefaults: defaults)
        let onlyA = row.with(layout: .leaf(sessionName: "a", title: "A", attentionText: nil, isBusy: false, attentionSource: nil),
            agents: Array(row.agents!.prefix(1)))
        controller.saveWorkspaceLayout(controller.workspaceLayout(identity: viewer.identity, worktree: onlyA),
            identity: viewer.identity, worktreePath: row.path)
        let discovered = controller.workspaceLayout(identity: viewer.identity, worktree: row)
        controller.saveWorkspaceLayout(discovered, identity: viewer.identity, worktreePath: row.path)
        let completed = onlyA.with(agents: [
            row.agents![0],
            .init(id: "b", name: "B", provider: "codex", status: "closed", sessionName: nil, retainedSessionName: "b")
        ])
        let restored = RemoteWorktreeViewerController(model: viewer.model, surfaces: viewer.surfaces,
            workspaceDefaults: defaults)
        #expect(restored.workspaceLayout(identity: viewer.identity, worktree: completed).canvasSessions == ["a", "b"])
    }

    @Test func legacyWorkspaceOrderMigratesWithoutSharingAnotherFingerprint() async throws {
        let viewer = try await ViewerHarness.opened(layout: .split(.leaf("a"), .leaf("b")))
        let defaults = try #require(UserDefaults(suiteName: "RemoteWorkspaceMigration-\(UUID())"))
        let original = try #require(viewer.model.worktreePanesByRemote[viewer.identity]?.first)
        let row = original.with(agents: [
            .init(id: "a", name: "A", provider: "codex", status: "running", sessionName: "a"),
            .init(id: "b", name: "B", provider: "codex", status: "running", sessionName: "b")
        ])
        var legacy = WorkspaceLayout<String>.initial(for: row)
        legacy.moveTab("b", relativeTo: "a", after: false)
        let oldKey = "remote.workspace.\(viewer.identity).\(row.path)"
        defaults.set(try JSONEncoder().encode(legacy), forKey: oldKey)
        let controller = RemoteWorktreeViewerController(model: viewer.model, surfaces: viewer.surfaces,
            workspaceDefaults: defaults)
        #expect(controller.workspaceLayout(identity: viewer.identity, worktree: row) == legacy)
        #expect(defaults.data(forKey: oldKey) == nil)
        let other = RemoteMacIdentity(id: viewer.identity.id,
            fingerprint: try .init(rawBytes: Data(repeating: 0x44, count: 32)))
        #expect(controller.workspaceLayout(identity: other, worktree: row).groups.first?.sessions == ["a", "b"])
    }

    @Test func sidebarOrderPublishesLocallyAndRestoresPerHost() async throws {
        let viewer = try await ViewerHarness.opened(layout: .split(.leaf("a"), .leaf("b")))
        let defaults = try #require(UserDefaults(suiteName: "RemoteWorkspaceOrder-\(UUID())"))
        let original = try #require(viewer.model.worktreePanesByRemote[viewer.identity]?.first)
        let row = original.with(agents: [
            .init(id: "a", name: "A", provider: "codex", status: "running", sessionName: "a"),
            .init(id: "b", name: "B", provider: "claude", status: "running", sessionName: "b")
        ])
        let controller = RemoteWorktreeViewerController(model: viewer.model, surfaces: viewer.surfaces,
            workspaceDefaults: defaults)
        var workspace = controller.workspaceLayout(identity: viewer.identity, worktree: row)
        let moved = workspace.moveTab("b", relativeTo: "a", after: false)
        #expect(moved)
        var changes = 0
        let subscription = controller.objectWillChange.sink { changes += 1 }
        defer { subscription.cancel() }
        controller.saveWorkspaceLayout(workspace, identity: viewer.identity, worktreePath: row.path)
        #expect(changes == 1)
        #expect(controller.workspaceLayout(identity: viewer.identity, worktree: row).groups.first?.sessions == ["b", "a"])
        controller.saveWorkspaceLayout(workspace, identity: viewer.identity, worktreePath: row.path)
        #expect(changes == 1)
        let restored = RemoteWorktreeViewerController(model: viewer.model, surfaces: viewer.surfaces,
            workspaceDefaults: defaults)
        #expect(restored.workspaceLayout(identity: viewer.identity, worktree: row) == workspace)
        let otherHost = RemoteMacIdentity(id: viewer.identity.id,
            fingerprint: try .init(rawBytes: Data(repeating: 0x44, count: 32)))
        #expect(restored.workspaceLayout(identity: otherHost, worktree: row).groups.first?.sessions == ["a", "b"])
    }

    @Test("@spec LAYOUT-2.183: When a remote worktree is selected again from its sidebar rows, the application shall preserve its current agent tab.")
    func sidebarReselectionKeepsCurrentAgent() async throws {
        let viewer = try await ViewerHarness.opened(layout: .split(.leaf("a"), .leaf("b")))
        viewer.controller.selectRemotePane(viewer.mac, worktreePath: ViewerHarness.path, sessionName: "b", acknowledging: false)
        await viewer.settle()
        viewer.controller.selectRemoteWorktree(viewer.mac, worktreePath: ViewerHarness.path, acknowledging: false)
        await viewer.settle()
        #expect(viewer.controller.selectedRemotePaneSessionName == "b")
    }

    @Test("@spec LAYOUT-2.170: When a remote workspace restores app visibility, the application shall show only that host's device-local selected sessions and keep hidden tabs hidden.")
    func workspaceVisibilitySurvivesAppUnhide() async throws {
        let viewer = try await ViewerHarness.opened(layout: .split(.leaf("a"), .leaf("b")))
        let a = try viewer.terminal("a"), b = try viewer.terminal("b")
        viewer.controller.setWorkspaceVisibleSessions(["b"], identity: viewer.identity, worktreePath: ViewerHarness.path)
        _ = viewer.controller.setAppVisible(false)
        #expect(viewer.surfaces.visibility[a] == false)
        #expect(viewer.surfaces.visibility[b] == false)
        _ = viewer.controller.setAppVisible(true)
        await viewer.settle()
        #expect(viewer.surfaces.visibility[a] == false)
        #expect(viewer.surfaces.visibility[b] == true)
    }

    @Test("@spec REMOTE-36.16: When a Mac selects a remote worktree, the viewer shall attach SSH terminal sessions lazily for visible panes rather than unmounted gallery tabs or closed-drawer shells, and shall thread initial bundled hello, which declares that this Mac opens links, and visibility into each remote terminal open.")
    func hiddenGalleryAndDrawerPanesAttachLazilyWithBundledHello() async throws {
        let surfaces = FakeViewerSurfaces()
        surfaces.startupGrid = try DisplayGrid(cols: 110, rows: 36)
        let harness = try ViewerHarness(surfaces: surfaces)
        let row = WorktreePanes(
            path: ViewerHarness.path,
            displayName: "feature",
            repoDisplayName: "graftty",
            displayBranch: "feature",
            state: .running,
            isMainCheckout: false,
            prBadge: nil,
            stats: nil,
            attentionText: nil,
            layout: Layout.split(.split(.leaf("agent-a"), .leaf("agent-b")), .leaf("drawer-sh")).node,
            agents: [
                .init(id: "1", name: "Agent A", provider: "codex", status: "running", sessionName: "agent-a"),
                .init(id: "2", name: "Agent B", provider: "claude", status: "running", sessionName: "agent-b"),
            ]
        )
        // Save a layout where agent-a is on stage, agent-b is hidden in the gallery, and drawer-sh is in the closed drawer.
        var layout = harness.controller.workspaceLayout(identity: harness.identity, worktree: row)
        layout.select("agent-a")
        layout.drawerVisible = false
        harness.controller.saveWorkspaceLayout(layout, identity: harness.identity, worktreePath: row.path)

        harness.model.worktreePanesByRemote = [harness.identity: [row]]
        harness.controller.reconcile(worktreePanesByRemote: harness.model.worktreePanesByRemote)
        harness.controller.selectRemoteWorktree(harness.mac, worktreePath: row.path, acknowledging: false)
        await harness.settle()

        // Only agent-a is visible — agent-b and drawer-sh must NOT open SSH sessions yet!
        #expect(harness.model.openedTerminalRequests.map(\.sessionName) == ["agent-a"])
        #expect(surfaces.liveTerminal(forSession: "agent-a") != nil)
        #expect(surfaces.liveTerminal(forSession: "agent-b") == nil)
        #expect(surfaces.liveTerminal(forSession: "drawer-sh") == nil)
        let firstOpen = try #require(harness.model.openedTerminalRequests.first)
        #expect(firstOpen.hello?.kind == .mac)
        #expect(firstOpen.hello?.visible == true)
        #expect(firstOpen.hello?.opensLinks == true)
        #expect(firstOpen.hello?.cols == 110 && firstOpen.hello?.rows == 36)
        #expect(firstOpen.visibility == .visible)
        #expect(surfaces.createdDisplayClientIDs.first == firstOpen.hello?.clientID)

        // Switching to agent-b lazily opens agent-b and hides agent-a without destroying it.
        harness.controller.setWorkspaceVisibleSessions(["agent-b"], identity: harness.identity, worktreePath: row.path)
        await harness.settle()
        #expect(harness.model.openedTerminalRequests.map(\.sessionName) == ["agent-a", "agent-b"])
        let aSlot = try #require(surfaces.liveTerminal(forSession: "agent-a"))
        let bSlot = try #require(surfaces.liveTerminal(forSession: "agent-b"))
        #expect(surfaces.visibility[aSlot] == false)
        #expect(surfaces.visibility[bSlot] == true)
        #expect(surfaces.liveTerminal(forSession: "drawer-sh") == nil)

        // Opening the drawer lazily attaches drawer-sh too.
        harness.controller.setWorkspaceVisibleSessions(["agent-b", "drawer-sh"], identity: harness.identity, worktreePath: row.path)
        await harness.settle()
        #expect(harness.model.openedTerminalRequests.map(\.sessionName) == ["agent-a", "agent-b", "drawer-sh"])
        #expect(surfaces.liveTerminal(forSession: "drawer-sh") != nil)
    }

    @Test("@spec REMOTE-36.17: While switching between remote worktrees or to local worktrees on Mac, the viewer shall retain a bounded LRU of recent remote worktree surfaces transitioned to hidden visibility instead of destroying them immediately, and on eviction or sleep shall call closeAfterPause and retain each pane's resume cursor for fast reattachment.")
    func warmRemoteRetentionEvictsLRUWithPauseAndRetainsResumeCursor() async throws {
        let surfaces = FakeViewerSurfaces()
        let harness = try ViewerHarness(surfaces: surfaces, warmWorktreeCapacity: 2, warmPaneCapacity: 4)
        let baseRow = WorktreePanes(
            path: "/repo/wt1",
            displayName: "wt1",
            repoDisplayName: "graftty",
            displayBranch: "wt1",
            state: .running,
            isMainCheckout: false,
            prBadge: nil,
            stats: nil,
            attentionText: nil,
            layout: Layout.leaf("s1").node
        )
        let wt1 = baseRow
        let wt2 = baseRow.with(path: "/repo/wt2", layout: Layout.leaf("s2").node)
        let wt3 = baseRow.with(path: "/repo/wt3", layout: Layout.leaf("s3").node)
        harness.model.worktreePanesByRemote = [harness.identity: [wt1, wt2, wt3]]
        harness.controller.reconcile(worktreePanesByRemote: harness.model.worktreePanesByRemote)

        // Select wt1 -> opens s1.
        harness.controller.selectRemoteWorktree(harness.mac, worktreePath: wt1.path, acknowledging: false)
        await harness.settle()
        let s1 = try #require(surfaces.liveTerminal(forSession: "s1"))
        let expectedCursor = TerminalResumeCursor(incarnation: 11, mutationEpoch: 2, lastSeq: 512)
        surfaces.pauseCursors[s1] = expectedCursor

        // Switch to wt2 -> wt1 stays warm & hidden, NOT destroyed!
        harness.controller.selectRemoteWorktree(harness.mac, worktreePath: wt2.path, acknowledging: false)
        await harness.settle()
        #expect(surfaces.hasRemoteSurface(s1), "wt1 must remain warm within capacity")
        #expect(surfaces.visibility[s1] == false)
        let s2 = try #require(surfaces.liveTerminal(forSession: "s2"))
        #expect(surfaces.visibility[s2] == true)

        // Leave for local selection -> wt1 & wt2 remain warm & hidden!
        harness.controller.leaveForLocalSelection()
        #expect(surfaces.hasRemoteSurface(s1))
        #expect(surfaces.hasRemoteSurface(s2))
        #expect(surfaces.visibility[s2] == false)

        // Return to wt2 -> reuses existing warm surface with ZERO new terminal open!
        let opensBeforeReturn = harness.model.openedTerminalRequests.count
        harness.controller.selectRemoteWorktree(harness.mac, worktreePath: wt2.path, acknowledging: false)
        await harness.settle()
        #expect(harness.model.openedTerminalRequests.count == opensBeforeReturn)
        #expect(surfaces.visibility[s2] == true)

        // Switch to wt3 -> exceeds capacity (2), evicting LRU wt1 via pauseAndDestroySurface!
        harness.controller.selectRemoteWorktree(harness.mac, worktreePath: wt3.path, acknowledging: false)
        await harness.settle()
        #expect(!surfaces.hasRemoteSurface(s1), "LRU worktree wt1 must be evicted when capacity is exceeded")
        #expect(surfaces.pausedAndDestroyed.contains(s1))
        #expect(surfaces.hasRemoteSurface(s2), "More-recent wt2 stays warm")
        #expect(surfaces.liveTerminal(forSession: "s3") != nil)

        // Returning to evicted wt1 passes the saved resume cursor!
        harness.controller.selectRemoteWorktree(harness.mac, worktreePath: wt1.path, acknowledging: false)
        await harness.settle()
        let reopenedS1 = try #require(harness.model.openedTerminalRequests.last)
        #expect(reopenedS1.sessionName == "s1")
        #expect(reopenedS1.resume == expectedCursor)

        // Sleep suspends all remaining surfaces with pauseAndDestroySurface, preserves workspaceCommands and cursors.
        let wt1Key = RemoteWorktreeViewerController.WorktreeKey(identity: harness.identity, worktreePath: wt1.path)
        var workspaceCommandHandled = false
        harness.controller.setWorkspaceCommandHandler(for: wt1Key) { _, _ in
            workspaceCommandHandled = true
            return true
        }
        let s1Reopened = try #require(surfaces.liveTerminal(forSession: "s1"))
        let sleepCursor = TerminalResumeCursor(incarnation: 11, mutationEpoch: 5, lastSeq: 900)
        surfaces.pauseCursors[s1Reopened] = sleepCursor
        harness.controller.suspendForSleep()
        #expect(surfaces.live.isEmpty)
        #expect(surfaces.pausedAndDestroyed.contains(s1Reopened))

        // Waking up reopens selected wt1 with the sleep resume cursor AND retains workspaceCommands!
        harness.controller.resumeAfterWake()
        await harness.settle()
        let wokenS1 = try #require(harness.model.openedTerminalRequests.last)
        #expect(wokenS1.sessionName == "s1")
        #expect(wokenS1.resume == sleepCursor)
        let wokenSlot = try #require(surfaces.liveTerminal(forSession: "s1"))
        surfaces.send(.equalize, from: wokenSlot)
        #expect(workspaceCommandHandled, "workspaceCommands must survive sleep/wake while view stays mounted")
    }

    @Test("Selecting creation diagnostics does not open a remote worktree until explicitly requested", arguments: [WorktreeCreationProgress.Phase.git, .failed, .interrupted])
    func creationSelectionDoesNotLaunchEarly(phase: WorktreeCreationProgress.Phase) async throws {
        var progress = WorktreeCreationProgress()
        progress.transition(to: phase)
        let viewer = try await ViewerHarness.opened(layout: nil,
            state: phase == .git ? .creating : .closed, creationProgress: progress)
        #expect(viewer.controller.selectedRemoteWorktreePath == ViewerHarness.path)
        #expect(viewer.controller.selectedWorktreeSnapshot?.showsCreationProgress == true)
        #expect(viewer.surfaces.live.isEmpty)
        #expect(viewer.model.openedWorktrees.isEmpty)
        if phase != .git {
            viewer.controller.selectRemoteWorktree(viewer.mac, worktreePath: ViewerHarness.path,
                acknowledging: false, inspectingCreation: false)
            await viewer.settle()
            #expect(viewer.model.openedWorktrees == [ViewerHarness.path])
        }
        viewer.publish(.leaf("created"))
        await viewer.settle()
        _ = try viewer.terminal("created")
    }

    @Test("@spec REMOTE-24.1: While a split request for a remote worktree is in flight, the application shall send later split and close requests for that worktree in order after the first split resolves.")
    func splitInFlightSerializesLaterMutations() async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"))
        let a = try viewer.terminal("a")
        viewer.surfaces.send(.split(.right), from: a)
        viewer.surfaces.send(.split(.down), from: a)
        viewer.surfaces.send(.close, from: a)
        await viewer.settle()
        #expect(viewer.model.requests == [.split(target: "a", direction: .right)])
        try await viewer.answer(0, .splitCreated(sessionName: "b"))
        #expect(viewer.model.requests.count == 2)
        try await viewer.answer(1, .splitCreated(sessionName: "c"))
        #expect(viewer.model.requests == [
            .split(target: "a", direction: .right),
            .split(target: "b", direction: .down),
            .close(target: "c", confirmIfRunning: true),
        ])
        try await viewer.answer(2, .ok)
        #expect(viewer.errors.messages.isEmpty)
    }

    @Test("@spec REMOTE-24.27: When the user splits a shell in a remote worktree's terminal drawer, the viewing Mac shall show the new shell beside it in the same tab, and shall add a tab for New Terminal.",
          arguments: [false, true])
    func remoteDrawerSplitStaysInItsTab(newTerminal: Bool) async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"))
        let row = try #require(viewer.model.worktreePanesByRemote[viewer.identity]?.first)
        var layout = WorkspaceLayout<String>()
        layout.addTerminal("a"); layout.select("a")
        viewer.controller.saveWorkspaceLayout(layout, identity: viewer.identity, worktreePath: row.path)
        if newTerminal { viewer.controller.createDrawerTerminal() }
        else { viewer.surfaces.send(.split(.right), from: try viewer.terminal("a")) }
        try await viewer.answer(0, .splitCreated(sessionName: "b"))
        viewer.publish(.split(.leaf("a"), .leaf("b")))
        await viewer.settle()
        let updated = try #require(viewer.model.worktreePanesByRemote[viewer.identity]?.first)
        let shown = viewer.controller.workspaceLayout(identity: viewer.identity, worktree: updated)
        #expect(shown.drawerTabs.map(\.sessions) == (newTerminal ? [["a"], ["b"]] : [["a", "b"]]))
        #expect(viewer.controller.pendingDrawerSplits.isEmpty)
    }

    /// The second split targets a pane that the host has not published yet.
    @Test func remoteSplitOfAnUnpublishedPaneStaysBesideIt() async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("agent"))
        var layout = WorkspaceLayout<String>()
        layout.addAgent("agent")
        viewer.controller.saveWorkspaceLayout(layout, identity: viewer.identity, worktreePath: ViewerHarness.path)
        for (index, created) in ["b", "c"].enumerated() {
            viewer.surfaces.send(.split(.right), from: try viewer.terminal("agent"))
            try await viewer.answer(index, .splitCreated(sessionName: created))
            #expect(try drawerTabs(viewer).isEmpty)
        }
        viewer.publish(.split(.leaf("agent"), .split(.leaf("b"), .leaf("c"))))
        await viewer.settle()
        #expect(try drawerTabs(viewer) == [["b", "c"]])
        #expect(viewer.controller.pendingDrawerSplits.isEmpty)
    }

    /// Reconciles the layout, as the view does after a split reply or a snapshot.
    private func drawerTabs(_ viewer: ViewerHarness) throws -> [[String]] {
        let row = try #require(viewer.model.worktreePanesByRemote[viewer.identity]?.first)
        return viewer.controller.workspaceLayout(identity: viewer.identity, worktree: row).drawerTabs.map(\.sessions)
    }

    /// New Terminal waits for nothing, so the split names a pane the viewer has not seen.
    @Test func remoteSplitOfANewTerminalStaysBesideIt() async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"))
        var layout = WorkspaceLayout<String>()
        layout.addTerminal("a"); layout.select("a")
        viewer.controller.saveWorkspaceLayout(layout, identity: viewer.identity, worktreePath: ViewerHarness.path)
        viewer.controller.createDrawerTerminal()
        try await viewer.answer(0, .splitCreated(sessionName: "b"))
        viewer.surfaces.send(.split(.right), from: try viewer.terminal("a"))
        try await viewer.answer(1, .splitCreated(sessionName: "c"))
        #expect(try drawerTabs(viewer) == [["a"]])
        viewer.publish(.split(.leaf("a"), .split(.leaf("b"), .leaf("c"))))
        await viewer.settle()
        #expect(try drawerTabs(viewer) == [["a"], ["b", "c"]])
        #expect(viewer.controller.pendingDrawerSplits.isEmpty)
    }

    /// A split queued behind a close goes to the shell that takes the closed one's place.
    @Test func remoteSplitQueuedBehindACloseGoesBesideTheNeighbor() async throws {
        let viewer = try await ViewerHarness.opened(layout: .split(.leaf("a"), .split(.leaf("b"), .leaf("c"))))
        var layout = WorkspaceLayout<String>()
        layout.addTerminal("a"); layout.addTerminal("b")
        layout.splitTerminal("b", adding: "c", edge: .right)
        layout.select("c")
        viewer.controller.saveWorkspaceLayout(layout, identity: viewer.identity, worktreePath: ViewerHarness.path)
        viewer.controller.selectRemotePane(viewer.mac, worktreePath: ViewerHarness.path, sessionName: "c", acknowledging: false)
        await viewer.settle()
        let c = try viewer.terminal("c")
        viewer.surfaces.send(.close, from: c)
        viewer.surfaces.send(.split(.right), from: c)
        try await viewer.answer(0, .ok)
        #expect(viewer.controller.selectedRemotePaneSessionName == "b")
        try await viewer.answer(1, .splitCreated(sessionName: "d"))
        viewer.publish(.split(.leaf("a"), .split(.leaf("b"), .leaf("d"))))
        await viewer.settle()
        #expect(try drawerTabs(viewer) == [["a"], ["b", "d"]])
        #expect(viewer.controller.selectedRemotePaneSessionName == "d")
    }

    /// The view already lists the pane as its own tab, so the reply must refresh it.
    @Test func splitReplyAfterItsSnapshotMovesTheShownPane() async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"))
        var layout = WorkspaceLayout<String>()
        layout.addTerminal("a"); layout.select("a")
        viewer.controller.saveWorkspaceLayout(layout, identity: viewer.identity, worktreePath: ViewerHarness.path)
        let a = try viewer.terminal("a")
        viewer.surfaces.send(.split(.right), from: a)
        await viewer.settle()
        // A click on the first shell keeps focus there, so the reply changes no selection.
        viewer.controller.focusTerminal(a)
        viewer.publish(.split(.leaf("a"), .leaf("b")))
        await viewer.settle()
        var published = 0
        let subscription = viewer.controller.objectWillChange.sink { published += 1 }
        defer { subscription.cancel() }
        try await viewer.answer(0, .splitCreated(sessionName: "b"))
        #expect(published > 0)
        let row = try #require(viewer.model.worktreePanesByRemote[viewer.identity]?.first)
        let shown = viewer.controller.workspaceLayout(identity: viewer.identity, worktree: row)
        #expect(shown.drawerTabs.map(\.sessions) == [["a", "b"]])
        #expect(shown.focusedSession == "a")
    }

    /// `exit` reaches the viewer only as a snapshot without the pane.
    @Test func remoteShellThatExitsFocusesItsDrawerNeighbor() async throws {
        let viewer = try await ViewerHarness.opened(layout: .split(.leaf("a"), .split(.leaf("b"), .leaf("c"))))
        var layout = WorkspaceLayout<String>()
        layout.addTerminal("a"); layout.addTerminal("b")
        layout.splitTerminal("b", adding: "c", edge: .right)
        layout.select("c")
        viewer.controller.saveWorkspaceLayout(layout, identity: viewer.identity, worktreePath: ViewerHarness.path)
        viewer.controller.selectRemotePane(viewer.mac, worktreePath: ViewerHarness.path, sessionName: "c", acknowledging: false)
        await viewer.settle()
        #expect(viewer.controller.selectedRemotePaneSessionName == "c")
        viewer.publish(.split(.leaf("a"), .leaf("b")))
        await viewer.settle()
        #expect(viewer.controller.selectedRemotePaneSessionName == "b")
    }

    @Test("@spec REMOTE-24.14: If a dispatched remote split or close has no reply after thirty seconds, then the Mac viewer shall report the timeout, cancel that worktree's queued mutations, and ignore the expired dispatch's late result.", arguments: [HostManagedPaneCommand.split(.right), .close])
    func hungMutationTimesOutAndIgnoresLateReply(command: HostManagedPaneCommand) async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"))
        let a = try viewer.terminal("a")
        viewer.surfaces.send(command, from: a)
        viewer.surfaces.send(.split(.down), from: a)
        try await viewer.expireFirstPaneRequest()
        #expect(viewer.model.requests.count == 1)
        #expect(viewer.errors.messages.count == 1)
        #expect(viewer.errors.messages.first?.contains("timed out") == true)
        #expect(viewer.model.operationTasks[0].isCancelled)
        try await viewer.answer(0, .splitCreated(sessionName: "late"))
        #expect(viewer.model.requests.count == 1)
        #expect(viewer.controller.selectedRemotePaneSessionName == "a")
    }

    @Test func expiredDispatchCannotAbortFreshWorkOnTheSameMac() async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"))
        let a = try viewer.terminal("a")
        viewer.surfaces.send(.split(.right), from: a)
        try await viewer.expireFirstPaneRequest()
        viewer.surfaces.send(.split(.down), from: a)
        viewer.surfaces.send(.close, from: a)
        await viewer.settle()
        #expect(viewer.model.requests.count == 2)
        try await viewer.answer(0, .error(code: "downstream-unavailable", message: "late failure"))
        #expect(viewer.errors.messages.count == 1)
        try await viewer.answer(1, .splitCreated(sessionName: "b"))
        #expect(viewer.model.requests.last == .close(target: "b", confirmIfRunning: true))
        try await viewer.answer(2, .ok)
    }

    @Test("@spec REMOTE-24.2: When a queued remote split completes with its created session, the application shall retarget later mutations queued against the split source under the same focus intent to the created pane.")
    func completedSplitRetargetsQueuedCommands() async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"))
        let a = try viewer.terminal("a")
        viewer.surfaces.send(.split(.right), from: a)
        try await viewer.answer(0, .splitCreated(sessionName: "b"))
        viewer.surfaces.send(.close, from: a)
        await viewer.settle()
        #expect(viewer.model.requests.last == .close(target: "b", confirmIfRunning: true))
        try await viewer.answer(1, .ok)
    }

    @Test("@spec REMOTE-24.3: If the user explicitly focuses or selects a pane while a remote split is in flight, then the viewer shall neither move focus to the pane that split creates nor retarget commands queued after that intent.")
    func explicitIntentDuringSplitKeepsFocusAndTargets() async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"))
        let a = try viewer.terminal("a")

        viewer.surfaces.send(.split(.right), from: a)
        await viewer.settle()
        viewer.controller.focusTerminal(a)
        viewer.surfaces.send(.split(.down), from: a)

        try await viewer.answer(0, .splitCreated(sessionName: "b"))
        await viewer.settle()
        #expect(viewer.model.requests.last == .split(target: "a", direction: .down))

        viewer.publish(.split(.leaf("a"), .leaf("b")))
        await viewer.settle()
        #expect(viewer.controller.selectedRemotePaneSessionName == "a")
        #expect(viewer.controller.focusedTerminalID == a)

        // Also cover snapshot-first ordering (REMOTE-24.12), where the new
        // pane is already in the layout when the response arrives.
        let snapshotFirst = try await ViewerHarness.opened(layout: .leaf("a"))
        let first = try snapshotFirst.terminal("a")
        snapshotFirst.surfaces.send(.split(.right), from: first)
        await snapshotFirst.settle()
        snapshotFirst.controller.focusTerminal(first)
        snapshotFirst.publish(.split(.leaf("a"), .leaf("b")))
        await snapshotFirst.settle()
        try await snapshotFirst.answer(0, .splitCreated(sessionName: "b"))
        await snapshotFirst.settle()
        #expect(snapshotFirst.controller.selectedRemotePaneSessionName == "a")
        #expect(snapshotFirst.surfaces.focused == first)
    }

    @Test("@spec REMOTE-24.4: If a remote split fails with a cancelled or downstream-unavailable code, then the viewer shall drop every queued mutation for that worktree, alerting only for downstream-unavailable; for any other error the viewer shall continue with the next queued mutation and show the error unless its code is no-matching-split.")
    func failedSplitAbortsOrContinuesTheQueue() async throws {
        let cancelled = try await ViewerHarness.opened(layout: .leaf("a"))
        let a = try cancelled.terminal("a")
        cancelled.surfaces.send(.split(.right), from: a)
        cancelled.surfaces.send(.split(.down), from: a)
        cancelled.surfaces.send(.close, from: a)
        await cancelled.settle()
        try await cancelled.answer(0, .error(code: "cancelled", message: "cancelled"))
        await cancelled.settle()
        #expect(cancelled.model.requests.count == 1)
        #expect(cancelled.errors.messages.isEmpty)
        cancelled.surfaces.send(.split(.left), from: a)
        await cancelled.settle()
        #expect(cancelled.model.requests.last == .split(target: "a", direction: .left))

        let unreachable = try await ViewerHarness.opened(layout: .leaf("a"))
        let unreachableA = try unreachable.terminal("a")
        unreachable.surfaces.send(.split(.right), from: unreachableA)
        unreachable.surfaces.send(.split(.down), from: unreachableA)
        await unreachable.settle()
        try await unreachable.answer(0, .error(code: "downstream-unavailable", message: "offline"))
        await unreachable.settle()
        #expect(unreachable.model.requests.count == 1)
        #expect(unreachable.errors.messages == ["offline"])

        let conflict = try await ViewerHarness.opened(layout: .leaf("a"))
        let conflictA = try conflict.terminal("a")
        conflict.surfaces.send(.split(.right), from: conflictA)
        conflict.surfaces.send(.split(.down), from: conflictA)
        await conflict.settle()
        try await conflict.answer(0, .error(code: "conflict", message: "busy"))
        await conflict.settle()
        #expect(conflict.model.requests == [
            .split(target: "a", direction: .right),
            .split(target: "a", direction: .down),
        ])
        #expect(conflict.errors.messages == ["busy"])
    }

    @Test("@spec REMOTE-24.5: When a host answers a remote split with a bare ok, the viewer shall keep that split in flight until a snapshot shows a new pane and shall then send the next queued mutation; if ten seconds elapse first, the viewer shall cancel that worktree's queued mutations and report the timeout.")
    func legacySplitWaitsForSnapshotOrTimeout() async throws {
        let snapshot = try await ViewerHarness.opened(layout: .leaf("a"))
        let a = try snapshot.terminal("a")
        snapshot.surfaces.send(.split(.right), from: a)
        snapshot.surfaces.send(.split(.down), from: a)
        await snapshot.settle()
        try await snapshot.answer(0, .ok)
        await snapshot.settle()
        #expect(snapshot.model.requests.count == 1)
        #expect(snapshot.clock.requested == [.seconds(30), .seconds(10)])
        snapshot.publish(.split(.leaf("a"), .leaf("b")))
        await snapshot.settle()
        #expect(snapshot.model.requests.last == .split(target: "b", direction: .down))
        snapshot.clock.fire(.seconds(10))
        await snapshot.settle()
        #expect(snapshot.errors.messages.isEmpty)
        #expect(snapshot.model.requests.count == 2)

        let timeout = try await ViewerHarness.opened(layout: .split(.leaf("a"), .leaf("b")))
        let timeoutA = try timeout.terminal("a")
        timeout.surfaces.send(.split(.right), from: timeoutA)
        timeout.surfaces.send(.close, from: timeoutA)
        await timeout.settle()
        try await timeout.answer(0, .ok)
        await timeout.settle()
        timeout.clock.fire(.seconds(10))
        await timeout.settle()
        // A stale deadline cannot alert twice or affect fresh work.
        #expect(timeout.model.requests.count == 1)
        #expect(timeout.errors.messages.count == 1)
        #expect(timeout.errors.messages.first?.contains("timed out") == true)
        #expect(timeout.errors.messages.first?.contains("cancelled") == true)
        timeout.clock.fire(.seconds(10))
        await timeout.settle()
        #expect(timeout.errors.messages.count == 1)
        timeout.surfaces.send(.split(.left), from: timeoutA)
        await timeout.settle()
        #expect(timeout.model.requests.last == .split(target: "a", direction: .left))
    }

    @Test("A host's refusal to end running work asks the user, and only a confirmed close is sent again", arguments: [true, false])
    func closeOfABusyRemotePaneAsks(confirmed: Bool) async throws {
        let viewer = try await ViewerHarness.opened(layout: .split(.leaf("a"), .leaf("b")))
        let a = try viewer.terminal("a")
        var asked: [String] = []
        viewer.controller.confirmClose = { asked.append($0); return confirmed }
        viewer.surfaces.send(.close, from: a)
        await viewer.settle()
        try await viewer.answer(0, .error(code: PaneControlResponse.runningProcessCode, message: "node is running."))
        await viewer.settle()
        #expect(asked == ["node is running."])
        #expect(viewer.errors.messages.isEmpty)
        #expect(viewer.surfaces.live.contains(a))
        #expect(viewer.model.requests == [.close(target: "a", confirmIfRunning: true)] + (confirmed ? [.close(target: "a")] : []))
        if confirmed {
            try await viewer.answer(1, .ok)
            await viewer.settle()
            #expect(!viewer.surfaces.live.contains(a))
        }
    }

    /// Shows the worktree, and reports the pane command target and the action that closes the tab in front.
    private func show(_ row: WorktreePanes, in viewer: ViewerHarness, onTarget: @escaping (PaneSlotID?) -> Void,
                      onClose: @escaping ((@MainActor () -> Void)?) -> Void, onFocus: @escaping (PaneSlotID?) -> Void = { _ in },
                      onStage: @escaping (Set<AgentTabKey>) -> Void = { _ in }) -> NSWindow {
        let window = UnanimatedTestWindow(contentRect: NSRect(x: -10000, y: -10000, width: 800, height: 500),
                                          styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: page(row, in: viewer, onTarget: onTarget, onClose: onClose,
                                                          onFocus: onFocus, onStage: onStage))
        window.orderFront(nil)
        return window
    }

    private func page(_ row: WorktreePanes, in viewer: ViewerHarness, onTarget: @escaping (PaneSlotID?) -> Void = { _ in },
                      onClose: @escaping ((@MainActor () -> Void)?) -> Void = { _ in }, onFocus: @escaping (PaneSlotID?) -> Void,
                      onStage: @escaping (Set<AgentTabKey>) -> Void = { _ in }) -> RemoteWorkspaceContentView {
        RemoteWorkspaceContentView(viewer: viewer.controller,
            terminalManager: TerminalManager(socketPath: "/tmp/graftty-remote-close-test.sock"), worktree: row,
            identity: viewer.identity, agentViews: viewer.agentViews, focused: nil, onFocus: onFocus,
            onPaneCommandTargetChange: onTarget, onTabCloseChange: onClose, onStageChange: onStage)
    }

    /// The page then says "No active agents", so Command-W must not end the shell.
    @Test(arguments: [true, false])
    func onlyAShownRemoteShellCanBeClosed(drawerShown: Bool) async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"))
        let row = try #require(viewer.model.worktreePanesByRemote[viewer.identity]?.first).with(agents: [])
        var layout = WorkspaceLayout<String>.initial(for: row)
        layout.select("a")
        if !drawerShown { layout.hideDrawer() }
        viewer.controller.saveWorkspaceLayout(layout, identity: viewer.identity, worktreePath: row.path)
        var close: (@MainActor () -> Void)?
        var target: PaneSlotID?
        let window = show(row, in: viewer, onTarget: { target = $0 }, onClose: { close = $0 })
        defer { window.orderOut(nil); window.contentView = nil }
        for _ in 0..<100 where target == nil || (close != nil) != drawerShown { try await Task.sleep(for: .milliseconds(20)) }
        #expect(target != nil)
        #expect((close != nil) == drawerShown)
        close?()
        await viewer.settle()
        #expect(viewer.model.requests == (drawerShown ? [.close(target: "a", confirmIfRunning: true)] : []))
    }

    @Test("@spec REMOTE-24.28: When the user invokes Close Pane on a remote tab, the Mac viewer shall ask the host to close the pane of a terminal or a live agent, including an agent that shows Chat, and shall remove an ended agent's tab from this Mac's layout.",
          arguments: [false, true])
    func closePaneClosesARemoteTabWithoutATerminal(ended: Bool) async throws {
        let viewer = try await ViewerHarness.opened(layout: .split(.leaf("a"), .leaf("b")))
        let row = try #require(viewer.model.worktreePanesByRemote[viewer.identity]?.first).with(agents: [
            AgentSessionInfo(id: "agent", name: "Checkout fixer", provider: "claude", status: ended ? "closed" : "running",
                             sessionName: "a", chatAvailable: true),
        ])
        var layout = WorkspaceLayout<String>.initial(for: row)
        // An ended agent can be in front without focus, as when this Mac first opens the worktree.
        if !ended { layout.select("a") }
        viewer.agentViews.setMode(.chat, focusedAgentHasChat: true)
        viewer.controller.saveWorkspaceLayout(layout, identity: viewer.identity, worktreePath: row.path)
        var close: (@MainActor () -> Void)?
        var target: PaneSlotID?
        let window = show(row, in: viewer, onTarget: { target = $0 }, onClose: { close = $0 })
        defer { window.orderOut(nil); window.contentView = nil }
        for _ in 0..<100 where close == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(target == nil)
        let closeTab = try #require(close)
        closeTab()
        await viewer.settle()
        #expect(viewer.model.requests == (ended ? [] : [.close(target: "a", confirmIfRunning: true)]))
        func saved() -> WorkspaceLayout<String> { viewer.controller.workspaceLayout(identity: viewer.identity, worktree: row) }
        for _ in 0..<100 where ended && saved().sessions.contains("a") { try await Task.sleep(for: .milliseconds(20)) }
        #expect(saved().sessions.contains("a") == !ended)
    }

    private func chatRow(_ viewer: ViewerHarness) throws -> WorktreePanes {
        try #require(viewer.model.worktreePanesByRemote[viewer.identity]?.first).with(agents: [
            AgentSessionInfo(id: "agent", name: "Checkout fixer", provider: "claude", status: "running",
                             sessionName: "a", chatAvailable: true),
        ])
    }

    @Test("@spec AGENT-6.480: When the user opens a paired Mac's worktree, the Mac application shall attach the terminal of an agent that offers Chat only while the application is in Terminal mode, even if the mode changed while that worktree was not selected.")
    func aWorktreeThatWasNotSelectedFollowsTheMode() async throws {
        for mode in [AgentViewMode.terminal, .chat] {
            let viewer = try ViewerHarness()
            viewer.publish(.split(.leaf("a"), .leaf("b")))
            let row = try chatRow(viewer)
            var layout = WorkspaceLayout<String>.initial(for: row)
            layout.addTerminal("b")
            layout.select("a")
            viewer.controller.saveWorkspaceLayout(layout, identity: viewer.identity, worktreePath: row.path)
            viewer.model.worktreePanesByRemote = [viewer.identity: [row]]
            viewer.controller.reconcile(worktreePanesByRemote: viewer.model.worktreePanesByRemote)
            viewer.agentViews.setMode(mode, focusedAgentHasChat: true)

            viewer.controller.selectRemoteWorktree(viewer.mac, worktreePath: ViewerHarness.path, acknowledging: false)
            await viewer.settle()

            #expect((viewer.surfaces.liveTerminal(forSession: "a") != nil) == (mode == .terminal))
            #expect(viewer.surfaces.liveTerminal(forSession: "b") != nil)
        }
    }

    @Test("@spec AGENT-6.488: When the mode changes or a terminal visit starts or ends while a paired Mac's worktree is selected, the Mac application shall draw only the focused agent's new view and move the keyboard to it, and shall send that Mac no request.")
    func aRemoteFlipMovesTheKeyboardAndReportsTheStage() async throws {
        let viewer = try await ViewerHarness.opened(layout: .split(.leaf("a"), .leaf("b")))
        let row = try chatRow(viewer)
        var layout = WorkspaceLayout<String>.initial(for: row)
        layout.addTerminal("b")
        layout.select("a")
        viewer.controller.saveWorkspaceLayout(layout, identity: viewer.identity, worktreePath: row.path)
        var focus: [PaneSlotID?] = []
        var stage: Set<AgentTabKey> = []
        let window = show(row, in: viewer, onTarget: { _ in }, onClose: { _ in }, onFocus: { focus.append($0) }, onStage: { stage = $0 })
        defer { window.orderOut(nil); window.contentView = nil }
        let tab = viewer.identity.agentTab(worktreePath: row.path, session: "a")
        for _ in 0..<100 where stage.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(stage == [tab])
        #expect(tab.host?.contains(viewer.identity.id.value) == true)
        let agent = try viewer.terminal("a")

        func after(_ change: () -> Void) async throws -> [PaneSlotID?] {
            try await Task.sleep(for: .milliseconds(100))
            focus = []
            viewer.surfaces.focused = nil
            change()
            for _ in 0..<100 where focus.isEmpty && viewer.surfaces.focused == nil { try await Task.sleep(for: .milliseconds(20)) }
            return focus + (viewer.surfaces.focused.map { [$0] } ?? [])
        }
        #expect(try await after { viewer.agentViews.flip(focusedAgentHasChat: true) } == [nil])
        #expect(viewer.surfaces.visibility[agent] == false)
        #expect(try await after { viewer.agentViews.visit(tab, reason: .chosen, needsInput: false) } == [agent])
        #expect(viewer.surfaces.visibility[agent] == true)
        #expect(try await after { viewer.agentViews.endVisit(tab) } == [nil])
        #expect(viewer.model.requests.isEmpty)
    }

    @Test("@spec AGENT-6.491: When the mode changes or a terminal visit starts or ends while a paired Mac's worktree is selected, the Mac application shall move only the keyboard: it shall acknowledge none of that Mac's notifications and keep a pane selection that is still connecting, which a click on a pane acknowledges and ends.")
    func aRemoteFlipIsNotAClick() async throws {
        let viewer = try await ViewerHarness.opened(layout: .split(.leaf("a"), .leaf("b")))
        let row = try chatRow(viewer)
        var layout = WorkspaceLayout<String>.initial(for: row)
        layout.addTerminal("b")
        layout.select("a")
        viewer.controller.saveWorkspaceLayout(layout, identity: viewer.identity, worktreePath: row.path)
        let window = show(row, in: viewer, onTarget: { _ in }, onClose: { _ in },
                          onFocus: { if let id = $0 { viewer.controller.focusTerminal(id) } })
        defer { window.orderOut(nil); window.contentView = nil }
        try await Task.sleep(for: .milliseconds(200))
        await viewer.settle()
        let agent = try viewer.terminal("a")
        var applied = 0
        func startSelectingShell() -> RouteGate {
            let gate = RouteGate()
            viewer.controller.ensureWorktree = { _, worktree in await gate.wait(); return worktree }
            viewer.controller.routeSelector.select(
                .init(remoteMac: viewer.mac, worktreePath: row.path, target: .pane(sessionName: "b")),
                source: row, willApply: { applied += 1 })
            return gate
        }
        #expect(viewer.model.acknowledged.isEmpty)

        let tab = viewer.identity.agentTab(worktreePath: row.path, session: "a")
        let resolving = startSelectingShell()
        let changes: [(change: () -> Void, showsTerminal: Bool)] = [
            ({ viewer.agentViews.flip(focusedAgentHasChat: true) }, false),
            ({ viewer.agentViews.visit(tab, reason: .chosen, needsInput: false) }, true),
            ({ viewer.agentViews.endVisit(tab) }, false),
            ({ viewer.agentViews.flip(focusedAgentHasChat: true) }, true),
        ]
        for (change, showsTerminal) in changes {
            viewer.surfaces.focused = nil
            change()
            try await Task.sleep(for: .milliseconds(150))
            await viewer.settle()
            #expect(viewer.surfaces.focused == (showsTerminal ? agent : nil))
        }
        #expect(viewer.model.acknowledged.isEmpty)
        resolving.open()
        await viewer.settle()
        #expect(applied == 1)

        viewer.controller.focusTerminal(agent)
        await viewer.settle()
        let before = viewer.model.acknowledged.count
        let abandoned = startSelectingShell()
        viewer.surfaces.send(.focusOrder(forward: true), from: agent)
        await viewer.settle()
        #expect(viewer.model.acknowledged.dropFirst(before) == ["b"])
        abandoned.open()
        await viewer.settle()
        #expect(applied == 1)
    }

    @Test("@spec AGENT-6.492: When Chat becomes available for the focused agent of a paired Mac without a change of mode, the Mac application shall clear terminal focus, so that the terminal it hides takes no keystrokes.")
    func chatArrivingForARemoteAgentClearsTerminalFocus() async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"))
        let row = try chatRow(viewer)
        let agent = try #require(row.agents?.first)
        let pending = row.with(agents: [AgentSessionInfo(id: agent.id, name: agent.name, provider: "claude", status: "running",
                                                         sessionName: "a", chatAvailable: false)])
        viewer.agentViews.setMode(.chat, focusedAgentHasChat: true)
        var layout = WorkspaceLayout<String>.initial(for: pending)
        layout.select("a")
        viewer.controller.saveWorkspaceLayout(layout, identity: viewer.identity, worktreePath: row.path)
        var focus: [PaneSlotID?] = []
        let window = show(pending, in: viewer, onTarget: { _ in }, onClose: { _ in }, onFocus: { focus.append($0) })
        defer { window.orderOut(nil); window.contentView = nil }
        try await Task.sleep(for: .milliseconds(200))
        #expect(!focus.contains(nil))
        focus = []

        let host = try #require(window.contentView as? NSHostingView<RemoteWorkspaceContentView>)
        host.rootView = page(row, in: viewer, onFocus: { focus.append($0) })
        for _ in 0..<50 where focus.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!focus.isEmpty && focus.allSatisfy { $0 == nil })
        #expect(viewer.surfaces.visibility[try viewer.terminal("a")] == false)
    }

    @Test("@spec REMOTE-24.6: When a remote close succeeds, the Mac viewer shall remove the closed terminal surface and focus an available replacement before the next snapshot arrives, and shall ignore commands from the final closed pane until a snapshot catches up.")
    func successfulCloseProjectsTheLayout() async throws {
        let viewer = try await ViewerHarness.opened(layout: .split(.leaf("a"), .leaf("b")))
        let a = try viewer.terminal("a")
        let b = try viewer.terminal("b")

        viewer.surfaces.send(.close, from: a)
        await viewer.settle()
        #expect(viewer.model.requests == [.close(target: "a", confirmIfRunning: true)])
        try await viewer.answer(0, .ok)
        await viewer.settle()
        #expect(viewer.surfaces.live == [b])
        #expect(viewer.controller.selectedRemotePaneSessionName == "b")
        #expect(viewer.surfaces.focused == b)

        viewer.publish(.leaf("b"))
        await viewer.settle()
        #expect(viewer.surfaces.destroyed.contains(a))
        #expect(viewer.surfaces.live == [b])

        let last = try await ViewerHarness.opened(layout: .leaf("a"))
        let lastA = try last.terminal("a")
        last.surfaces.send(.close, from: lastA)
        await last.settle()
        try await last.answer(0, .ok)
        await last.settle()
        #expect(last.surfaces.live.isEmpty)
        last.surfaces.send(.split(.right), from: lastA)
        await last.settle()
        #expect(last.model.requests == [.close(target: "a", confirmIfRunning: true)])
    }

    @Test("@spec REMOTE-24.8: When a remote surface closes unexpectedly or fails to open, the viewer shall wait 750 ms before retrying, double successive retry delays up to thirty seconds, reset the delay after a surface survives thirty seconds, and retry only while its worktree is selected and the host still lists the pane.")
    func surfacesAreRecreatedAndRetried() async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"))
        let original = try viewer.terminal("a")
        viewer.surfaces.closeUnexpectedly(original)
        await viewer.settle()
        #expect(viewer.surfaces.live.isEmpty)
        viewer.publish(.leaf("a"))
        await viewer.settle()
        #expect(viewer.surfaces.live.isEmpty)
        #expect(viewer.clock.requested == [.milliseconds(750)])
        viewer.clock.fire(.milliseconds(750))
        await viewer.settle()
        let replacement = try viewer.terminal("a")
        #expect(replacement != original)
        #expect(viewer.surfaces.destroyed.contains(original))
        #expect(viewer.controller.focusedTerminalID == replacement)

        let retry = try await ViewerHarness.opened(layout: .leaf("a"), failingCreates: 1)
        #expect(retry.surfaces.live.isEmpty)
        #expect(retry.clock.requested == [.milliseconds(750)])
        retry.clock.fire(.milliseconds(750))
        await retry.settle()
        #expect(retry.surfaces.live.count == 1)
    }

    @Test func repeatedTerminalClosesBackOffAndResetAfterAStableStream() async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"))
        for delay in [750, 1_500, 3_000, 6_000, 12_000, 24_000, 30_000, 30_000] {
            let terminal = try viewer.terminal("a")
            viewer.surfaces.closeUnexpectedly(terminal)
            await viewer.settle()
            #expect(viewer.surfaces.live.isEmpty)
            #expect(viewer.clock.requested.last == .milliseconds(delay))
            viewer.publish(.leaf("a"))
            await viewer.settle()
            #expect(viewer.surfaces.live.isEmpty)
            viewer.clock.fire(.milliseconds(delay))
            await viewer.settle()
            #expect(viewer.surfaces.live.count == 1)
        }
        // Only this surviving surface may reset its failure history.
        viewer.clock.fire(.seconds(30))
        await viewer.settle()
        viewer.surfaces.closeUnexpectedly(try viewer.terminal("a"))
        await viewer.settle()
        #expect(viewer.clock.requested.last == .milliseconds(750))
        #expect(viewer.surfaces.live.isEmpty)
    }

    @Test func terminalRetryCannotOutliveSelectionOrPaneRemoval() async throws {
        let removed = try await ViewerHarness.opened(layout: .leaf("a"))
        removed.surfaces.closeUnexpectedly(try removed.terminal("a"))
        await removed.settle()
        removed.publish(nil)
        removed.clock.fire(.milliseconds(750))
        await removed.settle()
        #expect(removed.surfaces.live.isEmpty)
        #expect(removed.controller.focusedTerminalID == nil)

        let selected = try await ViewerHarness.opened(layout: .leaf("a"))
        selected.surfaces.closeUnexpectedly(try selected.terminal("a"))
        await selected.settle()
        selected.controller.leaveForLocalSelection()
        selected.controller.selectRemoteWorktree(selected.mac, worktreePath: ViewerHarness.path, acknowledging: false)
        await selected.settle()
        selected.surfaces.closeUnexpectedly(try selected.terminal("a"))
        await selected.settle()
        // The first selection's sleeper must not consume the new retry.
        selected.clock.fireNext(.milliseconds(750))
        await selected.settle()
        #expect(selected.surfaces.live.isEmpty)
        selected.clock.fireNext(.milliseconds(750))
        await selected.settle()
        #expect(selected.surfaces.live.count == 1)
    }

    @Test func staleTerminalOpenFailureCannotScheduleANewSelectionsRetry() async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"))
        viewer.model.holdNextTerminalOpen = true
        viewer.controller.destroyAllRemoteSurfaces()
        viewer.publish(.leaf("a"))
        try await viewer.until("terminal open is suspended") { viewer.model.heldTerminalOpen != nil }
        viewer.controller.leaveForLocalSelection()
        viewer.controller.selectRemoteWorktree(viewer.mac, worktreePath: ViewerHarness.path, acknowledging: false)
        await viewer.settle()
        #expect(viewer.surfaces.live.count == 1)
        viewer.model.heldTerminalOpen?.resume(throwing: CancellationError())
        viewer.model.heldTerminalOpen = nil
        await viewer.settle()
        #expect(viewer.clock.requested.isEmpty)
        viewer.surfaces.closeUnexpectedly(try viewer.terminal("a"))
        await viewer.settle()
        #expect(viewer.clock.requested == [.milliseconds(750)])
        #expect(viewer.surfaces.live.isEmpty)
    }

    @Test(arguments: [false, true])
    func removedPaneCannotLeaveOrphanRetryState(fireOldRetryFirst: Bool) async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"))
        let a = try viewer.terminal("a")
        // Model publication can precede the view's reconcile callback.
        viewer.model.worktreePanesByRemote[viewer.identity] = []
        viewer.surfaces.closeUnexpectedly(a)
        await viewer.settle()
        if fireOldRetryFirst {
            viewer.clock.fire(.milliseconds(750))
            await viewer.settle()
        }
        viewer.publish(.leaf("a"))
        await viewer.settle()
        #expect(viewer.surfaces.live.count == 1)
        viewer.surfaces.closeUnexpectedly(try viewer.terminal("a"))
        await viewer.settle()
        #expect(viewer.surfaces.live.isEmpty)
        #expect(viewer.clock.requested.last == .milliseconds(750))
        if !fireOldRetryFirst {
            viewer.clock.fireNext(.milliseconds(750))
            await viewer.settle()
            #expect(viewer.surfaces.live.isEmpty)
        }
        viewer.clock.fire(.milliseconds(750))
        await viewer.settle()
        #expect(viewer.surfaces.live.count == 1)
    }

    @Test func failedReopenContinuesTheTerminalBackoff() async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"))
        viewer.model.failingTerminalOpens = 1
        viewer.surfaces.closeUnexpectedly(try viewer.terminal("a"))
        await viewer.settle()
        #expect(viewer.surfaces.live.isEmpty)
        viewer.clock.fire(.milliseconds(750))
        await viewer.settle()
        #expect(viewer.surfaces.live.isEmpty)
        #expect(viewer.clock.requested.last == .milliseconds(1_500))
        viewer.clock.fire(.milliseconds(1_500))
        await viewer.settle()
        #expect(viewer.surfaces.live.count == 1)
    }

    @Test("@spec REMOTE-24.9: When the window disappears, the viewer shall destroy every remote surface while keeping the worktree selection, so that the next snapshot recreates the surfaces; the panes' registered command handlers shall not keep the viewer alive.")
    func disappearResetsSurfacesAndHandlersDoNotRetainTheViewer() async throws {
        let viewer = try await ViewerHarness.opened(layout: .split(.leaf("a"), .leaf("b")))
        let before = viewer.surfaces.live
        viewer.controller.destroyAllRemoteSurfaces()
        #expect(viewer.surfaces.live.isEmpty)
        #expect(viewer.surfaces.live.isEmpty)
        #expect(viewer.controller.selectedRemoteWorktreePath == ViewerHarness.path)
        viewer.publish(.split(.leaf("a"), .leaf("b")))
        await viewer.settle()
        #expect(viewer.surfaces.live.count == 2)
        #expect(viewer.surfaces.live.isDisjoint(with: before))

        let surfaces = FakeViewerSurfaces()
        weak var released: RemoteWorktreeViewerController?
        do {
            let harness = try await ViewerHarness.opened(layout: .leaf("a"), surfaces: surfaces)
            released = harness.controller
            #expect(surfaces.live.count == 1)
        }
        #expect(released == nil)
    }

    @Test("@spec REMOTE-24.11: When the user selects a closed remote worktree, the viewer shall ask the host to open it and show it as opening until a snapshot shows it no longer closed; if the open fails, the viewer shall show the error and stop showing it as opening.")
    func closedWorktreeOpensOnSelection() async throws {
        let opened = try await ViewerHarness.opened(layout: nil, state: .closed)
        #expect(opened.model.openedWorktrees == [ViewerHarness.path])
        #expect(opened.controller.isOpeningSelectedWorktree)
        opened.publish(.leaf("a"))
        await opened.settle()
        #expect(!opened.controller.isOpeningSelectedWorktree)
        #expect(opened.surfaces.live.count == 1)

        let failed = try await ViewerHarness.opened(
            layout: nil,
            state: .closed,
            openResponse: .error(code: "failed", message: "no such worktree", forceAllowed: false, shortStatus: nil)
        )
        #expect(!failed.controller.isOpeningSelectedWorktree)
        #expect(failed.errors.messages == ["no such worktree"])
    }

    @Test("@spec REMOTE-24.12: When a snapshot shows the pane a remote split created before the split response arrives, and no explicit intent intervened, the viewer shall focus the created pane once the response arrives.")
    func createdPaneTakesFocusWhenTheSnapshotArrivesFirst() async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"))
        let a = try viewer.terminal("a")
        viewer.surfaces.send(.split(.right), from: a)
        await viewer.settle()
        viewer.publish(.split(.leaf("a"), .leaf("b")))
        await viewer.settle()
        try await viewer.answer(0, .splitCreated(sessionName: "b"))
        await viewer.settle()
        let b = try viewer.terminal("b")
        #expect(viewer.controller.selectedRemotePaneSessionName == "b")
        #expect(viewer.surfaces.focused == b)
    }

    @Test("@spec REMOTE-24.13: While remote pane mutations are queued or in flight, the viewer shall publish a change only when its selection, workspace, terminal slots, or opening state changes, so queue bookkeeping alone does not re-evaluate the window.")
    func queueBookkeepingDoesNotPublish() async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"))
        let a = try viewer.terminal("a")
        var published = 0
        let subscription = viewer.controller.objectWillChange.sink { published += 1 }
        defer { subscription.cancel() }
        var publishingSteps: [String] = []
        func step(_ name: String, _ body: () async throws -> Void) async throws {
            let before = published
            try await body()
            await viewer.settle()
            if published != before { publishingSteps.append(name) }
        }

        // The snapshots add panes and move focus to them. Queue operations
        // alone leave the rendered workspace unchanged.
        try await step("split") { viewer.surfaces.send(.split(.right), from: a) }
        try await step("queue split") { viewer.surfaces.send(.split(.down), from: a) }
        try await step("split 1 answered") { try await viewer.answer(0, .splitCreated(sessionName: "b")) }
        try await step("snapshot 1") { viewer.publish(.split(.leaf("a"), .leaf("b"))) }
        try await step("split 2 answered") { try await viewer.answer(1, .splitCreated(sessionName: "c")) }
        try await step("snapshot 2") { viewer.publish(.split(.leaf("a"), .split(.leaf("b"), .leaf("c")))) }
        #expect(publishingSteps == ["snapshot 1", "snapshot 2"])
    }

    @Test("@spec REMOTE-24.15: When a snapshot reveals a split-created pane after the split response, the viewer shall focus the created pane unless a newer user intent superseded the split.", arguments: [PaneControlResponse.splitCreated(sessionName: "b"), .ok])
    func createdPaneTakesFocusWhenTheResponseArrivesFirst(response: PaneControlResponse) async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"))
        let a = try viewer.terminal("a")
        viewer.surfaces.send(.split(.right), from: a)
        await viewer.settle()
        try await viewer.answer(0, response)
        viewer.publish(.split(.leaf("a"), .leaf("b")))
        await viewer.settle()
        let b = try viewer.terminal("b")
        #expect(viewer.controller.selectedRemotePaneSessionName == "b")
        #expect(viewer.controller.focusedTerminalID == b)
        #expect(viewer.surfaces.focused == b)
    }
}

// MARK: - Harness

@MainActor
private final class ViewerHarness {
    static let path = "/repo/feature"

    let mac: RemoteMac
    let identity: RemoteMacIdentity
    let model: FakeViewerModel
    let surfaces: FakeViewerSurfaces
    let clock = ManualViewerClock()
    let errors = ViewerErrorLog()
    let agentViews = scratchAgentViews(.terminal)
    let controller: RemoteWorktreeViewerController
    var state: WorktreeWireState

    init(
        surfaces: FakeViewerSurfaces? = nil,
        state: WorktreeWireState = .running,
        warmWorktreeCapacity: Int = 4,
        warmPaneCapacity: Int = 8
    ) throws {
        let surfaces = surfaces ?? FakeViewerSurfaces()
        mac = RemoteMac(
            id: RemoteDeviceID(value: "studio-mac"),
            label: "Studio Mac",
            fingerprint: try RemoteIdentityFingerprint(rawBytes: Data(repeating: 0x22, count: 32)),
            lastKnownBaseURL: URL(string: "http://studio.local:9443"),
            addedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        identity = RemoteMacIdentity(mac)
        model = FakeViewerModel(savedRemoteMacs: [mac])
        self.surfaces = surfaces
        self.state = state
        controller = RemoteWorktreeViewerController(
            model: model,
            surfaces: surfaces,
            workspaceDefaults: UserDefaults(suiteName: "RemoteWorktreeViewerControllerTests-\(UUID().uuidString)")!,
            agentViews: agentViews,
            presentError: { [errors] in errors.messages.append($0) },
            sleep: { [clock] in await clock.sleep($0) },
            warmWorktreeCapacity: warmWorktreeCapacity,
            warmPaneCapacity: warmPaneCapacity
        )
    }

    /// Publishes a snapshot, selects its worktree as a sidebar click would,
    /// and lets the surfaces open.
    static func opened(
        layout: Layout?,
        state: WorktreeWireState = .running,
        failingCreates: Int = 0,
        openResponse: WorktreeManagementResponse = .ok,
        surfaces: FakeViewerSurfaces? = nil,
        creationProgress: WorktreeCreationProgress? = nil,
        origin: WorktreeOrigin? = nil
    ) async throws -> ViewerHarness {
        let surfaces = surfaces ?? FakeViewerSurfaces()
        let harness = try ViewerHarness(surfaces: surfaces, state: state)
        surfaces.failingCreates = failingCreates
        harness.model.openWorktreeResponse = openResponse
        harness.model.worktreePanesByRemote = [harness.identity: [harness.worktree(layout).with(origin: origin, creationProgress: creationProgress)]]
        harness.controller.reconcile(worktreePanesByRemote: harness.model.worktreePanesByRemote)
        harness.controller.selectRemoteWorktree(harness.mac, worktreePath: path, acknowledging: false)
        await harness.settle()
        return harness
    }

    func publish(_ layout: Layout?, state: WorktreeWireState = .running) {
        self.state = state
        model.worktreePanesByRemote = [identity: [worktree(layout)]]
        controller.reconcile(worktreePanesByRemote: model.worktreePanesByRemote)
    }

    func terminal(_ sessionName: String) throws -> PaneSlotID {
        try #require(surfaces.liveTerminal(forSession: sessionName))
    }

    // Dispatch and deadline registration run in separate tasks. Firing the
    // manual clock before its sleeper registers would lose the timeout.
    func expireFirstPaneRequest() async throws {
        try await until("first pane request is in flight with its deadline armed") {
            !model.operationTasks.isEmpty && clock.requested.contains(.seconds(30))
        }
        clock.fire(.seconds(30))
        try await until("the viewer reports the timeout") { !errors.messages.isEmpty }
    }

    /// Answers the `index`th pane-control request once the viewer has sent
    /// it, waiting on that condition (bounded) rather than on a turn count,
    /// and failing the test rather than trapping if it never arrives.
    func answer(_ index: Int, _ response: PaneControlResponse) async throws {
        try await until("pane-control request \(index) is sent") {
            model.paneControls.indices.contains(index)
        }
        model.paneControls[index].resolve(response)
        await settle()
    }

    /// Yields until `condition` holds; bounded, with no wall-clock waits.
    func until(_ description: String, _ condition: () -> Bool) async throws {
        for _ in 0..<2_000 where !condition() {
            await Task.yield()
            surfaces.drainFirstResponders()
        }
        try #require(condition(), "timed out waiting until \(description); sent \(model.requests)")
    }

    /// Yields until the fakes have seen no new activity for 20 consecutive
    /// turns, so queued main-actor tasks and deferred first-responder
    /// promotions have run. Bounded, with no wall-clock waits; a viewer
    /// that keeps working past the bound is a test failure.
    ///
    /// Every task involved (the controller's, the fake pane-control and
    /// open tasks) is main-actor isolated, so a resumed continuation is
    /// enqueued on the main executor ahead of this loop's next turn; the
    /// longest chain (response, handler, dispatch, surface open) is a few
    /// hops, well inside 20 quiet turns. Positive waits on a request use
    /// `until` instead.
    func settle() async {
        var quietTurns = 0
        for _ in 0..<2_000 {
            let before = activity
            await Task.yield()
            surfaces.drainFirstResponders()
            quietTurns = activity == before ? quietTurns + 1 : 0
            if quietTurns >= 20 { return }
        }
        Issue.record("viewer did not settle within 2,000 turns")
    }

    private var activity: Int {
        model.paneControls.count + model.openedWorktrees.count + surfaces.events
            + clock.requested.count + errors.messages.count
    }

    private func worktree(_ layout: Layout?) -> WorktreePanes {
        WorktreePanes(
            path: Self.path,
            displayName: "feature",
            repoDisplayName: "graftty",
            displayBranch: "feature",
            state: state,
            isMainCheckout: false,
            prBadge: nil,
            stats: nil,
            attentionText: nil,
            layout: layout?.node
        )
    }
}

private indirect enum Layout {
    case leaf(String)
    case split(Layout, Layout)

    var node: PaneLayoutNode {
        switch self {
        case .leaf(let name):
            .leaf(sessionName: name, title: name, attentionText: nil, isBusy: false, attentionSource: nil)
        case let .split(left, right):
            .split(direction: .horizontal, ratio: 0.5, left: left.node, right: right.node)
        }
    }
}

@MainActor
private final class ViewerErrorLog {
    var messages: [String] = []
}

@MainActor
private final class ManualViewerClock {
    private(set) var requested: [Duration] = []
    private var sleepers: [(Duration, CheckedContinuation<Void, Never>)] = []

    func sleep(_ duration: Duration) async {
        requested.append(duration)
        await withCheckedContinuation { sleepers.append((duration, $0)) }
    }

    func fireNext(_ duration: Duration) {
        guard let index = sleepers.firstIndex(where: { $0.0 == duration }) else { return }
        sleepers.remove(at: index).1.resume()
    }

    func fire(_ duration: Duration) {
        let due = sleepers.filter { $0.0 == duration }
        sleepers.removeAll { $0.0 == duration }
        due.forEach { $0.1.resume() }
    }
}

@MainActor
private final class FakePaneControl {
    let request: PaneControlRequest
    private var resolved: PaneControlResponse?
    private var continuation: CheckedContinuation<PaneControlResponse, Never>?

    init(request: PaneControlRequest) {
        self.request = request
    }

    func response() async -> PaneControlResponse {
        if let resolved { return resolved }
        return await withCheckedContinuation { continuation = $0 }
    }

    func resolve(_ response: PaneControlResponse) {
        resolved = response
        continuation?.resume(returning: response)
        continuation = nil
    }
}

@MainActor
private final class FakeViewerModel: RemoteWorktreeViewerModel {
    var kind: RemoteDeviceKind?
    func pairedKind(for remote: RemoteMac) -> RemoteDeviceKind? { kind }
    /// The panes a viewer controlled each time it reported a change.
    private(set) var controlReports: [[RemoteMacIdentity: Set<ControlledPane>]] = []
    func controlChanged(in source: any ControlledPaneSource) { controlReports.append(source.controlledPanes) }
    @Published var savedRemoteMacs: [RemoteMac]
    var savedRemoteMacsChanges: AnyPublisher<[RemoteMac], Never> { $savedRemoteMacs.eraseToAnyPublisher() }
    var worktreePanesByRemote: [RemoteMacIdentity: [WorktreePanes]] = [:]
    var openWorktreeResponse: WorktreeManagementResponse = .ok
    var failingTerminalOpens = 0
    var holdNextTerminalOpen = false
    var heldTerminalOpen: CheckedContinuation<Void, Error>?
    private(set) var paneControls: [FakePaneControl] = []
    private(set) var operationTasks: [Task<PaneControlResponse, Never>] = []
    struct RecordedTerminalOpen {
        let sessionName: String
        let initialGrid: DisplayGrid?
        let hello: TerminalAttachHello?
        let visibility: TerminalVisibility?
        let resume: TerminalResumeCursor?
    }
    private(set) var openedWorktrees: [String] = []
    private(set) var startupGrids: [DisplayGrid?] = []
    private(set) var openedTerminalRequests: [RecordedTerminalOpen] = []
    private(set) var sockets: [FakeViewerTerminalClient] = []

    var requests: [PaneControlRequest] { paneControls.map(\.request) }

    init(savedRemoteMacs: [RemoteMac]) {
        self.savedRemoteMacs = savedRemoteMacs
    }

    func queuePaneControl(on remoteMac: RemoteMac, request: PaneControlRequest) -> Task<PaneControlResponse, Never> {
        let operation = FakePaneControl(request: request)
        paneControls.append(operation)
        let task = Task { await operation.response() }
        operationTasks.append(task)
        return task
    }

    func connectViewer(to remoteMac: RemoteMac) async throws {}

    func openViewerTerminalSession(
        identity: RemoteMacIdentity,
        sessionName: String,
        initialGrid: DisplayGrid?,
        hello: TerminalAttachHello?,
        visibility: TerminalVisibility?,
        resume: TerminalResumeCursor?
    ) async throws -> any WebSocketClient & Sendable {
        openedTerminalRequests.append(RecordedTerminalOpen(
            sessionName: sessionName,
            initialGrid: initialGrid,
            hello: hello,
            visibility: visibility,
            resume: resume
        ))
        return try await openViewerTerminalSession(identity: identity, sessionName: sessionName, initialGrid: initialGrid)
    }

    func openViewerTerminalSession(identity: RemoteMacIdentity, sessionName: String, initialGrid: DisplayGrid?) async throws
        -> any WebSocketClient & Sendable {
        startupGrids.append(initialGrid)
        return try await openViewerTerminalSession(identity: identity, sessionName: sessionName)
    }

    func openViewerTerminalSession(identity: RemoteMacIdentity, sessionName: String) async throws
        -> any WebSocketClient & Sendable {
        if holdNextTerminalOpen {
            holdNextTerminalOpen = false
            try await withCheckedThrowingContinuation { continuation in
                heldTerminalOpen = continuation
            }
        }
        if failingTerminalOpens > 0 {
            failingTerminalOpens -= 1
            throw CancellationError()
        }
        let socket = FakeViewerTerminalClient(sessionName: sessionName)
        sockets.append(socket)
        return socket
    }

    func openWorktree(on remoteMac: RemoteMac, worktreePath: String) async -> WorktreeManagementResponse {
        openedWorktrees.append(worktreePath)
        return openWorktreeResponse
    }

    /// The pane each acknowledgement named.
    private(set) var acknowledged: [String?] = []
    func acknowledgeViewedAttention(on remoteMac: RemoteMac, worktreePath: String, paneSessionName: String?) async {
        acknowledged.append(paneSessionName)
    }

    func sendWorktreeManagement(identity: RemoteMacIdentity, request: WorktreeManagementRequest) async throws
        -> WorktreeManagementResponse {
        .ok
    }
}

private final class FakeViewerTerminalClient: WebSocketClient, @unchecked Sendable {
    let sessionName: String
    private(set) var didClose = false

    init(sessionName: String) {
        self.sessionName = sessionName
    }

    func send(_ frame: WebSocketFrame) async throws {}
    let supportsWebControlTextFrames = true
    private let frames = AsyncStream<WebSocketFrame>.makeStream()
    func deliver(_ frame: WebSocketFrame) { frames.continuation.yield(frame) }
    func receive() async throws -> WebSocketFrame {
        for await frame in frames.stream { return frame }
        throw CancellationError()
    }
    func close() { didClose = true; frames.continuation.finish() }
}

@MainActor
private final class FakeViewerSurfaces: RemoteWorktreeViewerSurfaces {
    var startupGrid: DisplayGrid?
    func terminalStartupGrid() -> DisplayGrid? { startupGrid }
    var failingCreates = 0
    /// Every call the viewer makes, for `settle()`'s quiescence check.
    private(set) var events = 0
    private(set) var live: Set<PaneSlotID> = []
    private(set) var destroyed: [PaneSlotID] = []
    private(set) var pausedAndDestroyed: [PaneSlotID] = []
    var pauseCursors: [PaneSlotID: TerminalResumeCursor] = [:]
    private(set) var createdDisplayClientIDs: [DisplayClientID] = []
    private(set) var createdInitialVisibilities: [TerminalVisibility] = []
    /// Set to give each surface a running backend, keyed by session.
    var runsBackends = false
    private(set) var backends: [String: RemoteTerminalSurfaceBackend] = [:]
    var focused: PaneSlotID?
    private(set) var visibility: [PaneSlotID: Bool] = [:]
    private var sessionBySurface: [PaneSlotID: String] = [:]
    private var handlers: [PaneSlotID: (HostManagedPaneCommand) -> Void] = [:]
    private var unexpectedCloses: [PaneSlotID: () -> Void] = [:]
    private var pendingFirstResponders: [() -> Void] = []

    func liveTerminal(forSession sessionName: String) -> PaneSlotID? {
        live.first { sessionBySurface[$0] == sessionName }
    }

    func send(_ command: HostManagedPaneCommand, from terminalID: PaneSlotID) {
        handlers[terminalID]?(command)
    }

    func closeUnexpectedly(_ terminalID: PaneSlotID) {
        unexpectedCloses[terminalID]?()
    }

    func drainFirstResponders() {
        let pending = pendingFirstResponders
        pendingFirstResponders.removeAll()
        pending.forEach { $0() }
    }

    func hasRemoteSurface(_ terminalID: PaneSlotID) -> Bool {
        live.contains(terminalID)
    }

    func createRemoteSurface(
        terminalID: PaneSlotID,
        worktreePath: String,
        client: any WebSocketClient & Sendable,
        displayClientID: DisplayClientID,
        initialVisibility: TerminalVisibility,
        onBackendCreated: @escaping (RemoteTerminalSurfaceBackend) -> Void,
        onUnexpectedClose: @escaping () -> Void,
        agentCompletions: @escaping () async throws -> [AgentCompletionCandidate]
    ) -> Bool {
        createdDisplayClientIDs.append(displayClientID)
        createdInitialVisibilities.append(initialVisibility)
        guard createRemoteSurface(
            terminalID: terminalID,
            worktreePath: worktreePath,
            client: client,
            onUnexpectedClose: onUnexpectedClose,
            agentCompletions: agentCompletions
        ) else { return false }
        if runsBackends, let session = sessionBySurface[terminalID] {
            let backend = RemoteTerminalSurfaceBackend(client: client, displayClientID: displayClientID,
                                                       initialVisibility: initialVisibility, onUnexpectedClose: {})
            backends[session] = backend
            onBackendCreated(backend)
            backend.bindSurfaceSync(currentGridSize: { (80, 24) }, requestRefresh: {})
            try? backend.start(surface: fakeSurface())
        }
        return true
    }

    func pauseAndDestroySurface(terminalID: PaneSlotID) -> TerminalResumeCursor? {
        pausedAndDestroyed.append(terminalID)
        let cursor = pauseCursors[terminalID]
        destroySurface(terminalID: terminalID)
        return cursor
    }

    func createRemoteSurface(
        terminalID: PaneSlotID,
        worktreePath: String,
        client: any WebSocketClient & Sendable,
        onUnexpectedClose: @escaping () -> Void,
        agentCompletions: @escaping () async throws -> [AgentCompletionCandidate]
    ) -> Bool {
        events += 1
        guard failingCreates == 0 else {
            failingCreates -= 1
            return false
        }
        live.insert(terminalID)
        sessionBySurface[terminalID] = (client as? FakeViewerTerminalClient)?.sessionName
        unexpectedCloses[terminalID] = onUnexpectedClose
        return true
    }

    func destroySurface(terminalID: PaneSlotID) {
        events += 1
        if live.remove(terminalID) != nil { destroyed.append(terminalID) }
        handlers[terminalID] = nil
        unexpectedCloses[terminalID] = nil
        if focused == terminalID { focused = nil }
    }

    func setVisible(_ visible: Bool, for terminalID: PaneSlotID) {
        events += 1
        visibility[terminalID] = visible
    }

    func setFocus(_ terminalID: PaneSlotID) {
        events += 1
        focused = terminalID
    }

    func registerHostManagedPaneCommandHandler(
        for terminalID: PaneSlotID,
        handler: @escaping (HostManagedPaneCommand) -> Void
    ) {
        events += 1
        handlers[terminalID] = handler
    }

    func promoteToFirstResponder(
        _ terminalID: PaneSlotID,
        when shouldFocus: (() -> Bool)?,
        onFocused: (() -> Void)?
    ) {
        events += 1
        pendingFirstResponders.append {
            if shouldFocus?() ?? true { onFocused?() }
        }
    }
}

@Suite("@spec REMOTE-13.66: While an explicitly selected remote worktree resolves its route, the application shall show a connecting screen, and shall remove that screen when the route resolves, when resolving fails for a pane, or when any other navigation supersedes the selection.")
@MainActor
struct RemoteRouteSelectorTests {
    @Test func connectingScreenLastsUntilTheRouteResolves() async throws {
        let route = try await SelectorHarness()
        route.selectWorktree()
        #expect(route.selector.wakeFlow?.phase == .waking)
        route.gate.open()
        await route.viewer.settle()
        #expect(route.selector.wakeFlow == nil)
        #expect(route.applied == 1)
        #expect(route.viewer.controller.selectedRemoteWorktreePath == SelectorHarness.other)
    }

    @Test func removingTheConnectingHostCancelsTheSelection() async throws {
        let route = try await SelectorHarness()
        route.selectWorktree()
        #expect(route.selector.wakeFlow?.phase == .waking)
        route.viewer.model.savedRemoteMacs = []
        #expect(route.selector.wakeFlow == nil)
        route.gate.open()
        await route.viewer.settle()
        #expect(route.applied == 0)
        #expect(route.viewer.controller.selectedRemoteIdentity == nil)
        #expect(route.viewer.controller.selectedRemoteWorktreePath == nil)
    }

    @Test func failedPaneSelectionRemovesAnEarlierConnectingScreen() async throws {
        let route = try await SelectorHarness()
        route.selectWorktree()
        route.failure = RouteDown()
        route.selectPane("b")
        route.gate.open()
        await route.viewer.settle()
        #expect(route.selector.wakeFlow == nil)
        #expect(route.viewer.errors.messages == ["route down"])
        #expect(route.applied == 0)
    }

    @Test func paneWithoutAKnownRowRemovesAnEarlierConnectingScreen() async throws {
        let route = try await SelectorHarness()
        route.selectWorktree()
        route.selector.select(.init(remoteMac: route.viewer.mac, worktreePath: "/repo/gone", target: .pane(sessionName: "b")),
                              source: nil, willApply: { route.applied += 1 })
        #expect(route.selector.wakeFlow == nil)
        route.gate.open()
        await route.viewer.settle()
        #expect(route.applied == 0)
    }

    @Test func failedWorktreeOffersRetryUntilNavigationMovesOn() async throws {
        let route = try await SelectorHarness()
        route.failure = RouteDown()
        route.selectWorktree()
        route.gate.open()
        await route.viewer.settle()
        #expect(route.selector.wakeFlow?.phase == .failed(message: "route down"))
        #expect(route.viewer.errors.messages.isEmpty)
        route.selector.cancel()
        #expect(route.selector.wakeFlow == nil)
    }

    @Test func supersededSelectionIsNeverApplied() async throws {
        let route = try await SelectorHarness()
        var published = 0
        let changes = route.viewer.controller.objectWillChange.sink { published += 1 }
        defer { changes.cancel() }
        route.selectWorktree()
        #expect(published > 0)
        route.selector.cancel()
        route.gate.open()
        await route.viewer.settle()
        #expect(route.selector.wakeFlow == nil)
        #expect(route.applied == 0)
        #expect(route.viewer.controller.selectedRemoteWorktreePath == ViewerHarness.path)
    }

    @Test func resolvedPaneIsSelected() async throws {
        let route = try await SelectorHarness()
        route.selectPane("b")
        #expect(route.selector.wakeFlow == nil)
        route.gate.open()
        await route.viewer.settle()
        #expect(route.applied == 1)
        #expect(route.viewer.controller.selectedRemotePaneSessionName == "b")
    }

    /// A pane selection shows no connecting screen, so the terminal it would
    /// replace stays on screen and can be focused while the route resolves.
    @Test func focusingAVisiblePaneSupersedesAPendingPaneSelection() async throws {
        let route = try await SelectorHarness()
        route.selectPane("b")
        route.viewer.controller.focusTerminal(try route.viewer.terminal("a"))
        route.gate.open()
        await route.viewer.settle()
        #expect(route.applied == 0)
        #expect(route.viewer.controller.selectedRemotePaneSessionName == "a")
    }

    /// The connecting screen covers the terminals, so a focus that arrives
    /// while a worktree resolves did not come from the user.
    @Test func focusLeavesAWorktreeSelectionResolving() async throws {
        let route = try await SelectorHarness()
        route.selectWorktree()
        route.viewer.controller.focusTerminal(try route.viewer.terminal("a"))
        #expect(route.selector.wakeFlow?.phase == .waking)
        route.gate.open()
        await route.viewer.settle()
        #expect(route.applied == 1)
        #expect(route.viewer.controller.selectedRemoteWorktreePath == SelectorHarness.other)
    }

    @Test func routeToARowThatStartedDeletingChangesNothing() async throws {
        let route = try await SelectorHarness()
        route.selectWorktree()
        route.startDeletingOther()
        route.gate.open()
        await route.viewer.settle()
        #expect(route.selector.wakeFlow == nil)
        #expect(route.applied == 0)
        #expect(route.viewer.controller.selectedRemoteWorktreePath == ViewerHarness.path)
    }
}

private struct RouteDown: LocalizedError {
    var errorDescription: String? { "route down" }
}

/// A viewer on `/repo/feature` (panes a and b) with a second worktree, whose
/// route resolver waits on `gate` and then throws `failure` if one is set.
@MainActor
private final class SelectorHarness {
    static let other = "/repo/other"
    let viewer: ViewerHarness
    let gate = RouteGate()
    var failure: (any Error)?
    var applied = 0
    var selector: RemoteRouteSelector { viewer.controller.routeSelector }

    init() async throws {
        viewer = try await ViewerHarness.opened(layout: .split(.leaf("a"), .leaf("b")))
        let row = try #require(viewer.model.worktreePanesByRemote[viewer.identity]?.first)
        viewer.model.worktreePanesByRemote = [viewer.identity: [row, row.with(path: Self.other, layout: Layout.leaf("c").node)]]
        viewer.controller.reconcile(worktreePanesByRemote: viewer.model.worktreePanesByRemote)
        viewer.controller.ensureWorktree = { [unowned self] _, worktree in
            let failure = self.failure
            await self.gate.wait()
            if let failure { throw failure }
            return worktree
        }
    }

    private func row(_ path: String) -> WorktreePanes? {
        viewer.model.worktreePanesByRemote[viewer.identity]?.first { $0.path == path }
    }

    func selectWorktree() {
        selector.select(.init(remoteMac: viewer.mac, worktreePath: Self.other, target: .worktree),
                        source: row(Self.other), willApply: { self.applied += 1 })
    }

    /// Publishes a snapshot in which the second worktree is being deleted.
    func startDeletingOther() {
        let deleting = WorktreePanes(path: Self.other, displayName: "other", repoDisplayName: "graftty",
            displayBranch: "other", state: .deleting, isMainCheckout: false, prBadge: nil, stats: nil,
            attentionText: nil, layout: nil)
        viewer.model.worktreePanesByRemote = [viewer.identity: [row(ViewerHarness.path), deleting].compactMap { $0 }]
        viewer.controller.reconcile(worktreePanesByRemote: viewer.model.worktreePanesByRemote)
    }

    func selectPane(_ sessionName: String) {
        selector.select(.init(remoteMac: viewer.mac, worktreePath: ViewerHarness.path, target: .pane(sessionName: sessionName)),
                        source: row(ViewerHarness.path), willApply: { self.applied += 1 })
    }
}

@MainActor
private final class RouteGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}
