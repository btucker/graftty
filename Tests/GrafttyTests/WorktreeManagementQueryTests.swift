import Foundation
import SwiftUI
import Testing
import GrafttyKit
import GrafttyProtocol
@testable import Graftty

/// Repository listing, session lookup, default-branch pulls and deletes through
/// `WorktreeManagement`, which the web REST routes and the paired-device
/// envelope share.
@MainActor
struct WorktreeManagementQueryTests {
    @MainActor
    private final class StateBox {
        var state: AppState
        init(_ state: AppState) { self.state = state }
        var binding: Binding<AppState> { Binding(get: { self.state }, set: { self.state = $0 }) }
    }

    private let origin = WorktreeOrigin(deviceID: .init(value: "mac"), deviceLabel: "Mac", relayDepth: 0)

    private func service(_ box: StateBox, root: URL, terminalManager: TerminalManager? = nil,
                         statsStore: WorktreeStatsStore? = nil) -> WorktreeManagement {
        let inbox = TeamInbox(rootDirectory: root.appendingPathComponent("inbox"))
        return WorktreeManagement(
            appState: box.binding,
            terminalManager: terminalManager ?? TerminalManager(socketPath: root.appendingPathComponent("control.sock").path),
            teamInbox: inbox,
            teamEventDispatcher: TeamEventDispatcher(inbox: inbox, preferencesProvider: { TeamEventRoutingPreferences() },
                                                     templateProvider: { "" }),
            worktreeMonitor: WorktreeMonitor(), statsStore: statsStore ?? WorktreeStatsStore(), prStatusStore: PRStatusStore(),
            remoteBranchStore: RemoteBranchStore(), worktreeCreations: CLIWorktreeCreationStore(),
            worktreeRemovals: CLIWorktreeRemovalStore(), localOrigin: origin,
            agentPromptDirectory: root.appendingPathComponent("prompts")
        )
    }

    private func scratch() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("graftty-wtm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return URL(fileURLWithPath: CanonicalPath.canonicalize(root.path), isDirectory: true)
    }

