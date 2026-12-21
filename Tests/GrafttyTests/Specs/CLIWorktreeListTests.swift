import ArgumentParser
import Foundation
import SwiftUI
import Testing
@testable import Graftty
@testable import GrafttyCLI
@testable import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient

@Suite("@spec GIT-4.32: When `graftty worktree list` is invoked, the application shall return local and paired remote worktrees with explicit host availability statuses, optional bounded `--git` summaries capped at 200 changed files, and capability gating.")
struct CLIWorktreeListTests {
    @Test func cliParsingAndValidation() throws {
        let parsed = try WorktreeList.parse(["--json", "--project", "graftty", "--git"])
        #expect(parsed.json)
        #expect(parsed.project == "graftty")
        #expect(parsed.git)
        #expect(!parsed.localOnly)
        #expect(parsed.remote == nil)

        #expect(throws: (any Error).self) {
            try WorktreeList.parse(["--remote", "Studio", "--local-only"])
        }
        #expect(throws: (any Error).self) {
            try WorktreeList.parse(["--project", "graftty-mac://studio/repo", "--local-only"])
        }
        #expect(throws: (any Error).self) {
            try WorktreeList.parse(["--project", "  "])
        }
        #expect(throws: (any Error).self) {
            try WorktreeList.parse(["--remote", ""])
        }
    }

    @Test func cliProbesWorktreeListCapabilityAndFormatsJSONAndHumanOutput() throws {
        let sample = WorktreeListResult(
            hosts: [
                WorktreeListHostStatus(id: "local-mac", label: "My Mac", isLocal: true, status: .connected),
                WorktreeListHostStatus(id: "studio", label: "Studio Mac", isLocal: false, status: .asleep),
            ],
            worktrees: [
                WorktreeListItem(
                    id: "wt-1",
                    name: "fix-auth",
                    customName: nil,
                    path: "/repo/.worktrees/fix-auth",
                    projectName: "graftty",
                    projectPath: "/repo",
                    hostID: "local-mac",
                    hostLabel: "My Mac",
                    isLocal: true,
                    branch: "fix-auth",
                    isMain: false,
                    isPinned: false,
                    state: .running,
                    createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                    staleSince: nil,
                    brief: WorktreeBriefSummary(
                        title: "Auth",
                        context: nil,
                        completed: "Tests green",
                        next: "Open PR",
                        decisions: ["Use JWT"],
                        updatedAt: Date(timeIntervalSince1970: 1_700_000_100)
                    ),
                    attention: WorktreeAttentionSummary(),
                    blocker: nil,
                    isArchived: false,
                    pr: WorktreePRSummary(
                        number: 42,
                        state: .open,
                        checks: .success,
                        mergeable: .mergeable,
                        headSHA: "abc123",
                        url: URL(string: "https://github.com/org/repo/pull/42")!
                    ),
                    agents: [],
                    git: WorktreeGitStatus(
                        isDirty: true,
                        stagedCount: 1,
                        unstagedCount: 1,
                        untrackedCount: 0,
                        aheadOfDefault: 2,
                        behindDefault: 0,
                        changedFiles: ["a.swift", "b.swift"],
                        changedFilesTruncated: false
                    )
                ),
            ]
        )

        var requests: [NotificationMessage] = []
        var jsonLines: [String] = []
        let jsonCmd = try WorktreeList.parse(["--json", "--git", "--project", "graftty"])
        try jsonCmd.execute(
            resolveCurrentWorktree: { nil },
            send: { req in
                requests.append(req)
                if req == .capabilities { return .capabilities(["worktree_list"]) }
                return .worktreeList(sample)
            },
            writeLine: { jsonLines.append($0) }
        )
        #expect(requests == [
            .capabilities,
            .listWorktrees(project: "graftty", remote: nil, localOnly: false, includeGit: true),
        ])
        let jsonOutput = jsonLines.joined(separator: "\n")
        let decoder = JSONDecoder.iso8601()
        let decoded = try decoder.decode(WorktreeListResult.self, from: Data(jsonOutput.utf8))
        #expect(decoded == sample)

        var humanLines: [String] = []
        let humanCmd = try WorktreeList.parse([])
        try humanCmd.execute(
            resolveCurrentWorktree: { "/repo" },
            send: { req in
                if req == .capabilities { return .capabilities(["worktree_list"]) }
                return .worktreeList(sample)
            },
            writeLine: { humanLines.append($0) }
        )
        #expect(humanLines.contains { $0.contains("My Mac (local)") })
        #expect(humanLines.contains { $0.contains("fix-auth") && $0.contains("#42:open/success") && $0.contains("dirty:2") })
        #expect(humanLines.contains { $0.contains("Studio Mac (asleep)") })
    }

    @MainActor
    @Test func macRouterAggregatesLocalAndPairedRemoteHostsWithExplicitAvailabilityAndLocalOnlyFilter() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("worktree-list-router-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let connectedMac = RemoteMac(
            id: RemoteDeviceID(value: "studio-id"),
            label: "Studio Mac",
            fingerprint: try RemoteIdentityFingerprint(rawBytes: Data(repeating: 1, count: 32))
        )
        let unsupportedMac = RemoteMac(
            id: RemoteDeviceID(value: "old-id"),
            label: "Old Mac",
            fingerprint: try RemoteIdentityFingerprint(rawBytes: Data(repeating: 4, count: 32))
        )
        let sleepingMac = RemoteMac(
            id: RemoteDeviceID(value: "mini-id"),
            label: "Mac Mini",
            fingerprint: try RemoteIdentityFingerprint(rawBytes: Data(repeating: 2, count: 32))
        )
        let offlineMac = RemoteMac(
            id: RemoteDeviceID(value: "air-id"),
            label: "MacBook Air",
            fingerprint: try RemoteIdentityFingerprint(rawBytes: Data(repeating: 3, count: 32))
        )

        let store = RemoteMacStore(storeURL: dir.appendingPathComponent("remotes.json"))
        try store.add(connectedMac)
        try store.add(unsupportedMac)
        try store.add(sleepingMac)
        try store.add(offlineMac)

        let cache = HostSnapshotCache(directory: dir.appendingPathComponent("cache"))
        let sleepingRow = WorktreePanes(
            path: "/mini/repo", displayName: "main", repoDisplayName: "graftty",
            displayBranch: "main", state: .running, isMainCheckout: true,
            prBadge: nil, stats: nil, attentionText: nil, layout: nil
        )
        try cache.save(
            hostID: sleepingMac.id,
            projects: [SidebarProject(id: "mini-p", repositoryID: "/mini/repo", name: "graftty")],
            rows: [sleepingRow]
        )

        let connectedRow = WorktreePanes(
            path: "/studio/repo/.worktrees/remote-feat",
            displayName: "remote-feat",
            repoDisplayName: "graftty",
            repositoryID: "/studio/repo",
            displayBranch: "remote-feat",
            state: .running,
            isMainCheckout: false,
            prBadge: PRBadge(number: 99, state: .open, checks: .pending, mergeable: .mergeable,
                             url: URL(string: "https://github.com/org/graftty/pull/99")!),
            stats: nil,
            attentionText: nil,
            layout: nil,
            origin: WorktreeOrigin(deviceID: connectedMac.id, deviceLabel: connectedMac.label, relayDepth: 0),
            sidebar: SidebarWorktreeMetadata(
                id: "studio:wt-1",
                projectID: "/studio/repo",
                brief: WorktreeBrief(recap: AttentionRecap(title: "Remote work", completed: "Building", next: "Test"), at: Date(timeIntervalSinceReferenceDate: 50))
            )
        )
        let relayedRow = WorktreePanes(
            path: "/relayed/repo",
            displayName: "relayed",
            repoDisplayName: "graftty",
            repositoryID: "/relayed/repo",
            displayBranch: "relayed",
            state: .running,
            isMainCheckout: true,
            prBadge: nil,
            stats: nil,
            attentionText: nil,
            layout: nil,
            origin: WorktreeOrigin(deviceID: RemoteDeviceID(value: "downstream"), deviceLabel: "Downstream", relayDepth: 1)
        )
        let remoteOnlyRow = WorktreePanes(
            path: "/studio/remote-only",
            displayName: "remote-only-main",
            repoDisplayName: "remote-only-app",
            repositoryID: "/studio/remote-only",
            displayBranch: "main",
            state: .running,
            isMainCheckout: true,
            prBadge: nil,
            stats: nil,
            attentionText: nil,
            layout: nil,
            origin: WorktreeOrigin(deviceID: connectedMac.id, deviceLabel: connectedMac.label, relayDepth: 0)
        )
        let remoteRepoInfo = RemoteRepositoryInfo(
            id: "/studio/repo",
            displayName: "graftty",
            origin: WorktreeOrigin(deviceID: connectedMac.id, deviceLabel: connectedMac.label, relayDepth: 0),
            defaultBranchStatus: nil,
            branches: [],
            originKey: "github.com/org/graftty"
        )
        let remoteOnlyRepoInfo = RemoteRepositoryInfo(
            id: "/studio/remote-only",
            displayName: "remote-only-app",
            origin: WorktreeOrigin(deviceID: connectedMac.id, deviceLabel: connectedMac.label, relayDepth: 0),
            defaultBranchStatus: nil,
            branches: [],
            originKey: "github.com/org/remote-only-app"
        )
        let driver = StaticPanesDriver(rows: [connectedRow, remoteOnlyRow, relayedRow], repos: [remoteRepoInfo, remoteOnlyRepoInfo])
        let paneStore = WorktreePanesStore(driver: driver)
        let registry = RemoteMacConnectionRegistry(factory: { mac, identity in
            guard mac.id == connectedMac.id || mac.id == unsupportedMac.id else { throw URLError(.cannotConnectToHost) }
            return RemoteMacConnectionRegistry.Entry(
                id: UUID(),
                identity: identity,
                remoteMac: mac,
                createdAt: Date(),
                connection: MultiHostFakeLink(driver: driver),
                paneEnvironment: .init(worktreePanesStore: paneStore, paneControlClient: nil)
            )
        })
        let remoteModel = RemoteMacsModel(
            store: store,
            connectionRegistry: registry,
            hostSnapshotCache: cache,
            wakeableHostIDs: { [sleepingMac.id] }
        )
        await remoteModel.loadSavedRemotes()
        _ = try await remoteModel.connect(to: connectedMac)
        _ = try await remoteModel.connect(to: unsupportedMac)
        let connectedIdentity = RemoteMacIdentity(connectedMac)
        registry.onPaneSnapshot(connectedIdentity, [connectedRow, remoteOnlyRow, relayedRow])
        registry.onPaneFeedFailure(RemoteMacIdentity(unsupportedMac), "unsupported protocol version")
        _ = try await remoteModel.refreshRepositories(on: connectedMac)

        var localRepo = RepoEntry(
            path: "/local/repo",
            displayName: "graftty",
            worktrees: [WorktreeEntry(path: "/local/repo", branch: "main", state: .running)]
        )
        localRepo.originKey = "github.com/org/graftty"
        var state = AppState(repos: [localRepo])
        let binding = Binding(get: { state }, set: { state = $0 })
        let teamInbox = TeamInbox(rootDirectory: dir.appendingPathComponent("inbox"))
        let router = SocketRequestRouter(
            appState: binding,
            terminalManager: TerminalManager(socketPath: dir.appendingPathComponent("s.sock").path),
            teamInbox: teamInbox,
            teamEventDispatcher: TeamEventDispatcher(inbox: teamInbox, preferencesProvider: { TeamEventRoutingPreferences() }, templateProvider: { "" }),
            worktreeMonitor: WorktreeMonitor(),
            statsStore: WorktreeStatsStore(),
            prStatusStore: PRStatusStore(remoteBranchStore: RemoteBranchStore()),
            worktreeCreations: CLIWorktreeCreationStore(),
            worktreeRemovals: CLIWorktreeRemovalStore(),
            remoteBranchStore: RemoteBranchStore(),
            agentRegistry: ClaudeSessionRegistry(),
            remoteMacsModel: remoteModel,
            remoteTeamRouter: RemoteTeamRouter()
        )

        guard case .worktreeList(let full)? = await router.handleRequest(
            .listWorktrees(project: "/local/repo", remote: nil, localOnly: false, includeGit: false)
        ) else {
            Issue.record("expected worktreeList response")
            return
        }
        let statusByID = Dictionary(uniqueKeysWithValues: full.hosts.map { ($0.id, $0.status) })
        #expect(full.hosts.first?.isLocal == true)
        #expect(statusByID[connectedMac.id.value] == .connected)
        #expect(statusByID[unsupportedMac.id.value] == .unsupported)
        #expect(statusByID[sleepingMac.id.value] == .asleep)
        #expect(statusByID[offlineMac.id.value] == .unreachable)
        // Includes local worktree + direct remote row, excludes relayDepth >= 1 row and unrelated remote-only project.
        #expect(full.worktrees.map(\.name) == ["main", "remote-feat"])
        #expect(full.worktrees[1].path == "graftty-mac://studio-id/studio/repo/.worktrees/remote-feat")
        #expect(full.worktrees[1].pr?.number == 99)

        // Unfiltered query (project == nil) includes remote-only projects too.
        guard case .worktreeList(let unfiltered)? = await router.handleRequest(
            .listWorktrees(project: nil, remote: nil, localOnly: false, includeGit: false)
        ) else {
            Issue.record("expected unfiltered worktreeList response")
            return
        }
        #expect(unfiltered.worktrees.map(\.name) == ["main", "remote-feat", "remote-only-main"])

        // --local-only excludes all remote hosts and worktrees.
        guard case .worktreeList(let localOnly)? = await router.handleRequest(
            .listWorktrees(project: "/local/repo", remote: nil, localOnly: true, includeGit: false)
        ) else {
            Issue.record("expected local-only worktreeList response")
            return
        }
        #expect(localOnly.hosts.count == 1)
        #expect(localOnly.hosts[0].isLocal)
        #expect(localOnly.worktrees.map(\.name) == ["main"])

        // --remote targeting sleeping host reports explicit asleep status without failing.
        guard case .worktreeList(let sleepingOnly)? = await router.handleRequest(
            .listWorktrees(project: nil, remote: "Mac Mini", localOnly: false, includeGit: false)
        ) else {
            Issue.record("expected sleeping remote worktreeList response")
            return
        }
        #expect(sleepingOnly.hosts == [WorktreeListHostStatus(id: "mini-id", label: "Mac Mini", isLocal: false, status: .asleep)])
        #expect(sleepingOnly.worktrees.isEmpty)

        // When --git is requested, remote hosts explicitly mark gitStatusOmittedReason while local stays nil.
        guard case .worktreeList(let withGit)? = await router.handleRequest(
            .listWorktrees(project: "/local/repo", remote: nil, localOnly: false, includeGit: true)
        ) else {
            Issue.record("expected worktreeList with --git")
            return
        }
        let localHostStatus = try #require(withGit.hosts.first { $0.isLocal })
        #expect(localHostStatus.gitStatusOmittedReason == nil)
        let remoteHostStatuses = withGit.hosts.filter { !$0.isLocal }
        #expect(!remoteHostStatuses.isEmpty)
        for host in remoteHostStatuses {
            #expect(host.gitStatusOmittedReason != nil)
        }
        let humanWithGit = WorktreeList.formatHuman(withGit)
        #expect(humanWithGit.contains { $0.contains("(git:") })
    }

    @MainActor
    @Test func connectedRemoteBeforeSnapshotReportsAwaitingSnapshotAndUsesExactRosterAgentIDs() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("worktree-list-partial-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let waitingMac = RemoteMac(
            id: RemoteDeviceID(value: "waiting-id"),
            label: "Waiting Mac",
            fingerprint: try RemoteIdentityFingerprint(rawBytes: Data(repeating: 5, count: 32))
        )
        let readyMac = RemoteMac(
            id: RemoteDeviceID(value: "ready-id"),
            label: "Ready Mac",
            fingerprint: try RemoteIdentityFingerprint(rawBytes: Data(repeating: 6, count: 32))
        )
        let store = RemoteMacStore(storeURL: dir.appendingPathComponent("remotes.json"))
        try store.add(waitingMac)
        try store.add(readyMac)

        var firstCodex = AgentSessionInfo(
            id: "managed-1", name: "Codex A", provider: "codex", status: "running", sessionName: "pane-a"
        )
        firstCodex.nativeAgentID = "codex-111111111111"
        // Second agent simulates an older remote host snapshot omitting nativeAgentID, resolved via RemoteTeamRoster.
        let secondCodex = AgentSessionInfo(
            id: "managed-2", name: "Codex B", provider: "codex", status: "running", sessionName: "pane-b"
        )
        let readyRow = WorktreePanes(
            path: "/ready/repo/.worktrees/dual",
            displayName: "dual",
            repoDisplayName: "graftty",
            repositoryID: "/ready/repo",
            displayBranch: "dual",
            state: .running,
            isMainCheckout: false,
            prBadge: nil,
            stats: nil,
            attentionText: nil,
            layout: nil,
            origin: WorktreeOrigin(deviceID: readyMac.id, deviceLabel: readyMac.label, relayDepth: 0),
            agents: [firstCodex, secondCodex]
        )

        let waitingDriver = DelayedPanesDriver()
        let readyDriver = StaticPanesDriver(rows: [readyRow], repos: [])
        let registry = RemoteMacConnectionRegistry(factory: { mac, identity in
            let driver: any PanesStateSubscriptionDriver & WorktreeManagementChannelDriver =
                mac.id == waitingMac.id ? waitingDriver : readyDriver
            return RemoteMacConnectionRegistry.Entry(
                id: UUID(),
                identity: identity,
                remoteMac: mac,
                createdAt: Date(),
                connection: FlexibleFakeLink(driver: driver),
                paneEnvironment: .init(worktreePanesStore: WorktreePanesStore(driver: driver), paneControlClient: nil)
            )
        })
        let remoteModel = RemoteMacsModel(
            store: store,
            connectionRegistry: registry,
            hostSnapshotCache: HostSnapshotCache(directory: dir.appendingPathComponent("cache"))
        )
        await remoteModel.loadSavedRemotes()
        _ = try await remoteModel.connect(to: waitingMac)
        _ = try await remoteModel.connect(to: readyMac)
        // Deliver snapshot ONLY for readyMac; waitingMac is connected but has no snapshot yet.
        registry.onPaneSnapshot(RemoteMacIdentity(readyMac), [readyRow])

        let remoteTeamRouter = RemoteTeamRouter()
        let rosterReply = RemoteTeamResponse.members([
            TeamListMember(
                name: "dual",
                branch: "dual",
                worktreePath: "/ready/repo/.worktrees/dual",
                isMainWorktree: false,
                isRunning: true,
                agents: [
                    TeamListAgent(
                        id: "codex-111111111111",
                        address: "/ready/repo/.worktrees/dual#codex-111111111111",
                        runtime: .codex,
                        displayName: "Codex A",
                        isReachable: true,
                        paneSessionName: "pane-a"
                    ),
                    TeamListAgent(
                        id: "codex-222222222222",
                        address: "/ready/repo/.worktrees/dual#codex-222222222222",
                        runtime: .codex,
                        displayName: "Codex B",
                        isReachable: true,
                        paneSessionName: "pane-b"
                    ),
                ]
            ),
        ])
        let encodedRoster = try JSONEncoder().encode(rosterReply)
        remoteTeamRouter.register(
            deviceID: readyMac.id,
            connectionID: UUID(),
            label: readyMac.label,
            send: { _ in encodedRoster }
        )

        var state = AppState(repos: [])
        let binding = Binding(get: { state }, set: { state = $0 })
        let teamInbox = TeamInbox(rootDirectory: dir.appendingPathComponent("inbox"))
        let router = SocketRequestRouter(
            appState: binding,
            terminalManager: TerminalManager(socketPath: dir.appendingPathComponent("s.sock").path),
            teamInbox: teamInbox,
            teamEventDispatcher: TeamEventDispatcher(inbox: teamInbox, preferencesProvider: { TeamEventRoutingPreferences() }, templateProvider: { "" }),
            worktreeMonitor: WorktreeMonitor(),
            statsStore: WorktreeStatsStore(),
            prStatusStore: PRStatusStore(remoteBranchStore: RemoteBranchStore()),
            worktreeCreations: CLIWorktreeCreationStore(),
            worktreeRemovals: CLIWorktreeRemovalStore(),
            remoteBranchStore: RemoteBranchStore(),
            agentRegistry: ClaudeSessionRegistry(),
            remoteMacsModel: remoteModel,
            remoteTeamRouter: remoteTeamRouter
        )

        guard case .worktreeList(let result)? = await router.handleRequest(
            .listWorktrees(project: nil, remote: nil, localOnly: false, includeGit: false)
        ) else {
            Issue.record("expected worktreeList response")
            return
        }
        let statusByID = Dictionary(uniqueKeysWithValues: result.hosts.map { ($0.id, $0.status) })
        #expect(statusByID[waitingMac.id.value] == .awaitingSnapshot, "must not report connected before snapshot arrives")
        #expect(statusByID[readyMac.id.value] == .connected)

        let dual = try #require(result.worktrees.first { $0.name == "dual" })
        #expect(dual.agents.count == 2)
        #expect(dual.agents.map(\.nativeAgentID) == ["codex-111111111111", "codex-222222222222"])
        #expect(dual.agents.map(\.address) == [
            "graftty-mac://ready-id/ready/repo/.worktrees/dual#codex-111111111111",
            "graftty-mac://ready-id/ready/repo/.worktrees/dual#codex-222222222222",
        ])
    }

    @Test func gitCaptureIsImmuneToStatusBranchAndShowUntrackedFilesConfigAndResolvesQualifiedDefaultRef() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("worktree-list-git-helpers-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let localRepo = root.appendingPathComponent("local-only", isDirectory: true)
        try FileManager.default.createDirectory(at: localRepo, withIntermediateDirectories: true)
        _ = try await GitRunner.run(args: ["init", "-b", "main"], at: localRepo.path)
        _ = try await GitRunner.run(args: ["config", "user.email", "test@example.com"], at: localRepo.path)
        _ = try await GitRunner.run(args: ["config", "user.name", "Test"], at: localRepo.path)
        _ = try await GitRunner.run(args: ["config", "status.branch", "true"], at: localRepo.path)
        _ = try await GitRunner.run(args: ["config", "status.showUntrackedFiles", "no"], at: localRepo.path)
        try "init\n".write(to: localRepo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        _ = try await GitRunner.run(args: ["add", "README.md"], at: localRepo.path)
        _ = try await GitRunner.run(args: ["commit", "-m", "init"], at: localRepo.path)
        try "untracked\n".write(to: localRepo.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)

        let localQualified = try #require(await GitOriginDefaultBranch.resolveQualifiedRef(
            repoPath: localRepo.path,
            defaultBranchHint: "main"
        ))
        #expect(localQualified.fullRef == "refs/heads/main")
        #expect(localQualified.displayName == "main")
        #expect(!localQualified.isRemoteTracking)

        let status = try #require(await WorktreeGitStatus.capture(
            at: localRepo.path,
            defaultRef: localQualified.fullRef
        ))
        #expect(status.isDirty)
        #expect(status.untrackedCount == 1)
        #expect(status.changedFiles == ["new.txt"])
        #expect(status.aheadOfDefault == 0)
        #expect(status.behindDefault == 0)

        // Clone with an origin remote: qualified ref prefers `refs/remotes/origin/main`.
        let bareOrigin = root.appendingPathComponent("origin.git", isDirectory: true)
        _ = try await GitRunner.run(args: ["clone", "--bare", localRepo.path, bareOrigin.path], at: root.path)
        let clonedRepo = root.appendingPathComponent("cloned", isDirectory: true)
        _ = try await GitRunner.run(args: ["clone", bareOrigin.path, clonedRepo.path], at: root.path)
        let originQualified = try #require(await GitOriginDefaultBranch.resolveQualifiedRef(
            repoPath: clonedRepo.path,
            defaultBranchHint: "main"
        ))
        #expect(originQualified.fullRef == "refs/remotes/origin/main")
        #expect(originQualified.displayName == "origin/main")
        #expect(originQualified.isRemoteTracking)
    }

    @Test func gitCaptureCapsChangedFilesAt200InARealRepository() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("worktree-list-git-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        _ = try await GitRunner.run(args: ["init", "-b", "main"], at: dir.path)
        _ = try await GitRunner.run(args: ["config", "user.email", "test@example.com"], at: dir.path)
        _ = try await GitRunner.run(args: ["config", "user.name", "Test"], at: dir.path)
        try "init\n".write(to: dir.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        _ = try await GitRunner.run(args: ["add", "README.md"], at: dir.path)
        _ = try await GitRunner.run(args: ["commit", "-m", "init"], at: dir.path)

        for i in 0..<205 {
            try "x".write(to: dir.appendingPathComponent("file-\(String(format: "%03d", i)).txt"), atomically: true, encoding: .utf8)
        }
        let status = try #require(await WorktreeGitStatus.capture(at: dir.path, defaultRef: "main"))
        #expect(status.isDirty)
        #expect(status.untrackedCount == 205)
        #expect(status.changedFiles.count == WorktreeGitStatus.maxChangedFiles)
        #expect(status.changedFilesTruncated)
    }
}

