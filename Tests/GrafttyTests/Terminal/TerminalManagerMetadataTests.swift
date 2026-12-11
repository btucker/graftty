import Combine
import Foundation
import GhosttyKit
import GrafttyProtocol
import Testing
@testable import Graftty
@testable import GrafttyKit

@MainActor
@Suite("TerminalManager pane metadata")
struct TerminalManagerMetadataTests {
    @Test("@spec REMOTE-13.81: When a remote terminal requests a local session name, the Mac shall require a registered pane session before preparing its launch.")
    func remoteLaunchRequiresRegisteredPane() async {
        let manager = TerminalManager(socketPath: "/tmp/graftty-session-validation.sock")
        await #expect(throws: HostRuntimeError.self) {
            try await manager.remoteSpawnConfiguration(forSessionName: "unregistered")
        }
    }

    @Test("@spec TERM-11.25: When a new pane inherits startup dimensions from an existing pane, the application shall use that pane's attached display owner's grid, falling back to its host viewport when it has no owner.")
    func newSessionInheritsControllingClientGrid() throws {
        let manager = TerminalManager(socketPath: "/tmp/graftty-startup-grid.sock")
        let store = SessionDisplayOwnershipStore()
        manager.displayOwnershipStore = store
        let slot = PaneSlotID(), session = PaneSessionID()
        let harness = SurfaceHandleTestHarness(surface: fakeSurface())
        harness.sizeStub = .testSize132x43
        let handle = try #require(SurfaceHandle(terminalID: slot, app: fakeApp(), worktreePath: "/repo",
            socketPath: "/tmp/graftty-startup-grid.sock", surfaceFactory: harness.factory))
        manager.insertSurfaceForTesting(handle, for: slot)
        manager.recordPaneSession(session, for: slot, worktreePath: "/repo")
        let local = manager.initialWindowSizeForNewSession(inheritingFrom: slot)
        #expect(local?.cols == 132 && local?.rows == 43)
        _ = store.attachClient(sessionName: ZmxLauncher.sessionName(for: session), clientID: .init("ipad"),
            kind: .ios, role: .interactive, visible: true, grid: try DisplayGrid(cols: 73, rows: 29))
        let remote = manager.initialWindowSizeForNewSession(inheritingFrom: slot)
        #expect(remote?.cols == 73 && remote?.rows == 29)
        #expect(manager.initialWindowSizeForNewSession(inheritingFrom: PaneSlotID()) == nil)
    }
    @Test("@spec TEAM-15.15: When a native Mac pane is reassigned to another tracked worktree, the application shall dismiss pending completion and use the pane's new worktree context for subsequent agent discovery.")
    func completionContextFollowsPaneReassignment() async throws {
        let manager = TerminalManager(socketPath: "/tmp/graftty-completion-move.sock")
        let slot = PaneSlotID()
        let harness = SurfaceHandleTestHarness(surface: fakeSurface())
        let handle = try #require(SurfaceHandle(terminalID: slot, app: fakeApp(), worktreePath: "/project-a/fix",
            socketPath: "/tmp/graftty-completion-move.sock", terminalManager: manager, surfaceFactory: harness.factory))
        manager.insertSurfaceForTesting(handle, for: slot)
        let view = try #require(handle.view as? SurfaceNSView)
        view.surfaceOperations.text = { _, _ in }
        view.surfaceOperations.imeRect = { _ in .zero }
        var loadedPath: String?
        manager.agentCompletionLoader = { path, _ in loadedPath = path; return [] }
        #expect(view.agentCompletion.openSearch())
        manager.recordPaneSession(PaneSessionID(), for: slot, worktreePath: "/project-b/fix")
        #expect(!view.agentCompletion.isActive)
        #expect(view.agentCompletion.currentWorktreePath == "/project-b/fix")
        #expect(!view.agentCompletion.handleText(" "))
        #expect(view.agentCompletion.openSearch())
        await view.agentCompletion.waitForLoad()
        #expect(loadedPath == "/project-b/fix")
        view.agentCompletion.cancel(preserveLiteral: false)
    }
    @Test("@spec PERSIST-3.8: When Graftty quits and reopens with running worktrees, the application shall restore each pane's last title or PWD label and preserve title-over-PWD precedence as fresh metadata arrives.")
    func paneTitlesSurviveStateRoundTrip() throws {
        let namedSlot = PaneSlotID()
        let pwdSlot = PaneSlotID()
        let named = WorktreeEntry(path: "/repo/named", branch: "named", state: .running,
                                  splitTree: SplitTree(root: .leaf(namedSlot)))
        let byPWD = WorktreeEntry(path: "/repo/pwd", branch: "pwd", state: .running,
                                  splitTree: SplitTree(root: .leaf(pwdSlot)))
        var state = AppState(repos: [RepoEntry(path: "/repo", displayName: "Repo",
                                               worktrees: [named, byPWD])])
        let manager = TerminalManager(socketPath: "/tmp/graftty-title-persist-test.sock")
        manager.recordTitle("Codex: attention cards", for: namedSlot)
        manager.recordPWD("/repo/pwd/research", for: pwdSlot)

        state.capturePaneTitleMetadata(manager.paneTitleMetadata)
        let restoredState = try JSONDecoder().decode(AppState.self, from: JSONEncoder().encode(state))
        let reopened = TerminalManager(socketPath: "/tmp/graftty-title-restore-test.sock")
        reopened.restorePaneTitleMetadata(restoredState.savedPaneTitleMetadata)

        #expect(reopened.displayTitle(for: namedSlot) == "Codex: attention cards")
        #expect(reopened.displayTitle(for: pwdSlot) == "research")
        reopened.recordPWD("/repo/named/other-dir", for: namedSlot)
        #expect(reopened.displayTitle(for: namedSlot) == "Codex: attention cards")
        reopened.recordPWD("/repo/pwd/followup", for: pwdSlot)
        #expect(reopened.displayTitle(for: pwdSlot) == "followup")
        reopened.recordTitle("Codex: done", for: namedSlot)
        #expect(reopened.displayTitle(for: namedSlot) == "Codex: done")
    }

    @Test("""
@spec LAYOUT-2.19: When repeated terminal title or PWD actions leave a pane's rendered sidebar title unchanged, the application shall retain the latest raw metadata without publishing a sidebar invalidation.
""")
    func rawPWDUpdatesWithoutPublishingWhenRenderedTitleIsUnchanged() {
        let manager = TerminalManager(socketPath: "/tmp/graftty-test.sock")
        let terminalID = PaneSlotID(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        var publishCount = 0
        let cancellable = manager.paneTitleInvalidations.objectWillChange.sink { publishCount += 1 }

        #expect(manager.recordPWD("/tmp/work", for: terminalID))
        #expect(manager.displayTitle(for: terminalID) == "work")
        #expect(manager.pwds[terminalID] == "/tmp/work")
        #expect(manager.paneTitleInvalidations.flushPendingForTests())
        #expect(publishCount == 1)

        #expect(!manager.recordPWD("/var/work", for: terminalID))
        #expect(manager.displayTitle(for: terminalID) == "work")
        #expect(manager.pwds[terminalID] == "/var/work")
        #expect(!manager.paneTitleInvalidations.flushPendingForTests())
        #expect(publishCount == 1)

        _ = cancellable
    }

    @Test("""
@spec LAYOUT-2.20: While a program-set pane title is the rendered sidebar title, incoming PWD actions shall update the raw pane PWD without publishing sidebar invalidations.
""")
    func pwdUpdatesUnderProgramTitleDoNotPublishSidebarTitleChanges() {
        let manager = TerminalManager(socketPath: "/tmp/graftty-test.sock")
        let terminalID = PaneSlotID(id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!)
        var publishCount = 0
        let cancellable = manager.paneTitleInvalidations.objectWillChange.sink { publishCount += 1 }

        #expect(manager.recordTitle("claude", for: terminalID))
        #expect(manager.displayTitle(for: terminalID) == "claude")
        #expect(manager.paneTitleInvalidations.flushPendingForTests())
        #expect(publishCount == 1)

        #expect(!manager.recordPWD("/tmp/work", for: terminalID))
        #expect(manager.displayTitle(for: terminalID) == "claude")
        #expect(manager.pwds[terminalID] == "/tmp/work")
        #expect(!manager.paneTitleInvalidations.flushPendingForTests())
        #expect(publishCount == 1)

        _ = cancellable
    }

    @Test("""
@spec LAYOUT-2.21: When a terminal title action sanitizes to a rendered sidebar title equal to the current fallback title, the application shall store the raw title without publishing a sidebar invalidation.
""")
    func whitespaceTitleStoresWithoutPublishingWhenFallbackTitleIsUnchanged() {
        let manager = TerminalManager(socketPath: "/tmp/graftty-test.sock")
        let terminalID = PaneSlotID(id: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!)
        var publishCount = 0
        let cancellable = manager.paneTitleInvalidations.objectWillChange.sink { publishCount += 1 }

        #expect(manager.recordPWD("/tmp/work", for: terminalID))
        #expect(manager.displayTitle(for: terminalID) == "work")
        #expect(manager.paneTitleInvalidations.flushPendingForTests())
        #expect(publishCount == 1)

        #expect(!manager.recordTitle("   ", for: terminalID))
        #expect(manager.titles[terminalID] == "   ")
        #expect(manager.displayTitle(for: terminalID) == "work")
        #expect(!manager.paneTitleInvalidations.flushPendingForTests())
        #expect(publishCount == 1)

        _ = cancellable
    }

    @Test("""
@spec PERF-1.6: Pane title metadata changes shall not publish through TerminalManager itself, so title churn does not invalidate MainWindow observers.
""")
    func paneTitleChangesDoNotPublishTerminalManagerObjectWillChange() {
        let manager = TerminalManager(socketPath: "/tmp/graftty-test.sock")
        let terminalID = PaneSlotID(id: UUID(uuidString: "00000000-0000-0000-0000-000000000004")!)
        var managerPublishCount = 0
        let cancellable = manager.objectWillChange.sink { managerPublishCount += 1 }

        #expect(manager.recordTitle("claude", for: terminalID))
        #expect(manager.paneTitleInvalidations.flushPendingForTests())
        #expect(managerPublishCount == 0)

        _ = cancellable
    }

    @Test("""
@spec PERF-1.7: Multiple rendered pane-title changes in one debounce window shall coalesce into one sidebar invalidation.
""")
    func paneTitleInvalidationsCoalesce() {
        let manager = TerminalManager(socketPath: "/tmp/graftty-test.sock")
        let terminalID = PaneSlotID(id: UUID(uuidString: "00000000-0000-0000-0000-000000000005")!)
        var publishCount = 0
        let cancellable = manager.paneTitleInvalidations.objectWillChange.sink { publishCount += 1 }

        #expect(manager.recordTitle("one", for: terminalID))
        #expect(manager.recordTitle("two", for: terminalID))
        #expect(manager.recordTitle("three", for: terminalID))
        #expect(manager.paneTitleInvalidations.flushPendingForTests())
        #expect(publishCount == 1)
        #expect(manager.displayTitle(for: terminalID) == "three")

        _ = cancellable
    }

    @Test func zmxSpawnConfigurationUsesPaneSessionIDNotSlotID() throws {
        let manager = TerminalManager(socketPath: "/tmp/graftty-test.sock")
        manager.zmxLauncher = ZmxLauncher(
            executable: URL(fileURLWithPath: "/bin/sh"),
            zmxDir: URL(fileURLWithPath: "/tmp/zmx-dir", isDirectory: true)
        )
        let slotID = PaneSlotID(id: UUID(uuidString: "DEADBEEF-0000-0000-0000-000000000000")!)
        let sessionID = PaneSessionID(id: UUID(uuidString: "01234567-89AB-CDEF-FEDC-BA9876543210")!)

        let config = try #require(manager.resolveZmxSpawnConfiguration(
            for: slotID,
            paneSessionID: sessionID,
            worktreePath: "/tmp/worktree"
        ))

        #expect(config.sessionName == "graftty-01234567")
        #expect(config.argv[2] == "graftty-01234567")
    }

    @Test func liveZmxSessionNameUsesRecordedPaneSessionIDNotSlotID() {
        let manager = TerminalManager(socketPath: "/tmp/graftty-test.sock")
        let slotID = PaneSlotID(id: UUID(uuidString: "DEADBEEF-0000-0000-0000-000000000000")!)
        let sessionID = PaneSessionID(id: UUID(uuidString: "01234567-89AB-CDEF-FEDC-BA9876543210")!)

        manager.recordPaneSession(sessionID, for: slotID)

        #expect(manager.zmxSessionName(for: slotID) == "graftty-01234567")
    }

    @Test func currentSessionNameChangesWhenSlotGetsNewSession() {
        let manager = TerminalManager(socketPath: "/tmp/graftty-test.sock")
        let slot = PaneSlotID(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let first = PaneSessionID(id: UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000000")!)
        let second = PaneSessionID(id: UUID(uuidString: "BBBBBBBB-0000-0000-0000-000000000000")!)

        manager.recordPaneSession(first, for: slot)
        #expect(manager.paneID(forSessionName: "graftty-aaaaaaaa") == slot.id)

        manager.recordPaneSession(second, for: slot)
        #expect(manager.paneID(forSessionName: "graftty-aaaaaaaa") == nil)
        #expect(manager.paneID(forSessionName: "graftty-bbbbbbbb") == slot.id)
    }

    @Test("""
    @spec REMOTE-13.16: When a remote client wins the race to create a pane's \
    zmx daemon, the host shall start that daemon in the pane's owning \
    worktree directory.
    """)
    func sessionLookupRetainsOwningWorktreeForRemoteAttach() {
        let manager = TerminalManager(socketPath: "/tmp/graftty-test.sock")
        let slot = PaneSlotID()
        let session = PaneSessionID(
            id: UUID(
                uuidString: "CCCCCCCC-0000-0000-0000-000000000000"
            )!
        )

        manager.recordPaneSession(
            session,
            for: slot,
            worktreePath: "/repos/app/.worktrees/feature"
        )

        #expect(
            manager.worktreePath(forSessionName: "graftty-cccccccc")
                == "/repos/app/.worktrees/feature"
        )
    }

    @Test("failable surfaces retain authoritative metadata until rollback")
    func failableSurfaceMetadataCanBeExplicitlyDiscarded() {
        let manager = TerminalManager(socketPath: "/tmp/graftty-test.sock")
        let slot = PaneSlotID()
        let session = PaneSessionID(
            id: UUID(
                uuidString: "DDDDDDDD-0000-0000-0000-000000000000"
            )!
        )

        #expect(manager.createSurface(
            terminalID: slot,
            paneSessionID: session,
            worktreePath: "/repos/app/.worktrees/feature"
        ) == nil)
        #expect(
            manager.paneID(forSessionName: "graftty-dddddddd") == slot.id
        )

        manager.discardPaneSessionMetadata(for: slot)
        #expect(
            manager.paneID(forSessionName: "graftty-dddddddd") == nil
        )
    }

    @Test("@spec TERM-5.16: When an explicit terminal launch is replaced before its shell becomes ready, the application shall ignore the old launch's timeout and deliver the replacement input once on shell readiness.", arguments: [false, true])
    func explicitLaunchWaitsForFirstShellReadySignal(replaced: Bool) async throws {
        let manager = TerminalManager(socketPath: "/tmp/graftty-test.sock")
        let terminalID = PaneSlotID()
        let backend = FakeSurfaceHandleZmxBackend()
        let harness = SurfaceHandleTestHarness(surface: fakeSurface())
        let handle = try #require(SurfaceHandle(
            terminalID: terminalID,
            app: fakeApp(),
            worktreePath: "/tmp/worktree",
            socketPath: "/tmp/graftty.sock",
            zmxSpawnConfiguration: testSurfaceHandleSpawnConfiguration(),
            surfaceFactory: harness.factory,
            hostManagedBackend: backend
        ))
        manager.insertSurfaceForTesting(handle, for: terminalID)
        if replaced {
            manager.queueInitialInputUntilShellReadyForTesting("old launch", for: terminalID)
            let started = AsyncStream<Void>.makeStream()
            let oldDelivery = Task { @MainActor in
                started.continuation.yield(())
                return await manager.waitForExplicitInitialInputDelivery(for: terminalID, timeout: 0.1)
            }
            var iterator = started.stream.makeAsyncIterator()
            _ = await iterator.next()
            manager.discardInitialInput(for: terminalID)
            #expect(!(await oldDelivery.value))
        }
        manager.queueInitialInputUntilShellReadyForTesting(
            "claude -- task\r",
            for: terminalID
        )

        #expect(handle.startForBackgroundLaunch())
        #expect(backend.writes.isEmpty)

        let delivery = Task { @MainActor in
            await manager.waitForExplicitInitialInputDelivery(
                for: terminalID,
                timeout: 1
            )
        }
        await Task.yield()
        #expect(backend.writes.isEmpty)

        if replaced { try await Task.sleep(for: .milliseconds(200)) }
        manager.shellBecameReady(for: terminalID)
        #expect(await delivery.value)
        #expect(backend.writes == [Data("claude -- task\r".utf8)])

        manager.shellBecameReady(for: terminalID)
        #expect(backend.writes.count == 1)
    }

    @Test("Failed creation discards pending launch input and rehydration suppresses unconsumed cached loaders")
    func abandonedLaunchIsNotReplayed() async throws {
        let defaults = try #require(UserDefaults(suiteName: "graftty-abandoned-\(UUID().uuidString)"))
        defaults.set("", forKey: "defaultCommand")
        let manager = TerminalManager(socketPath: "/tmp/graftty-test.sock")
        manager.zmxLauncher = ZmxLauncher(executable: URL(fileURLWithPath: "/usr/bin/true"),
            zmxDir: URL(fileURLWithPath: "/tmp/zmx-test"))
        let pane = PaneSlotID()
        let session = PaneSessionID()
        let pending = try #require(manager.resolveZmxSpawnConfiguration(for: pane,
            paneSessionID: session, worktreePath: "/tmp", initialCommand: "printf abandoned", defaults: defaults))
        #expect(pending.runsInitialCommand)
        manager.markRehydrated(pane)
        #expect(manager.resolveZmxSpawnConfiguration(for: pane,
            paneSessionID: session, worktreePath: "/tmp", defaults: defaults)?.runsInitialCommand == false)
        manager.queueInitialInputUntilShellReadyForTesting("printf abandoned\r", for: pane)
        manager.discardInitialInput(for: pane)
        #expect(!(await manager.waitForExplicitInitialInputDelivery(for: pane)))
        manager.clearRehydrated(pane)
        #expect(manager.resolveZmxSpawnConfiguration(for: pane,
            paneSessionID: session, worktreePath: "/tmp", defaults: defaults)?.runsInitialCommand == false)
    }

    @Test("Initial input only waits when the configured shell can emit readiness")
    func initialInputReadinessGateMatchesSpawnConfiguration() {
        let unsupported = testSurfaceHandleSpawnConfiguration()
        let supported = ZmxSpawnConfiguration(
            sessionName: unsupported.sessionName,
            argv: unsupported.argv,
            env: unsupported.env,
            workingDirectory: unsupported.workingDirectory,
            shellReadySignalAvailable: true
        )

        #expect(!TerminalManager.shouldWaitForShellReady(
            extraInitialInput: "claude\r",
            configuration: unsupported
        ))
        #expect(TerminalManager.shouldWaitForShellReady(
            extraInitialInput: "claude\r",
            configuration: supported
        ))
        #expect(!TerminalManager.shouldWaitForShellReady(
            extraInitialInput: nil,
            configuration: supported
        ))
    }

    @Test("@spec GIT-5.24: When a local or paired client opens an ordinary terminal, the application shall start a shell without executing a legacy default command or launching the default agent.")
    func ordinaryTerminalDoesNotLaunchLegacyCommand() async throws {
        let defaults = try #require(UserDefaults(suiteName: "graftty-startup-\(UUID().uuidString)"))
        defaults.set("printf mobile", forKey: "defaultCommand")
        defaults.set(true, forKey: "defaultCommandFirstPaneOnly")
        let manager = TerminalManager(socketPath: "/tmp/graftty-test.sock")
        manager.zmxLauncher = ZmxLauncher(executable: URL(fileURLWithPath: "/usr/bin/true"), zmxDir: URL(fileURLWithPath: "/tmp/zmx-test"))
        let primary = PaneSlotID()
        let secondary = PaneSlotID()
        let firstSession = PaneSessionID()
        let secondSession = PaneSessionID()
        manager.recordPaneSession(firstSession, for: primary, worktreePath: "/tmp")
        manager.recordPaneSession(secondSession, for: secondary, worktreePath: "/tmp")
        manager.markFirstPane(primary)
        // A Mac surface may prepare its spawn before the mobile client.
        // Both configurations must give the winning daemon the command.
        let macConfiguration = try #require(manager.resolveZmxSpawnConfiguration(
            for: primary, paneSessionID: firstSession, worktreePath: "/tmp", defaults: defaults
        ))
        let configuration = try #require(await manager.remoteSpawnConfiguration(
            forSessionName: ZmxLauncher.sessionName(for: firstSession), defaults: defaults
        ))
        #expect(configuration.env["GRAFTTY_INITIAL_COMMAND"] == nil)
        #expect(macConfiguration.env["GRAFTTY_INITIAL_COMMAND"] == configuration.env["GRAFTTY_INITIAL_COMMAND"])
        #expect(try await manager.remoteSpawnConfiguration(
            forSessionName: ZmxLauncher.sessionName(for: secondSession), defaults: defaults
        )?.runsInitialCommand == false)
        #expect(!manager.consumeExplicitInitialInputMarker(primary))
        manager.markRehydrated(secondary)
        defaults.set(false, forKey: "defaultCommandFirstPaneOnly")
        #expect(try await manager.remoteSpawnConfiguration(
            forSessionName: ZmxLauncher.sessionName(for: secondSession), defaults: defaults
        )?.runsInitialCommand == false)
    }

    @Test("A consumed agent prompt loader is not replayed by a later remote attachment")
    func remoteAttachmentDoesNotReplayConsumedLoader() async throws {
        let manager = TerminalManager(socketPath: "/tmp/graftty-test.sock")
        manager.zmxLauncher = ZmxLauncher(executable: URL(fileURLWithPath: "/usr/bin/true"), zmxDir: URL(fileURLWithPath: "/tmp/zmx-test"))
        let pane = PaneSlotID()
        let session = PaneSessionID()
        manager.recordPaneSession(session, for: pane, worktreePath: "/tmp")
        let first = try #require(manager.resolveZmxSpawnConfiguration(
            for: pane, paneSessionID: session, worktreePath: "/tmp", initialCommand: "run-saved-agent-prompt"
        ))
        let receipt = try #require(first.startupReceipt)
        defer { try? FileManager.default.removeItem(at: receipt) }
        try Data().write(to: receipt)
        #expect(try await manager.remoteSpawnConfiguration(
            forSessionName: ZmxLauncher.sessionName(for: session)
        )?.runsInitialCommand == false)
    }
}