    @Test("@spec GIT-5.36: When a user creates a worktree with an agent from the Add worktree form, the application shall retain user-origin creation history rather than recording the repository as its creating agent.")
    func formAgentCreationRetainsUserHistory() async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = root.appendingPathComponent("missing-repo").path
        let box = StateBox(AppState(repos: [RepoEntry(path: repo, displayName: "repo", worktrees: [
            WorktreeEntry(path: repo, branch: "main")
        ])]))
        let management = service(box, root: root)
        await GrafttyApp.$appStatePersisterOverride.withValue(AppStatePersister(directory: root.appendingPathComponent("state"))) {
            let result = await management.beginCreation(repoPath: repo, worktreeName: "feature",
                branch: .createNew(name: "feature"), agent: .init(provider: "codex"))
            guard case .success(let status) = result else { Issue.record("Expected creation admission"); return }
            #expect(box.state.worktree(forPath: status.worktreePath)?.history?.origin?.source == .user)
            // The repository is deliberately absent. Finish the rejected Git
            // operation before removing the isolated fixture; no agent runs.
            _ = await management.waitForCreation(status)
        }
    }

    @Test("@spec GIT-5.38: When Git worktree creation fails after leaving its directory on disk, the application shall preserve the Git failure for native alerts and web responses.")
    func failedCheckoutHookRetainsGitFailure() async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await GitRunner.run(args: ["init", "--initial-branch=main"], at: root.path)
        _ = try await GitRunner.run(args: ["-c", "user.name=Test", "-c", "user.email=test@example.invalid",
            "-c", "core.hooksPath=/dev/null", "commit", "--allow-empty", "-m", "initial"], at: root.path)
        let hooks = root.appendingPathComponent("hooks")
        try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: true)
        let hook = hooks.appendingPathComponent("post-checkout")
        try Data("#!/bin/sh\necho checkout-hook-failed >&2\nexit 1\n".utf8).write(to: hook)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        _ = try await GitRunner.run(args: ["config", "core.hooksPath", hooks.path], at: root.path)
        let box = StateBox(AppState(repos: [RepoEntry(path: root.path, displayName: "repo", worktrees: [
            WorktreeEntry(path: root.path, branch: "main")
        ])]))
        let management = service(box, root: root)
        await GrafttyApp.$appStatePersisterOverride.withValue(AppStatePersister(directory: root.appendingPathComponent("state"))) {
            let result = await management.create(repoPath: root.path, worktreeName: "feature",
                branch: .createNew(name: "feature"), entryPoint: .nativeSidebar, agent: .init(provider: "codex"))
            guard case .failure(.gitFailed(let message)) = result else {
                Issue.record("Expected Git failure, got \(result)")
                return
            }
            #expect(message.contains("checkout-hook-failed"))
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(".worktrees/feature/.git").path))
        }
    }

    @Test("Web repository rows carry no branch list; paired-device and relayed rows do")
    func repositoryRowsPerTransport() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let box = StateBox(AppState(repos: [RepoEntry(path: "/repo", displayName: "Repo", worktrees: [
            WorktreeEntry(path: "/repo", branch: "main"),
            WorktreeEntry(path: "/repo/.worktrees/a", branch: "a"),
        ])]))
        let service = service(box, root: root)

        let web = service.repositories(includingBranches: false).map { WebServer.RepoInfo($0, includingBranches: false) }
        #expect(web == [WebServer.RepoInfo(path: "/repo", displayName: "Repo", defaultBranchStatus: nil, origin: origin)])

        let relayed = RemoteRepositoryInfo(id: "relay-repo", displayName: "Other", origin: origin,
            defaultBranchStatus: .init(branchName: "main", remoteRef: "origin/main", behindCount: 2),
            branches: [.init(name: "b", source: .local, lastCommitDate: Date(timeIntervalSince1970: 0),
                             mountedWorktreeID: nil, pullRequest: nil)])
        #expect(WebServer.RepoInfo(relayed, includingBranches: true) == WebServer.RepoInfo(path: "relay-repo",
            displayName: "Other", defaultBranchStatus: relayed.defaultBranchStatus, branches: relayed.branches, origin: origin))

        let paired = try #require(service.repositories(includingBranches: true).first)
        #expect(paired.id == "/repo" && paired.origin == origin && paired.defaultBranchStatus == nil)
        let unbranched = service.repositories(includingBranches: false)
        #expect(unbranched.allSatisfy { $0.branches.isEmpty })
    }

    @Test("A web attach resolves its session to the worktree its pane was recorded in")
    func sessionLookupUsesRecordedPanes() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let pane = PaneSlotID()
        let session = PaneSessionID()
        var worktree = WorktreeEntry(path: "/repo/.worktrees/a", branch: "a", state: .running)
        worktree.splitTree = SplitTree(root: .leaf(pane))
        worktree.paneSessions = [pane: session]
        let box = StateBox(AppState(repos: [RepoEntry(path: "/repo", displayName: "Repo", worktrees: [
            WorktreeEntry(path: "/repo", branch: "main"), worktree,
        ])]))
        let manager = TerminalManager(socketPath: root.appendingPathComponent("control.sock").path)
        manager.recordPaneSessions(for: worktree.splitTree, paneSessions: worktree.paneSessions, worktreePath: worktree.path)
        let service = service(box, root: root, terminalManager: manager)

        #expect(service.registeredWebSession(named: ZmxLauncher.sessionName(for: session))?.worktreePath == worktree.path)
        #expect(service.registeredWebSession(named: ZmxLauncher.sessionName(for: PaneSessionID())) == nil)
    }

    @Test("@spec WEB-4.12: If a web client attaches to a pane whose worktree has gone stale, then the application shall start its zmx attach child without the missing worktree directory as its working directory.")
    func sessionLookupPreservesRegisteredStalePanes() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let pane = PaneSlotID()
        let session = PaneSessionID()
        // GIT-3.4: a worktree deleted while running keeps its live panes.
        var worktree = WorktreeEntry(path: "/repo/.worktrees/gone", branch: "gone", state: .running)
        worktree.splitTree = SplitTree(root: .leaf(pane))
        worktree.paneSessions = [pane: session]
        worktree.markStale()
        let box = StateBox(AppState(repos: [RepoEntry(path: "/repo", displayName: "Repo", worktrees: [
            WorktreeEntry(path: "/repo", branch: "main"), worktree,
        ])]))
        let manager = TerminalManager(socketPath: root.appendingPathComponent("control.sock").path)
        manager.recordPaneSessions(for: worktree.splitTree, paneSessions: worktree.paneSessions, worktreePath: worktree.path)
        let service = service(box, root: root, terminalManager: manager)

        let registration = try #require(service.registeredWebSession(named: ZmxLauncher.sessionName(for: session)))
        #expect(registration.worktreePath == nil)
    }

    /// Relocation rewrites a running worktree's path but keeps its panes and
    /// sessions; `TerminalManager` still holds the path recorded before the
    /// move. A closed worktree never had a cwd for web attaches.
    @Test("@spec WEB-4.13: When a web client attaches to a pane, the application shall start its zmx attach child in the current directory of the running worktree that owns the pane, including after its repository is relocated, and in no worktree directory for a pane whose worktree is not running.")
    func sessionLookupFollowsTheOwningRunningWorktree() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let pane = PaneSlotID()
        let session = PaneSessionID()
        var worktree = WorktreeEntry(path: "/old/repo/.worktrees/a", branch: "a", state: .running)
        worktree.splitTree = SplitTree(root: .leaf(pane))
        worktree.paneSessions = [pane: session]
        let manager = TerminalManager(socketPath: root.appendingPathComponent("control.sock").path)
        manager.recordPaneSessions(for: worktree.splitTree, paneSessions: worktree.paneSessions, worktreePath: worktree.path)
        var moved = worktree
        moved.path = "/new/repo/.worktrees/a"
        let box = StateBox(AppState(repos: [RepoEntry(path: "/new/repo", displayName: "Repo", worktrees: [
            WorktreeEntry(path: "/new/repo", branch: "main"), moved,
        ])]))
        let service = service(box, root: root, terminalManager: manager)
        let name = ZmxLauncher.sessionName(for: session)

        #expect(service.registeredWebSession(named: name)?.worktreePath == "/new/repo/.worktrees/a")
        box.state.repos[0].worktrees[1].state = .closed
        #expect(service.registeredWebSession(named: name) == nil)
    }

    @Test("@spec WEB-7.14: When a web or paired-device client pulls a repository's default branch, the application shall fast-forward the main checkout and then refresh its divergence stats.")
    func pullRefreshesStats() async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let originRepo = root.appendingPathComponent("origin.git").path
        let clone = root.appendingPathComponent("clone").path
        func git(_ args: [String], at path: String) async throws -> String {
            try await GitRunner.run(args: ["-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                                           "-c", "core.hooksPath=/dev/null"] + args, at: path)
        }
        _ = try await git(["init", "--bare", "--initial-branch=main", originRepo], at: root.path)
        _ = try await git(["clone", originRepo, clone], at: root.path)
        _ = try await git(["commit", "--allow-empty", "-m", "first"], at: clone)
        _ = try await git(["commit", "--allow-empty", "-m", "second"], at: clone)
        _ = try await git(["push", "origin", "main"], at: clone)
        _ = try await git(["reset", "--hard", "HEAD~1"], at: clone)
        let originHead = try await git(["rev-parse", "origin/main"], at: clone).trimmingCharacters(in: .whitespacesAndNewlines)

        final class Computes: @unchecked Sendable {
            let lock = NSLock()
            var count = 0
            func next() -> Int { lock.withLock { count += 1; return count } }
            var value: Int { lock.withLock { count } }
        }
        let computes = Computes()
        let stats = WorktreeStatsStore(compute: { _, _, _, _ in
            // Behind until the pull lands; the refresh after it reports even.
            let behind = computes.next() == 1 ? 1 : 0
            return .init(defaultBranch: "main", stats: WorktreeStats(ahead: 0, behind: behind, insertions: 0, deletions: 0,
                upstreamRefs: UpstreamRefs(defaultRef: "origin/main")))
        }, fetch: { _ in })
        defer { stats.clear(worktreePath: clone) }
        let box = StateBox(AppState(repos: [RepoEntry(path: clone, displayName: "clone", worktrees: [
            WorktreeEntry(path: clone, branch: "main"),
        ])]))
        stats.refresh(worktreePath: clone, repoPath: clone, branch: "main")
        let primed = ContinuousClock.now + .seconds(10)
        while stats.stats[clone] == nil, ContinuousClock.now < primed { try await Task.sleep(for: .milliseconds(5)) }
        try #require(stats.stats[clone]?.behind == 1, "stats were not primed")

        let result = await service(box, root: root, statsStore: stats).pullDefaultBranch(repoPath: clone)

        guard case .success = result else {
            Issue.record("pull failed: \(result)")
            return
        }
        #expect(try await git(["rev-parse", "HEAD"], at: clone).trimmingCharacters(in: .whitespacesAndNewlines) == originHead)
        let refreshed = ContinuousClock.now + .seconds(10)
        while stats.stats[clone]?.behind != 0, ContinuousClock.now < refreshed { try await Task.sleep(for: .milliseconds(5)) }
        #expect(computes.value == 2)
        #expect(stats.stats[clone]?.behind == 0)
    }

    @Test("@spec REMOTE-13.70: When a paired client requests deletion of a pinned linked worktree, the host shall require the worktree to be unpinned before running Git, even for a forced deletion.",
          arguments: [false, true])
    func pairedDeleteRequiresUnpin(force: Bool) async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = AppState.linkedWorktreePath(repoPath: root.path, worktreeName: "feature")
        _ = try await GitRunner.run(args: ["init", "-b", "main"], at: root.path)
        _ = try await GitRunner.run(args: ["-c", "user.name=Test", "-c", "user.email=test@example.invalid",
            "-c", "core.hooksPath=/dev/null", "commit", "--no-gpg-sign", "--allow-empty", "-m", "Initial"], at: root.path)
        _ = try await GitRunner.run(args: ["-c", "core.hooksPath=/dev/null", "worktree", "add", "-b", "feature", path], at: root.path)
        var linked = WorktreeEntry(path: path, branch: "feature")
        linked.isPinned = true
        let box = StateBox(AppState(repos: [RepoEntry(path: root.path, displayName: "repo", worktrees: [
            WorktreeEntry(path: root.path, branch: "main"), linked
        ])]))
        let service = service(box, root: root)
        let manage = GrafttyApp.makeWorktreeManagementMutator(
            appState: box.binding, workspaceWindows: WorkspaceWindows(), terminalManager: service.terminalManager,
            services: { preconditionFailure("Local deletion should only use the worktree service") },
            worktreeManagement: service, portScanner: PortScanner(), localWorktreeOrigin: origin)
        let request = WorktreeManagementRequest.delete(worktreeID: path, force: force)
        let persister = AppStatePersister(write: { _ in })
        // The removal flow publishes .deleting immediately before it invokes Git.
        var beganRemoval = false
        persister.onMarkDirty = {
            if box.state.worktree(forPath: path)?.state == .deleting { beganRemoval = true }
        }
        try await GrafttyApp.$appStatePersisterOverride.withValue(persister) {
            #expect(await manage(request) == .error(code: "git-failed", message: "unpin the worktree before deleting it",
                forceAllowed: false, shortStatus: nil))
            #expect(!beganRemoval)
            #expect(box.state.worktree(forPath: path) == linked)
            try #require(FileManager.default.fileExists(atPath: path + "/.git"))

            try #require(SidebarHostNavigation.setPinned(false, worktreeID: linked.id, in: &box.state.repos))
            #expect(await manage(request) == .deleted(dismissed: false))
            #expect(beganRemoval)
            #expect(box.state.worktree(forPath: path) == nil)
            #expect(!FileManager.default.fileExists(atPath: path))
        }
    }

    /// Before #640 a web or paired-device delete pruned a row whose creation
    /// was still running (its directory did not exist yet, so GIT-4.13
    /// treated it as vanished), leaving the new worktree on disk untracked.
    @Test("@spec WEB-7.16: If a web or paired-device client asks to delete a worktree whose creation or removal is still in progress, then the application shall refuse it as a failure that a forced retry cannot resolve, without running Git or changing the worktree's row.",
          arguments: [WorktreeState.creating, .deleting])
    func deleteRefusesAnInFlightWorktree(state: WorktreeState) async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await GitRunner.run(args: ["init"], at: root.path)
        var inFlight = WorktreeEntry(path: root.appendingPathComponent(".worktrees/new").path, branch: "new")
        inFlight.state = state
        let box = StateBox(AppState(repos: [RepoEntry(path: root.path, displayName: "repo", worktrees: [
            WorktreeEntry(path: root.path, branch: "main"), inFlight,
        ])]))

        let result = await GrafttyApp.$appStatePersisterOverride.withValue(
            AppStatePersister(directory: root.appendingPathComponent("state"))
        ) {
            await service(box, root: root).delete(worktreePath: inFlight.path, force: false)
        }

        let message = WorktreeRemovalError.operationInProgressMessage
        #expect(result == .failure(.gitFailedFinal(message)))
        #expect(box.state.worktree(forPath: inFlight.path)?.state == state)
        // What each transport now sends for it.
        #expect(WebServer.DeleteWorktreeOutcome(result) == .gitFailedFinal(message))
        #expect(WorktreeManagementResponse(removal: result) == .error(
            code: "git-failed", message: message, forceAllowed: false, shortStatus: nil))
    }
}
