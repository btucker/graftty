import AppKit
import SwiftUI
import XCTest
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient
import GrafttyTestSupport
@testable import GrafttyCommandUI
@testable import Graftty

private struct LayoutTimeout: Error {}

/// SwiftUI preferences and AppKit layout can update on successive passes.
/// Wait for the rows to be ready and stable across two more layout passes.
@MainActor
func waitForSidebarLayout<Snapshot: Equatable>(_ host: NSView, snapshot: () -> Snapshot?) async throws {
    let deadline = ContinuousClock.now + .seconds(4)
    var previous: Snapshot?
    var stable = 0
    repeat {
        try await Task.sleep(for: .milliseconds(16))
        host.window?.contentView?.superview?.layoutSubtreeIfNeeded()
        host.layoutSubtreeIfNeeded()
        let current = snapshot()
        stable = current != nil && current == previous ? stable + 1 : 0
        if stable == 2 { return }
        previous = current
    } while ContinuousClock.now < deadline
    throw LayoutTimeout()
}

@MainActor
private final class SidebarScrollHarness: ObservableObject {
    @Published var state: AppState
    var selections: [String] = []
    var remoteSelections: [String] = []
    /// The paired Mac's worktree on screen, as `MainWindow` tracks it.
    @Published var selectedRemote: (identity: RemoteMacIdentity, path: String)?
    @Published var columnVisibility = NavigationSplitViewVisibility.all
    let navigation = SidebarNavigationState(prefix: "sidebar.mac")
    /// Ends a step's pause only when the test moves it on.
    let clock: ManualStepClock
    let stepController: SidebarStepController
    /// While set, each worktree opens a chat composer holding this draft.
    @Published var chatDraft: String?
    @Published var pendingAddWorktree: AddWorktreeRequest?
    /// SwiftUI builds its accessibility tree only when this is on.
    @Published var buildsAccessibilityTree = false
    var deleteRequests: [(path: String, window: NSWindow)] = []
    let manager = TerminalManager(socketPath: "/tmp/sidebar-test-unused.sock")
    let remoteStore = RemoteMacStore(storeURL: URL.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    /// The remote host only reports rows, so its connection carries nothing.
    lazy var remoteRegistry = RemoteMacConnectionRegistry { [remoteFeed] remote, identity in
        .init(id: UUID(), identity: identity, remoteMac: remote, createdAt: Date(), connection: SilentRemoteHost(),
              paneEnvironment: .init(worktreePanesStore: remoteFeed.store, paneControlClient: nil))
    }
    private let remoteFeed = RemoteFeed()
    lazy var remotes = RemoteMacsModel(store: remoteStore, connectionRegistry: remoteRegistry)
    let voice = VoiceDictationController()
    let stats = WorktreeStatsStore()
    let prs = PRStatusStore()
    let registry = ClaudeSessionRegistry()
    let branches = RemoteBranchStore()
    let web: WebServerController

    init(pinnedCount: Int, taskCount: Int = 30) throws {
        let clock = ManualStepClock()
        self.clock = clock
        stepController = SidebarStepController(now: { clock.pressTime() }, sleep: { try await clock.sleep(for: $0) })
        let settings = WebAccessSettings()
        web = WebServerController(settings: settings, zmxExecutable: URL(fileURLWithPath: "/unused"), zmxDir: .temporaryDirectory)
        var rows = [WorktreeEntry(path: "/sidebar-test", branch: "main")]
        for index in 0..<pinnedCount {
            var row = WorktreeEntry(path: "/sidebar-test/.worktrees/pinned-\(index)", branch: "pinned-\(index)")
            row.isPinned = true
            rows.append(row)
        }
        rows += (0..<taskCount).map { WorktreeEntry(path: "/sidebar-test/.worktrees/task-\($0)", branch: "task-\($0)") }
        state = AppState(repos: [RepoEntry(path: "/sidebar-test", displayName: "Sidebar test", worktrees: rows)])
    }

    /// Lists rows as if a paired Mac had just reported them.
    func addRemoteHost(rows: [WorktreePanes], connected: Bool = false, projects: [SidebarProject]? = nil) async throws {
        let remote = RemoteMac(id: .init(value: UUID().uuidString), label: "Test Mac",
            fingerprint: try RemoteIdentityFingerprint(rawBytes: Data(repeating: 0x22, count: 32)),
            lastKnownBaseURL: nil, addedAt: Date())
        try remoteStore.add(remote)
        await remotes.loadSavedRemotes()
        if let projects {
            let store = WorktreePanesStore(driver: ProjectListDriver(projects: projects))
            await store.applySnapshot(rows)
            remoteFeed.store = store
        }
        if connected { try await remotes.connectHost(remote) }
        remoteRegistry.onPaneSnapshot(RemoteMacIdentity(remote), rows)
    }
}

private final class RemoteFeed: @unchecked Sendable {
    var store: WorktreePanesStore?
}

/// Names a paired Mac's projects, which rows alone cannot match to a local project.
private final class ProjectListDriver: PanesStateSubscriptionDriver, SidebarSnapshotProviding, @unchecked Sendable {
    let sidebarSnapshot: SidebarSnapshot?
    init(projects: [SidebarProject]) { sidebarSnapshot = SidebarSnapshot(projects: projects) }
    func open() async throws {}
    func close() {}
    func setCallbacks(onSnapshot _: @escaping PanesStateChannelClient.OnSnapshot,
                      onClosed _: @escaping PanesStateChannelClient.OnClosed) {}
}

/// Chat's own editor, focused as its composer is: once the worktree's view is on screen.
private struct ChatStandIn: View {
    @State var draft: String
    @State private var focused = false
    var body: some View {
        AgentChatPasteTextView(text: $draft, focus: $focused, foreground: .primary) { _, _ in false }
            .onAppear { Task { focused = true } }
    }
}

private struct SilentRemoteHost: RemoteHostLinkFake {
    var state: RemoteHostConnectionState { .connected }
    func setOnStateChange(_ handler: (@Sendable (RemoteHostConnectionState) -> Void)?) {}
    func makePanesStateDriver(originAware _: Bool) async throws -> any PanesStateSubscriptionDriver {
        throw RemoteHostLinkChannelUnavailable()
    }
    func makePaneControlDriver() async throws -> any PaneControlChannelDriver { throw RemoteHostLinkChannelUnavailable() }
    func openTerminalClient(sessionName: String, preferPaged: Bool) async throws -> any WebSocketClient & Sendable {
        throw RemoteHostLinkChannelUnavailable()
    }
    func close() async {}
}

private struct HostedSidebarScrollView: View {
    @ObservedObject var harness: SidebarScrollHarness
    var body: some View {
        NavigationSplitView(columnVisibility: $harness.columnVisibility) {
            SidebarView(appState: $harness.state, terminalManager: harness.manager,
                paneTitleInvalidations: PaneTitleInvalidationSource(), voiceDictation: harness.voice,
                selectedVoicePaneID: nil, theme: .fallback, statsStore: harness.stats, prStatusStore: harness.prs,
                claudeSessionRegistry: harness.registry, remoteBranchStore: harness.branches,
                remoteMacsModel: harness.remotes,
                selectedLocalWorktreePath: harness.state.selectedWorktreePath,
                selectedRemoteIdentity: harness.selectedRemote?.identity, selectedRemoteWorktreePath: harness.selectedRemote?.path,
                selectedRemotePaneSessionName: nil, onSelect: {
                    // MainWindow cancels stepping whenever it opens a worktree.
                    harness.stepController.cancel()
                    harness.selections.append($0)
                    harness.selectedRemote = nil
                    harness.state.selectedWorktreePath = $0
                },
                onSelectRemoteMac: { _ in }, onSelectRemoteWorktree: {
                    harness.stepController.cancel()
                    harness.remoteSelections.append($1)
                    harness.state.selectedWorktreePath = nil
                    harness.selectedRemote = (RemoteMacIdentity($0), $1)
                }, onWakeRemoteWorktree: { _, _ in },
                onDeleteRemoteWorktree: { _, _ in },
                onAddRemoteMac: {}, onAddRepo: {}, onAddPath: { _ in }, onRemoveRepo: { _ in }, onInitializeGit: { _ in },
                onStopWorktree: { _ in }, onDeleteWorktree: { harness.deleteRequests.append(($0, $1)) },
                onAddWorktree: { _, _, _, _ in nil }, pendingAddWorktree: $harness.pendingAddWorktree,
                navigation: harness.navigation, stepController: harness.stepController)
                .environmentObject(harness.web)
                .environmentObject(PortBindingsModel())
                // GrafttyApp refreshes the shared host data on every state change.
                .task(id: harness.state) {
                    await SidebarHostController.shared.refreshHostData(state: $harness.state, remoteMacsModel: harness.remotes)
                }
                .navigationSplitViewColumnWidth(min: 300, ideal: 440, max: 540)
        } detail: {
            if let draft = harness.chatDraft {
                ChatStandIn(draft: draft).id(harness.state.selectedWorktreePath)
            } else {
                Color.clear
            }
        }
        .transformEnvironment(\.accessibilityEnabled) { if harness.buildsAccessibilityTree { $0 = true } }
    }
}

/// Mounted sidebar controls can stop Swift Testing's async-main run loop.
/// XCTest keeps the AppKit run loop alive until every native assertion finishes.
@MainActor
final class SidebarScrollLayoutTests: XCTestCase {
    /// @spec TECH-6.7: When the native sidebar test fixture creates a window, the fixture shall disable native window animations before displaying the window.
    func testHostedWindowDisablesAnimations() async throws {
        _ = NSApplication.shared
        let hosted = try await Hosted.make(pinnedCount: 1, rail: false)
        defer { hosted.tearDown() }
        XCTAssertEqual(hosted.window.animationBehavior, .none)
    }

    /// @spec LAYOUT-2.122: While the macOS sidebar is displayed below native window controls, the application shall place pinned content below the native toolbar's full hit region, including after resizing.
    func testPinnedContentClearsNativeToolbar() async throws {
        for rail in [false, true] {
            for compactToolbar in [false, true] {
                try await pinnedContentClearsNativeToolbar(rail: rail, compactToolbar: compactToolbar)
            }
        }
    }

