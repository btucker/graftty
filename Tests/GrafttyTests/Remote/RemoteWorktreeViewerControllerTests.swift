import Combine
import CoreGraphics
import Foundation
import GrafttyProtocol
import GrafttyRemoteClient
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
        #expect(viewer.model.requests == [.split(target: "a", direction: .right), .close(target: "b")])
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

    @Test("@spec REMOTE-24.25: If a cancelled route recovery reports that its worktree is unavailable, then the viewer shall preserve the newer selection.")
    func unavailableOldRouteDoesNotClearNewSelection() async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"))
        let original = try #require(viewer.model.worktreePanesByRemote[viewer.identity]?.first)
        let next = original.with(path: "/repo/next", layout: Layout.leaf("b").node)
        viewer.model.worktreePanesByRemote = [viewer.identity: [original, next]]
        viewer.controller.resolveWorktreeRoute = { _, _, _ in
            viewer.controller.selectRemoteWorktree(viewer.mac, worktreePath: next.path, acknowledging: false)
            throw HostRouteResolver<RemoteMacIdentity>.Failure.worktreeUnavailable
        }
        viewer.surfaces.closeUnexpectedly(try viewer.terminal("a"))
        await viewer.settle()
        viewer.clock.fire(.milliseconds(750))
        await viewer.settle()
        #expect(viewer.controller.selectedRemoteWorktreePath == next.path)
        #expect(viewer.surfaces.liveTerminal(forSession: "b") != nil)
        viewer.controller.resolveWorktreeRoute = nil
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

    @Test("A newer explicit open prevents adoption of an older recovery")
    func explicitOpenCancelsOldRouteRecovery() async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"))
        let original = try #require(viewer.model.worktreePanesByRemote[viewer.identity]?.first)
        var attempted = false
        var intent: UUID?
        viewer.controller.resolveWorktreeRoute = { _, _, _ in
            attempted = true
            intent = viewer.controller.beginRouteSelection()
            return (viewer.mac, original.with(path: "old-recovery"))
        }
        viewer.surfaces.closeUnexpectedly(try viewer.terminal("a"))
        await viewer.settle()
        viewer.clock.fire(.milliseconds(750))
        await viewer.settle()
        #expect(attempted)
        #expect(viewer.controller.selectedRemoteWorktreePath == original.path)
        viewer.controller.endRouteSelection(try #require(intent))
    }

    @Test("Focusing another pane during recovery retains reconnect and the newer focus", arguments: [false, true])
    func focusDuringRouteRecoveryRetainsReconnect(nonTerminal: Bool) async throws {
        let viewer = try await ViewerHarness.opened(layout: .split(.leaf("a"), .leaf("b")))
        let row = try #require(viewer.model.worktreePanesByRemote[viewer.identity]?.first)
        var recoveries = 0
        viewer.controller.resolveWorktreeRoute = { _, _, _ in recoveries += 1; return (viewer.mac, row) }
        viewer.surfaces.closeUnexpectedly(try viewer.terminal("a"))
        await viewer.settle()
        if nonTerminal {
            let key = RemoteWorktreeViewerController.WorktreeKey(identity: viewer.identity, worktreePath: row.path)
            viewer.controller.focusWorkspaceContent("b", for: key)
        } else {
            viewer.controller.focusTerminal(try viewer.terminal("b"))
        }
        await viewer.settle()
        viewer.clock.fire(.milliseconds(750))
        await viewer.settle()
        #expect(recoveries == 1)
        #expect(viewer.surfaces.liveTerminal(forSession: "a") != nil)
        #expect(viewer.controller.selectedRemotePaneSessionName == "b")
    }

    @Test("A terminal establishment failure explores another path before retrying the failed host")
    func terminalOpenFailureUsesRouteRecovery() async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"))
        let row = try #require(viewer.model.worktreePanesByRemote[viewer.identity]?.first)
        var failures: Set<RemoteMacIdentity> = []
        viewer.controller.resolveWorktreeRoute = { _, _, excluded in
            failures = excluded
            return (viewer.mac, row)
        }
        viewer.model.failingTerminalOpens = 1
        viewer.surfaces.closeUnexpectedly(try viewer.terminal("a"))
        await viewer.settle()
        viewer.clock.fire(.milliseconds(750))
        await viewer.settle()
        viewer.clock.fire(.milliseconds(750))
        await viewer.settle()
        #expect(failures == [viewer.identity])
        #expect(viewer.surfaces.liveTerminal(forSession: "a") != nil)
    }

    @Test("Recovery never reopens a worktree whose final pane closed")
    func closedWorktreeIsNotReopenedByRecovery() async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"))
        viewer.controller.resolveWorktreeRoute = { _, _, _ in
            (viewer.mac, viewer.model.worktreePanesByRemote[viewer.identity]!.first!)
        }
        viewer.surfaces.closeUnexpectedly(try viewer.terminal("a"))
        viewer.publish(nil, state: .closed)
        await viewer.settle()
        viewer.clock.fire(.milliseconds(750))
        await viewer.settle()
        #expect(viewer.model.openedWorktrees.isEmpty)
    }

    @Test("@spec REMOTE-13.62: When a selected Mac terminal loses its delivery path, the application shall resolve a direct-first replacement route and reconnect using its identifiers, while keeping a healthy active relay when direct access later returns.")
    func droppedPathRecoversWithoutMigratingHealthySession() async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("direct-pane"))
        let original = try #require(viewer.model.worktreePanesByRemote[viewer.identity]?.first)
        let gateway = RemoteMac(id: .init(value: "gateway"), label: "Tailscale Mac", fingerprint: try .init(rawBytes: Data(repeating: 3, count: 32)))
        let gatewayIdentity = RemoteMacIdentity(gateway)
        let relayed = original.with(path: "relay-worktree-feature",
            layout: .leaf(sessionName: "relay-pane", title: "Terminal", attentionText: nil, isBusy: false, attentionSource: nil),
            origin: .init(deviceID: viewer.mac.id, deviceLabel: viewer.mac.label, relayDepth: 1))
        viewer.model.savedRemoteMacs.append(gateway)
        viewer.model.worktreePanesByRemote[gatewayIdentity] = [relayed]
        var recoveries = 0
        viewer.controller.resolveWorktreeRoute = { _, _, _ in recoveries += 1; return (gateway, relayed) }
        viewer.model.worktreePanesByRemote[viewer.identity] = nil
        viewer.controller.reconcile(worktreePanesByRemote: viewer.model.worktreePanesByRemote)
        await viewer.settle()
        viewer.clock.fire(.milliseconds(750))
        await viewer.settle()
        #expect(recoveries == 1)
        #expect(viewer.controller.selectedRemoteIdentity == gatewayIdentity)
        #expect(viewer.controller.selectedRemoteWorktreePath == relayed.path)
        #expect(viewer.surfaces.liveTerminal(forSession: "relay-pane") != nil)
        viewer.model.worktreePanesByRemote[viewer.identity] = [original]
        viewer.controller.reconcile(worktreePanesByRemote: viewer.model.worktreePanesByRemote)
        await viewer.settle()
        #expect(recoveries == 1)
        #expect(viewer.controller.selectedRemoteIdentity == gatewayIdentity)
    }

    @Test("@spec REMOTE-13.54: When a Mac selects a worktree relayed by its paired intermediary, the viewer shall display its terminal layout and send pane commands using that intermediary's session identifiers.")
    func downstreamWorktreeOpensThroughIntermediary() async throws {
        let downstream = WorktreeOrigin(deviceID: .init(value: "worker"), deviceLabel: "Worker", relayDepth: 1)
        let viewer = try await ViewerHarness.opened(layout: .leaf("relayed-pane"), origin: downstream)
        #expect(viewer.controller.selectedWorktreeSnapshot?.origin == downstream)
        let terminal = try viewer.terminal("relayed-pane")
        viewer.surfaces.send(.close, from: terminal)
        await viewer.settle()
        #expect(viewer.model.requests == [.close(target: "relayed-pane")])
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
            .close(target: "c"),
        ])
        try await viewer.answer(2, .ok)
        #expect(viewer.errors.messages.isEmpty)
    }

    @Test("@spec REMOTE-24.14: If a dispatched remote split or close has no reply after thirty seconds, then the Mac viewer shall report the timeout, cancel that worktree's queued mutations, and ignore the expired dispatch's late result.", arguments: [HostManagedPaneCommand.split(.right), .close])
    func hungMutationTimesOutAndIgnoresLateReply(command: HostManagedPaneCommand) async throws {
        let viewer = try await ViewerHarness.opened(layout: .leaf("a"))
        let a = try viewer.terminal("a")
        viewer.surfaces.send(command, from: a)
        viewer.surfaces.send(.split(.down), from: a)
        await viewer.settle()
        viewer.clock.fire(.seconds(30))
        await viewer.settle()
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
        await viewer.settle()
        viewer.clock.fire(.seconds(30))
        await viewer.settle()
        viewer.surfaces.send(.split(.down), from: a)
        viewer.surfaces.send(.close, from: a)
        await viewer.settle()
        #expect(viewer.model.requests.count == 2)
        try await viewer.answer(0, .error(code: "downstream-unavailable", message: "late failure"))
        #expect(viewer.errors.messages.count == 1)
        try await viewer.answer(1, .splitCreated(sessionName: "b"))
        #expect(viewer.model.requests.last == .close(target: "b"))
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
        #expect(viewer.model.requests.last == .close(target: "b"))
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

    @Test("@spec REMOTE-24.6: When a remote close succeeds, the Mac viewer shall remove the closed terminal surface and focus an available replacement before the next snapshot arrives, and shall ignore commands from the final closed pane until a snapshot catches up.")
    func successfulCloseProjectsTheLayout() async throws {
        let viewer = try await ViewerHarness.opened(layout: .split(.leaf("a"), .leaf("b")))
        let a = try viewer.terminal("a")
        let b = try viewer.terminal("b")

        viewer.surfaces.send(.close, from: a)
        await viewer.settle()
        #expect(viewer.model.requests == [.close(target: "a")])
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
        #expect(last.model.requests == [.close(target: "a")])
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
    let controller: RemoteWorktreeViewerController
    var state: WorktreeWireState

    private init(surfaces: FakeViewerSurfaces, state: WorktreeWireState) throws {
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
            presentError: { [errors] in errors.messages.append($0) },
            sleep: { [clock] in await clock.sleep($0) }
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
    var savedRemoteMacs: [RemoteMac]
    var worktreePanesByRemote: [RemoteMacIdentity: [WorktreePanes]] = [:]
    var openWorktreeResponse: WorktreeManagementResponse = .ok
    var failingTerminalOpens = 0
    var holdNextTerminalOpen = false
    var heldTerminalOpen: CheckedContinuation<Void, Error>?
    private(set) var paneControls: [FakePaneControl] = []
    private(set) var operationTasks: [Task<PaneControlResponse, Never>] = []
    private(set) var openedWorktrees: [String] = []
    private(set) var startupGrids: [DisplayGrid?] = []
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

    func acknowledgeViewedAttention(on remoteMac: RemoteMac, worktreePath: String, paneSessionName: String?) async {}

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
    func receive() async throws -> WebSocketFrame { throw CancellationError() }
    func close() { didClose = true }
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
        viewer.controller.resolveWorktreeRoute = { [unowned self] mac, worktree, _ in
            let failure = self.failure
            await self.gate.wait()
            if let failure { throw failure }
            return (mac, worktree)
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
