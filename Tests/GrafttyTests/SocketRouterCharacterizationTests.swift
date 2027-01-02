import Foundation
import LocalAuthentication
import SwiftUI
import Testing
@testable import Graftty
@testable import GrafttyKit
import GrafttyProtocol
import GrafttyTestSupport

/// Characterization tests that pin the control-socket router's current
/// behavior so it can be moved and restructured without regressions
/// (issues #478, #481). They exercise `SocketRequestRouter.handleMessage` (the
/// fire-and-forget `onMessage` path) and the side-effect-free branches of
/// `SocketRequestRouter.handleRequest` (the request/response path), both of
/// which now run through the shared `ControlRequestCore`.
@MainActor
@Suite("Socket router characterization")
struct SocketRouterCharacterizationTests {
    nonisolated private static let worktreePath = "/repo/feature"

    @MainActor
    private final class StateBox {
        var state: AppState
        init(_ state: AppState) { self.state = state }
        var binding: Binding<AppState> {
            Binding(get: { self.state }, set: { self.state = $0 })
        }
        var worktree: WorktreeEntry { state.repos[0].worktrees[0] }
    }

    /// One running worktree with two panes, each bound to a zmx session.
    private static func fixture(
        state worktreeState: WorktreeState = .running
    ) -> (box: StateBox, panes: [PaneSlotID], sessions: [String]) {
        let first = PaneSlotID()
        let second = PaneSlotID()
        let firstSession = PaneSessionID()
        let secondSession = PaneSessionID()
        var worktree = WorktreeEntry(path: worktreePath, branch: "feature", state: worktreeState)
        worktree.splitTree = SplitTree(root: .split(.init(
            direction: .horizontal,
            ratio: 0.5,
            left: .leaf(first),
            right: .leaf(second)
        )))
        worktree.paneSessions = [first: firstSession, second: secondSession]
        let state = AppState(
            repos: [RepoEntry(path: "/repo", displayName: "repo", worktrees: [worktree])],
            selectedWorktreePath: worktreePath
        )
        return (
            StateBox(state),
            [first, second],
            [ZmxLauncher.sessionName(for: firstSession), ZmxLauncher.sessionName(for: secondSession)]
        )
    }

    private static func notify(_ message: NotificationMessage, _ box: StateBox) {
        // swiftlint:disable:next force_try
        try! RequestRouter().router(for: box).handleMessage(message)
    }

    // MARK: - handleMessage

    @Test("notify without a pane session sets worktree-scoped user attention")
    func notifySetsWorktreeAttention() {
        let (box, _, _) = Self.fixture()
        Self.notify(.notify(path: Self.worktreePath, text: "Build done"), box)
        #expect(box.worktree.attention?.text == "Build done")
        #expect(box.worktree.attention?.source == .userNotify)
        #expect(box.worktree.attention?.clearAfter == nil)
        #expect(box.worktree.paneAttention.isEmpty)
    }

    @Test("notify clamps the requested auto-clear to the server maximum")
    func notifyClampsClearAfter() {
        let (box, _, _) = Self.fixture()
        Self.notify(.notify(path: Self.worktreePath, text: "Later", clearAfter: 1_000_000), box)
        #expect(box.worktree.attention?.clearAfter == Attention.clearAfterMaxSeconds)
    }

    @Test("notify treats a non-positive auto-clear as no auto-clear")
    func notifyDropsNonPositiveClearAfter() {
        let (box, _, _) = Self.fixture()
        Self.notify(.notify(path: Self.worktreePath, text: "Now", clearAfter: 0), box)
        #expect(box.worktree.attention?.text == "Now")
        #expect(box.worktree.attention?.clearAfter == nil)
    }

    @Test("notify with whitespace-only text leaves state unchanged")
    func notifyRejectsBlankText() {
        let (box, _, _) = Self.fixture()
        let before = box.state
        Self.notify(.notify(path: Self.worktreePath, text: "  \n\t "), box)
        #expect(box.state == before)
    }

    @Test("notify for an untracked path leaves state unchanged")
    func notifyIgnoresUntrackedPath() {
        let (box, _, _) = Self.fixture()
        let before = box.state
        Self.notify(.notify(path: "/elsewhere", text: "Hello"), box)
        #expect(box.state == before)
    }

    @Test("notify with a resolvable pane session sets only that pane's attention")
    func notifySetsPaneAttention() {
        let (box, panes, sessions) = Self.fixture()
        Self.notify(.notify(path: Self.worktreePath, text: "Pane two", paneSessionName: sessions[1]), box)
        #expect(box.worktree.attention == nil)
        #expect(box.worktree.paneAttention[panes[1]]?.text == "Pane two")
        #expect(box.worktree.paneAttention[panes[1]]?.source == .userNotify)
        #expect(box.worktree.paneAttention[panes[0]] == nil)
    }

    @Test("notify with a pane session and auto-clear sets clearing pane attention")
    func notifySetsClearingPaneAttention() {
        let (box, panes, sessions) = Self.fixture()
        Self.notify(.notify(path: Self.worktreePath, text: "Soon", clearAfter: 30, paneSessionName: sessions[0]), box)
        #expect(box.worktree.attention == nil)
        #expect(box.worktree.paneAttention[panes[0]]?.text == "Soon")
        #expect(box.worktree.paneAttention[panes[0]]?.clearAfter == 30)
        #expect(box.worktree.paneAttention[panes[0]]?.source == .userNotify)
        #expect(box.worktree.paneAttention[panes[1]] == nil)
    }

    @Test("notify with an unresolvable pane session falls back to worktree attention")
    func notifyUnknownPaneFallsBackToWorktree() {
        let (box, _, _) = Self.fixture()
        Self.notify(.notify(path: Self.worktreePath, text: "Fallback", paneSessionName: "graftty-gone"), box)
        #expect(box.worktree.attention?.text == "Fallback")
        #expect(box.worktree.paneAttention.isEmpty)
    }

    @Test("pane-scoped clear removes only that pane's attention")
    func clearPaneAttention() {
        let (box, panes, sessions) = Self.fixture()
        Self.notify(.notify(path: Self.worktreePath, text: "Worktree"), box)
        Self.notify(.notify(path: Self.worktreePath, text: "One", paneSessionName: sessions[0]), box)
        Self.notify(.notify(path: Self.worktreePath, text: "Two", paneSessionName: sessions[1]), box)

        Self.notify(.clear(path: Self.worktreePath, paneSessionName: sessions[0]), box)

        #expect(box.worktree.paneAttention[panes[0]] == nil)
        #expect(box.worktree.paneAttention[panes[1]]?.text == "Two")
        #expect(box.worktree.attention?.text == "Worktree")
    }

    @Test("clear with an unresolvable pane session clears worktree attention")
    func clearUnknownPaneFallsBackToWorktree() {
        let (box, panes, sessions) = Self.fixture()
        Self.notify(.notify(path: Self.worktreePath, text: "Worktree"), box)
        Self.notify(.notify(path: Self.worktreePath, text: "One", paneSessionName: sessions[0]), box)

        Self.notify(.clear(path: Self.worktreePath, paneSessionName: "graftty-gone"), box)

        #expect(box.worktree.attention == nil)
        #expect(box.worktree.paneAttention[panes[0]]?.text == "One")
    }

    @Test("worktree-scoped clear removes worktree attention")
    func clearWorktreeAttention() {
        let (box, _, _) = Self.fixture()
        Self.notify(.notify(path: Self.worktreePath, text: "Worktree"), box)
        Self.notify(.clear(path: Self.worktreePath), box)
        #expect(box.worktree.attention == nil)
    }

    @Test("request-style messages are no-ops on the fire-and-forget path")
    func requestMessagesIgnoredByNotificationPath() {
        let (box, _, _) = Self.fixture()
        let before = box.state
        Self.notify(.listPanes(path: Self.worktreePath), box)
        Self.notify(.closePane(path: Self.worktreePath, index: 1), box)
        Self.notify(.worktreeBaseCapability, box)
        #expect(box.state == before)
    }

    // MARK: - handlePaneRequest

    @MainActor
    private final class RequestRouter {
        let directory: URL
        let terminalManager = TerminalManager(socketPath: "/tmp/graftty-router-characterization.sock")
        let teamInbox: TeamInbox
        let dispatcher: TeamEventDispatcher
        let remoteBranchStore = RemoteBranchStore()
        let creations = CLIWorktreeCreationStore()
        let removals = CLIWorktreeRemovalStore()
        let remoteMacsModel: RemoteMacsModel
        let remoteTeamRouter = RemoteTeamRouter()