    private func pinnedContentClearsNativeToolbar(rail: Bool, compactToolbar: Bool) async throws {
        let hosted = try await Hosted.make(pinnedCount: 1, rail: rail)
        defer { hosted.tearDown() }
        hosted.window.toolbarStyle = compactToolbar ? .unifiedCompact : .unified
        try await hosted.settle()
        for width in [900.0, 720.0] {
            hosted.window.setContentSize(NSSize(width: width, height: 540))
            try await hosted.settle()
            let toggle = try hosted.sidebarToggle()
            let toolbarItem = try XCTUnwrap(toggle.superview)
            let toolbarFrame = toolbarItem.convert(toolbarItem.bounds, to: hosted.hosting)
            let tile = try hosted.dragView(named: "pinned-0")
            XCTAssertTrue(tile.convert(tile.bounds, to: hosted.hosting).minY >= toolbarFrame.maxY)
        }
    }

    /// @spec LAYOUT-2.120: While the macOS sidebar displays pinned agents, the application shall start their tiles below the dedicated search row without an extra title-bar inset.
    func testPinnedContentStartsBelowSearchStrip() async throws {
        for rail in [false, true] {
            let hosted = try await Hosted.make(pinnedCount: 1, rail: rail)
            defer { hosted.tearDown() }
            let tile = try hosted.dragView(named: "main")
            let content = tile.convert(tile.bounds, to: hosted.hosting)
            let search = try XCTUnwrap(Self.find(NSTextField.self, in: hosted.hosting).first {
                $0.placeholderString == "Search projects and worktrees"
            })
            let searchFrame = search.convert(search.bounds, to: hosted.hosting)
            XCTAssertTrue(content.minY >= searchFrame.maxY)
            // Without the rail, the project's disclosure row sits between them. The
            // glass shelf's own inset sits between its edge and the tiles (LAYOUT-2.242).
            XCTAssertTrue(content.minY - searchFrame.maxY <= (rail ? 16 : 48) + PinnedTileShelf.inset,
                          "Tiles start \(content.minY - searchFrame.maxY) points below search")
            try hosted.captureIfRequested(name: "sidebar-tiles-\(rail ? "rail" : "single")")
        }
    }

    /// @spec LAYOUT-2.121: When the user first clicks a pinned tile in an inactive macOS window, the application shall select that agent on the same click without requiring a second click.
    func testFirstPinnedHeadingClickSelects() async throws {
        for rail in [false, true] {
            for name in ["main", "pinned-0"] {
                try await firstPinnedHeadingClickSelects(rail: rail, name: name)
            }
        }
    }

    private func firstPinnedHeadingClickSelects(rail: Bool, name: String) async throws {
        let hosted = try await Hosted.make(pinnedCount: 1, rail: rail)
        defer { hosted.tearDown() }
        let row = try hosted.dragView(named: name)
        let originalFrame = row.convert(row.bounds, to: hosted.hosting)
        XCTAssertTrue(!hosted.window.isKeyWindow)
        let location = row.convert(CGPoint(x: row.bounds.midX, y: row.bounds.midY), to: nil)
        let down = try NSEvent.syntheticClick(.leftMouseDown, at: location, in: hosted.window)
        let up = try NSEvent.syntheticClick(.leftMouseUp, at: location, in: hosted.window)
        let sources = Self.find(WorktreeDragSourceView.self, in: hosted.hosting)
        for source in sources { source.currentEvent = { down } }
        defer { for source in sources { source.currentEvent = { NSApp.currentEvent } } }
        let root = try XCTUnwrap(hosted.window.contentView)
        let hit = try XCTUnwrap(root.hitTest(root.superview?.convert(location, from: nil) ?? location))
        XCTAssertTrue(hit.acceptsFirstMouse(for: down))
        hosted.window.sendEvent(down)
        hosted.window.sendEvent(up)
        try await hosted.settle()
        let expectedPath = name == "main" ? "/sidebar-test" : "/sidebar-test/.worktrees/" + name
        XCTAssertTrue(hosted.harness.selections == [expectedPath])
        XCTAssertTrue(hosted.harness.state.selectedWorktreePath == expectedPath)
        let selected = try hosted.dragView(named: name)
        XCTAssertTrue(selected.convert(selected.bounds, to: hosted.hosting) == originalFrame)
    }

    /// @spec LAYOUT-2.322: When a user drags a worktree on macOS into the pinned tile shelf, onto a pinned tile, or out of Pinned Agents into the temporary worktree area, the drop target shall accept AppKit move drag operations and pin or unpin the worktree.
    func testDragToPinAndUnpinAcceptsAppKitMoveOperations() async throws {
        for rail in [false, true] {
            let hosted = try await Hosted.make(pinnedCount: 1, rail: rail)
            defer { hosted.tearDown() }
            let repo = try XCTUnwrap(hosted.harness.state.repos.first)
            let task0 = try XCTUnwrap(repo.worktrees.first { $0.branch == "task-0" })
            let task1 = try XCTUnwrap(repo.worktrees.first { $0.branch == "task-1" })
            let pinned0 = try XCTUnwrap(repo.worktrees.first { $0.branch == "pinned-0" })

            // 1. Hover leading half of pinned-0 tile -> live placeholder opens and shifts pinned-0 right;
            // dropping onto the opened placeholder lands task-0 directly before pinned-0.
            let pinnedTileView = try hosted.dragView(named: "pinned-0")
            let initialPinnedFrame = pinnedTileView.convert(pinnedTileView.bounds, to: nil)
            let tileLeadingPoint = CGPoint(x: initialPinnedFrame.minX + 8, y: initialPinnedFrame.midY)
            try await hoverAndDropOnOpenedPlaceholder(
                payload: TransferableWorktreeMove(repoID: repo.id, worktreeID: task0.id),
                hoverAt: tileLeadingPoint,
                in: hosted,
                until: { hosted.harness.state.worktree(forPath: task0.path)?.isPinned == true }
            )
            XCTAssertEqual(hosted.harness.state.worktree(forPath: task0.path)?.isPinned, true, "rail=\(rail) placeholder drop should pin task-0")
            let pinnedOrder = SidebarHostNavigation.displayedWorktrees(in: try XCTUnwrap(hosted.harness.state.repos.first))
                .prefix(3).map(\.branch)
            XCTAssertEqual(Array(pinnedOrder), ["main", "task-0", "pinned-0"], "rail=\(rail) placeholder drop should place task-0 before pinned-0")

            // 2. Drag temporary task-1 onto the pinned shelf inset (outside individual tiles) -> pins it.
            let mainTileView = try hosted.dragView(named: "main")
            let mainTileFrame = mainTileView.convert(mainTileView.bounds, to: nil)
            let shelfInsetPoint = CGPoint(x: mainTileFrame.minX - 3, y: mainTileFrame.midY)
            try await performAppKitMoveDrop(
                payload: TransferableWorktreeMove(repoID: repo.id, worktreeID: task1.id),
                at: shelfInsetPoint,
                in: hosted,
                until: { hosted.harness.state.worktree(forPath: task1.path)?.isPinned == true }
            )
            XCTAssertEqual(hosted.harness.state.worktree(forPath: task1.path)?.isPinned, true, "rail=\(rail) shelf drop should pin task-1")

            // 3. Drag pinned-0 out onto the temporary worktree list -> unpins it.
            let taskView = try hosted.dragView(named: "task-2")
            let taskPoint = taskView.convert(CGPoint(x: taskView.bounds.midX, y: taskView.bounds.midY), to: nil)
            try await performAppKitMoveDrop(
                payload: TransferableWorktreeMove(repoID: repo.id, worktreeID: pinned0.id),
                at: taskPoint,
                in: hosted,
                until: { hosted.harness.state.worktree(forPath: pinned0.path)?.isPinned == false }
            )
            XCTAssertEqual(hosted.harness.state.worktree(forPath: pinned0.path)?.isPinned, false, "rail=\(rail) task list drop should unpin pinned-0")
        }

        // 4. With project rail and zero temporary worktrees, dragging a pinned tile into the empty list area still unpins it.
        let emptyTasksHosted = try await Hosted.make(pinnedCount: 1, taskCount: 0, rail: true)
        defer { emptyTasksHosted.tearDown() }
        let repo = try XCTUnwrap(emptyTasksHosted.harness.state.repos.first)
        let pinned0 = try XCTUnwrap(repo.worktrees.first { $0.branch == "pinned-0" })
        let pinnedFrame = try emptyTasksHosted.dragView(named: "pinned-0").convert(emptyTasksHosted.dragView(named: "pinned-0").bounds, to: nil)
        let emptyColumnPoint = CGPoint(x: pinnedFrame.midX, y: pinnedFrame.minY - 80)
        try await performAppKitMoveDrop(
            payload: TransferableWorktreeMove(repoID: repo.id, worktreeID: pinned0.id),
            at: emptyColumnPoint,
            in: emptyTasksHosted,
            until: { emptyTasksHosted.harness.state.worktree(forPath: pinned0.path)?.isPinned == false }
        )
        XCTAssertEqual(emptyTasksHosted.harness.state.worktree(forPath: pinned0.path)?.isPinned, false, "empty task column drop should unpin pinned-0")
    }

    func testWaitingPinCardAcceptsUnpinDropsAndOnlyItsTileMoves() async throws {
        let hosted = try await Hosted.make(pinnedCount: 2, taskCount: 0, rail: true)
        defer { hosted.tearDown() }
        let repo = hosted.harness.state.repos[0]
        let waiting = repo.worktrees[1]
        let dragged = repo.worktrees[2]
        hosted.harness.state.repos[0].worktrees[1].attention = .init(text: "Review", timestamp: Date())
        func copies() -> [WorktreeDragSourceView] {
            hosted.visibleRows.filter { $0.reference?.path == waiting.path }
        }
        try await hosted.settle { copies().count == 2 }
        let card = try XCTUnwrap(copies().min { $0.convert($0.bounds, to: nil).midY < $1.convert($1.bounds, to: nil).midY })
        XCTAssertNil(card.payload)
        XCTAssertEqual(copies().compactMap { $0.payload?.worktreeID }, [waiting.id])
        try await performAppKitMoveDrop(
            payload: TransferableWorktreeMove(repoID: repo.id, worktreeID: dragged.id),
            at: card.convert(CGPoint(x: card.bounds.midX, y: card.bounds.midY), to: nil),
            in: hosted,
            until: { hosted.harness.state.worktree(forPath: dragged.path)?.isPinned == false }
        )
        XCTAssertEqual(hosted.harness.state.worktree(forPath: dragged.path)?.isPinned, false)
        XCTAssertEqual(hosted.harness.state.worktree(forPath: waiting.path)?.isPinned, true)
    }

