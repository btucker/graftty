import Foundation
import SwiftUI
import Testing
@testable import Graftty
@testable import GrafttyKit
import GrafttyProtocol

@MainActor
@Suite("@spec AGENT-3.66: When a pane send targets a pane with a recorded open prompt, the application shall refuse it and type nothing.")
struct SendPanePromptGuardTests {
    enum Prompt: CaseIterable {
        case shown, dismissed
    }

    @Test(arguments: Prompt.allCases)
    func refusesThroughTheSurface(prompt: Prompt) async throws {
        let fixture = try Fixture(prompt: prompt)
        let backend = try fixture.attachSurface()

        #expect(await fixture.send("1") == .error(Self.refusal))
        #expect(backend.writes.isEmpty)
    }

    @Test(arguments: Prompt.allCases)
    func refusesWithoutASurface(prompt: Prompt) async throws {
        let fixture = try Fixture(prompt: prompt)

        #expect(await fixture.send("1") == .error(Self.refusal))
        #expect(fixture.zmxCalls == nil)
    }

    @Test func sendsThroughTheSurfaceWithNoPrompt() async throws {
        let fixture = try Fixture(prompt: nil)
        let backend = try fixture.attachSurface()

        #expect(await fixture.send("pnpm test") == .ok)
        #expect(backend.writes == [Data("pnpm test\r".utf8)])
    }

    @Test func sendsWithoutASurfaceWithNoPrompt() async throws {
        let fixture = try Fixture(prompt: nil)

        #expect(await fixture.send("pnpm test") == .ok)
        #expect(fixture.zmxCalls == "send \(fixture.sessionName) pnpm test\r")
    }

    @Test func aPromptInAnotherPaneDoesNotBlockTheSend() async throws {
        let fixture = try Fixture(prompt: .shown)

        #expect(await fixture.send("pnpm test", to: 2) == .ok)
        #expect(fixture.zmxCalls != nil)
    }

    @Test func refusesAPromptThatArrivesWithThePendingHandoff() async throws {
        let fixture = try Fixture(prompt: nil)

        let response = await fixture.route("1") { fixture.openPrompt(); return .saved }

        #expect(response == .error(Self.refusal))
        #expect(fixture.zmxCalls == nil)
    }

    @Test func refusesWhenPendingPromptsCannotBeChecked() async throws {
        let fixture = try Fixture(prompt: nil)

        let response = await fixture.route("1") { .readFailed }

        #expect(response == .error("Could not check whether the agent in this pane is waiting for an answer. Try again."))
        #expect(fixture.zmxCalls == nil)
    }

    @Test func sendsWhenTheEventsWereAppliedButNotSaved() async throws {
        let fixture = try Fixture(prompt: nil)

        #expect(await fixture.route("pnpm test") { .saveFailed } == .ok)
        #expect(fixture.zmxCalls == "send \(fixture.sessionName) pnpm test\r")
    }

    @Test func refusesAnUnsavedPrompt() async throws {
        let fixture = try Fixture(prompt: nil)

        let response = await fixture.route("1") { fixture.openPrompt(); return .saveFailed }

        #expect(response == .error(Self.refusal))
        #expect(fixture.zmxCalls == nil)
    }

    @Test(arguments: [AttentionDrainOutcome.readFailed, .saveFailed])
    func answersAndLaunchesStillNeedASave(outcome: AttentionDrainOutcome) async throws {
        let fixture = try Fixture(prompt: nil)
        let question = fixture.askQuestion()

        let response = await fixture.answer("Hold", to: question) { outcome }

        #expect(response == AttentionPaneInput.unreadPrompts)
        #expect(fixture.zmxCalls == nil)
        #expect(await fixture.launchSeesCurrentTurn { outcome } == false)
    }