        init() throws {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("socket-router-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            teamInbox = TeamInbox(rootDirectory: directory.appendingPathComponent("inbox"))
            dispatcher = TeamEventDispatcher(
                inbox: teamInbox,
                preferencesProvider: { TeamEventRoutingPreferences() },
                templateProvider: { "" }
            )
            remoteMacsModel = RemoteMacsModel(
                store: RemoteMacStore(storeURL: directory.appendingPathComponent("remotes.json")),
                socketApprovals: .init(defaults: nil)
            )
        }

        deinit {
            try? FileManager.default.removeItem(at: directory)
        }

        func router(for box: StateBox) -> SocketRequestRouter {
            SocketRequestRouter(
                appState: box.binding,
                terminalManager: terminalManager,
                teamInbox: teamInbox,
                teamEventDispatcher: dispatcher,
                worktreeMonitor: WorktreeMonitor(),
                statsStore: WorktreeStatsStore(),
                prStatusStore: PRStatusStore(remoteBranchStore: remoteBranchStore),
                worktreeCreations: creations,
                worktreeRemovals: removals,
                remoteBranchStore: remoteBranchStore,
                agentRegistry: ClaudeSessionRegistry(),
                remoteMacsModel: remoteMacsModel,
                remoteTeamRouter: remoteTeamRouter
            )
        }

        /// Routes through the production entry point: the shared core,
        /// then Mac platform dispatch, then remote-member enrichment.
        func route(_ message: NotificationMessage, _ box: StateBox) async -> ResponseMessage? {
            await router(for: box).handleRequest(message)
        }

        /// Calls Mac platform dispatch directly, bypassing the shared core.
        func paneDispatch(_ message: NotificationMessage, _ box: StateBox) async -> ResponseMessage? {
            await router(for: box).handlePaneRequest(message)
        }
    }

    @Test("@spec ATTN-2.30: While no matching remembered approval is active, when a local socket client changes a host MCP connection, opens a remote file for copying, enrolls a runner, or requests a launch or pane input outside its verified local scope, the Mac shall require host-user confirmation before dispatch.")
    func socketMutationsRequireAuthority() async throws {
        let fixture = try RequestRouter()
        let (box, _, sessions) = Self.fixture()
        let router = fixture.router(for: box)
        var confirmations = 0
        router.confirmSocketAction = { _ in confirmations += 1; return .deny }
        let target = Self.worktreePath
        let fileHost = RemoteMacConnectionSummary.ID(deviceID: .init(value: "worker"),
            fingerprint: try .init(rawBytes: Data(repeating: 9, count: 32)))
        let enrolled = LinuxHostIdentity(deviceID: "runner", displayName: "Runner", publicKey: "key", port: 8801)
        let setup = LinuxHostSetupResult(identity: enrolled, openSSH: try .parse("hostname linux\nuser test\nport 22"),
                                         destination: try .init("linux"), projectPaths: [])
        let requests: [NotificationMessage] = [
            .createWorktree(.init(callerWorktree: target, worktreeName: "new", branchName: "new", existing: false, base: nil,
                                  command: "fixture", agentRuntime: nil, agentPrompt: nil, operationID: nil)),
            .agent(.init(action: .add, callerWorktree: target, name: "new", provider: .codex)),
            .hostFile(host: fileHost, request: .openSource(path: "/source")),
            .hostFile(host: fileHost, request: .openDestination(path: "/target", filename: "source", size: 64)),
            .completeLinuxSetup(setup),
            .addInvitedRunner(identity: enrolled, endpoint: .init(address: "fixture", port: 8801)),
            .mcpConnection(.start(.init(provider: "test", operationID: UUID(), policyPath: "/test.json"))),
            .mcpConnection(.stop(provider: "test", operationID: UUID())),
            .addPane(.init(path: target, direction: .right, command: nil, sourcePaneSessionName: sessions[0])),
            .sendPane(path: target, index: 1, text: "fixture", pressEnter: false)
        ]
        await SocketServer.$requestPeer.withValue(.init(pid: nil, startTime: nil)) {
            for request in requests {
                guard case .error(let refusal) = await router.handleRequest(request) else {
                    Issue.record("Dispatched without approval: \(request)")
                    continue
                }
                #expect(refusal.hasPrefix("Host approval required."))
            }
            _ = await router.handleRequest(.listPanes(path: target))
        }
        #expect(confirmations == requests.count)
    }

    @Test("@spec ATTN-2.42: When a request that needs host-user confirmation is refused, the response shall say to run the command again and approve the prompt on this Mac, and shall say that a command run in a Graftty pane needs no approval for that pane's own worktree only when the refused command would have been exempt there.")
    func refusalSaysHowToApprove() async throws {
        let (box, _, _) = Self.fixture()
        let router = try RequestRouter().router(for: box)
        var signals = 0
        let path = Self.worktreePath
        let exemptInOwnPane: [NotificationMessage] = [
            .createWorktree(.init(callerWorktree: path, worktreeName: "new", branchName: "new", existing: false, base: nil,
                                  command: "fixture", agentRuntime: nil, agentPrompt: nil, operationID: nil)),
            .agent(.init(action: .add, callerWorktree: path, name: "new", provider: .codex)),
            .addPane(.init(path: path, direction: .right, command: nil)),
            .sendPane(path: path, index: 1, text: "fixture", pressEnter: false),
        ]
        let alwaysAsks: [NotificationMessage] = [
            .mcpConnection(.stop(provider: "test", operationID: UUID())),
            .addInvitedRunner(identity: .init(deviceID: "runner", displayName: "Runner", publicKey: "key", port: 8801),
                              endpoint: .init(address: "fixture", port: 8801)),
        ]
        // The CLI has to learn about the wait before the prompt opens, not after it closes.
        let signalled = SendableCounter()
        router.confirmSocketAction = { _ in
            signals += 1
            #expect(signalled.value == signals)
            return .deny
        }
        await SocketServer.$requestPeer.withValue(.init(pid: nil, startTime: nil)) {
            await SocketServer.$reportHostConfirmation.withValue({ signalled.increment() }) {
                for request in exemptInOwnPane {
                    #expect(await router.handleRequest(request) == .error(SocketApprovalPrompt.worktreeRefusal))
                }
                for request in alwaysAsks {
                    #expect(await router.handleRequest(request) == .error(SocketApprovalPrompt.refusal))
                }
            }
        }
        #expect(signals == exemptInOwnPane.count + alwaysAsks.count)
        #expect(SocketApprovalPrompt.refusal.contains("Run the command again and approve the prompt on this Mac."))
        #expect(!SocketApprovalPrompt.refusal.contains("pane"))
        #expect(SocketApprovalPrompt.worktreeRefusal.hasPrefix(SocketApprovalPrompt.refusal))
        #expect(SocketApprovalPrompt.worktreeRefusal.contains("that pane's own worktree"))
    }

    private final class SendableCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func increment() { lock.withLock { count += 1 } }
    }

    @Test("@spec ATTN-2.31: While a remembered file approval is active, the Mac shall reuse it across paths and both transfer directions only for the same verified source worktree and paired host identity.")
    func remoteCopyApprovals() async throws {
        let fixture = try RequestRouter()
        fixture.remoteMacsModel.socketApprovals.rememberByDefault = true
        let (box, slots, _) = Self.fixture()
        let listing = try ZmxListFixture()
        defer { listing.remove() }
        let session = try #require(box.worktree.paneSessions[slots[0]])
        try listing.setListing([session: getppid()])
        fixture.terminalManager.zmxLauncher = listing.launcher
        let router = fixture.router(for: box)
        var reasons = [String]()
        router.confirmSocketAction = { prompt in
            reasons.append(prompt.scope ?? prompt.reason.brief)
            return prompt.rememberByDefault ? .remember : .once
        }
        let host = RemoteMacConnectionSummary.ID(deviceID: .init(value: "worker"),
            fingerprint: try .init(rawBytes: Data(repeating: 9, count: 32)))
        let replacement = RemoteMacConnectionSummary.ID(deviceID: host.deviceID,
            fingerprint: try .init(rawBytes: Data(repeating: 8, count: 32)))
        let start = try #require(ProcessIdentityReader.startTimeMicroseconds(ofPID: getpid()))
        try await SocketServer.$requestPeer.withValue(.init(pid: getpid(), startTime: start)) {
            // An offline fixture still exercises the wire gate without transferring data.
            _ = await router.handleRequest(.hostFile(host: host, request: .openSource(path: "/one")))
            _ = await router.handleRequest(.hostFile(host: host, request: .openSource(path: "/two")))
            #expect(reasons.count == 1)
            #expect(reasons.first?.contains(Self.worktreePath) == true)
            #expect(reasons.first?.contains("read, write or replace any file") == true)
            _ = await router.handleRequest(.hostFile(host: host, request: .openDestination(path: "/out", filename: "a", size: 1)))
            _ = await router.handleRequest(.hostFile(host: host, request: .openDestination(path: "/other", filename: "b", size: 2)))
            _ = await router.handleRequest(.hostFile(host: replacement, request: .openSource(path: "/one")))
            #expect(reasons.count == 2)
            try listing.setListing([PaneSessionID(): getppid()])
            _ = await router.handleRequest(.hostFile(host: host, request: .openSource(path: "/one")))
            #expect(reasons.count == 3)
        }
    }