    /// @spec LAYOUT-2.341: If the user clicks a worktree row or its Clear attention button within 600 milliseconds after a new request reaches the list or a held card appears, then the application shall ignore the click on Mac and mobile, because the row may have moved under the pointer.
    func testClickRightAfterACardArrivesIsIgnored() async throws {
        let hosted = try await Hosted.make(pinnedCount: 0, taskCount: 3, rail: true)
        defer { hosted.tearDown() }
        // The list can count its first rows as arrivals.
        try await Task.sleep(for: .milliseconds(700))
        let target = hosted.harness.state.repos[0].worktrees[2]
        func row() -> WorktreeDragSourceView? { hosted.visibleRows.first { $0.reference?.path == target.path } }
        let before = try XCTUnwrap(row()).convert(NSPoint.zero, to: nil)
        hosted.harness.state.repos[0].worktrees[3].attention = .init(text: "Review", timestamp: Date())
        try await waitUntil(in: hosted) { row().map { $0.convert(.zero, to: nil) != before } ?? false }
        try XCTUnwrap(row()?.onClick)()
        XCTAssertEqual(hosted.harness.selections, [], "The card moved this row an instant ago")
        try await Task.sleep(for: .milliseconds(700))
        try XCTUnwrap(row()?.onClick)()
        XCTAssertEqual(hosted.harness.selections, [target.path])
    }

    /// Without the rail every project shares one list, so a card moves the tiles of the projects below it.
    func testPinnedTileClickRightAfterACardInAnotherProjectIsIgnored() async throws {
        let hosted = try await Hosted.make(pinnedCount: 0, taskCount: 1, rail: false)
        defer { hosted.tearDown() }
        var pinned = WorktreeEntry(path: "/sidebar-below/.worktrees/pinned", branch: "pinned")
        pinned.isPinned = true
        hosted.harness.state.repos.append(RepoEntry(path: "/sidebar-below", displayName: "Below",
            worktrees: [WorktreeEntry(path: "/sidebar-below", branch: "main"), pinned]))
        func tile() -> WorktreeDragSourceView? { hosted.visibleRows.first { $0.reference?.path == pinned.path } }
        try await hosted.settle { tile() != nil }
        try await Task.sleep(for: .milliseconds(700))
        let before = try XCTUnwrap(tile()).convert(NSPoint.zero, to: nil)
        hosted.harness.state.repos[0].worktrees[1].attention = .init(text: "Review", timestamp: Date())
        try await waitUntil(in: hosted) { tile().map { $0.convert(NSPoint.zero, to: nil) != before } ?? false }
        XCTAssertNotEqual(tile()?.convert(NSPoint.zero, to: nil), before)
        try XCTUnwrap(tile()?.onClick)()
        XCTAssertEqual(hosted.harness.selections, [], "The card moved this tile an instant ago")
        try await Task.sleep(for: .milliseconds(700))
        try XCTUnwrap(tile()?.onClick)()
        XCTAssertEqual(hosted.harness.selections, [pinned.path])
    }

    private func waitUntil(
        in hosted: Hosted,
        condition: () -> Bool
    ) async throws {
        try await hosted.waitUntil(condition)
        hosted.hosting.layoutSubtreeIfNeeded()
    }

    private func hoverAndDropOnOpenedPlaceholder(
        payload: TransferableWorktreeMove,
        hoverAt windowPoint: CGPoint,
        in hosted: Hosted,
        until condition: () -> Bool
    ) async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        let writer = try XCTUnwrap(WorktreeDragPasteboardWriter(payload))
        XCTAssertTrue(pasteboard.writeObjects([writer]))
        let info = SyntheticWorktreeDraggingInfo(
            window: hosted.window,
            location: windowPoint,
            pasteboard: pasteboard,
            sourceOperationMask: .move
        )
        let tileTarget = try XCTUnwrap(
            Self.innermostDropView(at: windowPoint, in: hosted.hosting),
            "Expected a tile drop destination view at \(windowPoint)"
        )
        XCTAssertTrue(tileTarget.draggingEntered(info).contains(.move))
        XCTAssertTrue(tileTarget.draggingUpdated(info).contains(.move))
        // Let the live placeholder open and shift the hovered tile aside.
        try await waitUntil(in: hosted) {
            guard let view = try? hosted.dragView(named: "pinned-0") else { return false }
            return !view.convert(view.bounds, to: nil).contains(windowPoint)
        }
        let shiftedPinnedView = try hosted.dragView(named: "pinned-0")
        let shiftedPinnedFrame = shiftedPinnedView.convert(shiftedPinnedView.bounds, to: nil)
        XCTAssertFalse(shiftedPinnedFrame.contains(windowPoint), "Hovering leading half of pinned-0 should open room and shift pinned-0 away from \(windowPoint), still at \(shiftedPinnedFrame)")
        // Now the placeholder sits at `windowPoint` — drop directly onto it.
        let placeholderTarget = try XCTUnwrap(
            Self.innermostDropView(at: windowPoint, in: hosted.hosting),
            "Expected the opened placeholder drop view at \(windowPoint)"
        )
        XCTAssertTrue(placeholderTarget.draggingUpdated(info).contains(.move))
        XCTAssertTrue(placeholderTarget.performDragOperation(info))
        try await waitUntil(in: hosted, condition: condition)
        try await hosted.settle()
    }