    @Test func refusesWhenTheProviderCannotBeRead() async throws {
        let fixture = try Fixture(prompt: nil)
        fixture.onRefresh = { _ in false }

        #expect(await fixture.send("1")
            == .error("Codex did not respond, so Graftty could not check whether it is waiting for an answer. Nothing was typed. Try again."))
        #expect(fixture.zmxCalls == nil)
    }

    @Test func refusesAPromptThatTheProviderReports() async throws {
        let fixture = try Fixture(prompt: nil)
        fixture.onRefresh = { [unowned fixture] pane in
            if pane == fixture.sessionName { fixture.openPrompt() }
            return true
        }

        #expect(await fixture.send("1") == .error(Self.refusal))
        #expect(fixture.zmxCalls == nil)
    }

    @Test func readsTheProviderAfterTheWaitingEvents() async throws {
        let fixture = try Fixture(prompt: nil)
        var asks = false
        fixture.onRefresh = { [unowned fixture] _ in
            if asks { fixture.openPrompt() }
            return true
        }

        let response = await fixture.route("1") { asks = true; return .saved }

        #expect(response == .error(Self.refusal))
        #expect(fixture.zmxCalls == nil)
    }

    @Test(arguments: Prompt.allCases)
    func sendsOnceTheProviderReportsThatThePromptEnded(prompt: Prompt) async throws {
        let fixture = try Fixture(prompt: prompt)
        fixture.onRefresh = { [unowned fixture] _ in fixture.endPrompt(); return true }

        #expect(await fixture.send("pnpm test") == .ok)
        #expect(fixture.zmxCalls == "send \(fixture.sessionName) pnpm test\r")
    }

    enum PromptEnd: CaseIterable {
        case approvedAndStillRunning, declined, agentExited
    }

    @Test(arguments: PromptEnd.allCases)
    func sendsAgainOnceThePromptEnds(_ end: PromptEnd) async throws {
        let fixture = try Fixture(prompt: .shown)
        try await fixture.followPrompt(status: "waiting", agentRuns: true)
        #expect(await fixture.send("1") == .error(Self.refusal))

        switch end {
        case .approvedAndStillRunning: try await fixture.followPrompt(status: "busy", agentRuns: true)
        case .declined: try await fixture.followPrompt(status: "idle", agentRuns: true)
        case .agentExited: try await fixture.followPrompt(status: "waiting", agentRuns: false)
        }

        #expect(await fixture.send("pnpm test") == .ok)
        #expect(fixture.zmxCalls == "send \(fixture.sessionName) pnpm test\r")
    }

    @Test func doesNotSendToThePaneThatTookTheIndexDuringTheCheck() async throws {
        let fixture = try Fixture(prompt: nil)

        let response = await fixture.route("pnpm test") { fixture.closeFirstPane(); return .saved }

        #expect(response == .error("The target pane changed. Retry the request."))
        #expect(fixture.zmxCalls == nil)
    }

    @Test func doesNotSendOnceTheRequestExpiredDuringTheCheck() async throws {
        let fixture = try Fixture(prompt: nil)

        let response = await SocketServer.$requestIsActive.withValue({ false }) {
            await fixture.route("pnpm test") { .saved }
        }

        #expect(response == .error("The socket request expired."))
        #expect(fixture.zmxCalls == nil)
    }

    @Test func anAnswerIsTypedBeforeItsCheckedQuestionCanChange() async throws {
        let fixture = try Fixture(prompt: nil)
        let question = fixture.askQuestion()
        var drains = 0, refreshes = 0
        fixture.onRefresh = { [unowned fixture] _ in
            refreshes += 1
            if refreshes > 1 { fixture.clearQuestion() }
            return true
        }

        let response = await fixture.answer("Hold", to: question) {
            drains += 1
            if drains > 1 { fixture.clearQuestion() }
            return .saved
        }

        #expect(response == .ok)
        #expect(fixture.questionIsPending)
        #expect(fixture.zmxCalls?.contains("Hold") == true)
    }

    private static let refusal = "The agent in this pane is waiting for an answer. Answer it in Graftty."

    @MainActor
    private final class Fixture {
        private static let path = "/repo/feature"
        private let directory: URL
        private let calls: URL
        private let pane = PaneSlotID()
        private let manager = TerminalManager(socketPath: "/tmp/graftty-send-pane-prompt-guard.sock")
        private let harness = SurfaceHandleTestHarness(surface: fakeSurface())
        private let agentIsRunning = Flag()
        private let monitor: OpenPromptMonitor
        private var state: AppState
        let sessionName: String
        /// Stands in for reading the prompts of the provider that runs in the named pane.
        var onRefresh: @MainActor (String) async -> Bool = { _ in true }

        init(prompt: Prompt?) throws {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("send-pane-prompt-guard-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            calls = directory.appendingPathComponent("calls")
            monitor = OpenPromptMonitor(
                sessionsDirectory: directory.appendingPathComponent("sessions"),
                presence: TeamPresenceStorage(rootDirectory: directory.appendingPathComponent("teams")),
                startTime: { [agentIsRunning] _ in agentIsRunning.value ? 1_000_000 : nil })
            let executable = directory.appendingPathComponent("zmx")
            try "#!/bin/sh\nprintf '%s' \"$*\" >> '\(calls.path)'\n"
                .write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
            manager.zmxLauncher = ZmxLauncher(executable: executable, zmxDir: directory)

            let other = PaneSlotID(), session = PaneSessionID()
            sessionName = ZmxLauncher.sessionName(for: session)
            var worktree = WorktreeEntry(path: Self.path, branch: "feature", state: .running)
            worktree.splitTree = SplitTree(root: .split(.init(
                direction: .horizontal, ratio: 0.5, left: .leaf(pane), right: .leaf(other))))
            worktree.paneSessions = [pane: session, other: PaneSessionID()]
            state = AppState(repos: [RepoEntry(path: "/repo", displayName: "repo", worktrees: [worktree])])
            if prompt != nil { openPrompt() }
            if prompt == .dismissed { state.repos[0].worktrees[0].acknowledgeAttention() }
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        var zmxCalls: String? { try? String(contentsOf: calls, encoding: .utf8) }

        func openPrompt() {
            state.repos[0].worktrees[0].setAttention(
                Attention(text: "Claude needs permission", timestamp: Date(), source: .agentStop,
                          providerSessionKey: "claude:session:session"), pane: pane)
        }

        func endPrompt() {
            state.repos[0].worktrees[0].clearAgentStopAttention(providerSessionKey: "claude:session:session")
        }

        /// Applies what Claude's session status and process show some time after the prompt.
        func followPrompt(status: String, agentRuns: Bool) async throws {
            let sessions = directory.appendingPathComponent("sessions")
            try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
            let asked = Date()
            let row: [String: Any] = [
                "pid": 4242, "sessionId": "session", "status": status,
                "startedAt": 2000, "statusUpdatedAt": (asked.timeIntervalSince1970 + 5) * 1000]
            try JSONSerialization.data(withJSONObject: row).write(to: sessions.appendingPathComponent("4242.json"))
            agentIsRunning.set(agentRuns)
            state.endPrompts(observed: await monitor.observations(in: state, now: asked + 10))
        }

        func closeFirstPane() {
            let tree = state.repos[0].worktrees[0].splitTree
            state.repos[0].worktrees[0].splitTree = tree.removing(pane)
        }

        func attachSurface() throws -> FakeSurfaceHandleZmxBackend {
            let backend = FakeSurfaceHandleZmxBackend()
            let handle = try #require(SurfaceHandle(
                terminalID: pane, app: fakeApp(), worktreePath: Self.path,
                socketPath: "/tmp/graftty-send-pane-prompt-guard.sock",
                zmxSpawnConfiguration: testSurfaceHandleSpawnConfiguration(),
                surfaceFactory: harness.factory,
                zmxBackendFactory: { _, _, _, _ in backend }))
            manager.insertSurfaceForTesting(handle, for: pane)
            return backend
        }

        var questionIsPending: Bool { state.repos[0].worktrees[0].unseenAgentStop?.question != nil }

        func askQuestion() -> SidebarAttentionOccurrence {
            let stop = SidebarAgentStop(
                agentName: "Claude", stoppedAt: Date(),
                recap: AttentionRecap(title: "Release", completed: "Found it.", next: "Decide.", need: "Hold or ship?"),
                paneSlotID: pane.id.uuidString, providerSessionKey: "claude:session:session")
            state.repos[0].worktrees[0].unseenAgentStop = stop
            return stop.occurrence
        }

        func clearQuestion() { state.repos[0].worktrees[0].unseenAgentStop = nil }

        func answer(_ text: String, to question: SidebarAttentionOccurrence,
                    drain: @escaping @MainActor () async -> AttentionDrainOutcome) async -> WorktreeManagementResponse {
            await AttentionAnswerDelivery.deliver(
                worktreeID: Self.path, paneID: sessionName, occurrence: question, text: text, platform: makeRouter(drain: drain))
        }

        /// An agent launch reads the caller's turn only after this succeeds.
        func launchSeesCurrentTurn(drain: @escaping @MainActor () async -> AttentionDrainOutcome) async -> Bool {
            await makeRouter(drain: drain).drainAttentionHandoff()
        }

        func send(_ text: String, to index: Int = 1) async -> ResponseMessage? {
            await route(text, to: index) { .saved }
        }

        func route(_ text: String, to index: Int = 1, drain: @escaping @MainActor () async -> AttentionDrainOutcome) async -> ResponseMessage? {
            await makeRouter(drain: drain)
                .handleRequest(.sendPane(path: Self.path, index: index, text: text, pressEnter: true))
        }

        /// `drain` stands in for applying the hook files that are waiting when the request arrives.
        private func makeRouter(drain: @escaping @MainActor () async -> AttentionDrainOutcome) -> SocketRequestRouter {
            let inbox = TeamInbox(rootDirectory: directory.appendingPathComponent("inbox"))
            let branches = RemoteBranchStore()
            let router = SocketRequestRouter(
                appState: Binding(get: { self.state }, set: { self.state = $0 }),
                terminalManager: manager,
                teamInbox: inbox,
                teamEventDispatcher: TeamEventDispatcher(
                    inbox: inbox, preferencesProvider: { TeamEventRoutingPreferences() }, templateProvider: { "" }),
                worktreeMonitor: WorktreeMonitor(),
                statsStore: WorktreeStatsStore(),
                prStatusStore: PRStatusStore(remoteBranchStore: branches),
                worktreeCreations: CLIWorktreeCreationStore(),
                worktreeRemovals: CLIWorktreeRemovalStore(),
                remoteBranchStore: branches,
                agentRegistry: ClaudeSessionRegistry(),
                remoteMacsModel: RemoteMacsModel(
                    store: RemoteMacStore(storeURL: directory.appendingPathComponent("remotes.json")),
                    socketApprovals: .init(defaults: nil)),
                remoteTeamRouter: RemoteTeamRouter())
            router.drainPendingAttention = drain
            router.refreshCodexPrompts = onRefresh
            router.contextHandoff = AttentionFileHandoff(rootDirectory: directory.appendingPathComponent("attention"))
            return router
        }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = true
        var value: Bool { lock.withLock { stored } }
        func set(_ value: Bool) { lock.withLock { stored = value } }
    }
}
