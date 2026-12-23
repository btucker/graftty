import AppKit
import GrafttyTestSupport
import SwiftUI
import Testing
import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol
@testable import Graftty

@Suite("Sidebar worktree deletion confirmation", .serialized)
@MainActor
struct DeleteWorktreeConfirmationTests {
    @Test("@spec GIT-4.20: When Delete Worktree is invoked on an unselected local sidebar worktree, the application shall present confirmation on that row's owning window after menu tracking ends and delete the requested path without changing selection first.", arguments: [true, false])
    func unselectedWorktreeConfirmsOnOwningWindow(confirm: Bool) async throws {
        let selectedPath = "/repo"
        let targetPath = "/repo/.worktrees/task"
        var state = AppState(repos: [RepoEntry(path: selectedPath, displayName: "Project", worktrees: [
            WorktreeEntry(path: selectedPath, branch: "main"),
            WorktreeEntry(path: targetPath, branch: "task")
        ])], selectedWorktreePath: selectedPath)
        let window = UnanimatedTestWindow(contentRect: NSRect(x: -10000, y: -10000, width: 480, height: 300),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .alertFirstButtonReturn) }
            window.orderOut(nil)
        }
        #expect(NSApp.mainWindow !== window, "The test window must not rely on global main-window selection")
        var deleted: [String] = []
        var confirmationWindow: NSWindow?
        DeleteWorktreeConfirmation.present(worktreePath: targetPath, on: window, prompt: {
            WorktreeDeletionPrompt(name: "task", hasRunningProcesses: false, ignoredFiles: [])
        }) { path, host in
            confirmationWindow = host
            deleted.append(path)
            state.removeWorktree(atPath: path)
        }
        #expect(window.attachedSheet == nil, "The menu action must return before the sheet opens")
        // Other window tests can hold the main thread for longer than any fixed wait.
        for _ in 0..<250 where window.attachedSheet == nil { try await Task.sleep(for: .milliseconds(20)) }
        let sheet = try #require(window.attachedSheet)
        #expect(state.selectedWorktreePath == selectedPath)
        #expect(deleted.isEmpty)
        window.endSheet(sheet, returnCode: confirm ? .alertSecondButtonReturn : .alertFirstButtonReturn)
        try await Task.sleep(for: .milliseconds(100))
        for _ in 0..<250 where confirm && deleted.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(deleted == (confirm ? [targetPath] : []))
        #expect(confirm ? confirmationWindow === window : confirmationWindow == nil)
        #expect(state.selectedWorktreePath == selectedPath)
        #expect(state.worktree(forPath: selectedPath) != nil)
        #expect((state.worktree(forPath: targetPath) == nil) == confirm)
    }

    @Test("""
    @spec GIT-4.2: When the user triggers "Delete Worktree", the application shall display a confirmation dialog that names the worktree, whose informative text explicitly states "This will delete the worktree but not the branch.", whose default button is Cancel, and that warns about processes still running in the worktree and about files ignored by Git, which are deleted without another warning. The dialog shall list the ignored files of a local worktree and shall warn about ignored files in general when it cannot list them.
    """)
    func confirmationNamesTheWorktreeAndWhatWillBeLost() {
        let clean = WorktreeDeletionPrompt(name: "fix-login", hasRunningProcesses: false, ignoredFiles: [])
        let config = DeleteWorktreeConfirmation.configuration(clean)
        #expect(config.messageText == "Delete “fix-login”?")
        #expect(config.informativeText == "This will delete the worktree but not the branch.")
        #expect(config.primaryButton == "Cancel")
        #expect(config.secondaryButton == "Delete Worktree")

        let files = [".env"] + (1...9).map { "cache-\($0)/" }
        let busy = WorktreeDeletionPrompt(name: "fix-login", hasRunningProcesses: true, ignoredFiles: files).message
        #expect(busy.hasPrefix("This will delete the worktree but not the branch."))
        #expect(busy.contains("Processes are still running"))
        #expect(busy.contains("\n.env\n"))
        #expect(busy.contains("cache-7/"))
        #expect(!busy.contains("cache-8/"))
        #expect(busy.hasSuffix("… (2 more)"))

        let unknown = WorktreeDeletionPrompt(name: "fix-login", hasRunningProcesses: false, ignoredFiles: nil).message
        #expect(unknown.contains("Files ignored by Git, such as .env, will also be deleted."))
    }

    @Test func remoteRowWarnsAboutLiveAgentsAndIgnoredFiles() {
        func row(_ state: WorktreeWireState, agent: String?) -> WorktreePanes {
            WorktreePanes(path: "/repo/task", displayName: "task", repoDisplayName: "repo", displayBranch: "task",
                          state: state, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
                          agents: agent.map { [AgentSessionInfo(id: "a", name: "Agent", provider: "claude", status: $0, sessionName: "s")] })
        }
        let live = WorktreeDeletionPrompt(row: row(.running, agent: "waiting"))
        #expect(live.title == "Delete “task”?")
        #expect(live.hasRunningProcesses)
        #expect(live.ignoredFiles == nil)
        #expect(!WorktreeDeletionPrompt(row: row(.running, agent: "exited")).hasRunningProcesses)
        #expect(!WorktreeDeletionPrompt(row: row(.closed, agent: nil)).hasRunningProcesses)
    }

    @Test func localPromptWarnsAboutAgentsWhoseTerminalsAreUnloaded() {
        func prompt(agent: String?, terminal: Bool) -> WorktreeDeletionPrompt {
            let row = WorktreePanes(path: "/repo/task", displayName: "task", repoDisplayName: "repo", displayBranch: "task",
                                    state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
                                    agents: agent.map { [AgentSessionInfo(id: "a", name: "Agent", provider: "claude", status: $0, sessionName: "s")] })
            return WorktreeDeletionPrompt(name: "task", localRow: row, terminalNeedsConfirmation: terminal, ignoredFiles: [])
        }
        #expect(prompt(agent: "running", terminal: false).hasRunningProcesses)
        #expect(prompt(agent: nil, terminal: true).hasRunningProcesses)
        #expect(!prompt(agent: "exited", terminal: false).hasRunningProcesses)
    }

    /// The menu hides Delete Worktree for an in-flight row, but the
    /// confirmation and Force Delete sheets are asynchronous: a web,
    /// paired-device or CLI removal can start while one is open.
    @Test("@spec GIT-4.21: If the user confirms Delete Worktree or Force Delete for a worktree whose creation or removal is already in progress, then the application shall refuse the deletion with a single-button error alert, without running Git or changing the worktree's row.",
          arguments: [WorktreeState.creating, .deleting], [false, true])
    func confirmedDeletionOfAnInFlightWorktreeIsRefused(state: WorktreeState, force: Bool) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-confirmed-in-flight-delete-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await GitRunner.run(args: ["init"], at: root.path)
        var inFlight = WorktreeEntry(path: root.appendingPathComponent(".worktrees/new").path, branch: "new")
        inFlight.state = state
        var appState = AppState(repos: [RepoEntry(path: root.path, displayName: "repo", worktrees: [
            WorktreeEntry(path: root.path, branch: "main"), inFlight,
        ])])
        let binding = Binding(get: { appState }, set: { appState = $0 })
        let inbox = TeamInbox(rootDirectory: root.appendingPathComponent("inbox"))

        let result = await GrafttyApp.$appStatePersisterOverride.withValue(
            AppStatePersister(directory: root.appendingPathComponent("state"))
        ) {
            await DeleteWorktreeFlow.delete(
                worktreePath: inFlight.path, force: force, appState: binding,
                terminalManager: TerminalManager(socketPath: root.appendingPathComponent("control.sock").path),
                statsStore: WorktreeStatsStore(), prStatusStore: PRStatusStore(),
                teamEventDispatcher: TeamEventDispatcher(inbox: inbox, preferencesProvider: { TeamEventRoutingPreferences() },
                                                         templateProvider: { "" })
            )
        }

        guard case .failure(.gitFailedFinal(let message)) = result else {
            Issue.record("expected a final refusal, got \(result)")
            return
        }
        #expect(message == WorktreeRemovalError.operationInProgressMessage)
        #expect(ForceDeleteAlert.gitFailedFinalConfiguration(message: message).secondaryButton == nil)
        #expect(appState.worktree(forPath: inFlight.path)?.state == state)
    }
}