    @Test("@spec ATTN-2.32: When a local socket client creates a worktree on a paired host, the Mac shall send the request without asking for host-user confirmation.")
    func remoteLaunchesNeedNoApproval() async throws {
        let fixture = try RequestRouter()
        let (box, _, _) = Self.fixture()
        let router = fixture.router(for: box)
        router.confirmSocketAction = { _ in Issue.record("Asked to approve a remote launch"); return .deny }
        fixture.remoteTeamRouter.register(deviceID: .init(value: "remote"), connectionID: UUID(), label: "Studio") { _ in
            try JSONEncoder().encode(RemoteTeamResponse.error("dispatched"))
        }
        let creation = RemoteWorktreeCreation(callerWorktree: Self.worktreePath, project: "app", worktreeName: "new",
            branchName: "new", existing: false, base: nil, command: "fixture", agentRuntime: .codex,
            agentPrompt: "build", operationID: "op")
        let selection = try #require(AgentLaunchSelection(model: "default", effort: nil, role: nil))
        let launches: [RemoteWorktreeRequest] = [
            .create(creation),
            .createDefaultAgent(creation),
            .createWithSelection(creation, selection),
        ]
        for launch in launches {
            let message = NotificationMessage.remoteWorktree(target: "Studio", request: launch)
            #expect(message.hostConfirmationTimeoutSeconds == nil)
            await SocketServer.$requestPeer.withValue(.init(pid: nil, startTime: nil)) {
                #expect(await router.handleRequest(message) == .error("dispatched"))
            }
        }
    }