    private func performAppKitMoveDrop(
        payload: TransferableWorktreeMove,
        at windowPoint: CGPoint,
        in hosted: Hosted,
        until condition: () -> Bool
    ) async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        let writer = try XCTUnwrap(WorktreeDragPasteboardWriter(payload))
        XCTAssertTrue(pasteboard.writeObjects([writer]))
        let info = SyntheticWorktreeDraggingInfo(
            window: hosted.window,
            location: windowPoint,
            pasteboard: pasteboard,
            sourceOperationMask: .move
        )
        let target = try XCTUnwrap(
            Self.innermostDropView(
                at: windowPoint,
                in: hosted.hosting
            ),
            "Expected a drop destination view at \(windowPoint)"
        )
        let entered = target.draggingEntered(info)
        XCTAssertTrue(entered.contains(.move), "Expected .move drag operation on enter, got \(entered)")
        let updated = target.draggingUpdated(info)
        XCTAssertTrue(updated.contains(.move), "Expected .move drag operation on update, got \(updated)")
        XCTAssertTrue(target.performDragOperation(info), "Expected performDragOperation to succeed")
        // Give async loadTransferable + MainActor Task time to mutate state.
        try await waitUntil(in: hosted, condition: condition)
        try await hosted.settle()
    }

    private static func innermostDropView(
        at windowPoint: CGPoint,
        in root: NSView
    ) -> NSView? {
        var best: (view: NSView, area: CGFloat)?
        func visit(_ view: NSView) {
            guard !view.isHidden else { return }
            let frame = view.convert(view.bounds, to: nil)
            // SwiftUI `.onDrop` registers broad types (e.g. `public.data`, `public.item`) on
            // `_PlatformDraggingDestinationView` and filters UTType conformance in its DropDelegate.
            if !view.registeredDraggedTypes.isEmpty, frame.contains(windowPoint) {
                let area = frame.width * frame.height
                if best.map({ area <= $0.area }) ?? true {
                    best = (view, area)
                }
            }
            for subview in view.subviews { visit(subview) }
        }
        visit(root)
        return best?.view
    }

    /// @spec LAYOUT-2.89: While the ordinary worktree list scrolls with the project rail shown, the application shall keep the pinned tiles and the Add worktree line fixed above its viewport; without the rail, each project's tiles shall scroll with its list.
    func testOrdinaryScrollKeepsPinnedRowsFixed() async throws {
        for rail in [false, true] {
            try await ordinaryScrollKeepsPinnedRowsFixed(rail: rail)
        }
    }

    private func ordinaryScrollKeepsPinnedRowsFixed(rail: Bool) async throws {
        let hosted = try await Hosted.make(pinnedCount: 1, rail: rail)
        defer { hosted.tearDown() }
        let pinned = try hosted.dragView(named: "pinned-0")
        let task = try hosted.dragView(named: "task-0")
        let ordinary = try XCTUnwrap(hosted.enclosingScroll(task))
        let originalPinned = pinned.convert(pinned.bounds, to: hosted.hosting)
        let originalTask = task.convert(task.bounds, to: hosted.hosting)
        // Without the rail the tiles are part of the list, so they scroll with it.
        XCTAssertTrue((hosted.enclosingScroll(pinned) === ordinary) == !rail)
        ordinary.contentView.scroll(to: CGPoint(x: 0, y: 120))
        ordinary.reflectScrolledClipView(ordinary.contentView)
        try await hosted.settle()
        XCTAssertTrue(ordinary.contentView.bounds.origin.y == 120)
        XCTAssertTrue(task.convert(task.bounds, to: hosted.hosting).minY != originalTask.minY)
        if rail {
            XCTAssertTrue(pinned.convert(pinned.bounds, to: hosted.hosting) == originalPinned)
        }
    }

    /// @spec LAYOUT-2.119: While a project has more pinned agents than fit in one row, the application shall wrap its tiles onto further rows without scrolling them separately, so every tile stays visible and the list below takes the remaining height.
    func testPinnedTilesWrapWithoutScrolling() async throws {
        let hosted = try await Hosted.make(pinnedCount: 11, rail: true)
        defer { hosted.tearDown() }
        let first = try hosted.dragView(named: "pinned-0")
        let last = try hosted.dragView(named: "pinned-10")
        XCTAssertNil(hosted.enclosingScroll(last))
        let lastFrame = last.convert(last.bounds, to: hosted.hosting)
        XCTAssertGreaterThan(lastFrame.minY, first.convert(first.bounds, to: hosted.hosting).maxY)
        XCTAssertTrue(hosted.hosting.bounds.contains(lastFrame))
        let ordinary = try XCTUnwrap(hosted.enclosingScroll(try hosted.dragView(named: "task-0")))
        XCTAssertGreaterThanOrEqual(ordinary.convert(ordinary.bounds, to: hosted.hosting).minY, lastFrame.maxY)
        try hosted.captureIfRequested(name: "sidebar-rail-tiles-11")
    }

    /// @spec LAYOUT-2.227: While the sidebar shows a project that can add worktrees, the application shall offer Add worktree as a line directly below the pinned tiles and above Needs you, Working, and Recent, in both macOS sidebar modes.
    func testNewWorktreeLineSitsBetweenTilesAndList() async throws {
        for rail in [false, true] {
            let hosted = try await Hosted.make(pinnedCount: 1, rail: rail)
            defer { hosted.tearDown() }
            let tile = try hosted.dragView(named: "pinned-0")
            let task = try hosted.dragView(named: "task-0")
            let tileFrame = tile.convert(tile.bounds, to: nil)
            // Window coordinates grow upward: the line is just below the tiles.
            let location = CGPoint(x: tileFrame.minX + 30, y: tileFrame.minY - 18)
            XCTAssertGreaterThan(location.y, task.convert(task.bounds, to: nil).maxY)
            let down = try NSEvent.syntheticClick(.leftMouseDown, at: location, in: hosted.window)
            let up = try NSEvent.syntheticClick(.leftMouseUp, at: location, in: hosted.window)
            hosted.window.sendEvent(down)
            hosted.window.sendEvent(up)
            try await hosted.settle()
            guard case .local(let repo) = hosted.harness.pendingAddWorktree?.target else { return XCTFail("expected a local Add Worktree request") }
            XCTAssertEqual(repo.path, "/sidebar-test")
            XCTAssertTrue(hosted.harness.selections.isEmpty)
        }
    }

    func testPinnedMenusDoNotShadowOrdinaryRows() async throws {
        for rail in [false, true] {
            try await pinnedMenusDoNotShadowOrdinaryRows(rail: rail)
        }
    }

    private func pinnedMenusDoNotShadowOrdinaryRows(rail: Bool) async throws {
        let hosted = try await Hosted.make(pinnedCount: 8, rail: rail)
        defer { hosted.tearDown() }
        let row = try hosted.dragView(named: "task-0")
        let scroll = try XCTUnwrap(hosted.enclosingScroll(row))
        let location = row.convert(CGPoint(x: row.bounds.midX, y: row.bounds.midY), to: nil)
        let expected = try XCTUnwrap(Self.find(RightClickMenuHostView.self, in: hosted.hosting).first {
            hosted.enclosingScroll($0) === scroll && $0.convert($0.bounds, to: nil).contains(location)
        })
        XCTAssertTrue(RightClickMenuHostView.innermostHost(at: location, in: hosted.hosting) === expected)
    }

    func testSplitRegionsKeepWorktreeHeadingClicks() async throws {
        for rail in [false, true] {
            try await splitRegionsKeepWorktreeHeadingClicks(rail: rail)
        }
    }

    private func splitRegionsKeepWorktreeHeadingClicks(rail: Bool) async throws {
        let hosted = try await Hosted.make(pinnedCount: 1, rail: rail)
        defer { hosted.tearDown() }
        for name in ["pinned-0", "task-0"] {
            let row = try hosted.dragView(named: name)
            let location = row.convert(CGPoint(x: row.bounds.midX, y: row.bounds.midY), to: nil)
            let down = try NSEvent.syntheticClick(.leftMouseDown, at: location, in: hosted.window)
            let up = try NSEvent.syntheticClick(.leftMouseUp, at: location, in: hosted.window)
            let sources = Self.find(WorktreeDragSourceView.self, in: hosted.hosting)
            for source in sources { source.currentEvent = { down } }
            defer { for source in sources { source.currentEvent = { NSApp.currentEvent } } }
            let root = try XCTUnwrap(hosted.window.contentView)
            let hit = try XCTUnwrap(root.hitTest(root.superview?.convert(location, from: nil) ?? location))
            XCTAssertTrue(hit === row)
            hit.mouseDown(with: down)
            hit.mouseUp(with: up)
            XCTAssertTrue(hosted.harness.selections.last == "/sidebar-test/.worktrees/" + name)
        }
    }


    @MainActor
    fileprivate final class Hosted {
        let harness: SidebarScrollHarness
        let hosting: NSHostingView<HostedSidebarScrollView>
        let window: NSWindow
        let oldRail: Any?

        static func make(pinnedCount: Int, taskCount: Int = 30, rail: Bool) async throws -> Hosted {
            let hosted = try Hosted(pinnedCount: pinnedCount, taskCount: taskCount, rail: rail)
            do {
                try await hosted.settle()
                return hosted
            } catch {
                hosted.tearDown()
                throw error
            }
        }
        init(pinnedCount: Int, taskCount: Int = 30, rail: Bool, sidebarHidden: Bool = false) throws {
            oldRail = UserDefaults.standard.object(forKey: SidebarLayoutPolicy.projectRailSettingKey)
            UserDefaults.standard.set(rail, forKey: SidebarLayoutPolicy.projectRailSettingKey)
            harness = try SidebarScrollHarness(pinnedCount: pinnedCount, taskCount: taskCount)
            if sidebarHidden { harness.columnVisibility = .detailOnly }
            hosting = NSHostingView(rootView: HostedSidebarScrollView(harness: harness))
            window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 540),
                styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.animationBehavior = .none
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = hosting
            window.orderFront(nil)
        }
        func dragView(named name: String) throws -> WorktreeDragSourceView {
            let row = try XCTUnwrap(harness.state.repos[0].worktrees.first { $0.branch == name })
            // The default checkout can't be dragged, so its tile is the one without a payload.
            return try XCTUnwrap(SidebarScrollLayoutTests.find(WorktreeDragSourceView.self, in: hosting).first {
                name == "main" ? $0.payload == nil : $0.payload?.worktreeID == row.id
            })
        }
        func sidebarToggle() throws -> NSView {
            try XCTUnwrap(window.toolbar?.items.first {
                $0.itemIdentifier == .toggleSidebar || $0.itemIdentifier.rawValue.hasSuffix("toggleSidebar")
            }?.view)
        }
        func enclosingScroll(_ view: NSView) -> NSScrollView? {
            var ancestor = view.superview
            while let current = ancestor {
                if let scroll = current as? NSScrollView { return scroll }
                ancestor = current.superview
            }
            return nil
        }
        func captureIfRequested(name: String) throws {
            guard let path = ProcessInfo.processInfo.environment["GRAFTTY_TEST_SCREENSHOT_DIR"] else { return }
            let directory = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            window.displayIfNeeded()
            hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: directory.appendingPathComponent(name + ".png"))
        }
        func tearDown() {
            harness.stepController.cancel()
            window.orderOut(nil)
            window.contentView = nil
            harness.web.stop()
            UserDefaults.standard.set(oldRail, forKey: SidebarLayoutPolicy.projectRailSettingKey)
        }
        func settle(ready: () -> Bool = { true }) async throws {
            try await waitForSidebarLayout(hosting) { () -> [CGRect]? in
                let rows = visibleRows
                guard !rows.isEmpty, ready() else { return nil }
                return rows.map { $0.convert($0.bounds, to: hosting) }
            }
        }

        /// Stops waiting after a while; assert the condition afterwards.
        func waitUntil(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while !condition(), ContinuousClock.now < deadline {
                hosting.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        var visibleRows: [WorktreeDragSourceView] {
            SidebarScrollLayoutTests.find(WorktreeDragSourceView.self, in: hosting)
                .filter { !$0.isHiddenOrHasHiddenAncestor }
        }
    }
    fileprivate static func find<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { find(type, in: $0) }
    }
}

/// Native text selection tracking uses XCTest because it can stop the
/// Swift Testing async-main run loop, just like native menu tracking.
@MainActor
final class SidebarSearchNativeTests: XCTestCase {
    /// @spec LAYOUT-2.151: When the user clicks the macOS sidebar search field, the application shall focus an editable search control below the native toolbar and filter worktrees as the user types, including after resizing.
    func testSearchReceivesClicksBelowToolbar() async throws {
        for rail in [false, true] {
            for compactToolbar in [false, true] {
                let hosted = try await SidebarScrollLayoutTests.Hosted.make(pinnedCount: 1, rail: rail)
                defer { hosted.tearDown() }
                hosted.window.toolbarStyle = compactToolbar ? .unifiedCompact : .unified
                for width in [900.0, 720.0] {
                    hosted.window.setContentSize(NSSize(width: width, height: 540))
                    try await hosted.settle()
                    let search = try XCTUnwrap(SidebarScrollLayoutTests.find(NSTextField.self, in: hosted.hosting).first {
                        $0.placeholderString == "Search projects and worktrees"
                    })
                    let toggle = try hosted.sidebarToggle()
                    let toolbar = try XCTUnwrap(toggle.superview)
                    let searchFrame = search.convert(search.bounds, to: hosted.hosting)
                    XCTAssertGreaterThanOrEqual(searchFrame.minY, toolbar.convert(toolbar.bounds, to: hosted.hosting).maxY)
                    XCTAssertGreaterThanOrEqual(searchFrame.height, 28)
                    let chrome = try XCTUnwrap(hosted.window.contentView?.superview)
                    let location = search.convert(CGPoint(x: search.bounds.midX, y: search.bounds.midY), to: nil)
                    let hit = try XCTUnwrap(chrome.hitTest(chrome.superview?.convert(location, from: nil) ?? location))
                    XCTAssertTrue(hit === search || hit.isDescendant(of: search))
                    let down = try NSEvent.syntheticClick(.leftMouseDown, at: location, in: hosted.window)
                    let up = try NSEvent.syntheticClick(.leftMouseUp, at: location, in: hosted.window)
                    // NSTextView may synchronously track selection until mouse-up.
                    // Queue the release before entering that native tracking loop.
                    NSApp.postEvent(up, atStart: true)
                    hosted.window.sendEvent(down)
                    let editor = try XCTUnwrap(search.currentEditor() as? NSTextView)
                    XCTAssertTrue(hosted.window.firstResponder === editor)
                    editor.selectAll(nil)
                    editor.insertText("task-29", replacementRange: editor.selectedRange())
                    try await hosted.settle { hosted.visibleRows.count == 1 }
                    // The project column keeps recycled rows hidden until it reuses them.
                    let visible = hosted.visibleRows
                    let target = try XCTUnwrap(hosted.harness.state.repos[0].worktrees.first { $0.branch == "task-29" })
                    XCTAssertEqual(search.stringValue, "task-29")
                    XCTAssertEqual(visible.count, 1)
                    XCTAssertTrue(hosted.harness.selections.isEmpty)
                    // Search disables reordering, so these rows have no drag payload.
                    // Resolve the remaining row through its selection action instead.
                    try XCTUnwrap(visible.first).onClick?()
                    XCTAssertEqual(hosted.harness.selections, [target.path])
                    hosted.harness.selections.removeAll()
                    editor.selectAll(nil)
                    editor.insertText("", replacementRange: editor.selectedRange())
                    try await hosted.settle { hosted.visibleRows.count > 1 }
                    // The whole list is back, at the row just opened (LAYOUT-2.377).
                    try await hosted.waitUntil { (try? hosted.dragView(named: "task-29")) != nil }
                    _ = try hosted.dragView(named: "task-29")
                    XCTAssertTrue(hosted.harness.selections.isEmpty)
                }
            }
        }
    }