private final class StaticPanesDriver: PanesStateSubscriptionDriver, WorktreeManagementChannelDriver, @unchecked Sendable {
    let rows: [WorktreePanes]
    let repos: [RemoteRepositoryInfo]
    private let lock = NSLock()
    private var snapshotCallback: PanesStateChannelClient.OnSnapshot = { _ in }
    var managementHandler: (@Sendable (WorktreeManagementRequest) async -> WorktreeManagementResponse)?

    init(rows: [WorktreePanes], repos: [RemoteRepositoryInfo]) {
        self.rows = rows
        self.repos = repos
    }

    func setCallbacks(
        onSnapshot: @escaping PanesStateChannelClient.OnSnapshot,
        onClosed _: @escaping PanesStateChannelClient.OnClosed
    ) {
        lock.withLock { snapshotCallback = onSnapshot }
    }

    func open() async throws {
        let cb = lock.withLock { snapshotCallback }
        await cb(rows)
    }

    func close() {}

    func send(_ request: WorktreeManagementRequest) async throws -> WorktreeManagementResponse {
        if case .listRepositories = request { return .repositories(repos) }
        if let managementHandler { return await managementHandler(request) }
        return .ok
    }
}

private final class DelayedPanesDriver: PanesStateSubscriptionDriver, WorktreeManagementChannelDriver, @unchecked Sendable {
    func setCallbacks(
        onSnapshot _: @escaping PanesStateChannelClient.OnSnapshot,
        onClosed _: @escaping PanesStateChannelClient.OnClosed
    ) {}
    func open() async throws {}
    func close() {}
    func send(_ request: WorktreeManagementRequest) async throws -> WorktreeManagementResponse { .ok }
}