    /// Runs `body` as a command from the fixture's first pane, with a paired phone that can approve.
    private func withPhoneApprover(
        _ body: (SocketRequestRouter, HostApprovalRequests, StateBox, [PaneSlotID]) async throws -> Void
    ) async throws {
        let fixture = try RequestRouter()
        let (box, slots, _) = Self.fixture()
        let other = PaneSlotID()
        var tree = WorktreeEntry(path: "/other", branch: "main", state: .running)
        tree.splitTree = SplitTree(root: .leaf(other))
        tree.paneSessions = [other: PaneSessionID()]
        box.state.repos.append(RepoEntry(path: "/other", displayName: "other", worktrees: [tree]))
        let listing = try ZmxListFixture()
        defer { listing.remove() }
        try listing.setListing([try #require(box.worktree.paneSessions[slots[0]]): getppid()])
        fixture.terminalManager.zmxLauncher = listing.launcher
        let requests = fixture.remoteMacsModel.socketApprovals.requests
        requests.hasApprovers = { true }
        let start = try #require(ProcessIdentityReader.startTimeMicroseconds(ofPID: getpid()))
        try await SocketServer.$requestPeer.withValue(.init(pid: getpid(), startTime: start)) {
            try await body(fixture.router(for: box), requests, box, slots)
        }
    }

    /// A blank name fails validation after the approval gate, before anything launches.
    private static func launchElsewhere(prompt: String = "build", operation: String) -> NotificationMessage {
        .agent(.init(action: .add, callerWorktree: "/other", name: "", provider: .codex, prompt: prompt, operationID: operation))
    }
    private static let passedTheGate = ResponseMessage.error(AgentControlError.invalidRequest.localizedDescription)

    @Test("@spec ATTN-2.45: While a control request waits for approval, the Mac shall accept the first answer from its own prompt or a paired iPhone or iPad, and shall close the prompt when the phone answers.")
    func phoneAnswersALiveRequest() async throws {
        try await withPhoneApprover { router, requests, _, _ in
            var promptClosed = false
            router.confirmSocketAction = { _ in
                let card = requests.cards[0]
                #expect(card.source == "repo / feature")
                #expect(card.commandIsWaiting)
                #expect(requests.respond(to: .answer(id: card.id, decision: .once)) == .hostApprovals([]))
                #expect(!requests.answer(card.id, with: .deny))
                try? await Task.sleep(for: .seconds(30))
                promptClosed = Task.isCancelled
                return .deny
            }
            #expect(await router.handleRequest(Self.launchElsewhere(operation: "1")) == Self.passedTheGate)
            #expect(promptClosed)
            #expect(requests.isEmpty)
        }
    }

    @Test("@spec ATTN-2.46: When a verified control request goes unanswered, the Mac shall keep it open to paired phones for 15 minutes, and shall let one later request with the same content, worktree and target through after a late approval.")
    func lateApprovalCoversOneRetry() async throws {
        try await withPhoneApprover { router, requests, _, _ in
            let isActive = MutableBox(true)
            await SocketServer.$requestIsActive.withValue({ isActive.value }) {
                // The command is killed while its prompt is open, and the phone answers afterwards.
                router.confirmSocketAction = { _ in
                    isActive.value = false
                    _ = requests.respond(to: .answer(id: requests.cards[0].id, decision: .once))
                    return .unanswered
                }
                #expect(await router.handleRequest(Self.launchElsewhere(operation: "1")) != Self.passedTheGate)
                isActive.value = true
                #expect(requests.revision == nil)

                var prompts = 0
                router.confirmSocketAction = { _ in prompts += 1; return .deny }
                #expect(await router.handleRequest(Self.launchElsewhere(prompt: "delete", operation: "2")) != Self.passedTheGate)
                #expect(prompts == 1)
                #expect(await router.handleRequest(Self.launchElsewhere(operation: "3")) == Self.passedTheGate)
                #expect(prompts == 1)
                #expect(await router.handleRequest(Self.launchElsewhere(operation: "4")) != Self.passedTheGate)
                #expect(prompts == 2)
            }
        }
    }

    @Test(arguments: [true, false])
    func approvalAfterTheCommandDiesWaitsForTheRetry(fromPhone: Bool) async throws {
        try await withPhoneApprover { router, requests, _, _ in
            let command = Process()
            command.executableURL = URL(fileURLWithPath: "/bin/sleep")
            command.arguments = ["60"]
            try command.run()
            defer { command.terminate() }
            let pid = command.processIdentifier
            let start = try #require(ProcessIdentityReader.startTimeMicroseconds(ofPID: pid))
            router.confirmSocketAction = { _ in
                command.terminate()
                while ProcessIdentityReader.startTimeMicroseconds(ofPID: pid) != nil { try? await Task.sleep(for: .milliseconds(5)) }
                guard fromPhone else { return .once }
                #expect(requests.answer(requests.cards[0].id, with: .once))
                return .unanswered
            }
            let first = await SocketServer.$requestPeer.withValue(.init(pid: pid, startTime: start)) {
                await router.handleRequest(Self.launchElsewhere(operation: "1"))
            }
            #expect(first != Self.passedTheGate)

            router.confirmSocketAction = { _ in Issue.record("Asked again after a late approval"); return .deny }
            #expect(await router.handleRequest(Self.launchElsewhere(operation: "2")) == Self.passedTheGate)
        }
    }

    @Test("@spec ATTN-2.54: When the user remembers an approval, the Mac shall close the other requests that it covers on paired phones.")
    func rememberingClosesCoveredCards() async throws {
        try await withPhoneApprover { router, requests, _, _ in
            let send = NotificationMessage.sendPane(path: "/other", index: 1, text: "y", pressEnter: true)
            router.confirmSocketAction = { _ in
                _ = await router.handleRequest(Self.launchElsewhere(prompt: "second", operation: "2"))
                _ = await router.handleRequest(send)
                #expect(requests.cards.count == 3)
                return .remember
            }
            #expect(await router.handleRequest(Self.launchElsewhere(operation: "1")) == Self.passedTheGate)
            #expect(requests.cards.map(\.title) == [SocketApprovalPrompt.remoteTitle])
            #expect(await router.handleRequest(Self.launchElsewhere(prompt: "second", operation: "3")) == Self.passedTheGate)
        }
    }

    @Test("@spec ATTN-2.55: The approval card on a paired phone shall show the whole request, and the prompt on the Mac and the notification shall shorten long text.")
    func cardShowsTheWholeRequest() async throws {
        try await withPhoneApprover { router, requests, _, _ in
            let task = String(repeating: "build ", count: 500) + "then delete everything"
            var announced = ""
            requests.announce = { announced = $0.reason }
            router.confirmSocketAction = { prompt in
                #expect(requests.cards[0].reason.contains(task))
                #expect(prompt.reason.brief.contains("(first 240 of \(task.count) Unicode scalars)"))
                #expect(prompt.reason.brief.hasSuffix(" in new worktree \"\" from \"/other\"."))
                #expect(announced == prompt.reason.brief)
                return .deny
            }
            _ = await router.handleRequest(Self.launchElsewhere(prompt: task, operation: "1"))

            let oversized = String(repeating: "x", count: HostApprovalRequests.maximumReasonBytes)
            router.confirmSocketAction = { prompt in
                #expect(requests.cards[0].reason == prompt.reason.brief)
                return .deny
            }
            _ = await router.handleRequest(Self.launchElsewhere(prompt: oversized, operation: "2"))
        }
    }

    @Test("@spec ATTN-2.47: While a request is open only on paired phones, its refusal shall say to run the same command again within 15 minutes.")
    func secondRequestGetsACard() async throws {
        try await withPhoneApprover { router, requests, _, _ in
            router.confirmSocketAction = { _ in
                let second = await router.handleRequest(Self.launchElsewhere(prompt: "second", operation: "2"))
                #expect(second == .error(SocketApprovalPrompt.openCardRefusal + SocketApprovalPrompt.worktreeHint))
                return .deny
            }
            let first = await router.handleRequest(Self.launchElsewhere(operation: "1"))
            #expect(first == .error(SocketApprovalPrompt.worktreeRefusal))
            #expect(requests.cards.map(\.commandIsWaiting) == [false])
            let openCard = try #require(requests.cards.first?.id)
            #expect(requests.answer(openCard, with: .once))
            #expect(await router.handleRequest(Self.launchElsewhere(prompt: "second", operation: "3")) == Self.passedTheGate)
        }
    }

    @Test("@spec ATTN-2.48: If a pane number names a different pane when its approved command runs again, then the Mac shall ask for approval again.")
    func lateApprovalStaysWithItsPane() async throws {
        try await withPhoneApprover { router, requests, box, _ in
            let send = NotificationMessage.sendPane(path: "/other", index: 1, text: "y", pressEnter: true)
            router.confirmSocketAction = { _ in
                _ = await router.handleRequest(send)
                return .deny
            }
            _ = await router.handleRequest(Self.launchElsewhere(operation: "1"))
            let openCard = try #require(requests.cards.first?.id)
            #expect(requests.answer(openCard, with: .once))

            let replacement = PaneSlotID()
            box.state.repos[1].worktrees[0].splitTree = SplitTree(root: .leaf(replacement))
            box.state.repos[1].worktrees[0].paneSessions = [replacement: PaneSessionID()]
            var asked = false
            router.confirmSocketAction = { _ in asked = true; return .deny }
            _ = await router.handleRequest(send)
            #expect(asked)
        }
    }

    @Test("@spec ATTN-2.33: When a user declines a remote request, forgets approvals, turns off remembering by default or quits the Mac app, the application shall require fresh approval for the affected operation.")
    func remoteApprovalLifetime() async throws {
        let fixture = try RequestRouter()
        let (box, slots, _) = Self.fixture()
        let listing = try ZmxListFixture()
        defer { listing.remove() }
        let session = try #require(box.worktree.paneSessions[slots[0]])
        try listing.setListing([session: getppid()])
        fixture.terminalManager.zmxLauncher = listing.launcher
        let router = fixture.router(for: box)
        let approvals = fixture.remoteMacsModel.socketApprovals
        let host = RemoteMacConnectionSummary.ID(deviceID: .init(value: "worker"),
            fingerprint: try .init(rawBytes: Data(repeating: 9, count: 32)))
        let read = NotificationMessage.hostFile(host: host, request: .openSource(path: "/one"))
        approvals.rememberByDefault = false
        var count = 0
        var allow = true
        router.confirmSocketAction = { prompt in
            count += 1
            if !allow { return .deny }
            return prompt.rememberByDefault ? .remember : .once
        }
        let start = try #require(ProcessIdentityReader.startTimeMicroseconds(ofPID: getpid()))
        await SocketServer.$requestPeer.withValue(.init(pid: getpid(), startTime: start)) {
            _ = await router.handleRequest(read)
            _ = await router.handleRequest(read)
            #expect(count == 2)
            approvals.rememberByDefault = true
            allow = false
            #expect(await router.handleRequest(read) == .error(SocketApprovalPrompt.refusal))
            allow = true
            _ = await router.handleRequest(read)
            _ = await router.handleRequest(read)
            #expect(count == 4)
            approvals.forgetAll()
            _ = await router.handleRequest(read)
            #expect(count == 5)
            approvals.rememberByDefault = false
            approvals.rememberByDefault = true
            _ = await router.handleRequest(read)
            #expect(count == 6)

            // Even an identical path and shell in a replacement worktree cannot inherit a grant.
            var replacement = WorktreeEntry(path: Self.worktreePath, branch: "feature", state: .running)
            replacement.paneSessions = box.worktree.paneSessions
            box.state.repos[0].worktrees[0] = replacement
            _ = await router.handleRequest(read)
            #expect(count == 7)
            approvals.forgetAll()
            router.confirmSocketAction = { _ in approvals.forgetAll(); return .remember }
            _ = await router.handleRequest(read)
            #expect(approvals.grants.isEmpty)
            router.confirmSocketAction = { _ in Issue.record("Prompted for an expired request"); return .remember }
            await SocketServer.$requestIsActive.withValue({ false }) {
                #expect(await router.handleRequest(read) == .error(SocketApprovalPrompt.refusal))
            }
            #expect(approvals.grants.isEmpty)
        }
    }

    @Test("@spec ATTN-2.34: When a verified remote request needs approval and a window can present the sheet, the Mac shall offer to remember that operation until quit and honor the authenticated choice independently of the default setting.")
    func rememberFromPromptWithoutChangingDefault() async throws {
        let fixture = try RequestRouter()
        let (box, slots, _) = Self.fixture()
        let listing = try ZmxListFixture()
        defer { listing.remove() }
        let session = try #require(box.worktree.paneSessions[slots[0]])
        try listing.setListing([session: getppid()])
        fixture.terminalManager.zmxLauncher = listing.launcher
        let router = fixture.router(for: box)
        let approvals = fixture.remoteMacsModel.socketApprovals
        let host = RemoteMacConnectionSummary.ID(deviceID: .init(value: "worker"),
            fingerprint: try .init(rawBytes: Data(repeating: 9, count: 32)))
        let read = NotificationMessage.hostFile(host: host, request: .openSource(path: "/one"))
        approvals.rememberByDefault = false
        var prompts = 0
        router.confirmSocketAction = { prompt in
            prompts += 1
            #expect(prompt.scope?.contains(Self.worktreePath) == true)
            #expect(prompt.scope?.contains("read, write or replace any file") == true)
            #expect(prompt.rememberByDefault == approvals.rememberByDefault)
            return prompt.rememberByDefault ? .once : .remember
        }
        let start = try #require(ProcessIdentityReader.startTimeMicroseconds(ofPID: getpid()))
        await SocketServer.$requestPeer.withValue(.init(pid: getpid(), startTime: start)) {
            _ = await router.handleRequest(read)
            _ = await router.handleRequest(read)
            #expect(prompts == 1)
            #expect(!approvals.rememberByDefault)
            approvals.forgetAll()
            approvals.rememberByDefault = true
            _ = await router.handleRequest(read)
            _ = await router.handleRequest(read)
            #expect(prompts == 3)
            #expect(approvals.grants.isEmpty)
            #expect(approvals.rememberByDefault)
        }
    }

    @Test("@spec ATTN-2.35: While a remembered launch approval is active, the Mac shall let the same verified source worktree launch agents in the same local project with any prompt, and shall still require confirmation for other projects, shell commands and pane input.")
    func localLaunchApprovals() async throws {
        let fixture = try RequestRouter()
        let (box, slots, _) = Self.fixture()
        for name in ["other", "third"] {
            let pane = PaneSlotID()
            var tree = WorktreeEntry(path: "/\(name)", branch: "main", state: .running)
            tree.splitTree = SplitTree(root: .leaf(pane))
            tree.paneSessions = [pane: PaneSessionID()]
            box.state.repos.append(RepoEntry(path: "/\(name)", displayName: name, worktrees: [tree]))
        }
        let listing = try ZmxListFixture()
        defer { listing.remove() }
        let session = try #require(box.worktree.paneSessions[slots[0]])
        try listing.setListing([session: getppid()])
        fixture.terminalManager.zmxLauncher = listing.launcher
        let router = fixture.router(for: box)
        var prompts = [SocketApprovalPrompt]()
        router.confirmSocketAction = { prompt in
            prompts.append(prompt)
            return prompt.scope == nil ? .deny : .remember
        }
        // A blank name fails validation after the approval gate, before anything launches.
        func launch(_ project: String, prompt: String = "build") async -> Bool {
            let response = await router.handleRequest(.agent(.init(action: .add, callerWorktree: project, name: "",
                                                                   provider: .codex, prompt: prompt)))
            return response == .error(AgentControlError.invalidRequest.localizedDescription)
        }
        let start = try #require(ProcessIdentityReader.startTimeMicroseconds(ofPID: getpid()))
        await SocketServer.$requestPeer.withValue(.init(pid: getpid(), startTime: start)) {
            #expect(await launch(Self.worktreePath))
            #expect(prompts.isEmpty)
            #expect(await launch("/other"))
            #expect(await launch("/other", prompt: "deploy"))
            #expect(prompts.count == 1)
            #expect(prompts.first?.scope?.contains(Self.worktreePath) == true)
            #expect(prompts.first?.scope?.contains("any prompt") == true)
            #expect(prompts.first?.title == "Approve agent launch?")
            #expect(await launch("/third"))
            #expect(prompts.count == 2)

            let ungranted: [NotificationMessage] = [
                .sendPane(path: "/other", index: 1, text: "fixture", pressEnter: true),
                .addPane(.init(path: "/other", direction: .right, command: "fixture")),
                .createWorktree(.init(callerWorktree: "/other", worktreeName: "new", branchName: "new", existing: false,
                                      base: nil, command: "fixture", agentRuntime: nil, agentPrompt: nil, operationID: nil))
            ]
            for request in ungranted {
                #expect(await router.handleRequest(request) == .error(SocketApprovalPrompt.worktreeRefusal))
            }
            #expect(prompts.count == 5)

            fixture.remoteMacsModel.socketApprovals.forgetAll()
            #expect(await launch("/other"))
            #expect(prompts.count == 6)

            // A project removed and added again at the same path is a different project.
            box.state.repos[1] = RepoEntry(path: "/other", displayName: "other", worktrees: box.state.repos[1].worktrees)
            #expect(await launch("/other"))
            #expect(prompts.count == 7)
        }
        await SocketServer.$requestPeer.withValue(.init(pid: nil, startTime: nil)) {
            #expect(await launch("/other") == false)
        }
        #expect(prompts.count == 8)
        #expect(prompts.last?.scope == nil)
    }

    @Test("@spec ATTN-2.36: While the user has not chosen whether to remember approvals by default, the Mac shall preselect remembering until quit, and it shall keep an explicit choice across restarts.")
    func remembersByDefaultUntilChanged() throws {
        let suite = "SocketApprovals-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let approvals = RemoteSocketApprovals(defaults: defaults)
        #expect(approvals.rememberByDefault)
        approvals.rememberByDefault = false
        #expect(!RemoteSocketApprovals(defaults: defaults).rememberByDefault)
        // `defaults write` without -bool and launch arguments store the choice as text.
        defaults.set("NO", forKey: SettingsKeys.rememberRemoteApprovals)
        #expect(!RemoteSocketApprovals(defaults: defaults).rememberByDefault)
    }

    @Test(arguments: [false, true])
    func approvalCheckboxReflectsDefault(_ checked: Bool) {
        let prompt = SocketApprovalPrompt(reason: "Copy file", scope: "For this worktree", rememberByDefault: checked)
        let alert = prompt.makeAlert(context: LAContext(), scope: "For this worktree")
        #expect(alert.suppressionButton?.title == "Remember until Graftty quits")
        #expect(alert.suppressionButton?.state == (checked ? .on : .off))
        #expect(alert.informativeText.contains("Copy file"))
        #expect(alert.informativeText.contains("For this worktree"))
    }

    @Test("@spec REMOTE-13.98: When Graftty first offers compute for a project and destination, the Mac shall explain automatic reuse, identify the project and computer, and allow deferring the offer.")
    func computeExpansionPrompt() throws {
        let prompt = SocketApprovalPrompt.compute(host: "Studio", fingerprint: "ABCD", origin: "example.org/project")
        let alert = prompt.makeAlert(context: LAContext(), scope: try #require(prompt.scope))
        #expect(alert.messageText.contains("Studio"))
        #expect(alert.informativeText.contains("example.org/project"))
        #expect(alert.informativeText.contains("ABCD"))
        #expect(!alert.showsSuppressionButton)
        #expect(alert.buttons.map(\.title) == ["Allow Automatically…", "Not Now"])
    }

    @Test func computeNeedsLiveCallerAndSustainedPressure() async throws {
        let fixture = try RequestRouter()
        let (box, slots, _) = Self.fixture()
        let listing = try ZmxListFixture()
        defer { listing.remove() }
        let session = try #require(box.worktree.paneSessions[slots[0]])
        try listing.setListing([session: getppid()])
        fixture.terminalManager.zmxLauncher = listing.launcher
        let router = fixture.router(for: box)
        router.confirmSocketAction = { _ in Issue.record("Unexpected compute approval"); return .deny }
        let offer = NotificationMessage.compute(.run(directory: Self.worktreePath, arguments: ["true"],
                                                      system: nil, architecture: nil, agentID: nil))
        guard case .error = await router.handleRequest(offer) else {
            Issue.record("An unverified process could submit work"); return
        }
        let start = try #require(ProcessIdentityReader.startTimeMicroseconds(ofPID: getpid()))
        await SocketServer.$requestPeer.withValue(.init(pid: getpid(), startTime: start)) {
            guard case .compute(.unavailable) = await router.handleRequest(offer) else {
                Issue.record("A healthy Mac accepted a compute offer"); return
            }
        }
    }

    @Test func onlyLiveShellAncestryGrantsWorktreeScope() async throws {
        let fixture = try RequestRouter()
        let (box, slots, sessions) = Self.fixture()
        let listing = try ZmxListFixture()
        defer { listing.remove() }
        let session = try #require(box.worktree.paneSessions[slots[0]])
        try listing.setListing([session: getppid()])
        fixture.terminalManager.zmxLauncher = listing.launcher
        let router = fixture.router(for: box)
        var confirmations = 0
        router.confirmSocketAction = { _ in confirmations += 1; return .deny }
        // A harmless validation error lets the test observe dispatch without creating a pane.
        let request = NotificationMessage.addPane(.init(path: Self.worktreePath, direction: .right, command: nil,
                                                       agentPrompt: "fixture", sourcePaneSessionName: sessions[0]))
        let start = try #require(ProcessIdentityReader.startTimeMicroseconds(ofPID: getpid()))
        await SocketServer.$requestPeer.withValue(.init(pid: getpid(), startTime: start)) {
            #expect(await router.handleRequest(request) == .error("an agent prompt requires an agent runtime"))
        }
        #expect(confirmations == 0)
        try listing.setListing([PaneSessionID(): getppid()])
        await SocketServer.$requestPeer.withValue(.init(pid: getpid(), startTime: start)) {
            #expect(await router.handleRequest(request) == .error(SocketApprovalPrompt.worktreeRefusal))
        }
        #expect(confirmations == 1)
    }

    @Test func rejectsHostReservationsOnWire() async throws {
        let (box, _, _) = Self.fixture()
        let router = try RequestRouter().router(for: box)
        var reserved = ManagedAgent(name: "fixture", provider: .codex, parent: nil, status: .starting)
        reserved.paneSlotID = PaneSlotID()
        reserved.paneSessionID = PaneSessionID()
        let path = Self.worktreePath
        let requests: [NotificationMessage] = [
            .addPane(.init(path: path, direction: .right, command: nil, managedAgent: reserved)),
            .createWorktree(.init(callerWorktree: path, worktreeName: "other", branchName: "other", existing: false,
                                  base: nil, command: nil, agentRuntime: .codex, agentPrompt: nil, operationID: nil, managedAgent: reserved))
        ]
        let before = box.state
        router.confirmSocketAction = { _ in Issue.record("Host reservations should be rejected immediately"); return .deny }
        await SocketServer.$requestPeer.withValue(.init(pid: nil, startTime: nil)) {
            for request in requests {
                #expect(await router.handleRequest(request) == .error("Pane and session reservations are host-managed."))
            }
        }
        #expect(box.state == before)
    }

    @Test func deniedManagedLaunchLeavesAgentStateAlone() async throws {
        let (box, _, _) = Self.fixture()
        let path = Self.worktreePath
        let agent = ManagedAgent(name: "existing", provider: .codex, parent: nil, status: .failed)
        box.state.repos[0].worktrees[0].agents = [agent]
        let router = try RequestRouter().router(for: box)
        router.confirmSocketAction = { _ in .deny }
        let before = box.state
        await SocketServer.$requestPeer.withValue(.init(pid: nil, startTime: nil)) {
            for request in [AgentControlRequest(action: .resume, callerWorktree: path, agentID: agent.id),
                            .init(action: .add, callerWorktree: path, name: "review", worktree: path, provider: .codex)] {
                #expect(await router.handleRequest(.agent(request)) == .error(SocketApprovalPrompt.worktreeRefusal))
            }
        }
        #expect(box.state == before)
    }

    @Test func confirmationBindsPaneSessionAndInput() async throws {
        let (box, slots, _) = Self.fixture()
        let router = try RequestRouter().router(for: box)
        router.confirmSocketAction = { prompt in
            #expect(prompt.reason.brief.contains("print fixture"))
            box.state.repos[0].worktrees[0].paneSessions[slots[0]] = PaneSessionID()
            return .once
        }
        await SocketServer.$requestPeer.withValue(.init(pid: nil, startTime: nil)) {
            let request = NotificationMessage.sendPane(path: Self.worktreePath, index: 1, text: "print fixture", pressEnter: true)
            #expect(await router.handleRequest(request) == .error("The target pane changed. Retry the request."))
        }
    }

    private static let remoteWorktreeStatus = NotificationMessage.remoteWorktree(
        target: "mac", request: .status(operationID: "op")
    )

    @Test("@spec ZMX-7.7: While a control request waits for the zmx session list, the host shall continue serving team inbox file I/O.")
    func sessionProbeLeavesInboxQueueFree() async throws {
        let fixture = try RequestRouter()
        let probe = try ZmxListFixture(blocked: true)
        try "name=live".write(to: probe.listing, atomically: true, encoding: .utf8)
        defer { probe.remove() }
        fixture.terminalManager.zmxLauncher = probe.launcher
        let router = fixture.router(for: Self.fixture().box)
        let inbox = Task.detached {
            try await probe.waitUntilStarted()
            try await OffMainIO.run { try probe.unblock() }
        }
        let names = try await router.agentSessionNames()
        try await inbox.value
        #expect(names == ["live"])
    }

    @Test("A Mac asks zmx again before it reports a pane's terminal as gone, although a list from before the pane is still cached.")
    func agentLivenessIgnoresTheCachedList() async throws {
        let fixture = try RequestRouter()
        let (box, slots, _) = Self.fixture()
        let listing = try ZmxListFixture()
        defer { listing.remove() }
        fixture.terminalManager.zmxLauncher = listing.launcher
        let router = fixture.router(for: box)
        try listing.setListing([:])
        #expect(try await router.agentSessionNames().isEmpty)
        try listing.setListing([try #require(box.worktree.paneSessions[slots[0]]): getppid()])
        #expect(try await router.agentSessionIsAlive(worktree: Self.worktreePath, slot: slots[0]))
    }

    @Test func endedAgentStopsWorkingOnMac() throws {
        let fixture = try RequestRouter()
        let router = fixture.router(for: Self.fixture().box)
        router.recordHookLiveness(runtime: .claude, event: .userPromptSubmit, sessionID: "conversation",
                                  paneSessionName: "graftty-aaaa1111", attentionReason: nil, subagentsRunning: false)
        #expect(router.agentRegistry.livenessBySession["graftty-aaaa1111"] == .busy)
        router.agentSessionEnded(paneSessionName: "graftty-aaaa1111")
        #expect(router.agentRegistry.livenessBySession["graftty-aaaa1111"] == nil)
    }

    @Test func routesParentMCPRequestsToAppOwnedService() async throws {
        let fixture = try RequestRouter()
        let (box, _, _) = Self.fixture()
        let router = fixture.router(for: box)
        let service = MCPConnectionSupervisor(directory: fixture.directory) { _, ready in
            await ready(); try await Task.sleep(for: .seconds(30))
        }
        router.parentMCPConnections = service
        let configuration = MCPConnectionConfiguration(provider: "fixture", operationID: UUID(), policyPath: "/policy.json")
        let response = await router.handleRequest(.mcpConnection(.start(configuration)))
        guard case .mcpConnections(let statuses) = response else { Issue.record("MCP start was not routed"); return }
        #expect(statuses.first?.configuration == configuration)
        _ = await router.handleRequest(.mcpConnection(.stop(provider: "fixture", operationID: configuration.operationID)))
        await service.shutdown()
        #expect(await router.handleRequest(.mcpConnection(.list)) == .mcpConnections([]))
    }

    @Test("fire-and-forget messages produce no request response")
    func fireAndForgetMessagesReturnNil() async throws {
        let router = try RequestRouter()
        let (box, _, _) = Self.fixture()
        #expect(await router.route(.notify(path: Self.worktreePath, text: "Hi"), box) == nil)
        #expect(await router.route(.clear(path: Self.worktreePath), box) == nil)
        // The request path must not apply the notification itself.
        #expect(box.worktree.attention == nil)
    }

    @Test("capability probes answer ok")
    func capabilityProbesAnswerOK() async throws {
        let router = try RequestRouter()
        let (box, _, _) = Self.fixture()
        for probe: NotificationMessage in [
            .agentPromptStagingCapability, .worktreeBaseCapability,
            .worktreeCreateIdempotencyCapability, .remoteWorktreeCapability,
            .worktreeRemoveCapability, .worktreePinnedRemovalCapability, .worktreePinCapability,
        ] {
            #expect(await router.route(probe, box) == .ok)
        }
        #expect(await router.route(.capabilities, box)
            == .capabilities(ControlCapability.allCases.map(\.rawValue)))
    }

    @Test("listPanes reports untracked and non-running worktrees as errors")
    func listPanesErrors() async throws {
        let router = try RequestRouter()
        let (running, _, _) = Self.fixture()
        #expect(await router.route(.listPanes(path: "/elsewhere"), running) == .error("not tracked"))
        let (closed, _, _) = Self.fixture(state: .closed)
        #expect(await router.route(.listPanes(path: Self.worktreePath), closed) == .error("worktree not running"))
    }

    @Test("listPanes numbers panes in tree order and marks focus")
    func listPanesReportsPanes() async throws {
        let router = try RequestRouter()
        let (box, panes, _) = Self.fixture()
        box.state.repos[0].worktrees[0].focusedPaneSlotID = panes[1]
        guard case .paneList(let list)? = await router.route(.listPanes(path: Self.worktreePath), box) else {
            Issue.record("expected a pane list")
            return
        }
        #expect(list.map(\.id) == [1, 2])
        #expect(list.map(\.focused) == [false, true])
    }

    @Test("showPane reports zmx, tracking, state, and pane errors in guard order")
    func showPaneErrors() async throws {
        let router = try RequestRouter()
        let (running, _, _) = Self.fixture()
        #expect(await router.route(.showPane(path: "/elsewhere", index: 1, lines: 10), running)
            == .error("zmx unavailable"))
        router.terminalManager.zmxLauncher = ZmxLauncher(
            executable: URL(fileURLWithPath: "/usr/bin/false"),
            zmxDir: router.directory.appendingPathComponent("zmx")
        )
        #expect(await router.route(.showPane(path: "/elsewhere", index: 1, lines: 10), running)
            == .error("not tracked"))
        let (closed, _, _) = Self.fixture(state: .closed)
        #expect(await router.route(.showPane(path: Self.worktreePath, index: 1, lines: 10), closed)
            == .error("worktree not running"))
        #expect(await router.route(.showPane(path: Self.worktreePath, index: 3, lines: 10), running)
            == .error("no pane with id 3 in this worktree"))
        running.state.repos[0].worktrees[0].paneSessions = [:]
        #expect(await router.route(.showPane(path: Self.worktreePath, index: 1, lines: 10), running)
            == .error("pane has no session"))
    }

    @Test("showPane tails the addressed pane's zmx history and reports zmx failures")
    func showPaneReadsAddressedSession() async throws {
        let router = try RequestRouter()
        let (box, _, sessions) = Self.fixture()
        // `zmx history <session>` prints two lines and then the session it
        // was asked for; the second pane's session fails like a dead zmx.
        let script = router.directory.appendingPathComponent("fake-zmx")
        try """
        #!/bin/sh
        [ "$1" = history ] || exit 64
        if [ "$2" = "\(sessions[1])" ]; then echo "session ended" >&2; exit 3; fi
        printf 'first\\nsecond\\n%s\\n' "$2"
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        router.terminalManager.zmxLauncher = ZmxLauncher(
            executable: script,
            zmxDir: router.directory.appendingPathComponent("zmx")
        )

        #expect(await router.route(.showPane(path: Self.worktreePath, index: 1, lines: 2), box)
            == .paneShow("second\n\(sessions[0])\n"))
        #expect(await router.route(.showPane(path: Self.worktreePath, index: 2, lines: 2), box)
            == .error("zmx history failed: zmx history failed: session ended"))
    }

    @Test("Mac platform dispatch answers remote routing itself and leaves team replies to the shared core")
    func platformDispatchHasNoRoutingStubs() async throws {
        let router = try RequestRouter()
        let (box, _, _) = Self.fixture()
        #expect(await router.paneDispatch(.reconnectRemoteClient(target: "mac"), box)
            == .error("Unknown or disconnected viewing Mac 'mac'. Connected clients: none"))
        #expect(await router.paneDispatch(Self.remoteWorktreeStatus, box)
            == .error("Unknown or disconnected host 'mac'. Connected hosts: none"))
        #expect(await router.paneDispatch(
            .teamReply(callerWorktree: Self.worktreePath, messageID: "m", text: "t", priority: .normal), box
        ) == .error("This request is not handled by the Mac app"))
    }

    @Test("the router answers remote and reply messages through the production path")
    func routerPreRoutesBeforePaneDispatch() async throws {
        let router = try RequestRouter()
        let (box, _, _) = Self.fixture()
        #expect(await router.route(.reconnectRemoteClient(target: "mac"), box)
            == .error("Unknown or disconnected viewing Mac 'mac'. Connected clients: none"))
        #expect(await router.route(Self.remoteWorktreeStatus, box)
            == .error("Unknown or disconnected host 'mac'. Connected hosts: none"))
        // The shared core's reply handler rejects an unknown message.
        guard case .error(let replyError)? = await router.route(
            .teamReply(callerWorktree: Self.worktreePath, messageID: "m", text: "t", priority: .normal), box
        ) else {
            Issue.record("expected the team reply handler to reject an unknown message")
            return
        }
        #expect(replyError != "This request is not handled by the Mac app")
    }

    /// A connected peer that records forwarded sends and lists one member.
    @MainActor
    private final class FakePeer {
        let device = RemoteDeviceID(value: "peer-device")
        var sent: [RemoteTeamRequest] = []

        func connect(_ router: RemoteTeamRouter) {
            router.register(deviceID: device, connectionID: UUID(), label: "Studio") { [self] data in
                let request = try JSONDecoder().decode(RemoteTeamRequest.self, from: data)
                let response: RemoteTeamResponse
                if case .list = request {
                    response = .members([TeamListMember(name: "api", branch: "main", worktreePath: "/Users/peer/api",
                                                        isMainWorktree: true, isRunning: true)])
                } else {
                    await MainActor.run { sent.append(request) }
                    response = .ok
                }
                return try JSONEncoder().encode(response)
            }
        }
    }

    @Test("graftty-mac team sends and messages forward to the connected peer through the shared core")
    func remoteTeamSendForwardsToPeer() async throws {
        let router = try RequestRouter()
        let peer = FakePeer()
        peer.connect(router.remoteTeamRouter)
        let (box, _, _) = Self.fixture()
        let address = "graftty-mac://peer-device/Users/peer/api"
        #expect(await router.route(.teamSend(callerWorktree: Self.worktreePath, callerAgentID: "codex-test",
            recipient: address, text: "hello", priority: .urgent), box) == .ok)
        #expect(await router.route(.teamSend(callerWorktree: Self.worktreePath, recipient: address, text: "hi", priority: .normal), box) == .ok)
        #expect(peer.sent == [
            .send(senderWorktree: Self.worktreePath, senderAgentID: "codex-test", recipientWorktree: "/Users/peer/api",
                  recipientSuffix: nil, text: "hello", priority: .urgent),
            .send(senderWorktree: Self.worktreePath, senderAgentID: nil, recipientWorktree: "/Users/peer/api",
                  recipientSuffix: nil, text: "hi", priority: .normal),
        ])
    }

    @Test("@spec TEAM-1.1: When Graftty starts, the application shall make Agent Teams available without an enable switch, including for users who previously disabled them.")
    func legacyAgentTeamsOptOutIsIgnored() async throws {
        let legacyKey = "agentTeamsEnabled"
        let previous = UserDefaults.standard.object(forKey: legacyKey)
        UserDefaults.standard.set(false, forKey: legacyKey)
        defer {
            if let previous {
                UserDefaults.standard.set(previous, forKey: legacyKey)
            } else {
                UserDefaults.standard.removeObject(forKey: legacyKey)
            }
        }
        let router = try RequestRouter()
        let (box, _, _) = Self.fixture()
        guard case .teamList(_, let members)? = await router.route(.teamList(callerWorktree: Self.worktreePath), box) else {
            Issue.record("a saved Agent Teams opt-out must not disable team requests")
            return
        }
        #expect(members.contains { $0.worktreePath == Self.worktreePath })
    }

    @Test("team lists through the router include the connected peer's members")
    func teamListIncludesRemoteMembers() async throws {
        let router = try RequestRouter()
        FakePeer().connect(router.remoteTeamRouter)
        let (box, _, _) = Self.fixture()
        guard case .teamList(_, let members)? = await router.route(.teamList(callerWorktree: Self.worktreePath), box) else {
            Issue.record("expected a team list")
            return
        }
        #expect(members.map(\.name).contains("Studio/api"))
        #expect(members.contains { $0.worktreePath == Self.worktreePath })
        // A scoped member query is not enriched.
        guard case .teamList(_, let scoped)? = await router.route(
            .teamMembers(callerWorktree: Self.worktreePath, worktree: Self.worktreePath, repo: nil), box
        ) else {
            Issue.record("expected a scoped team list")
            return
        }
        #expect(!scoped.map(\.name).contains("Studio/api"))
    }

    @Test("unknown worktree operation IDs report expiry")
    func unknownOperationStatusErrors() async throws {
        let router = try RequestRouter()
        let (box, _, _) = Self.fixture()
        #expect(await router.route(.worktreeCreateStatus(operationID: "missing"), box)
            == .error("unknown or expired worktree creation operation"))
        #expect(await router.route(.worktreeRemoveStatus(operationID: "missing"), box)
            == .error("unknown or expired worktree removal operation"))
    }

    // MARK: - graftty open

    /// Records what the host would open instead of opening it.
    @MainActor
    private final class OpenRecorder {
        private(set) var urls: [URL] = []
        private(set) var documents: [String] = []
        var opener: LocalResourceOpener {
            LocalResourceOpener { [self] target in
                switch target {
                case .web(let url): urls.append(url)
                case .document(let document): documents.append(try document.snapshot().filename)
                }
            }
        }
    }

    /// Makes one client lead a pane and returns the client ID and its ownership epoch.
    private static func lead(_ session: String, in store: SessionDisplayOwnershipStore,
                             as device: RemoteDeviceID?) throws -> UInt64 {
        let client = DisplayClientID(device.map { "ssh-\($0.value)-\(UUID().uuidString)" } ?? "local")
        let grid = try DisplayGrid(cols: 80, rows: 24)
        _ = store.attachClient(sessionName: session, clientID: client, kind: .mac, role: .interactive, visible: true,
                               grid: grid, opensLinks: device != nil)
        return store.claimOwner(sessionName: session, clientID: client, kind: .mac, grid: grid).snapshot.epoch
    }

    @Test("@spec PORTS-5.74: When graftty open runs in a pane, the host shall either open the resource itself or store it for the device that controls the pane, never both, and shall mark a stored offer with that device's current turn at the pane.")
    func openEitherOpensHereOrStoresTheOffer() async throws {
        let fixture = try RequestRouter()
        let (box, _, sessions) = Self.fixture()
        let router = fixture.router(for: box)
        let ownership = SessionDisplayOwnershipStore(), offers = RemoteOpenStore(), recorder = OpenRecorder()
        fixture.terminalManager.displayOwnershipStore = ownership
        router.openStore = offers
        router.resourceOpener = recorder.opener
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("report".utf8).write(to: file)
        let url = try #require(URL(string: "https://example.com/report"))
        func open(_ target: String) async -> ResponseMessage? {
            await router.handlePaneRequest(.offerResource(path: "", target: target, paneSessionName: sessions[0]))
        }

        _ = try Self.lead(sessions[0], in: ownership, as: nil)
        #expect(await open(url.absoluteString) == .ok)
        #expect(await open(file.path) == .ok)
        #expect(recorder.urls == [url])
        #expect(recorder.documents == [file.lastPathComponent])
        #expect(await offers.list(worktree: Self.worktreePath).isEmpty)

        let laptop = RemoteDeviceID(value: "laptop-\(UUID().uuidString)")
        let epoch = try Self.lead(sessions[0], in: ownership, as: laptop)
        #expect(await open(url.absoluteString) == .ok)
        #expect(await open(file.path) == .ok)
        #expect(recorder.urls.count == 1)
        #expect(recorder.documents.count == 1)
        let stored = await offers.list(worktree: Self.worktreePath, deviceID: laptop)
        #expect(stored.map(\.url) == [url, nil])
        #expect(stored.allSatisfy { $0.browserOwnerDeviceID == laptop && $0.controlEpoch == epoch && $0.paneSessionName == sessions[0] })
    }

    @Test func openSendsOnlyTheWorktreesOwnPortsToAnotherDevice() async throws {
        let fixture = try RequestRouter()
        let (box, _, sessions) = Self.fixture()
        let router = fixture.router(for: box)
        let ownership = SessionDisplayOwnershipStore(), offers = RemoteOpenStore(), recorder = OpenRecorder()
        fixture.terminalManager.displayOwnershipStore = ownership
        router.openStore = offers
        router.resourceOpener = recorder.opener
        let binding = PortBinding(port: 3000, scope: .loopback, processName: "test", pid: getpid(), host: "127.0.0.1")
        router.worktreeListeners = WorktreeListeners(find: { path in
            path == Self.worktreePath ? .init(worktreeID: UUID(), bindings: [binding]) : nil
        })
        func open(_ port: Int) async -> ResponseMessage? {
            await router.handlePaneRequest(.offerResource(path: "", target: "http://localhost:\(port)/", paneSessionName: sessions[0]))
        }
        let laptop = RemoteDeviceID(value: "laptop-\(UUID().uuidString)")
        defer { BrowserTunnelApprovalStore.shared.revoke(deviceID: laptop) }
        _ = try Self.lead(sessions[0], in: ownership, as: laptop)
        #expect(await open(5432) == .error("Port 5432 isn’t part of this worktree. Start the server in this worktree, then try again."))
        #expect(await open(3000) == .ok)
        #expect(await offers.list(worktree: Self.worktreePath, deviceID: laptop).map(\.url?.port) == [3000])
        #expect(recorder.urls.isEmpty)

        _ = try Self.lead(sessions[0], in: ownership, as: nil)
        #expect(await open(5432) == .ok, "this host can open any link of its own")
        #expect(recorder.urls.map(\.port) == [5432])
    }

    @Test func openSendsNothingIfAnotherDeviceTakesThePaneMeanwhile() async throws {
        let fixture = try RequestRouter()
        let (box, _, sessions) = Self.fixture()
        let router = fixture.router(for: box)
        let ownership = SessionDisplayOwnershipStore(), offers = RemoteOpenStore()
        fixture.terminalManager.displayOwnershipStore = ownership
        router.openStore = offers
        let laptop = RemoteDeviceID(value: "laptop-\(UUID().uuidString)"), desktop = RemoteDeviceID(value: "desktop-\(UUID().uuidString)")
        defer { BrowserTunnelApprovalStore.shared.revoke(deviceID: laptop) }
        let binding = PortBinding(port: 3000, scope: .loopback, processName: "test", pid: getpid(), host: "127.0.0.1")
        router.worktreeListeners = WorktreeListeners(find: { _ in
            await MainActor.run { _ = try? Self.lead(sessions[0], in: ownership, as: desktop) }
            return .init(worktreeID: UUID(), bindings: [binding])
        })
        _ = try Self.lead(sessions[0], in: ownership, as: laptop)
        #expect(await router.handlePaneRequest(.offerResource(path: "", target: "http://localhost:3000/", paneSessionName: sessions[0]))
            == .error("Another device took control of this pane. Try again."))
        #expect(await offers.list(worktree: Self.worktreePath).isEmpty)
        #expect(!BrowserTunnelApprovalStore.shared.isApproved(deviceID: laptop, host: "localhost", port: 3000))
    }

    @Test("@spec PORTS-5.75: If graftty open names an address that the device controlling the pane can't open, then the host shall refuse it without opening it and explain the address, asking for localhost in place of 0.0.0.0 or [::].", arguments: [
        ("http://0.0.0.0:3000/docs", "http://localhost:3000/docs"), ("http://[::]:3000", "http://localhost:3000"), ("http://169.254.10.1/", nil),
        ("http://0:3000/docs", "http://localhost:3000/docs"), ("http://[::ffff:0:0]:3000", "http://localhost:3000"), ("http://2852039166/", nil)
    ] as [(String, String?)])
    func openExplainsABlockedAddress(target: String, replacement: String?) async throws {
        let fixture = try RequestRouter()
        let (box, _, sessions) = Self.fixture()
        let router = fixture.router(for: box)
        let ownership = SessionDisplayOwnershipStore(), offers = RemoteOpenStore(), recorder = OpenRecorder()
        fixture.terminalManager.displayOwnershipStore = ownership
        router.openStore = offers
        router.resourceOpener = recorder.opener
        _ = try Self.lead(sessions[0], in: ownership, as: RemoteDeviceID(value: "laptop"))
        guard case .error(let message)? = await router.handlePaneRequest(
            .offerResource(path: "", target: target, paneSessionName: sessions[0])) else {
            Issue.record("The address was accepted")
            return
        }
        #expect(!message.contains("file"))
        if let replacement { #expect(message.contains(replacement)) } else { #expect(!message.contains("localhost")) }
        #expect(recorder.urls.isEmpty)
        #expect(await offers.list(worktree: Self.worktreePath).isEmpty)
    }

    @Test("@spec PORTS-5.76: When a paired Mac asks its host to open a link instead, the host shall open only an unexpired link that was offered to that Mac from a pane it still controls.")
    func hostOpensALinkTheMacCouldNot() async throws {
        let fixture = try RequestRouter()
        let (box, _, sessions) = Self.fixture()
        let router = fixture.router(for: box)
        let ownership = SessionDisplayOwnershipStore(), offers = RemoteOpenStore(), recorder = OpenRecorder()
        fixture.terminalManager.displayOwnershipStore = ownership
        router.openStore = offers
        router.resourceOpener = recorder.opener
        let laptop = RemoteDeviceID(value: "laptop"), other = RemoteDeviceID(value: "other")
        let url = try #require(URL(string: "https://example.com/report"))
        _ = try Self.lead(sessions[0], in: ownership, as: laptop)
        #expect(await router.handlePaneRequest(.offerResource(path: "", target: url.absoluteString, paneSessionName: sessions[0])) == .ok)
        let id = try #require(await offers.list(worktree: Self.worktreePath).first).id

        for (id, path, device) in [(UUID(), Self.worktreePath, laptop), (id, "/other", laptop), (id, Self.worktreePath, other)] {
            await #expect(throws: RemoteOpenStore.Failure.self) { try await router.openOfferedLink(id: id, worktree: path, for: device) }
        }
        #expect(recorder.urls.isEmpty)
        try await router.openOfferedLink(id: id, worktree: Self.worktreePath, for: laptop)
        #expect(recorder.urls == [url])

        _ = try Self.lead(sessions[0], in: ownership, as: other)
        await #expect(throws: RemoteOpenStore.Failure.self) {
            try await router.openOfferedLink(id: id, worktree: Self.worktreePath, for: laptop)
        }
        #expect(recorder.urls == [url])
    }
}