    /// @spec LAYOUT-2.342: When a worktree search has results on Mac or mobile, the application shall group them under their project's name and show each row's worktree name without the project name.
    func testSearchNamesRowsByWorktree() async throws {
        try await search(for: "task-29") { hosted, readsText in
            try await hosted.settle { hosted.visibleRows.count == 1 }
            guard readsText else { return }
            let found = self.accessibilityTexts(in: hosted.hosting)
            XCTAssertTrue(found.contains("task-29"), "\(found)")
            XCTAssertTrue(found.contains("Sidebar test"), "\(found)")
            XCTAssertFalse(found.contains { $0.contains("Sidebar test / ") }, "\(found)")
        }
    }

    /// @spec LAYOUT-2.343: If a worktree search on Mac or mobile matches nothing, then the application shall state that no worktrees match and repeat the search text.
    func testSearchWithoutMatchSaysSo() async throws {
        try await search(for: "zzzz") { hosted, readsText in
            let message = "No worktrees match “zzzz”"
            let deadline = ContinuousClock.now + .seconds(4)
            while !hosted.visibleRows.isEmpty || (readsText && !self.accessibilityTexts(in: hosted.hosting).contains(message)),
                  ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(hosted.visibleRows.isEmpty)
            if readsText { XCTAssertTrue(self.accessibilityTexts(in: hosted.hosting).contains(message)) }
        }
    }

    /// A search draws other hosts' rows itself, so LAYOUT-2.341 has to reach them too.
    func testSearchIgnoresAClickOnARemoteRowRightAfterACardArrives() async throws {
        let hosted = try await SidebarScrollLayoutTests.Hosted.make(pinnedCount: 0, taskCount: 2, rail: true)
        defer { hosted.tearDown() }
        try await hosted.harness.addRemoteHost(rows: [
            WorktreePanes(path: "/remote/far-task", displayName: "far-task", repoDisplayName: "Remote repo", repositoryID: "repo",
                          displayBranch: "far-task", state: .closed, isMainCheckout: false, prBadge: nil, stats: nil,
                          attentionText: nil, layout: nil, sidebar: .init(id: "far-task", projectID: "far:repo")),
        ])
        let field = try XCTUnwrap(SidebarScrollLayoutTests.find(NSTextField.self, in: hosted.hosting).first {
            $0.placeholderString == "Search projects and worktrees"
        })
        XCTAssertTrue(hosted.window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText("task", replacementRange: editor.selectedRange())
        func row() -> RemoteWorktreeDragSourceView? {
            SidebarScrollLayoutTests.find(RemoteWorktreeDragSourceView.self, in: hosted.hosting).first { $0.reference?.path == "/remote/far-task" }
        }
        try await hosted.settle { row() != nil && hosted.visibleRows.count == 2 }
        try await Task.sleep(for: .milliseconds(700))
        let task = try XCTUnwrap(hosted.visibleRows.first)
        let height = task.bounds.height
        hosted.harness.state.repos[0].worktrees[1].attention = .init(text: "Review", timestamp: Date())
        try await hosted.settle { hosted.visibleRows.contains { $0.bounds.height != height } }
        try XCTUnwrap(row()?.onClick)()
        XCTAssertEqual(hosted.harness.remoteSelections, [], "The card may have moved this row an instant ago")
        try await Task.sleep(for: .milliseconds(700))
        try XCTUnwrap(row()?.onClick)()
        XCTAssertEqual(hosted.harness.remoteSelections, ["/remote/far-task"])
    }

    /// A result in another project changes the selected project, but the results stay on screen.
    func testSelectingAResultInAnotherProjectKeepsTheScrollPosition() async throws {
        let hosted = try await SidebarScrollLayoutTests.Hosted.make(pinnedCount: 0, taskCount: 20, rail: true)
        defer { hosted.tearDown() }
        let harness = hosted.harness
        harness.state.repos.append(RepoEntry(path: "/sidebar-below", displayName: "Below",
            worktrees: (0..<20).map { WorktreeEntry(path: "/sidebar-below/.worktrees/task-\($0)", branch: "task-\($0)") }))
        harness.state.selectedWorktreePath = "/sidebar-test/.worktrees/task-0"
        try await hosted.settle()
        harness.navigation.query = "task"
        func scroll() -> NSScrollView? { hosted.visibleRows.last.flatMap(hosted.enclosingScroll) }
        try await hosted.waitUntil { (scroll()?.documentView?.bounds.height ?? 0) > 1000 }
        func result() -> WorktreeDragSourceView? {
            hosted.visibleRows.last { $0.reference?.path.hasPrefix("/sidebar-below") == true }
        }
        // The lazy list knows its full height only once its end is drawn.
        for _ in 0..<20 where result() == nil {
            let clip = try XCTUnwrap(scroll()?.contentView), document = try XCTUnwrap(scroll()?.documentView)
            clip.scroll(to: CGPoint(x: 0, y: document.bounds.height - clip.bounds.height))
            scroll()?.reflectScrolledClipView(clip)
            try await hosted.settle()
        }
        let row = try XCTUnwrap(result())
        let project = harness.navigation.selectedProjectID
        let offset = try XCTUnwrap(scroll()).contentView.bounds.minY
        XCTAssertGreaterThan(offset, 100)
        row.onClick?()
        try await hosted.waitUntil { harness.navigation.selectedProjectID != project }
        XCTAssertNotEqual(harness.navigation.selectedProjectID, project)
        for _ in 0..<5 { try await Task.sleep(for: .milliseconds(40)); hosted.hosting.layoutSubtreeIfNeeded() }
        XCTAssertEqual(try XCTUnwrap(scroll()).contentView.bounds.minY, offset, accuracy: 2)
    }

    /// Both layouts draw the same results. The project rail puts them in a scroll view,
    /// whose text a test can't read, so `readsText` is true only without the rail.
    private func search(
        for query: String,
        check: (_ hosted: SidebarScrollLayoutTests.Hosted, _ readsText: Bool) async throws -> Void
    ) async throws {
        for rail in [false, true] {
            let hosted = try await SidebarScrollLayoutTests.Hosted.make(pinnedCount: 1, rail: rail)
            defer { hosted.tearDown() }
            hosted.harness.buildsAccessibilityTree = true
            let field = try XCTUnwrap(SidebarScrollLayoutTests.find(NSTextField.self, in: hosted.hosting).first {
                $0.placeholderString == "Search projects and worktrees"
            })
            XCTAssertTrue(hosted.window.makeFirstResponder(field))
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            editor.insertText(query, replacementRange: editor.selectedRange())
            try await check(hosted, !rail)
        }
    }

    private func accessibilityTexts(in root: NSView) -> Set<String> {
        func value<T>(_ object: NSObject, _ name: String) -> T? {
            let selector = NSSelectorFromString(name)
            guard object.responds(to: selector) else { return nil }
            return object.perform(selector)?.takeUnretainedValue() as? T
        }
        var texts: Set<String> = [], seen: Set<ObjectIdentifier> = [], pending: [NSObject] = [root]
        while let object = pending.popLast(), seen.count < 8192 {
            guard seen.insert(ObjectIdentifier(object)).inserted else { continue }
            for name in ["accessibilityLabel", "accessibilityValue"] {
                if let text: String = value(object, name) { texts.insert(text) }
            }
            pending += value(object, "accessibilityChildren") ?? [NSObject]()
            if let view = object as? NSView { pending += view.subviews }
        }
        return texts
    }
}

/// Native menu tracking stops the Swift Testing async-main run loop on some
/// Swift runtimes, so native menu construction uses the XCTest AppKit process.
@MainActor
final class SidebarDeleteMenuNativeTests: XCTestCase {
    func testUnselectedDeleteTargetsOwningWindow() async throws {
        for rail in [false, true] {
            let hosted = try await SidebarScrollLayoutTests.Hosted.make(pinnedCount: 1, rail: rail)
            defer { hosted.tearDown() }
            hosted.harness.state.selectedWorktreePath = "/sidebar-test"
            try await hosted.settle()
            let row = try hosted.dragView(named: "task-0")
            let point = row.convert(CGPoint(x: row.bounds.maxX - 12, y: row.bounds.midY), to: nil)
            let host = try XCTUnwrap(RightClickMenuHostView.innermostHost(at: point, in: hosted.hosting))
            let event = try NSEvent.syntheticClick(.rightMouseDown, at: point, in: hosted.window)
            let menu = try XCTUnwrap(host.menu(for: event))
            let item = try XCTUnwrap(menu.items.first { $0.title == "Delete Worktree" })
            _ = item.target?.perform(item.action, with: item)
            let request = try XCTUnwrap(hosted.harness.deleteRequests.first)
            XCTAssertEqual(hosted.harness.deleteRequests.count, 1)
            XCTAssertEqual(request.path, "/sidebar-test/.worktrees/task-0")
            XCTAssertTrue(request.window === hosted.window)
            XCTAssertEqual(hosted.harness.state.selectedWorktreePath, "/sidebar-test")
            XCTAssertTrue(hosted.harness.selections.isEmpty)
        }
    }
}

/// Command+Up and Command+Down through the sidebar the window really mounts.
@MainActor
final class SidebarSteppingTests: XCTestCase {
    private typealias Hosted = SidebarScrollLayoutTests.Hosted

