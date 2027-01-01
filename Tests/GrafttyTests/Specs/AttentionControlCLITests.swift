import ArgumentParser
import Foundation
import SwiftUI
import Testing
@testable import Graftty
@testable import GrafttyCLI
@testable import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient

@Suite("@spec ATTN-1.32: When `graftty attention list`, `answer`, or `dismiss` is invoked, the application shall require capability support, validate exact occurrence IDs and live options, authorize answers semantically without double-prompting `sendPane`, dismiss without changing worktree selection, and route local and paired remote targets cleanly.")
struct AttentionControlCLITests {
    @Test func cliParsingAndValidation() throws {
        // `attention answer` requires --occurrence and exactly one of --option / --text / --stdin.
        #expect(throws: (any Error).self) {
            try AttentionAnswer.parse(["fix-auth", "--text", "Ship"])
        }
        #expect(throws: (any Error).self) {
            try AttentionAnswer.parse(["fix-auth", "--occurrence", "abc"])
        }
        #expect(throws: (any Error).self) {
            try AttentionAnswer.parse(["fix-auth", "--occurrence", "abc", "--option", "Ship", "--text", "Ship"])
        }
        #expect(throws: (any Error).self) {
            try AttentionAnswer.parse(["fix-auth", "--occurrence", "abc", "--text", "   "])
        }
        let validAnswer = try AttentionAnswer.parse(["fix-auth", "--occurrence", "abc123", "--option", "Ship"])
        #expect(validAnswer.target == "fix-auth")
        #expect(validAnswer.occurrence == "abc123")
        #expect(validAnswer.option == "Ship")

        // `attention dismiss` requires exactly one of --occurrence or --all-notices.
        #expect(throws: (any Error).self) {
            try AttentionDismiss.parse(["fix-auth"])
        }
        #expect(throws: (any Error).self) {
            try AttentionDismiss.parse(["fix-auth", "--occurrence", "abc", "--all-notices"])
        }
        #expect(throws: (any Error).self) {
            try AttentionDismiss.parse(["fix-auth", "--all-notices", "--pane", "pane-1"])
        }
        let validDismiss = try AttentionDismiss.parse(["fix-auth", "--all-notices"])
        #expect(validDismiss.allNotices)

        // `attention list` rejects --remote or remote graftty-mac:// URI with --local-only.
        #expect(throws: (any Error).self) {
            try AttentionList.parse(["--remote", "Studio", "--local-only"])
        }
        #expect(throws: (any Error).self) {
            try AttentionList.parse(["--worktree", "graftty-mac://studio/repo", "--local-only"])
        }
    }

    @Test func cliCommandsProbeAttentionControlAndForwardRequests() throws {
        let occ = SidebarAttentionOccurrence(
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            text: "Codex stopped",
            source: .agentStop
        )
        let token = AttentionOccurrenceToken.id(for: occ)
        let listItem = AttentionListItem(
            kind: .ask,
            worktreePath: "/repo/.worktrees/fix-auth",
            worktreeName: "fix-auth",
            projectName: "graftty",
            hostID: "local",
            hostLabel: "My Mac",
            isLocal: true,
            occurrenceID: token,
            occurrence: occ,
            paneID: "pane-1",
            agentName: "Codex",
            agentID: "codex-1",
            text: "Ship now?",
            options: [.init(label: "Ship"), .init(label: "Hold")],
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        var listRequests: [NotificationMessage] = []
        var listOutput: [String] = []
        let listCmd = try AttentionList.parse(["--json", "--local-only"])
        try listCmd.execute(
            resolveCurrentWorktree: { "/repo" },
            send: { msg in
                listRequests.append(msg)
                if msg == .capabilities { return .capabilities(["attention_control"]) }
                return .attentionList([listItem])
            },
            writeLine: { listOutput.append($0) }
        )
        #expect(listRequests == [
            .capabilities,
            .listAttention(worktree: nil, project: "/repo", remote: nil, localOnly: true),
        ])
        let decoded = try JSONDecoder.iso8601().decode([AttentionListItem].self, from: Data(listOutput.joined(separator: "\n").utf8))
        #expect(decoded == [listItem])

        var answerRequests: [NotificationMessage] = []
        let answerCmd = try AttentionAnswer.parse(["fix-auth", "--occurrence", token, "--stdin"])
        try answerCmd.execute(
            readStdin: { "Proceed with Option A" },
            resolveCurrentWorktree: { "/repo" },
            resolveCallerAgentID: { _ in "codex-main" },
            send: { msg in
                answerRequests.append(msg)
                if msg == .capabilities { return .capabilities(["attention_control"]) }
                return .ok
            },
            writeLine: { _ in }
        )
        #expect(answerRequests == [
            .capabilities,
            .answerAttention(
                target: "fix-auth",
                remote: nil,
                paneID: nil,
                occurrence: token,
                text: "Proceed with Option A",
                option: nil,
                callerWorktree: "/repo",
                callerAgentID: "codex-main"
            ),
        ])

        var dismissRequests: [NotificationMessage] = []
        let dismissCmd = try AttentionDismiss.parse(["fix-auth", "--occurrence", token])
        try dismissCmd.execute(
            resolveCurrentWorktree: { "/repo" },
            send: { msg in
                dismissRequests.append(msg)
                if msg == .capabilities { return .capabilities(["attention_control"]) }
                return .ok
            },
            writeLine: { _ in }
        )
        #expect(dismissRequests == [
            .capabilities,
            .dismissAttention(target: "fix-auth", remote: nil, paneID: nil, occurrence: token, allNotices: false),
        ])

        // `attention list --worktree .` outside a tracked worktree fails instead of listing everything.
        let dotListCmd = try AttentionList.parse(["--worktree", "."])
        #expect(throws: ExitCode(1)) {
            try dotListCmd.execute(
                resolveCurrentWorktree: { nil },
                send: { msg in
                    if msg == .capabilities { return .capabilities(["attention_control"]) }
                    Issue.record("unexpected request when --worktree . cannot resolve")
                    return .attentionList([])
                },
                writeLine: { _ in }
            )
        }

        // `attention list --project .` canonicalizes relative paths.
        let tempProject = FileManager.default.temporaryDirectory
            .appendingPathComponent("attn-list-proj-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempProject, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempProject) }
        var relProjectRequests: [NotificationMessage] = []
        let relProjectCmd = try AttentionList.parse(["--project", "."])
        try relProjectCmd.execute(
            workingDirectory: tempProject.path,
            resolveCurrentWorktree: { nil },
            send: { msg in
                relProjectRequests.append(msg)
                if msg == .capabilities { return .capabilities(["attention_control"]) }
                return .attentionList([])
            },
            writeLine: { _ in }
        )
        let canonicalTemp = CanonicalPath.canonicalizeExisting(tempProject.path)
        #expect(relProjectRequests == [
            .capabilities,
            .listAttention(worktree: nil, project: canonicalTemp, remote: nil, localOnly: false),
        ])
    }

    @MainActor
    @Test func macRouterAuthorizesAnswerSemanticallyOnceWithoutDoublePromptingSendPane() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("attn-auth-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let slot = PaneSlotID()
        let session = PaneSessionID()
        let sessionName = ZmxLauncher.sessionName(for: session)
        var recap = AttentionRecap(title: "Fix", completed: "Ready", next: "Decide", need: "Ship?")
        recap.options = [.init(label: "Ship"), .init(label: "Wait")]
        let stop = SidebarAgentStop(
            agentName: "Codex",
            stoppedAt: Date(timeIntervalSinceReferenceDate: 200),
            recap: recap,
            paneSlotID: slot.id.uuidString,
            providerSessionKey: "codex-1"
        )
        let token = AttentionOccurrenceToken.id(for: stop.occurrence)

        var targetWorktree = WorktreeEntry(path: "/repo/.worktrees/fix", branch: "fix", state: .running)
        targetWorktree.splitTree = SplitTree(root: .leaf(slot))
        targetWorktree.paneSessions = [slot: session]
        targetWorktree.unseenAgentStop = stop
        let mainWorktree = WorktreeEntry(path: "/repo", branch: "main", state: .running)

        var state = AppState(
            repos: [RepoEntry(path: "/repo", displayName: "repo", worktrees: [mainWorktree, targetWorktree])],
            selectedWorktreePath: "/repo"
        )
        let binding = Binding(get: { state }, set: { state = $0 })

        let sentLog = dir.appendingPathComponent("sent.txt")
        let fakeZmx = dir.appendingPathComponent("fake-zmx")
        try """
        #!/bin/sh
        printf '%s\\n' "$@" >> "\(sentLog.path)"
        """.write(to: fakeZmx, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeZmx.path)

        let terminalManager = TerminalManager(socketPath: dir.appendingPathComponent("s.sock").path)
        terminalManager.zmxLauncher = ZmxLauncher(executable: fakeZmx, zmxDir: dir.appendingPathComponent("zmx"))
        let teamInbox = TeamInbox(rootDirectory: dir.appendingPathComponent("inbox"))
        let remoteModel = RemoteMacsModel(
            store: RemoteMacStore(storeURL: dir.appendingPathComponent("remotes.json")),
            socketApprovals: .init(defaults: nil)
        )
        let router = SocketRequestRouter(
            appState: binding,
            terminalManager: terminalManager,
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

        // Read-only queries never prompt.
        var promptReasons: [String] = []
        router.confirmSocketAction = { prompt in
            promptReasons.append(prompt.reason.brief)
            return .deny
        }
        await SocketServer.$requestPeer.withValue(.init(pid: nil, startTime: nil)) {
            guard case .worktreeList = await router.handleRequest(.listWorktrees(project: nil, remote: nil, localOnly: true, includeGit: false)),
                  case .worktreeContext = await router.handleRequest(.showWorktreeContext(target: "/repo/.worktrees/fix", remote: nil)),
                  case .attentionList = await router.handleRequest(.listAttention(worktree: nil, project: nil, remote: nil, localOnly: true)) else {
                Issue.record("expected read-only queries to succeed without approval")
                return
            }
            #expect(promptReasons.isEmpty)

            // Denying semantic approval blocks answering without touching zmx.
            let denied = await router.handleRequest(.answerAttention(
                target: "/repo/.worktrees/fix", remote: nil, paneID: nil, occurrence: token,
                text: "Ship", option: "Ship", callerWorktree: "/repo", callerAgentID: "codex-main"
            ))
            #expect(denied == .error(SocketApprovalPrompt.worktreeRefusal))
            #expect(promptReasons.count == 1)
            #expect(promptReasons[0].contains("Answer Attention ask"))
            #expect(!FileManager.default.fileExists(atPath: sentLog.path))
        }

        // Allowing semantic approval executes inner sendPane WITHOUT prompting a second time!
        promptReasons.removeAll()
        router.confirmSocketAction = { prompt in
            promptReasons.append(prompt.reason.brief)
            return .once
        }
        await SocketServer.$requestPeer.withValue(.init(pid: nil, startTime: nil)) {
            let allowed = await router.handleRequest(.answerAttention(
                target: "/repo/.worktrees/fix", remote: nil, paneID: nil, occurrence: token,
                text: "Ship", option: "Ship", callerWorktree: "/repo", callerAgentID: "codex-main"
            ))
            #expect(allowed == .ok)
        }
        #expect(promptReasons.count == 1, "must authorize semantically once without double-prompting sendPane")
        let logged = try String(contentsOf: sentLog, encoding: .utf8)
        #expect(logged.contains(sessionName))
        #expect(logged.contains("<graftty-peer-message agent=\"/repo#codex-main\" graftty-history-encoding=\"xml-v1\">Ship</graftty-peer-message>"))

        // Dismissing with a wrong --pane is rejected; dismissing with the asking pane succeeds without changing selection.
        #expect(await router.handleRequest(.dismissAttention(
            target: "/repo/.worktrees/fix", remote: nil, paneID: "wrong-pane", occurrence: token, allNotices: false
        )) == .error("This request has changed or already cleared."))
        #expect(state.worktree(forPath: "/repo/.worktrees/fix")?.unseenAgentStop != nil)

        let dismissed = await router.handleRequest(.dismissAttention(
            target: "/repo/.worktrees/fix", remote: nil, paneID: sessionName, occurrence: token, allNotices: false
        ))
        #expect(dismissed == .ok)
        #expect(state.selectedWorktreePath == "/repo")
        #expect(state.worktree(forPath: "/repo/.worktrees/fix")?.unseenAgentStop == nil)
    }

    @MainActor
    @Test func remoteAnswerPreWrapsWithoutDoubleWrappingAndRemoteContextHydratesColdDetail() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("attn-remote-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let remoteMac = RemoteMac(
            id: RemoteDeviceID(value: "studio-id"),
            label: "Studio Mac",
            fingerprint: try RemoteIdentityFingerprint(rawBytes: Data(repeating: 7, count: 32))
        )
        let store = RemoteMacStore(storeURL: dir.appendingPathComponent("remotes.json"))
        try store.add(remoteMac)

        var recap = AttentionRecap(title: "Remote Fix", completed: "Done", next: "Ship", need: "Deploy?")
        recap.options = [.init(label: "Deploy"), .init(label: "Hold")]
        let stop = SidebarAgentStop(
            agentName: "Claude",
            stoppedAt: Date(timeIntervalSinceReferenceDate: 300),
            recap: recap,
            paneSlotID: "slot-1",
            providerSessionKey: "claude-1"
        )
        var noticeRecap = AttentionRecap(title: "Remote Fix", completed: "Done", next: "Ship")
        noticeRecap.notice = "Build finished"
        let noticeStop = SidebarAgentStop(
            agentName: "Claude",
            stoppedAt: Date(timeIntervalSinceReferenceDate: 310),
            recap: noticeRecap,
            paneSlotID: "slot-1",
            providerSessionKey: "claude-1"
        )
        var sidebar = SidebarWorktreeMetadata(
            id: "studio:wt-1",
            projectID: "/studio/repo",
            paneIDs: ["remote-pane-1": "slot-1"],
            unseenAgentStop: stop,
            brief: WorktreeBrief(recap: recap, at: Date(timeIntervalSinceReferenceDate: 300))
        )
        sidebar.unreadAgentNotices = [noticeStop]
        let paneNotifyTime = Date(timeIntervalSinceReferenceDate: 320)
        let remoteRow = WorktreePanes(
            path: "/studio/repo/.worktrees/fix",
            displayName: "fix",
            repoDisplayName: "graftty",
            repositoryID: "/studio/repo",
            displayBranch: "fix",
            state: .running,
            isMainCheckout: false,
            prBadge: nil,
            stats: nil,
            attentionText: nil,
            layout: .leaf(
                sessionName: "remote-pane-2",
                title: "tests",
                attentionText: "Tests finished",
                isBusy: false,
                attentionSource: .userNotify,
                attentionTimestamp: paneNotifyTime
            ),
            origin: WorktreeOrigin(deviceID: remoteMac.id, deviceLabel: remoteMac.label, relayDepth: 0),
            sidebar: sidebar
        )
        let coldCheckpoint = WorktreeBrief.Checkpoint(
            id: UUID(),
            timestamp: 300,
            title: "Cold Milestone",
            completed: "Hydrated from worktreeDetail",
            decisions: [],
            isExplicitEntry: true
        )
        let coldDetail = WorktreeDetail(
            revision: "rev-1",
            history: WorktreeHistory(origin: .init(date: Date(timeIntervalSinceReferenceDate: 100), source: .user)),
            briefHistory: [coldCheckpoint]
        )

        let recorder = RemoteAttentionDriver(rows: [remoteRow], detail: coldDetail)
        let paneStore = WorktreePanesStore(driver: recorder)
        let registry = RemoteMacConnectionRegistry(factory: { mac, identity in
            RemoteMacConnectionRegistry.Entry(
                id: UUID(),
                identity: identity,
                remoteMac: mac,
                createdAt: Date(),
                connection: RemoteAttentionLink(driver: recorder),
                paneEnvironment: .init(worktreePanesStore: paneStore, paneControlClient: nil)
            )
        })
        let remoteModel = RemoteMacsModel(
            store: store,
            connectionRegistry: registry,
            hostSnapshotCache: HostSnapshotCache(directory: dir.appendingPathComponent("cache"))
        )
        await remoteModel.loadSavedRemotes()
        _ = try await remoteModel.connect(to: remoteMac)
        registry.onPaneSnapshot(RemoteMacIdentity(remoteMac), [remoteRow])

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
            remoteTeamRouter: RemoteTeamRouter()
        )

        let canonical = "graftty-mac://studio-id/studio/repo/.worktrees/fix"
        // Remote context show fetches cold worktreeDetail and hydrates milestones/history.
        guard case .worktreeContext(let ctx)? = await router.handleRequest(
            .showWorktreeContext(target: canonical, remote: nil)
        ) else {
            Issue.record("expected remote worktreeContext")
            return
        }
        #expect(ctx.worktreePath == canonical)
        #expect(ctx.brief?.history.map(\.title) == ["Cold Milestone"])
        #expect(ctx.history?.origin?.source == .user)

        // Remote answer pre-wraps text with XML peer envelope and passes sender: nil to prevent double-wrapping.
        let token = AttentionOccurrenceToken.id(for: stop.occurrence)
        let ansResp = await router.handleRequest(.answerAttention(
            target: canonical, remote: nil, paneID: nil, occurrence: token,
            text: "Deploy", option: "Deploy", callerWorktree: "/local/main", callerAgentID: "codex-main"
        ))
        #expect(ansResp == .ok)
        let recorded = await recorder.sentRequests()
        let expectedAnswer = WorktreeManagementRequest.answerRequest(
            worktreeID: "/studio/repo/.worktrees/fix",
            paneID: "remote-pane-1",
            occurrence: stop.occurrence,
            text: "<graftty-peer-message agent=\"/local/main#codex-main\" graftty-history-encoding=\"xml-v1\">Deploy</graftty-peer-message>",
            sender: nil
        )
        #expect(recorded.contains(expectedAnswer))

        // Remote-only --project falls back to paired remote hosts and includes pane-scoped notifications.
        guard case .attentionList(let remoteProjectItems)? = await router.handleRequest(
            .listAttention(worktree: nil, project: "graftty", remote: nil, localOnly: false)
        ) else {
            Issue.record("expected remote-only project attention items")
            return
        }
        #expect(remoteProjectItems.map(\.kind) == [.ask, .notice, .userNotify])
        let paneNotifyItem = try #require(remoteProjectItems.last)
        #expect(paneNotifyItem.paneID == "remote-pane-2")
        #expect(paneNotifyItem.text == "Tests finished")

        // Dismissing the remote pane-scoped notification forwards its exact paneID and occurrence.
        let paneDismissResp = await router.handleRequest(.dismissAttention(
            target: canonical, remote: nil, paneID: paneNotifyItem.paneID,
            occurrence: paneNotifyItem.occurrenceID, allNotices: false
        ))
        #expect(paneDismissResp == .ok)
        let afterPaneDismiss = await recorder.sentRequests()
        #expect(afterPaneDismiss.contains(.acknowledgeOccurrence(
            worktreeID: "/studio/repo/.worktrees/fix",
            paneID: "remote-pane-2",
            occurrence: paneNotifyItem.occurrence
        )))

        // Remote dismiss with asking --pane forwards paneID: nil for asks so remote acknowledge succeeds.
        let askDismissWithWrongPane = await router.handleRequest(.dismissAttention(
            target: canonical, remote: nil, paneID: "wrong-pane", occurrence: token, allNotices: false
        ))
        #expect(askDismissWithWrongPane == .error("This request has changed or already cleared."))

        let askDismissWithPane = await router.handleRequest(.dismissAttention(
            target: canonical, remote: nil, paneID: "remote-pane-1", occurrence: token, allNotices: false
        ))
        #expect(askDismissWithPane == .ok)
        let afterAskDismiss = await recorder.sentRequests()
        #expect(afterAskDismiss.contains(.acknowledgeOccurrence(
            worktreeID: "/studio/repo/.worktrees/fix",
            paneID: nil,
            occurrence: stop.occurrence
        )))

        // Remote dismiss --all-notices forwards acknowledgeOccurrence for the unread notice.
        let dismissResp = await router.handleRequest(.dismissAttention(
            target: canonical, remote: nil, paneID: nil, occurrence: nil, allNotices: true
        ))
        #expect(dismissResp == .ok)
        let afterDismiss = await recorder.sentRequests()
        #expect(afterDismiss.contains(.acknowledgeOccurrence(
            worktreeID: "/studio/repo/.worktrees/fix",
            paneID: nil,
            occurrence: noticeStop.occurrence
        )))
    }

    @MainActor
    @Test func consentBindsExactHostAndCanonicalWorktreeAgainstRenameAndRepairRedirects() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("attn-consent-bind-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let macA = RemoteMac(
            id: RemoteDeviceID(value: "studio-a"),
            label: "Studio",
            fingerprint: try RemoteIdentityFingerprint(rawBytes: Data(repeating: 11, count: 32))
        )
        let macB = RemoteMac(
            id: RemoteDeviceID(value: "studio-b"),
            label: "Backup",
            fingerprint: try RemoteIdentityFingerprint(rawBytes: Data(repeating: 22, count: 32))
        )
        let store = RemoteMacStore(storeURL: dir.appendingPathComponent("remotes.json"))
        try store.add(macA)
        try store.add(macB)

        var recapA = AttentionRecap(title: "A", completed: "Done", next: "Ship", need: "Ship A?")
        recapA.notice = "Notice A"
        let stopA = SidebarAgentStop(
            agentName: "Codex",
            stoppedAt: Date(timeIntervalSinceReferenceDate: 400),
            recap: recapA,
            paneSlotID: "slot-a",
            providerSessionKey: "codex-a"
        )
        var sidebarA = SidebarWorktreeMetadata(
            id: "a:wt-1",
            projectID: "/studio/repo",
            paneIDs: ["pane-a": "slot-a"],
            unseenAgentStop: stopA
        )
        sidebarA.unreadAgentNotices = [stopA]
        let rowA = WorktreePanes(
            path: "/studio/repo/.worktrees/alpha",
            displayName: "target",
            repoDisplayName: "graftty",
            repositoryID: "/studio/repo",
            displayBranch: "alpha",
            state: .running,
            isMainCheckout: false,
            prBadge: nil,
            stats: nil,
            attentionText: nil,
            layout: nil,
            origin: WorktreeOrigin(deviceID: macA.id, deviceLabel: macA.label, relayDepth: 0),
            sidebar: sidebarA
        )

        var recapB = AttentionRecap(title: "B", completed: "Done", next: "Ship", need: "Ship B?")
        recapB.notice = "Notice B"
        let stopB = SidebarAgentStop(
            agentName: "Codex",
            stoppedAt: Date(timeIntervalSinceReferenceDate: 401),
            recap: recapB,
            paneSlotID: "slot-b",
            providerSessionKey: "codex-b"
        )
        var sidebarB = SidebarWorktreeMetadata(
            id: "b:wt-1",
            projectID: "/backup/repo",
            paneIDs: ["pane-b": "slot-b"],
            unseenAgentStop: stopB
        )
        sidebarB.unreadAgentNotices = [stopB]
        let rowB = WorktreePanes(
            path: "/backup/repo/.worktrees/beta",
            displayName: "target",
            repoDisplayName: "graftty",
            repositoryID: "/backup/repo",
            displayBranch: "beta",
            state: .running,
            isMainCheckout: false,
            prBadge: nil,
            stats: nil,
            attentionText: nil,
            layout: nil,
            origin: WorktreeOrigin(deviceID: macB.id, deviceLabel: macB.label, relayDepth: 0),
            sidebar: sidebarB
        )

        let driverA = RemoteAttentionDriver(rows: [rowA], detail: WorktreeDetail(revision: "a"))
        let driverB = RemoteAttentionDriver(rows: [rowB], detail: WorktreeDetail(revision: "b"))
        let registry = RemoteMacConnectionRegistry(factory: { mac, identity in
            let driver = mac.id == macA.id ? driverA : driverB
            return RemoteMacConnectionRegistry.Entry(
                id: UUID(),
                identity: identity,
                remoteMac: mac,
                createdAt: Date(),
                connection: RemoteAttentionLink(driver: driver),
                paneEnvironment: .init(worktreePanesStore: WorktreePanesStore(driver: driver), paneControlClient: nil)
            )
        })
        let remoteModel = RemoteMacsModel(
            store: store,
            connectionRegistry: registry,
            hostSnapshotCache: HostSnapshotCache(directory: dir.appendingPathComponent("cache"))
        )
        await remoteModel.loadSavedRemotes()
        _ = try await remoteModel.connect(to: macA)
        _ = try await remoteModel.connect(to: macB)
        registry.onPaneSnapshot(RemoteMacIdentity(macA), [rowA])
        registry.onPaneSnapshot(RemoteMacIdentity(macB), [rowB])

        // Also create two local worktrees to verify local rename-during-consent binding.
        let localSlot1 = PaneSlotID()
        let localSession1 = PaneSessionID()
        let localStop1 = SidebarAgentStop(
            agentName: "Codex",
            stoppedAt: Date(timeIntervalSinceReferenceDate: 410),
            recap: AttentionRecap(title: "Local 1", completed: "Done", next: "Go", need: "Go 1?"),
            paneSlotID: localSlot1.id.uuidString,
            providerSessionKey: "local-1"
        )
        var localWT1 = WorktreeEntry(path: "/local/.worktrees/one", branch: "one", state: .running)
        localWT1.customName = "mutable-name"
        localWT1.splitTree = SplitTree(root: .leaf(localSlot1))
        localWT1.paneSessions = [localSlot1: localSession1]
        localWT1.unseenAgentStop = localStop1

        let localSlot2 = PaneSlotID()
        let localSession2 = PaneSessionID()
        var localWT2 = WorktreeEntry(path: "/local/.worktrees/two", branch: "two", state: .running)
        localWT2.customName = "other-name"
        localWT2.splitTree = SplitTree(root: .leaf(localSlot2))
        localWT2.paneSessions = [localSlot2: localSession2]
        localWT2.unseenAgentStop = SidebarAgentStop(
            agentName: "Codex",
            stoppedAt: Date(timeIntervalSinceReferenceDate: 410),
            recap: AttentionRecap(title: "Local 1", completed: "Done", next: "Go", need: "Go 1?"),
            paneSlotID: localSlot2.id.uuidString,
            providerSessionKey: "local-2"
        )

        var state = AppState(repos: [RepoEntry(path: "/local", displayName: "local", worktrees: [localWT1, localWT2])])
        let binding = Binding(get: { state }, set: { state = $0 })

        let sentLog = dir.appendingPathComponent("local-sent.txt")
        let fakeZmx = dir.appendingPathComponent("fake-zmx")
        try """
        #!/bin/sh
        printf '%s\\n' "$@" >> "\(sentLog.path)"
        """.write(to: fakeZmx, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeZmx.path)

        let terminalManager = TerminalManager(socketPath: dir.appendingPathComponent("s.sock").path)
        terminalManager.zmxLauncher = ZmxLauncher(executable: fakeZmx, zmxDir: dir.appendingPathComponent("zmx"))
        let teamInbox = TeamInbox(rootDirectory: dir.appendingPathComponent("inbox"))
        let router = SocketRequestRouter(
            appState: binding,
            terminalManager: terminalManager,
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

        // 1. Unresolvable remote target fails closed BEFORE consent (confirmSocketAction never called).
        var promptCount = 0
        router.confirmSocketAction = { _ in
            promptCount += 1
            return .once
        }
        await SocketServer.$requestPeer.withValue(.init(pid: nil, startTime: nil)) {
            let unknown = await router.handleRequest(.dismissAttention(
                target: "target", remote: "NoSuchHost", paneID: nil, occurrence: nil, allNotices: true
            ))
            guard case .error = unknown else { Issue.record("expected fail-closed error"); return }
        }
        #expect(promptCount == 0)

        // 2. Remote rename of BOTH host display label AND worktree displayName during consent
        //    must still execute dismiss --all-notices on the exact originally bound (macA, /studio/repo/.worktrees/alpha).
        router.confirmSocketAction = { prompt in
            #expect(prompt.reason.brief.contains("/studio/repo/.worktrees/alpha"))
            // Swap remote host display labels and rename rowA's displayName mid-approval!
            var renamedA = macA; renamedA.label = "OldStudio"
            var renamedB = macB; renamedB.label = "Studio"
            try? store.update(renamedA)
            try? store.update(renamedB)
            await remoteModel.loadSavedRemotes()
            var updatedRowA = rowA
            updatedRowA.displayName = "renamed-away"
            registry.onPaneSnapshot(RemoteMacIdentity(macA), [updatedRowA])
            return .once
        }
        await SocketServer.$requestPeer.withValue(.init(pid: nil, startTime: nil)) {
            let resp = await router.handleRequest(.dismissAttention(
                target: "target", remote: "Studio", paneID: nil, occurrence: nil, allNotices: true
            ))
            #expect(resp == .ok)
        }
        let sentA = await driverA.sentRequests()
        let sentB = await driverB.sentRequests()
        #expect(sentA.contains(.acknowledgeOccurrence(worktreeID: "/studio/repo/.worktrees/alpha", paneID: nil, occurrence: stopA.occurrence)))
        #expect(sentB.isEmpty, "must never redirect to macB after label swap during consent")

        // 3. Re-pairing the remote host (fingerprint change) during consent FAILS CLOSED.
        router.confirmSocketAction = { _ in
            let repairedB = RemoteMac(
                id: macB.id,
                label: "Studio",
                fingerprint: try! RemoteIdentityFingerprint(rawBytes: Data(repeating: 99, count: 32))
            )
            try! store.delete(id: macB.id, fingerprint: macB.fingerprint)
            try! store.add(repairedB)
            await remoteModel.loadSavedRemotes()
            return .once
        }
        await SocketServer.$requestPeer.withValue(.init(pid: nil, startTime: nil)) {
            let resp = await router.handleRequest(.dismissAttention(
                target: "target", remote: "Studio", paneID: nil, occurrence: nil, allNotices: true
            ))
            guard case .error(let msg) = resp else {
                Issue.record("expected fail-closed error on host re-pair during consent, got \(String(describing: resp))")
                return
            }
            #expect(msg.contains("changed during approval"))
        }
        #expect(await driverB.sentRequests().isEmpty)

        // 4. Local worktree display-name swap during consent still delivers to originally bound canonical path.
        let localToken = AttentionOccurrenceToken.id(for: localStop1.occurrence)
        router.confirmSocketAction = { prompt in
            #expect(prompt.reason.brief.contains("/local/.worktrees/one"))
            state.repos[0].worktrees[0].customName = "renamed-one"
            state.repos[0].worktrees[1].customName = "mutable-name"
            return .once
        }
        await SocketServer.$requestPeer.withValue(.init(pid: nil, startTime: nil)) {
            let resp = await router.handleRequest(.answerAttention(
                target: "mutable-name", remote: nil, paneID: nil, occurrence: localToken,
                text: "Proceed", option: nil, callerWorktree: "/local", callerAgentID: "codex-main"
            ))
            #expect(resp == .ok)
        }
        let loggedLocal = try String(contentsOf: sentLog, encoding: .utf8)
        #expect(loggedLocal.contains(ZmxLauncher.sessionName(for: localSession1)))
        #expect(!loggedLocal.contains(ZmxLauncher.sessionName(for: localSession2)))
    }
}