private struct FlexibleFakeLink: RemoteHostLinkFake {
    let driver: any PanesStateSubscriptionDriver & WorktreeManagementChannelDriver

    var state: RemoteHostConnectionState { .connected }
    func setOnStateChange(_ handler: (@Sendable (RemoteHostConnectionState) -> Void)?) {}
    func makePanesStateDriver(originAware _: Bool) -> any PanesStateSubscriptionDriver { driver }
    func makePaneControlDriver() async throws -> any PaneControlChannelDriver { DummyPaneControlDriver() }
    func makeWorktreeManagementDriver() async throws -> any WorktreeManagementChannelDriver { driver }
    func openTerminalClient(sessionName: String, preferPaged: Bool) -> any WebSocketClient & Sendable { DummyWebSocketClient() }
    func close() async {}
}

private struct MultiHostFakeLink: RemoteHostLinkFake {
    let driver: StaticPanesDriver

    var state: RemoteHostConnectionState { .connected }
    func setOnStateChange(_ handler: (@Sendable (RemoteHostConnectionState) -> Void)?) {}
    func makePanesStateDriver(originAware _: Bool) -> any PanesStateSubscriptionDriver { driver }
    func makePaneControlDriver() async throws -> any PaneControlChannelDriver { DummyPaneControlDriver() }
    func makeWorktreeManagementDriver() async throws -> any WorktreeManagementChannelDriver { driver }
    func openTerminalClient(sessionName: String, preferPaged: Bool) -> any WebSocketClient & Sendable { DummyWebSocketClient() }
    func close() async {}
}

private struct DummyPaneControlDriver: PaneControlChannelDriver {
    func open() async throws {}
    func close() {}
    func send(_ request: PaneControlRequest) async throws -> PaneControlResponse { .ok }
}

private final class DummyWebSocketClient: WebSocketClient, @unchecked Sendable {
    func send(_ frame: WebSocketFrame) async throws {}
    func receive() async throws -> WebSocketFrame { .binary(Data()) }
    func close() {}
}