    /// Adds a project below the first, whose rows are its main checkout's tile and `names`.
    private func addProject(_ names: [String], to hosted: Hosted) async throws {
        let repo = RepoEntry(path: "/sidebar-below", displayName: "Below",
            worktrees: [WorktreeEntry(path: "/sidebar-below", branch: "main")]
                + names.map { WorktreeEntry(path: "/sidebar-below/.worktrees/\($0)", branch: $0) })
        hosted.harness.state.repos.append(repo)
        try await hosted.settle { SidebarHostController.shared.projects.contains { $0.id.hasSuffix(repo.id.uuidString) } }
    }

    private func stepRows(_ hosted: Hosted) -> [WorktreeStepRow] {
        hosted.harness.stepController.source?.rows() ?? []
    }

    private func press(_ count: Int = 1, forward: Bool = true, in hosted: Hosted) {
        for _ in 0..<count { hosted.harness.stepController.step(forward: forward) }
    }

    private func source(at path: String, in hosted: Hosted) -> WorktreeDragSourceView? {
        hosted.visibleRows.first { $0.reference?.path == path }
    }

    /// The paths of the rows and tiles drawn with a selection behind them.
    private func drawnSelected(in hosted: Hosted) throws -> [String] {
        hosted.window.displayIfNeeded()
        let view = hosted.hosting
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / view.bounds.width
        let rows = hosted.visibleRows.compactMap { row -> (path: String, red: CGFloat)? in
            let frame = row.convert(row.bounds, to: view)
            guard let path = row.reference?.path,
                  let color = bitmap.colorAt(x: Int((frame.minX + 5) * scale), y: Int(frame.midY * scale))?.usingColorSpace(.sRGB)
            else { return nil }
            return (path, color.redComponent)
        }
        // The selection is lighter than the sidebar behind every other row.
        guard let background = rows.map(\.red).min() else { return [] }
        return rows.filter { $0.red > background + 0.08 }.map(\.path)
    }

    func testStepsWhileTheSidebarIsHidden() async throws {
        let hosted = try Hosted(pinnedCount: 0, taskCount: 3, rail: true)
        defer { hosted.tearDown() }
        let harness = hosted.harness
        harness.columnVisibility = .detailOnly
        try await selectMainCheckout(hosted, rowCount: 4)
        let rows = stepRows(hosted).map(\.row.row.path)
        press(in: hosted)
        XCTAssertEqual(harness.selections, [rows[1]])
        press(2, in: hosted)
        try await endPause(in: hosted)
        try await hosted.waitUntil { harness.selections.count == 2 }
        XCTAssertEqual(harness.selections, [rows[1], rows[3]])
    }

    /// The window can open with its sidebar hidden, before it was ever on screen.
    func testStartsHiddenFromTheFirstRender() async throws {
        let hosted = try Hosted(pinnedCount: 0, taskCount: 2, rail: true, sidebarHidden: true)
        defer { hosted.tearDown() }
        try await selectMainCheckout(hosted, rowCount: 3)
        XCTAssertTrue(hosted.visibleRows.isEmpty, "The sidebar must be hidden for this test to mean anything")
        press(in: hosted)
        XCTAssertEqual(hosted.harness.selections, [stepRows(hosted)[1].row.row.path])
    }

    private func selectMainCheckout(_ hosted: Hosted, rowCount: Int) async throws {
        hosted.harness.state.selectedWorktreePath = "/sidebar-test"
        try await hosted.waitUntil {
            let rows = self.stepRows(hosted)
            return rows.count == rowCount && hosted.harness.stepController.source?.selectedID() == rows[0].row.id
        }
        XCTAssertEqual(stepRows(hosted).count, rowCount)
    }

    func testHighlightCrossesIntoTheNextProjectWithoutOpeningIt() async throws {
        let hosted = try await Hosted.make(pinnedCount: 0, taskCount: 2, rail: true)
        defer { hosted.tearDown() }
        let harness = hosted.harness
        try await addProject((0..<25).map { "below-\($0)" }, to: hosted)
        let rows = stepRows(hosted)
        XCTAssertEqual(rows.count, 29)
        harness.state.selectedWorktreePath = rows[1].row.row.path
        try await hosted.settle { harness.navigation.selectedProjectID == rows[1].projectID }
        harness.navigation.rememberedWorktrees = [:]
        let history = harness.navigation.history

        press(2, in: hosted)
        XCTAssertEqual(harness.selections, [rows[2].row.row.path])
        XCTAssertEqual(harness.stepController.highlightedID, rows[3].row.id)
        // The next press comes after the other project is on screen.
        try await hosted.waitUntil { self.source(at: rows[4].row.row.path, in: hosted) != nil }
        press(20, in: hosted)
        XCTAssertEqual(harness.stepController.highlightedID, rows[23].row.id)
        try await hosted.waitUntil { self.isInView(rows[23], in: hosted) }
        XCTAssertTrue(isInView(rows[23], in: hosted))
        XCTAssertEqual(harness.selections, [rows[2].row.row.path])
        XCTAssertNil(harness.navigation.rememberedWorktrees[rows[3].projectID])
        XCTAssertEqual(harness.navigation.history, history)

        try await endPause(in: hosted)
        try await hosted.waitUntil { harness.selections.count == 2 }
        XCTAssertEqual(harness.selections, [rows[2].row.row.path, rows[23].row.row.path])
        XCTAssertNil(harness.stepController.highlightedID)
        XCTAssertNotNil(harness.stepController.hold, "Opening the row must not end the hold")
        XCTAssertEqual(harness.navigation.selectedProjectID, rows[23].projectID)
        // Back up across the boundary.
        press(21, forward: false, in: hosted)
        try await endPause(in: hosted)
        try await hosted.waitUntil {
            harness.selections.last == rows[2].row.row.path && self.source(at: rows[2].row.row.path, in: hosted) != nil
        }
        XCTAssertEqual(harness.selections.last, rows[2].row.row.path)
        XCTAssertNotNil(source(at: rows[2].row.row.path, in: hosted))
    }

    /// The first press's selection arrives a render later, or once a paired Mac answers.
    func testAnEarlierSelectionDoesNotLeaveTheHighlightedProject() async throws {
        let hosted = try await Hosted.make(pinnedCount: 0, taskCount: 2, rail: true)
        defer { hosted.tearDown() }
        try await addProject(["below"], to: hosted)
        try await selectMainCheckout(hosted, rowCount: 5)
        let rows = stepRows(hosted)
        press(3, in: hosted)
        // Long enough for the first press's selection to be drawn.
        for _ in 0..<5 { try await Task.sleep(for: .milliseconds(40)); hosted.hosting.layoutSubtreeIfNeeded() }
        XCTAssertEqual(hosted.harness.state.selectedWorktreePath, rows[1].row.row.path)
        XCTAssertEqual(hosted.harness.stepController.highlightedID, rows[3].row.id)
        XCTAssertEqual(hosted.harness.navigation.selectedProjectID, rows[3].projectID)
    }

    /// @spec KBD-6.11: If the highlight that Command+Up or Command+Down moved ends without opening a worktree, then the application shall show the open worktree's project in the sidebar again.
    func testAHighlightThatOpensNothingReturnsToTheOpenProject() async throws {
        for rowDisappears in [false, true] {
            let hosted = try await Hosted.make(pinnedCount: 0, taskCount: 2, rail: true)
            defer { hosted.tearDown() }
            let harness = hosted.harness
            try await addProject(["below"], to: hosted)
            try await selectMainCheckout(hosted, rowCount: 5)
            let rows = stepRows(hosted)
            press(4, in: hosted)
            try await hosted.waitUntil {
                harness.state.selectedWorktreePath == rows[1].row.row.path && self.source(at: rows[4].row.row.path, in: hosted) != nil
            }
            XCTAssertEqual(harness.stepController.highlightedID, rows[4].row.id)
            XCTAssertEqual(harness.navigation.selectedProjectID, rows[4].projectID)
            if rowDisappears {
                harness.state.repos[1].worktrees.removeLast()
                try await hosted.waitUntil { self.stepRows(hosted).count == 4 }
                XCTAssertEqual(harness.navigation.selectedProjectID, rows[4].projectID)
                try await endPause(in: hosted)
            } else {
                // As Back does with nowhere to go.
                harness.stepController.cancel(openingNothing: true)
            }
            try await hosted.waitUntil { self.source(at: rows[1].row.row.path, in: hosted) != nil }
            XCTAssertNil(harness.stepController.highlightedID)
            XCTAssertEqual(harness.navigation.selectedProjectID, rows[1].projectID, "rowDisappears: \(rowDisappears)")
            XCTAssertNotNil(source(at: rows[1].row.row.path, in: hosted))
            XCTAssertEqual(harness.selections, [rows[1].row.row.path])
        }
    }