private final class RemoteAttentionDriver: PanesStateSubscriptionDriver, WorktreeManagementChannelDriver, @unchecked Sendable {
    let rows: [WorktreePanes]
    let detail: WorktreeDetail
    private let lock = NSLock()
    private var requests: [WorktreeManagementRequest] = []
    private var snapshotCallback: PanesStateChannelClient.OnSnapshot = { _ in }

    init(rows: [WorktreePanes], detail: WorktreeDetail) {
        self.rows = rows
        self.detail = detail
    }

    func sentRequests() async -> [WorktreeManagementRequest] {
        lock.withLock { requests }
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
        lock.withLock { requests.append(request) }
        if case .worktreeDetail = request {
            return .worktreeDetail(.detail(detail))
        }
        return .ok
    }
}

private struct RemoteAttentionLink: RemoteHostLinkFake {
    let driver: RemoteAttentionDriver

    var state: RemoteHostConnectionState { .connected }
    func setOnStateChange(_ handler: (@Sendable (RemoteHostConnectionState) -> Void)?) {}
    func makePanesStateDriver(originAware _: Bool) -> any PanesStateSubscriptionDriver { driver }
    func makePaneControlDriver() async throws -> any PaneControlChannelDriver { AttnDummyPaneControlDriver() }
    func makeWorktreeManagementDriver() async throws -> any WorktreeManagementChannelDriver { driver }
    func openTerminalClient(sessionName: String, preferPaged: Bool) -> any WebSocketClient & Sendable { AttnDummyWebSocketClient() }
    func close() async {}
}

private struct AttnDummyPaneControlDriver: PaneControlChannelDriver {
    func open() async throws {}
    func close() {}
    func send(_ request: PaneControlRequest) async throws -> PaneControlResponse { .ok }
}

private final class AttnDummyWebSocketClient: WebSocketClient, @unchecked Sendable {
    func send(_ frame: WebSocketFrame) async throws {}
    func receive() async throws -> WebSocketFrame { .binary(Data()) }
    func close() {}
}
