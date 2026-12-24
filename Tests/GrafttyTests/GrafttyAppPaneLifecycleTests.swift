import AppKit
import GhosttyKit
import GrafttyProtocol
import SwiftUI
import Testing
@testable import Graftty
@testable import GrafttyKit

@MainActor
@Suite("GrafttyApp pane lifecycle")
struct GrafttyAppPaneLifecycleTests {
    @Test("@spec AGENT-6.152: If a managed agent's terminal backend fails to start, then the application shall reject the launch and remove its unusable pane instead of reporting an attachable session.", arguments: [true, false])
    func firstManagedAgentRejectsBackendFailure(synchronousFailure: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pane = PaneSlotID(), session = PaneSessionID()
        var agent = ManagedAgent(name: "First", provider: .codex, parent: nil, status: .starting)
        agent.paneSlotID = pane
        agent.paneSessionID = session
        var worktree = WorktreeEntry(path: "/repo/empty", branch: "empty", state: .closed)
        worktree.agents = [agent]
        var state = AppState(repos: [RepoEntry(path: "/repo", displayName: "repo", worktrees: [worktree])])
        let binding = Binding<AppState>(get: { state }, set: { state = $0 })
        let manager = TerminalManager(socketPath: "/tmp/graftty-first-agent-failure.sock")
        let backend = FakeSurfaceHandleZmxBackend(startError: synchronousFailure ? CocoaError(.fileReadUnknown) : nil)
        backend.startupSucceeded = false
        let harness = SurfaceHandleTestHarness(surface: fakeSurface())
        let handle = try #require(SurfaceHandle(terminalID: pane, app: fakeApp(), worktreePath: worktree.path,
            socketPath: "/tmp/graftty-first-agent-failure.sock", zmxSpawnConfiguration: testSurfaceHandleSpawnConfiguration(),
            surfaceFactory: harness.factory, zmxBackendFactory: { _, _, _, _ in backend }))
        manager.insertSurfaceForTesting(handle, for: pane)
        let persister = AppStatePersister(write: { _ in }, schedule: { _, _ in {} })

        let response = await GrafttyApp.$appStatePersisterOverride.withValue(persister) {
            await SocketRequestRouter.addPane(path: worktree.path, direction: .right, command: nil,
                agentRuntime: .codex, agentPrompt: nil, managedAgent: agent, selectTab: false,
                teamInbox: TeamInbox(rootDirectory: directory), appState: binding, terminalManager: manager)
        }

        guard case .error = response else { Issue.record("Expected startup failure, got \(response)"); return }
        #expect(state.repos[0].worktrees[0].splitTree.allLeaves.isEmpty)
        #expect(manager.handle(for: pane) == nil)
    }

    @Test("@spec AGENT-6.150: When a managed agent starts in a worktree with no panes, the application shall use its reserved pane and session as the first pane without creating a shell first or changing the selected worktree.", arguments: [WorktreeState.closed, .running])
    func firstManagedAgentUsesReservedSession(state initialState: WorktreeState) throws {
        let pane = PaneSlotID(), session = PaneSessionID()
        var agent = ManagedAgent(name: "First", provider: .codex, parent: nil, status: .starting)
        agent.paneSlotID = pane
        agent.paneSessionID = session
        var worktree = WorktreeEntry(path: "/repo/empty", branch: "empty", state: initialState)
        worktree.agents = [agent]
        var state = AppState(repos: [RepoEntry(path: "/repo", displayName: "repo", worktrees: [worktree])],
            selectedWorktreePath: "/repo/other")
        let binding = Binding<AppState>(get: { state }, set: { state = $0 })
        let manager = TerminalManager(socketPath: "/tmp/graftty-first-agent-test.sock")
        let backend = FakeSurfaceHandleZmxBackend()
        let harness = SurfaceHandleTestHarness(surface: fakeSurface())
        let handle = try #require(SurfaceHandle(terminalID: pane, app: fakeApp(), worktreePath: worktree.path,
            socketPath: "/tmp/graftty-first-agent-test.sock", zmxSpawnConfiguration: testSurfaceHandleSpawnConfiguration(),
            surfaceFactory: harness.factory, zmxBackendFactory: { _, _, _, _ in backend }))
        manager.insertSurfaceForTesting(handle, for: pane)

        #expect(PaneCommands.startWorktree(path: worktree.path, appState: binding, terminalManager: manager,
            startSurfacesInBackground: true, initialAgent: agent) == .started)

        let opened = state.repos[0].worktrees[0]
        #expect(opened.splitTree.allLeaves == [pane])
        #expect(opened.paneSessions == [pane: session])
        #expect(opened.state == .running)
        #expect(backend.startCount == 1)
        #expect(state.selectedWorktreePath == "/repo/other")
    }

    @Test("""
    @spec REMOTE-13.13: When a user selects a closed remote worktree or a \
    relayed client opens one, the owning Mac shall start the worktree \
    without changing the owner's selected worktree.
    """)
    func remoteOpenStartsClosedWorktree() throws {
        let pane = PaneSlotID()
        let session = PaneSessionID()
        var worktree = WorktreeEntry(
            path: "/repo/feature",
            branch: "feature",
            state: .closed
        )
        worktree.splitTree = SplitTree(root: .leaf(pane))
        worktree.paneSessions[pane] = session
        var state = AppState(
            repos: [
                RepoEntry(
                    path: "/repo",
                    displayName: "repo",
                    worktrees: [worktree]
                ),
            ],
            selectedWorktreePath: "/repo/other"
        )
        let binding = Binding<AppState>(
            get: { state },
            set: { state = $0 }
        )
        let manager = TerminalManager(socketPath: "/tmp/graftty-open-test.sock")
        let backend = FakeSurfaceHandleZmxBackend()
        let harness = SurfaceHandleTestHarness(surface: fakeSurface())
        let handle = try #require(SurfaceHandle(
            terminalID: pane,
            app: fakeApp(),
            worktreePath: worktree.path,
            socketPath: "/tmp/graftty-open-test.sock",
            zmxSpawnConfiguration: testSurfaceHandleSpawnConfiguration(),
            surfaceFactory: harness.factory,
            zmxBackendFactory: { _, _, _, _ in backend }
        ))
        manager.insertSurfaceForTesting(handle, for: pane)

        let result = PaneCommands.startWorktree(
            path: worktree.path,
            appState: binding,
            terminalManager: manager,
            startSurfacesInBackground: true
        )

        let opened = state.repos[0].worktrees[0]
        #expect(result == .started)
        #expect(opened.state == .running)
        #expect(opened.splitTree.containsLeaf(pane))
        #expect(opened.paneSessions[pane] == session)
        #expect(manager.isFirstPane(pane))
        #expect(backend.startCount == 1)
        #expect(state.selectedWorktreePath == "/repo/other")
    }

    @Test("local worktree open keeps zmx start deferred until layout")
    func localOpenKeepsSurfaceStartDeferred() throws {
        let pane = PaneSlotID()
        let session = PaneSessionID()
        var worktree = WorktreeEntry(
            path: "/repo/local",
            branch: "local",
            state: .closed
        )
        worktree.splitTree = SplitTree(root: .leaf(pane))
        worktree.paneSessions[pane] = session
        var state = AppState(
            repos: [
                RepoEntry(
                    path: "/repo",
                    displayName: "repo",
                    worktrees: [worktree]
                ),
            ]
        )
        let binding = Binding<AppState>(
            get: { state },
            set: { state = $0 }
        )
        let manager = TerminalManager(socketPath: "/tmp/graftty-open-test.sock")
        let backend = FakeSurfaceHandleZmxBackend()
        let harness = SurfaceHandleTestHarness(surface: fakeSurface())
        let handle = try #require(SurfaceHandle(
            terminalID: pane,
            app: fakeApp(),
            worktreePath: worktree.path,
            socketPath: "/tmp/graftty-open-test.sock",
            zmxSpawnConfiguration: testSurfaceHandleSpawnConfiguration(),
            surfaceFactory: harness.factory,
            zmxBackendFactory: { _, _, _, _ in backend }
        ))
        manager.insertSurfaceForTesting(handle, for: pane)

        #expect(PaneCommands.startWorktree(
            path: worktree.path,
            appState: binding,
            terminalManager: manager
        ) == .started)
        #expect(backend.startCount == 0)
    }

    @Test("""
    @spec TERM-1.4: When the application reopens a closed worktree with a \
    saved multi-pane split tree, it shall designate exactly one pane for \
    worktree-level startup-command eligibility: the remembered primary pane \
    when it is still present in the split tree. Focus changes shall not \
    change the primary pane. State saved before primary-pane persistence \
    shall migrate once from a valid retained focus, then tree order.
    """)
    func reopeningMultiPaneWorktreeRemembersPrimaryIndependentlyOfFocus() {
        let left = PaneSlotID()
        let right = PaneSlotID()
        var worktree = WorktreeEntry(
            path: "/repo/restarted-zmx",
            branch: "restarted-zmx",
            state: .closed
        )
        worktree.splitTree = SplitTree(root: .split(.init(
            direction: .horizontal,
            ratio: 0.5,
            left: .leaf(left),
            right: .leaf(right)
        )))
        worktree.primaryPaneSlotID = left
        worktree.focusedPaneSlotID = right

        var state = AppState(repos: [
            RepoEntry(
                path: "/repo",
                displayName: "repo",
                worktrees: [worktree]
            ),
        ])
        let binding = Binding<AppState>(
            get: { state },
            set: { state = $0 }
        )
        let manager = TerminalManager(
            socketPath: "/tmp/graftty-multi-pane-open-test.sock"
        )

        #expect(PaneCommands.startWorktree(
            path: worktree.path,
            appState: binding,
            terminalManager: manager
        ) == .started)
        #expect(manager.isFirstPane(left))
        #expect(!manager.isFirstPane(right))
        #expect(state.repos[0].worktrees[0].primaryPaneSlotID == left)
        #expect(state.repos[0].worktrees[0].focusedPaneSlotID == right)

        let fallbackLeft = PaneSlotID()
        let fallbackRight = PaneSlotID()
        var fallbackWorktree = WorktreeEntry(
            path: "/repo/restarted-zmx-no-focus",
            branch: "restarted-zmx-no-focus",
            state: .closed
        )
        fallbackWorktree.splitTree = SplitTree(root: .split(.init(
            direction: .horizontal,
            ratio: 0.5,
            left: .leaf(fallbackLeft),
            right: .leaf(fallbackRight)
        )))
        fallbackWorktree.focusedPaneSlotID = PaneSlotID()
        var fallbackState = AppState(repos: [
            RepoEntry(
                path: "/repo",
                displayName: "repo",
                worktrees: [fallbackWorktree]
            ),
        ])
        let fallbackBinding = Binding<AppState>(
            get: { fallbackState },
            set: { fallbackState = $0 }
        )
        let fallbackManager = TerminalManager(
            socketPath: "/tmp/graftty-multi-pane-fallback-test.sock"
        )

        #expect(PaneCommands.startWorktree(
            path: fallbackWorktree.path,
            appState: fallbackBinding,
            terminalManager: fallbackManager
        ) == .started)
        #expect(fallbackManager.isFirstPane(fallbackLeft))
        #expect(!fallbackManager.isFirstPane(fallbackRight))
        #expect(
            fallbackState.repos[0].worktrees[0].primaryPaneSlotID
                == fallbackLeft
        )
        #expect(
            fallbackState.repos[0].worktrees[0].focusedPaneSlotID
                == fallbackLeft
        )
    }

    @Test("""
    @spec ZMX-7.5: When the application prepares a persisted running \
    multi-pane worktree for restoration, it shall mark every leaf as \
    rehydrated and its remembered primary leaf as the sole first-pane-eligible \
    pane, independent of the retained focus, so later missing-session recovery \
    can recreate missing shells without touching surviving sessions.
    """)
    func runningRestoreRetainsOnePrimaryMarkerForSessionLoss() {
        let left = PaneSlotID()
        let right = PaneSlotID()
        var worktree = WorktreeEntry(
            path: "/repo/restored-running",
            branch: "restored-running",
            state: .running
        )
        worktree.splitTree = SplitTree(root: .split(.init(
            direction: .horizontal,
            ratio: 0.5,
            left: .leaf(left),
            right: .leaf(right)
        )))
        worktree.primaryPaneSlotID = left
        worktree.focusedPaneSlotID = right
        let manager = TerminalManager(
            socketPath: "/tmp/graftty-running-restore-test.sock"
        )

        GrafttyApp.prepareRunningWorktreeForRestore(
            &worktree,
            terminalManager: manager
        )

        #expect(manager.wasRehydrated(left))
        #expect(manager.wasRehydrated(right))
        #expect(manager.isFirstPane(left))
        #expect(!manager.isFirstPane(right))
        #expect(worktree.primaryPaneSlotID == left)
        #expect(worktree.focusedPaneSlotID == right)
        #expect(worktree.paneSessions[left] != nil)
        #expect(worktree.paneSessions[right] != nil)
    }

    @Test("remote open is idempotent and refuses unavailable worktrees")
    func remoteOpenValidatesState() {
        let running = WorktreeEntry(
            path: "/repo/running",
            branch: "running",
            state: .running
        )
        let stale = WorktreeEntry(
            path: "/repo/stale",
            branch: "stale",
            state: .stale
        )
        var state = AppState(
            repos: [
                RepoEntry(
                    path: "/repo",
                    displayName: "repo",
                    worktrees: [running, stale]
                ),
            ]
        )
        let binding = Binding<AppState>(
            get: { state },
            set: { state = $0 }
        )
        let manager = TerminalManager(socketPath: "/tmp/graftty-open-test.sock")

        #expect(PaneCommands.startWorktree(
            path: running.path,
            appState: binding,
            terminalManager: manager
        ) == .alreadyRunning)
        #expect(PaneCommands.startWorktree(
            path: stale.path,
            appState: binding,
            terminalManager: manager
        ) == .unavailable)
        #expect(PaneCommands.startWorktree(
            path: "/repo/missing",
            appState: binding,
            terminalManager: manager
        ) == .notFound)
    }

    @Test("""
    @spec REMOTE-13.15: While a remote worktree is selected, the application \
    shall route split, close, focus, zoom, resize, and equalize commands \
    through that worktree's host-managed pane command handler.
    """)
    func hostManagedPaneCommandRouting() {
        let remote = PaneSlotID()
        let local = PaneSlotID()
        let manager = TerminalManager(socketPath: "/tmp/graftty-command-test.sock")
        var received: [HostManagedPaneCommand] = []
        manager.registerHostManagedPaneCommandHandler(for: remote) {
            received.append($0)
        }

        let commands: [HostManagedPaneCommand] = [
            .split(.left),
            .close,
            .focus(.right),
            .focusOrder(forward: true),
            .toggleZoom,
            .resize(direction: .down, amount: 4),
            .equalize,
        ]
        for command in commands {
            #expect(manager.routeHostManagedPaneCommand(
                command,
                for: remote
            ))
        }
        #expect(received.count == commands.count)
        guard case .split(.left) = received.first else {
            Issue.record("expected the remote split command")
            return
        }
        #expect(manager.routeHostManagedPaneCommand(
            .surfaceClosed,
            for: remote
        ))
        guard case .surfaceClosed = received.last else {
            Issue.record("expected the remote surface-close event")
            return
        }
        #expect(!manager.routeHostManagedPaneCommand(.close, for: local))

        manager.unregisterHostManagedPaneCommandHandler(for: remote)
        #expect(!manager.routeHostManagedPaneCommand(.close, for: remote))
    }

    @Test("dispatchPaneCommand routes to a host-managed handler before the local pane callback")
    func dispatchPaneCommandPrefersHostManagedHandler() {
        let remote = PaneSlotID()
        let local = PaneSlotID()
        let manager = TerminalManager(socketPath: "/tmp/graftty-command-test.sock")
        var routed: [HostManagedPaneCommand] = []
        var localCalls: [String] = []
        manager.registerHostManagedPaneCommandHandler(for: remote) { routed.append($0) }
        manager.onSplitRequest = { id, split in localCalls.append("split \(id == local) \(split)") }
        manager.onCloseRequest = { id in localCalls.append("close \(id == local)") }
        manager.onSurfaceClosed = { id in localCalls.append("surfaceClosed \(id == local)") }
        manager.onGotoSplit = { id, direction in localCalls.append("focus \(id == local) \(direction)") }
        manager.onGotoSplitOrder = { id, forward in localCalls.append("focusOrder \(id == local) \(forward)") }
        manager.onToggleZoom = { id in localCalls.append("zoom \(id == local)") }
        manager.onResizeSplit = { id, direction, amount in
            localCalls.append("resize \(id == local) \(direction) \(amount)")
        }
        manager.onEqualizeSplits = { id in localCalls.append("equalize \(id == local)") }

        let commands: [HostManagedPaneCommand] = [
            .split(.left), .close, .surfaceClosed, .focus(.right),
            .focusOrder(forward: true), .toggleZoom,
            .resize(direction: .down, amount: 4), .equalize,
        ]
        for command in commands {
            manager.dispatchPaneCommand(command, for: remote)
        }
        #expect(routed == commands)
        #expect(localCalls.isEmpty)

        for command in commands {
            manager.dispatchPaneCommand(command, for: local)
        }
        #expect(routed == commands)
        #expect(localCalls == [
            "split true left", "close true", "surfaceClosed true", "focus true right",
            "focusOrder true true", "zoom true", "resize true down 4", "equalize true",
        ])
    }

    @Test("Surface context-menu splits and surface closes for a host-managed pane reach its handler, not the local callbacks")
    func surfaceEntryPointsRouteHostManagedPaneCommands() throws {
        _ = NSApplication.shared
        let manager = TerminalManager(socketPath: "/tmp/graftty-command-test.sock")
        manager.initialize()
        manager.zmxLauncher = ZmxLauncher(
            executable: URL(fileURLWithPath: "/usr/bin/false"),
            zmxDir: URL(fileURLWithPath: "/tmp/graftty-command-unused")
        )
        let id = PaneSlotID()
        defer { manager.evictSurface(terminalID: id, forRetry: true) }
        let handle = try #require(manager.createSurface(
            terminalID: id,
            paneSessionID: PaneSessionID(),
            worktreePath: "/tmp"
        ))
        let view = try #require(handle.view as? SurfaceNSView)
        let box = Unmanaged<SurfaceUserdataBox>.fromOpaque(
            try #require(ghostty_surface_userdata(handle.surface))
        ).takeUnretainedValue()
        var routed: [HostManagedPaneCommand] = []
        var localCalls = 0
        manager.registerHostManagedPaneCommandHandler(for: id) { routed.append($0) }
        manager.onSplitRequest = { _, _ in localCalls += 1 }
        manager.onSurfaceClosed = { _ in localCalls += 1 }

        view.splitRight(nil)
        manager.receiveSurfaceClosed(box)

        #expect(routed == [.split(.right), .surfaceClosed])
        #expect(localCalls == 0)
    }

    /// A key bound only in the Ghostty config skips the menu and arrives through
    /// the same callback as a shell exit.
    @Test func aGhosttyCloseKeyAsksButAShellExitDoesNot() async throws {
        _ = NSApplication.shared
        let manager = TerminalManager(socketPath: "/tmp/graftty-close-key-test.sock")
        manager.initialize()
        manager.zmxLauncher = ZmxLauncher(
            executable: URL(fileURLWithPath: "/usr/bin/false"),
            zmxDir: URL(fileURLWithPath: "/tmp/graftty-close-key-unused")
        )
        let id = PaneSlotID()
        defer { manager.evictSurface(terminalID: id, forRetry: true) }
        let handle = try #require(manager.createSurface(terminalID: id, paneSessionID: PaneSessionID(), worktreePath: "/tmp"))
        var routed: [HostManagedPaneCommand] = []
        manager.registerHostManagedPaneCommandHandler(for: id) { routed.append($0) }
        func settle(count: Int) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while routed.count < count, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        }

        let action = "close_surface"
        #expect(ghostty_surface_binding_action(handle.surface, action, UInt(action.utf8.count)))
        try await settle(count: 1)
        #expect(routed == [.close])

        ghostty_surface_process_exit(handle.surface, 0, 60_000)
        try await settle(count: 2)
        #expect(routed == [.close, .surfaceClosed])
    }

    @Test("@spec AGENT-6.82: When a managed terminal changes directory into another registered worktree, the application shall preserve its owning worktree, session binding, and assignment.")
    func managedPaneStaysWithItsAssignment() {
        let slot = PaneSlotID(), session = PaneSessionID()
        var source = WorktreeEntry(path: "/repo/source", branch: "source", state: .running,
            splitTree: SplitTree(root: .leaf(slot)))
        source.paneSessions[slot] = session
        var agent = ManagedAgent(name: "Review", provider: .codex, parent: nil, launchOrigin: .cliAgentAdd, isPrimary: false)
        agent.paneSlotID = slot
        source.agents = [agent]
        let target = WorktreeEntry(path: "/repo/target", branch: "target")
        var state = AppState(repos: [RepoEntry(path: "/repo", displayName: "repo", worktrees: [source, target])])
        let binding = Binding(get: { state }, set: { state = $0 })
        let manager = TerminalManager(socketPath: "/tmp/graftty-test.sock")
        manager.recordPaneSession(session, for: slot, worktreePath: source.path)
        PaneCommands.reassignPaneByPWD(appState: binding, terminalManager: manager,
            terminalID: slot, newPWD: "/repo/target/subdir")
        #expect(state.repos[0].worktrees[0].paneSessions[slot] == session)
        #expect(state.repos[0].worktrees[0].agents == [agent])
        #expect(state.repos[0].worktrees[1].splitTree.root == nil)
    }

    @Test("@spec LAYOUT-2.174: When keyboard resizing changes a workspace split, the application shall clear zoom unless the caller explicitly requests preserving it.")
    func workspaceResizeClearsZoom() {
        for preserve in [false, true] {
            let a = PaneSlotID(), b = PaneSlotID()
            let tree = SplitTree(root: .leaf(a)).inserting(b, at: a, direction: .horizontal)
            var worktree = WorktreeEntry(path: "/repo", branch: "main", state: .running, splitTree: tree.withZoom(a))
            worktree.workspaceLayout = .preserving(tree)
            var state = AppState(repos: [RepoEntry(path: "/repo", displayName: "Repo", worktrees: [worktree])])
            let binding = Binding(get: { state }, set: { state = $0 })
            #expect(PaneCommands.resizeSplit(appState: binding, target: a, direction: .right, pixels: 40,
                ancestorBounds: CGRect(x: 0, y: 0, width: 1000, height: 600), preserveZoom: preserve))
            #expect(state.repos[0].worktrees[0].workspaceLayout?.visibleSplitTree != tree)
            #expect(state.repos[0].worktrees[0].splitTree.zoomed == (preserve ? a : nil))
        }
    }

    @Test("@spec LAYOUT-2.168: When the user zooms a workspace pane, the application shall zoom only a selected canvas tab and shall exclude drawer terminals and hidden tabs from canvas zoom.")
    func drawerCannotBecomeCanvasZoom() {
        let a = PaneSlotID(), b = PaneSlotID(), shell = PaneSlotID()
        var worktree = WorktreeEntry(path: "/repo", branch: "main", state: .running,
            splitTree: SplitTree(root: .leaf(a)).inserting(b, at: a, direction: .horizontal).inserting(shell, at: b, direction: .vertical))
        var layout = WorkspaceLayout<PaneSlotID>()
        layout.addAgent(a); layout.addAgent(b); layout.addTerminal(shell)
        worktree.workspaceLayout = layout
        var state = AppState(repos: [RepoEntry(path: "/repo", displayName: "repo", worktrees: [worktree])])
        let binding = Binding(get: { state }, set: { state = $0 })
        PaneCommands.toggleZoom(appState: binding, on: shell)
        #expect(state.repos[0].worktrees[0].splitTree.zoomed == nil)
        PaneCommands.toggleZoom(appState: binding, on: a)
        #expect(state.repos[0].worktrees[0].splitTree.zoomed == nil)
        PaneCommands.toggleZoom(appState: binding, on: b)
        #expect(state.repos[0].worktrees[0].splitTree.zoomed == b)
    }

    @Test func reassignPaneByPWDMovesPaneSessionToTargetWorktree() {
        let slot = PaneSlotID(id: UUID(uuidString: "00000000-0000-0000-0000-000000000031")!)
        let session = PaneSessionID(id: UUID(uuidString: "00000000-0000-0000-0000-000000000041")!)
        var source = WorktreeEntry(path: "/repo/source", branch: "source", state: .running)
        source.splitTree = SplitTree(root: .leaf(slot))
        source.focusedPaneSlotID = slot
        source.primaryPaneSlotID = slot
        source.paneSessions[slot] = session
        let target = WorktreeEntry(path: "/repo/target", branch: "target", state: .closed)
        var state = AppState(
            repos: [
                RepoEntry(
                    path: "/repo",
                    displayName: "repo",
                    worktrees: [source, target]
                )
            ],
            selectedWorktreePath: source.path
        )
        let binding = Binding<AppState>(
            get: { state },
            set: { state = $0 }
        )
        let manager = TerminalManager(socketPath: "/tmp/graftty-test.sock")
        manager.recordPaneSession(
            session,
            for: slot,
            worktreePath: source.path
        )

        PaneCommands.reassignPaneByPWD(
            appState: binding,
            terminalManager: manager,
            terminalID: slot,
            newPWD: "/repo/target/subdir"
        )

        let movedSource = state.repos[0].worktrees[0]
        let movedTarget = state.repos[0].worktrees[1]
        #expect(movedSource.paneSessions[slot] == nil)
        #expect(movedSource.primaryPaneSlotID == nil)
        #expect(movedTarget.paneSessions[slot] == session)
        #expect(movedTarget.splitTree.containsLeaf(slot))
        #expect(movedTarget.primaryPaneSlotID == slot)
        #expect(manager.isFirstPane(slot))
        #expect(
            manager.worktreePath(
                forSessionName: ZmxLauncher.sessionName(for: session)
            ) == target.path
        )
    }

    @Test("moving a primary pane transfers live eligibility to persisted owners")
    func reassigningPrimaryPaneRepairsBothWorktreesAndRuntimeMarkers() {
        let moving = PaneSlotID()
        let survivor = PaneSlotID()
        let targetPrimary = PaneSlotID()
        var source = WorktreeEntry(
            path: "/repo/source",
            branch: "source",
            state: .running
        )
        source.splitTree = SplitTree(root: .split(.init(
            direction: .horizontal,
            ratio: 0.5,
            left: .leaf(moving),
            right: .leaf(survivor)
        )))
        source.focusedPaneSlotID = moving
        source.primaryPaneSlotID = moving
        source.paneSessions[moving] = PaneSessionID()
        var target = WorktreeEntry(
            path: "/repo/target",
            branch: "target",
            state: .running
        )
        target.splitTree = SplitTree(root: .leaf(targetPrimary))
        target.focusedPaneSlotID = targetPrimary
        target.primaryPaneSlotID = targetPrimary
        var state = AppState(repos: [
            RepoEntry(
                path: "/repo",
                displayName: "repo",
                worktrees: [source, target]
            ),
        ])
        let binding = Binding<AppState>(
            get: { state },
            set: { state = $0 }
        )
        let manager = TerminalManager(
            socketPath: "/tmp/graftty-primary-pane-move-test.sock"
        )
        manager.markFirstPane(moving)
        manager.markFirstPane(targetPrimary)

        PaneCommands.reassignPaneByPWD(
            appState: binding,
            terminalManager: manager,
            terminalID: moving,
            newPWD: "/repo/target/subdir"
        )

        let movedSource = state.repos[0].worktrees[0]
        let movedTarget = state.repos[0].worktrees[1]
        #expect(movedSource.primaryPaneSlotID == survivor)
        #expect(movedTarget.primaryPaneSlotID == targetPrimary)
        #expect(!manager.isFirstPane(moving))
        #expect(manager.isFirstPane(survivor))
        #expect(manager.isFirstPane(targetPrimary))
    }

    @Test func defaultBranchStatusRequiresBehindDefaultCheckout() {
        let main = WorktreeEntry(path: "/repo", branch: "main")
        let repo = RepoEntry(path: "/repo", displayName: "repo", worktrees: [main])
        let stats = WorktreeStats(
            ahead: 0,
            behind: 2,
            insertions: 0,
            deletions: 0,
            upstreamRefs: UpstreamRefs(defaultRef: "origin/main")
        )

        let status = defaultBranchStatus(for: repo, stats: stats)

        #expect(status?.branchName == "main")
        #expect(status?.remoteRef == "origin/main")
        #expect(status?.behindCount == 2)
    }

    @Test func defaultBranchStatusIgnoresNonDefaultMainCheckout() {
        let current = WorktreeEntry(path: "/repo", branch: "release")
        let repo = RepoEntry(path: "/repo", displayName: "repo", worktrees: [current])
        let stats = WorktreeStats(
            ahead: 0,
            behind: 2,
            insertions: 0,
            deletions: 0,
            upstreamRefs: UpstreamRefs(defaultRef: "origin/main")
        )

        #expect(defaultBranchStatus(for: repo, stats: stats) == nil)
    }
}