    /// @spec LAYOUT-2.377: When the user clears a worktree search on Mac, the application shall bring the selected worktree's row into view.
    func testClearingASearchShowsTheSelectedRow() async throws {
        for rail in [false, true] {
            let hosted = try await Hosted.make(pinnedCount: 0, taskCount: 40, rail: rail)
            defer { hosted.tearDown() }
            let harness = hosted.harness
            let row = try XCTUnwrap(stepRows(hosted).last)
            harness.state.selectedWorktreePath = row.row.row.path
            try await hosted.waitUntil { harness.stepController.currentID == row.row.id }
            XCTAssertFalse(isInView(row, in: hosted), "The row must start off screen for this test to mean anything")
            harness.navigation.query = "task-3"
            try await hosted.settle { hosted.visibleRows.allSatisfy { $0.reference?.path.contains("task-3") == true } }
            harness.navigation.query = ""
            try await hosted.waitUntil { self.isInView(row, in: hosted) }
            XCTAssertTrue(isInView(row, in: hosted), "rail: \(rail)")
        }
    }

    /// Opens the highlighted row, if any. The next press then opens at once.
    private func endPause(in hosted: Hosted) async throws { try await hosted.harness.clock.advance(300) }

    private func isInView(_ step: WorktreeStepRow, in hosted: Hosted) -> Bool {
        guard let view = source(at: step.row.row.path, in: hosted), let scroll = hosted.enclosingScroll(view) else { return false }
        return scroll.contentView.convert(scroll.contentView.bounds, to: nil).insetBy(dx: 0, dy: -1)
            .contains(view.convert(view.bounds, to: nil))
    }

    func testOnlyTheHighlightedRowLooksSelected() async throws {
        let hosted = try await Hosted.make(pinnedCount: 0, taskCount: 5, rail: true)
        defer { hosted.tearDown() }
        let rows = stepRows(hosted).map(\.row.row.path)
        hosted.harness.state.selectedWorktreePath = rows[1]
        try await hosted.waitUntil { (try? self.drawnSelected(in: hosted)) == [rows[1]] }
        XCTAssertEqual(try drawnSelected(in: hosted), [rows[1]])
        press(3, in: hosted)
        try await hosted.waitUntil { (try? self.drawnSelected(in: hosted)) == [rows[4]] }
        XCTAssertEqual(hosted.harness.state.selectedWorktreePath, rows[2])
        XCTAssertNotNil(hosted.harness.stepController.highlightedID)
        XCTAssertEqual(try drawnSelected(in: hosted), [rows[4]])
    }

    func testOnlyTheHighlightedTileIsSelected() async throws {
        let hosted = try await Hosted.make(pinnedCount: 2, taskCount: 1, rail: false)
        defer { hosted.tearDown() }
        hosted.harness.buildsAccessibilityTree = true
        hosted.harness.state.selectedWorktreePath = "/sidebar-test"
        try await hosted.waitUntil { self.selectedTiles(in: hosted) == ["main"] }
        XCTAssertEqual(selectedTiles(in: hosted), ["main"])
        press(2, in: hosted)
        try await hosted.waitUntil { self.selectedTiles(in: hosted) == ["pinned-1"] }
        XCTAssertNotNil(hosted.harness.stepController.highlightedID)
        XCTAssertEqual(selectedTiles(in: hosted), ["pinned-1"])
    }

    private func selectedTiles(in hosted: Hosted) -> Set<String> {
        var names: Set<String> = [], seen: Set<ObjectIdentifier> = [], pending: [NSObject] = [hosted.hosting]
        while let object = pending.popLast(), seen.count < 8192 {
            guard seen.insert(ObjectIdentifier(object)).inserted else { continue }
            // SwiftUI's elements answer the selectors without adopting the protocol.
            func value<T>(_ name: String) -> T? {
                object.responds(to: NSSelectorFromString(name)) ? object.perform(NSSelectorFromString(name))?.takeUnretainedValue() as? T : nil
            }
            if object.responds(to: NSSelectorFromString("isAccessibilitySelected")),
               object.value(forKey: "accessibilitySelected") as? Bool == true, let label: String = value("accessibilityLabel") {
                names.insert(label)
            }
            pending += value("accessibilityChildren") ?? [NSObject]()
            if let view = object as? NSView { pending += view.subviews }
        }
        return names
    }

    func testCollapsedProjectsAreSkippedWithoutTheRail() async throws {
        let hosted = try await Hosted.make(pinnedCount: 0, taskCount: 2, rail: false)
        defer { hosted.tearDown() }
        try await addProject(["below"], to: hosted)
        XCTAssertEqual(stepRows(hosted).count, 5)
        hosted.harness.state.repos[1].isCollapsed = true
        try await hosted.settle()
        XCTAssertEqual(stepRows(hosted).count, 3)
        hosted.harness.state.repos[1].isCollapsed = false
        hosted.harness.state.repos[0].isCollapsed = true
        XCTAssertEqual(stepRows(hosted).map(\.row.row.path), ["/sidebar-below", "/sidebar-below/.worktrees/below"])
    }

    func testStepsScrollALongListWithoutTheRail() async throws {
        let hosted = try await Hosted.make(pinnedCount: 0, taskCount: 30, rail: false)
        defer { hosted.tearDown() }
        let rows = stepRows(hosted)
        press(29, in: hosted)
        try await hosted.waitUntil { self.isInView(rows[28], in: hosted) }
        XCTAssertTrue(isInView(rows[28], in: hosted))
    }

    func testStepsThroughAPairedMacsWorktrees() async throws {
        let hosted = try await Hosted.make(pinnedCount: 0, taskCount: 1, rail: true)
        defer { hosted.tearDown() }
        let harness = hosted.harness
        try await harness.addRemoteHost(rows: ["far-1", "far-2"].map {
            WorktreePanes(path: "/remote/" + $0, displayName: $0, repoDisplayName: "Remote repo", repositoryID: "repo",
                          displayBranch: $0, state: .closed, isMainCheckout: false, prBadge: nil, stats: nil,
                          attentionText: nil, layout: nil, sidebar: .init(id: $0, projectID: "far:repo"))
        }, connected: true)
        await SidebarHostController.shared.refreshHostData(state: .constant(harness.state), remoteMacsModel: harness.remotes)
        try await hosted.waitUntil { self.stepRows(hosted).count == 4 }
        let rows = stepRows(hosted)
        guard rows.count == 4 else { return XCTFail("The paired Mac's rows never arrived") }
        XCTAssertEqual(rows.map(\.row.row.path).suffix(2), ["/remote/far-1", "/remote/far-2"])

        harness.state.selectedWorktreePath = rows[1].row.row.path
        try await hosted.settle()
        press(in: hosted)
        XCTAssertEqual(harness.remoteSelections, ["/remote/far-1"])
        try await endPause(in: hosted)
        try await hosted.waitUntil { harness.stepController.source?.selectedID() == rows[2].row.id }
        // The paired Mac's selected row is found again by its identity.
        XCTAssertEqual(harness.stepController.source?.selectedID(), rows[2].row.id)
        press(in: hosted)
        XCTAssertEqual(harness.remoteSelections, ["/remote/far-1", "/remote/far-2"])
        try await endPause(in: hosted)
        try await hosted.waitUntil { harness.stepController.source?.selectedID() == rows[3].row.id }
        press(2, forward: false, in: hosted)
        try await endPause(in: hosted)
        try await hosted.waitUntil { harness.selections.count == 1 }
        XCTAssertEqual(harness.remoteSelections, ["/remote/far-1", "/remote/far-2", "/remote/far-1"])
        XCTAssertEqual(harness.selections, [rows[1].row.row.path])
    }

    /// Opening a chat focuses its composer, which must not take the next press.
    func testStepsThroughChatsThatTakeFocus() async throws {
        for draft in ["", "restored draft"] {
            let hosted = try await Hosted.make(pinnedCount: 0, taskCount: 3, rail: true)
            defer { hosted.tearDown() }
            let harness = hosted.harness
            try await selectMainCheckout(hosted, rowCount: 4)
            let rows = stepRows(hosted).map(\.row.row.path)
            harness.chatDraft = draft
            var composer: AgentChatPasteTextView.Editor?
            func waitForNewComposer() async throws {
                try await hosted.waitUntil {
                    guard let editor = hosted.window.firstResponder as? AgentChatPasteTextView.Editor else { return false }
                    return editor !== composer && editor.string == draft
                }
                let editor = try XCTUnwrap(hosted.window.firstResponder as? AgentChatPasteTextView.Editor)
                XCTAssertFalse(editor === composer, "Each worktree has its own composer")
                composer = editor
            }
            try await waitForNewComposer()
            // As from a terminal, since a draft on screen before the first press keeps it.
            press(in: hosted)
            for expected in 2...3 {
                try await waitForNewComposer()
                // The pause ends, so the next press opens rather than highlights.
                try await endPause(in: hosted)
                try pressNextKey(in: hosted)
                XCTAssertEqual(harness.selections, Array(rows[1...expected]), "draft: \(draft)")
            }
        }
    }

    /// The menu item's own path for a key press.
    private func pressNextKey(in hosted: Hosted) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0, windowNumber: hosted.window.windowNumber,
            context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 125))
        CursorKeyHandback.route(.next, triggeredBy: event, in: hosted.window,
                                isStepping: hosted.harness.stepController.isStepping) { _ in press(in: hosted) }
    }

    private func pile(in hosted: Hosted) -> WorktreeDragSourceView? {
        hosted.visibleRows.first { $0.reference == nil }
    }

    /// The same main checkout on two Macs shares one pile.
    private func makePile(in hosted: Hosted) async throws -> WorktreeDragSourceView {
        let harness = hosted.harness
        harness.state.repos[0].originKey = "example.com/app"
        let main = WorktreePanes(path: "/remote/app", displayName: "main", repoDisplayName: "Sidebar test", repositoryID: "repo",
                                 displayBranch: "main", state: .closed, isMainCheckout: true, prBadge: nil, stats: nil,
                                 attentionText: nil, layout: nil, sidebar: .init(id: "far-main", projectID: "far:repo", isPinned: true))
        try await harness.addRemoteHost(rows: [main], connected: true, projects: [
            SidebarProject(id: "far:repo", repositoryID: "repo", name: "Sidebar test", originKey: "example.com/app"),
        ])
        await SidebarHostController.shared.refreshHostData(state: .constant(harness.state), remoteMacsModel: harness.remotes)
        try await hosted.waitUntil { self.pile(in: hosted) != nil }
        return try XCTUnwrap(pile(in: hosted), "The two Macs' main checkouts never became a pile")
    }

    private func isPileOpen(in hosted: Hosted) -> Bool {
        let paths = stepRows(hosted).map(\.row.row.path)
        return paths.contains("/sidebar-test") && paths.contains("/remote/app")
    }

    /// Opens the paired Mac's main checkout and then a task, so neither pile host is selected.
    private func openRemoteMainThenTask(in hosted: Hosted) async throws {
        let harness = hosted.harness
        let mac = try XCTUnwrap(harness.remotes.savedRemoteMacs.first)
        harness.selectedRemote = (RemoteMacIdentity(mac), "/remote/app")
        try await hosted.waitUntil { harness.stepController.source?.selectedID()?.hasSuffix("far-main") == true }
        try await hosted.settle()
        harness.selectedRemote = nil
        harness.state.selectedWorktreePath = "/sidebar-test/.worktrees/task-0"
        try await hosted.waitUntil { harness.stepController.source?.selectedID()?.hasSuffix("far-main") == false }
        try await hosted.settle()
    }

    func testClickingAPileOpensItsLastOpenedHostAndKeepsItFannedOut() async throws {
        for rail in [true, false] {
            let hosted = try await Hosted.make(pinnedCount: 0, taskCount: 3, rail: rail)
            defer { hosted.tearDown() }
            _ = try await makePile(in: hosted)
            try await openRemoteMainThenTask(in: hosted)
            XCTAssertFalse(isPileOpen(in: hosted))
            try XCTUnwrap(pile(in: hosted)).onClick?()
            XCTAssertEqual(hosted.harness.remoteSelections, ["/remote/app"], "rail: \(rail)")
            try await hosted.waitUntil { self.isPileOpen(in: hosted) }
            try await hosted.settle()
            XCTAssertTrue(isPileOpen(in: hosted), "rail: \(rail)")
        }
    }

    /// Without the rail, opening an agent can also move the selection to its project.
    func testAPileInAnotherProjectStaysFannedOutWhenItsHostOpens() async throws {
        let hosted = try await Hosted.make(pinnedCount: 0, taskCount: 1, rail: false)
        defer { hosted.tearDown() }
        _ = try await makePile(in: hosted)
        try await addProject(["below"], to: hosted)
        hosted.harness.state.selectedWorktreePath = "/sidebar-below/.worktrees/below"
        let shown = hosted.harness.navigation.selectedProjectID
        try await hosted.waitUntil { hosted.harness.navigation.selectedProjectID != shown }
        let other = hosted.harness.navigation.selectedProjectID
        // Selecting a row centres it, which can scroll the first project's tiles away.
        let scroll = try XCTUnwrap(hosted.visibleRows.first.flatMap(hosted.enclosingScroll))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: -scroll.contentInsets.top))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await hosted.waitUntil { self.pile(in: hosted) != nil }
        try XCTUnwrap(pile(in: hosted)).onClick?()
        try await hosted.waitUntil { hosted.harness.navigation.selectedProjectID != other }
        try await hosted.settle()
        XCTAssertNotEqual(hosted.harness.navigation.selectedProjectID, other)
        XCTAssertTrue(isPileOpen(in: hosted))
    }

    /// @spec LAYOUT-2.379: While a pinned pile is fanned out, when the user clicks, touches, or on Mac types outside the sidebar, the application shall collapse the pile; clicks and touches inside the sidebar and Command shortcuts shall leave it open.
    func testInteractingOutsideTheSidebarCollapsesAPile() async throws {
        let hosted = try await Hosted.make(pinnedCount: 0, taskCount: 3, rail: true)
        defer { hosted.tearDown() }
        _ = try await makePile(in: hosted)
        hosted.harness.chatDraft = "draft"
        hosted.harness.state.selectedWorktreePath = "/sidebar-test/.worktrees/task-0"
        try await hosted.waitUntil { hosted.window.firstResponder is AgentChatPasteTextView.Editor }
        func reopen() async throws -> SidebarOutsideInteractionView {
            try await hosted.waitUntil { self.pile(in: hosted) != nil }
            try XCTUnwrap(pile(in: hosted)).onClick?()
            try await hosted.waitUntil { self.isPileOpen(in: hosted) }
            try await hosted.settle()
            XCTAssertTrue(isPileOpen(in: hosted))
            return try XCTUnwrap(SidebarScrollLayoutTests.find(SidebarOutsideInteractionView.self, in: hosted.hosting).first)
        }
        func key(_ modifiers: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: hosted.window.windowNumber,
                context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))
        }

        let observer = try await reopen()
        let row = try hosted.dragView(named: "task-1")
        let inside = row.convert(CGPoint(x: row.bounds.midX, y: row.bounds.midY), to: nil)
        observer.observe(try .syntheticClick(.leftMouseDown, at: inside, in: hosted.window))
        observer.observe(try key(.command))
        try await hosted.settle()
        XCTAssertTrue(isPileOpen(in: hosted))

        let titleBar = CGPoint(x: inside.x, y: hosted.window.frame.height - 4)
        observer.observe(try .syntheticClick(.leftMouseDown, at: titleBar, in: hosted.window))
        try await hosted.settle()
        XCTAssertTrue(isPileOpen(in: hosted), "title bar above the sidebar")

        observer.observe(try .syntheticClick(.leftMouseDown, at: CGPoint(x: 880, y: 200), in: hosted.window))
        try await hosted.waitUntil { !self.isPileOpen(in: hosted) }
        XCTAssertFalse(isPileOpen(in: hosted), "click")

        let second = try await reopen()
        try await hosted.waitUntil { hosted.window.firstResponder is AgentChatPasteTextView.Editor }
        XCTAssertTrue(hosted.window.firstResponder is AgentChatPasteTextView.Editor)
        second.observe(try key([]))
        try await hosted.waitUntil { !self.isPileOpen(in: hosted) }
        XCTAssertFalse(isPileOpen(in: hosted), "typing")
    }

    /// Opening an agent's card selects its host's own project rather than the one the hosts share.
    func testAPileStaysFannedOutWhenItsProjectIsSelectedByOneHost() async throws {
        let hosted = try await Hosted.make(pinnedCount: 0, taskCount: 1, rail: true)
        defer { hosted.tearDown() }
        try await makePile(in: hosted).onClick?()
        try await hosted.waitUntil { self.isPileOpen(in: hosted) }
        let member = try XCTUnwrap(stepRows(hosted).first { $0.row.row.path == "/remote/app" })
        let memberProject = SidebarProjection.projectID(member.row.row)
        XCTAssertNotEqual(memberProject, member.projectID)
        hosted.harness.navigation.selectedProjectID = memberProject
        try await hosted.settle()
        XCTAssertTrue(isPileOpen(in: hosted))
    }

    /// A waking Mac's rows can arrive after one of them is selected.
    func testARemoteWorktreeCountsAsOpenedOnceItsRowArrives() async throws {
        let hosted = try await Hosted.make(pinnedCount: 0, taskCount: 1, rail: true)
        defer { hosted.tearDown() }
        _ = try await makePile(in: hosted)
        let harness = hosted.harness
        let identity = RemoteMacIdentity(try XCTUnwrap(harness.remotes.savedRemoteMacs.first))
        let main = try XCTUnwrap(harness.remotes.worktreePanesByRemote[identity]?.first)
        harness.selectedRemote = (identity, "/remote/late")
        try await hosted.settle()
        let late = WorktreePanes(path: "/remote/late", displayName: "late", repoDisplayName: "Sidebar test", repositoryID: "repo",
            displayBranch: "late", state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: nil, origin: main.origin, sidebar: .init(id: "far-late", projectID: "far:repo", isPinned: true))
        harness.remoteRegistry.onPaneSnapshot(identity, [main, late])
        try await hosted.waitUntil { harness.navigation.recentlyOpenedRowIDs.first?.hasSuffix("far-late") == true }
        XCTAssertEqual(harness.navigation.recentlyOpenedRowIDs.first, MergedWorktreeList.identity(late))
    }

    func testExpandingAPileGivesUpThePendingRow() async throws {
        let hosted = try await Hosted.make(pinnedCount: 0, taskCount: 3, rail: true)
        defer { hosted.tearDown() }
        let view = try await makePile(in: hosted)
        press(2, in: hosted)
        XCTAssertNotNil(hosted.harness.stepController.highlightedID)
        view.onClick?()
        XCTAssertNil(hosted.harness.stepController.highlightedID)
    }

    func testClosedWindowLetsGoOfTheSidebar() async throws {
        let hosted = try await Hosted.make(pinnedCount: 0, taskCount: 1, rail: true)
        XCTAssertNotNil(hosted.harness.stepController.source)
        hosted.tearDown()
        try await hosted.waitUntil { hosted.harness.stepController.source == nil }
        XCTAssertNil(hosted.harness.stepController.source)
    }
}

final class SyntheticWorktreeDraggingInfo: NSObject, NSDraggingInfo {
    let draggingDestinationWindow: NSWindow?
    let draggingSourceOperationMask: NSDragOperation
    let draggingLocation: NSPoint
    let draggedImageLocation: NSPoint
    let draggedImage: NSImage? = nil
    let draggingPasteboard: NSPasteboard
    let draggingSequenceNumber: Int = 1
    let draggingSource: Any?
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination: Bool = false
    var numberOfValidItemsForDrop: Int = 1
    let springLoadingHighlight: NSSpringLoadingHighlight = .none

    init(window: NSWindow, location: NSPoint, pasteboard: NSPasteboard, sourceOperationMask: NSDragOperation, source: Any? = nil) {
        self.draggingSource = source
        self.draggingDestinationWindow = window
        self.draggingLocation = location
        self.draggedImageLocation = location
        self.draggingPasteboard = pasteboard
        self.draggingSourceOperationMask = sourceOperationMask
        super.init()
    }

    func slideDraggedImage(to screenPoint: NSPoint) {}

    func enumerateDraggingItems(
        options enumOpts: NSDraggingItemEnumerationOptions,
        for view: NSView?,
        classes classArray: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any],
        using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}

    func resetSpringLoading() {}
}
