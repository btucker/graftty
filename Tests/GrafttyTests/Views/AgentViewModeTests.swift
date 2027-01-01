import Testing
@testable import GrafttyKit
import GrafttyProtocol
@testable import GrafttyCommandUI
import SwiftUI
import AppKit
import Observation
@testable import Graftty

@MainActor
struct AgentViewModeTests {
    private func worktree(provider: TeamHookRuntime = .codex, path: String = "/repo/chat") -> (WorktreeEntry, PaneSlotID) {
        let slot = PaneSlotID()
        var entry = WorktreeEntry(path: path, branch: "chat", state: .running,
                                  splitTree: SplitTree(root: .leaf(slot)))
        var agent = ManagedAgent(name: "Agent", provider: provider, parent: nil)
        agent.paneSlotID = slot
        agent.providerSessionID = "thread-1"
        entry.agents = [agent]
        entry.paneSessions = [slot: PaneSessionID()]
        let group = WorkspaceLayout<PaneSlotID>.Group(sessions: [slot], selected: slot)
        entry.workspaceLayout = WorkspaceLayout(root: .group(group.id), groups: [group])
        entry.focusedPaneSlotID = slot
        return (entry, slot)
    }

    private func hosted(_ view: some View) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: -10000, y: -10000, width: 900, height: 600),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.orderFront(nil)
        return window
    }

    private func settle(_ window: NSWindow) async throws {
        for _ in 0..<5 {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    @Test func localNeedsAttentionCanAttachToTheAskingAgent() throws {
        let (entry, slot) = worktree(provider: .antigravity)
        let session = ZmxLauncher.sessionName(for: try #require(entry.paneSessions[slot]))
        let row = sidebarLocalWorktree(entry, repo: .init(path: "/repo", displayName: "Repo"),
            owner: .init(deviceID: .init(value: "local"), deviceLabel: "Mac", relayDepth: 0),
            displayName: "Chat", titles: [:], liveness: [:], prBadge: nil)
        #expect(row.chatAgent(session: session)?.id == entry.agents.first?.id)
    }

    @Test("@spec AGENT-6.183: When a supported running agent tab changes between Chat and Terminal on Mac or GrafttyMobile, the application shall keep the same tab, terminal session, provider process, assignment, and conversation in both directions.")
    func switchingViewsKeepsTheTabItsSessionAndItsAgent() async throws {
        let (original, slot) = worktree()
        var entry = original
        let views = scratchAgentViews(.terminal)
        let view = WorkspaceContentView(
            terminalManager: TerminalManager(socketPath: "/tmp/graftty-view-mode-test.sock"),
            worktree: Binding(get: { entry }, set: { entry = $0 }), agentViews: views,
            onFocusTerminal: { _ in }, onNewTerminal: {}, onCloseTerminal: { _ in }, onClearFocus: {})
        let window = hosted(view)
        defer { window.contentView = nil; window.close() }
        try await settle(window)
        let shown = entry

        views.flip(focusedAgentHasChat: true)
        try await settle(window)
        #expect(entry.showsChat(in: slot, views: views.state))
        #expect(entry == shown)

        views.flip(focusedAgentHasChat: true)
        try await settle(window)
        #expect(!entry.showsChat(in: slot, views: views.state))
        #expect(entry == shown)
        #expect(entry.agents == original.agents)
        #expect(entry.paneSessions == original.paneSessions)
    }

    @Test("@spec AGENT-6.478: While the application is in Chat mode, the Mac application shall show Chat for every running agent that offers it in every worktree, a terminal for every shell and for an agent running in the terminal drawer, and the finished page for a finished agent.")
    func oneFlipShowsChatForEveryAgentThatOffersIt() throws {
        let (first, one) = worktree(path: "/repo/one"), (second, two) = worktree(path: "/repo/two")
        var (finished, done) = worktree(path: "/repo/done")
        var agent = ManagedAgent(name: "Agent", provider: .codex, parent: nil, launchOrigin: .cliAgentAdd, isPrimary: false)
        agent.paneSlotID = done
        agent.providerSessionID = "thread-1"
        finished.agents = [agent]
        let assignment = agent.assignmentID
        _ = try finished.agents[0].finish(assignment: assignment, result: "Done")
        var (shell, prompt) = worktree(path: "/repo/shell")
        shell.agents = []
        var (drawer, typed) = worktree(path: "/repo/drawer")
        drawer.workspaceLayout?.moveToDrawer(typed)
        let views = scratchAgentViews(.terminal)
        for (entry, slot) in [(first, one), (second, two)] {
            #expect(!entry.showsNonTerminalContent(in: slot, views: views.state))
        }

        views.flip(focusedAgentHasChat: true)

        for (entry, slot) in [(first, one), (second, two)] {
            #expect(entry.showsChat(in: slot, views: views.state))
            #expect(entry.chatSlotsOnStage(views: views.state) == [slot])
            #expect(entry.visibleTerminalSlots(views: views.state).isEmpty)
        }
        #expect(!finished.showsChat(in: done, views: views.state))
        #expect(finished.showsNonTerminalContent(in: done, views: views.state))
        #expect(!shell.showsNonTerminalContent(in: prompt, views: views.state))
        #expect(!drawer.showsNonTerminalContent(in: typed, views: views.state))
    }

    @Test("@spec AGENT-6.186: When a user switches views with unsent input, the application shall preserve each view's draft in its original input field without submitting it.")
    func eachViewKeepsItsOwnUnsentInput() async throws {
        var (entry, _) = worktree()
        let store = WorkspaceChatTab.makeStore()
        let views = scratchAgentViews(.chat)
        let service = AgentChatService(storage: CodexAppServerSessionStorage(rootDirectory: FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-draft-flip-\(UUID())")), state: { AppState() })
        let window = hosted(WorkspaceContentView(
            terminalManager: TerminalManager(socketPath: "/tmp/graftty-draft-flip-test.sock"),
            worktree: Binding(get: { entry }, set: { entry = $0 }), agentViews: views,
            onFocusTerminal: { _ in }, onNewTerminal: {}, onCloseTerminal: { _ in }, onClearFocus: {})
            .environment(\.agentChatService, service).environment(\.workspaceChatModels, store))
        defer { window.contentView = nil; window.close() }
        let tab = WorkspaceChatTab(host: nil, worktreePath: entry.path, agentID: entry.agents[0].id)
        try await settle(window)
        store.model(for: tab).draft = "half-written prompt"

        for _ in 0..<2 {
            views.flip(focusedAgentHasChat: true)
            try await settle(window)
        }

        #expect(views.state.mode == .chat)
        #expect(store.model(for: tab).draft == "half-written prompt")
        #expect(entry.workspaceLayout?.sessions.count == 1)
    }

    @Test("@spec AGENT-6.423: When the user switches between worktrees on Mac, the application shall keep each agent's unsent Chat message with that agent alone until it is sent or cleared.")
    func draftsSurviveAWorktreeSwitch() async throws {
        let views = scratchAgentViews(.chat)
        let store = WorkspaceChatTab.makeStore()
        let service = AgentChatService(storage: CodexAppServerSessionStorage(rootDirectory: FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-draft-switch-\(UUID())")), state: { AppState() })
        let manager = TerminalManager(socketPath: "/tmp/graftty-draft-switch-test.sock")
        // MainWindow builds a new workspace view for each worktree.
        func show(_ shown: WorktreeEntry) async throws {
            var shown = shown
            let host = NSHostingView(rootView: WorkspaceContentView(
                terminalManager: manager, worktree: Binding(get: { shown }, set: { shown = $0 }), agentViews: views,
                onFocusTerminal: { _ in }, onNewTerminal: {}, onCloseTerminal: { _ in }
            )
            .environment(\.agentChatService, service)
            .environment(\.workspaceChatModels, store))
            let window = NSWindow(contentRect: .init(x: -10000, y: -10000, width: 900, height: 600),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFront(nil)
            defer { window.contentView = nil; window.close() }
            // The view attached the window's model, so it is the one the user types in.
            let model = store.model(for: .init(host: nil, worktreePath: shown.path, agentID: shown.agents[0].id))
            for _ in 0..<100 where model.unavailable == nil {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(model.unavailable != nil, "The workspace does not use the window's Chat models")
        }
        let first = worktree(path: "/repo/first").0, second = worktree(path: "/repo/second").0
        func draft(_ entry: WorktreeEntry) -> AgentChatModel {
            store.model(for: .init(host: nil, worktreePath: entry.path, agentID: entry.agents[0].id))
        }
        try await show(first)
        draft(first).draft = "Half a thought"
        try await show(second)
        #expect(draft(second).draft.isEmpty)
        try await show(first)
        #expect(draft(first).draft == "Half a thought")

        let peer = WorkspaceChatTab(host: nil, worktreePath: first.path, agentID: "another-agent")
        #expect(store.model(for: peer).draft.isEmpty)
        for index in 0..<60 { _ = store.model(for: .init(host: nil, worktreePath: "/repo/busy", agentID: "a\(index)")) }
        #expect(draft(first).draft == "Half a thought", "Unsent work outlives the store's limit")
    }

    @Test func aTabShowingChatDoesNotTakeTheTerminalKeyboard() {
        var (entry, slot) = worktree()
        let views = scratchAgentViews(.chat).state
        #expect(entry.showsNonTerminalContent(in: slot, views: views))
        // An agent that can no longer offer Chat falls back to its terminal.
        entry.agents[0].providerSessionID = nil
        #expect(!entry.showsNonTerminalContent(in: slot, views: views))
    }

    @Test func selectingChatClearsTerminalFocusThroughItsWindow() {
        var (entry, slot) = worktree()
        let views = scratchAgentViews(.chat)
        var clears = 0
        var focused: [PaneSlotID] = []
        let view = WorkspaceContentView(
            terminalManager: TerminalManager(socketPath: "/tmp/graftty-chat-window-focus-test.sock"),
            worktree: Binding(get: { entry }, set: { entry = $0 }), agentViews: views,
            onFocusTerminal: { focused.append($0) }, onNewTerminal: {}, onCloseTerminal: { _ in },
            onClearFocus: { clears += 1 }
        )
        view.stageAgent(slot)
        #expect(clears == 1)
        #expect(focused.isEmpty)

        views.setMode(.terminal, focusedAgentHasChat: true)
        view.stageAgent(slot)
        #expect(clears == 1)
        #expect(focused == [slot])
    }

    enum FocusedPane: CaseIterable { case agent, drawerShell }

    @Test("@spec AGENT-6.482: When the mode changes or a terminal visit starts or ends, the Mac application shall move the keyboard to the new view of the focused agent on stage, clearing terminal focus when that view is Chat, and shall leave the keyboard alone while the terminal drawer has it.",
          arguments: FocusedPane.allCases)
    func aFlipMovesTheKeyboardWithTheFocusedAgent(pane: FocusedPane) async throws {
        var (entry, slot) = worktree()
        let shell = PaneSlotID()
        entry.splitTree = entry.splitTree.inserting(shell, at: slot, direction: .vertical)
        entry.paneSessions[shell] = PaneSessionID()
        entry.workspaceLayout?.addTerminal(shell)
        let focusedPane = pane == .agent ? slot : shell
        entry.workspaceLayout?.select(focusedPane)
        entry.focusedPaneSlotID = focusedPane
        let views = scratchAgentViews(.terminal)
        var events: [String] = []
        func name(_ id: PaneSlotID) -> String { id == slot ? "agent" : "shell" }
        let window = hosted(WorkspaceContentView(
            terminalManager: TerminalManager(socketPath: "/tmp/graftty-flip-focus-test.sock"),
            worktree: Binding(get: { entry }, set: { entry = $0 }), agentViews: views,
            onFocusTerminal: { events.append("click \(name($0))") }, onNewTerminal: {}, onCloseTerminal: { _ in },
            onActivateTerminal: { events.append("activate \(name($0))") },
            onMoveKeyboard: { events.append("focus \(name($0))") }, onClearFocus: { events.append("clear") }))
        defer { window.contentView = nil; window.close() }
        try await settle(window)
        events = []
        func check(_ expected: [String]) async throws {
            try await settle(window)
            #expect(events == (pane == .agent ? expected : []))
            #expect(entry.workspaceLayout?.focusedSession == focusedPane)
            events = []
        }

        views.flip(focusedAgentHasChat: true)
        try await check(["clear"])
        let tab = entry.agentTab(slot)
        views.visit(tab, reason: .chosen, needsInput: false)
        try await check(["focus agent", "activate agent"])
        views.endVisit(tab)
        try await check(["clear"])
        views.flip(focusedAgentHasChat: true)
        try await check(["focus agent", "activate agent"])
    }

    @Test("@spec AGENT-6.490: When the mode changes or a terminal visit starts or ends, the Mac application shall move only the keyboard and leave the pane's notifications, which a click on that agent clears.")
    func aFlipIsNotAClick() async throws {
        let (entry, slot) = worktree()
        var state = AppState(repos: [RepoEntry(path: "/repo", displayName: "Repo", worktrees: [entry])])
        state.repos[0].worktrees[0].paneAttention[slot] = Attention(text: "Tests passed", timestamp: Date(), source: .userNotify)
        let views = scratchAgentViews(.terminal)
        var moves: [PaneSlotID] = [], clicks: [PaneSlotID] = []
        let view = WorkspaceContentView(
            terminalManager: TerminalManager(socketPath: "/tmp/graftty-flip-attention-test.sock"),
            worktree: Binding(get: { state.repos[0].worktrees[0] }, set: { state.repos[0].worktrees[0] = $0 }), agentViews: views,
            onFocusTerminal: { clicks.append($0); state.viewPaneAttention($0, forWorktreePath: entry.path) },
            onNewTerminal: {}, onCloseTerminal: { _ in }, onMoveKeyboard: { moves.append($0) }, onClearFocus: {})
        let window = hosted(view)
        defer { window.contentView = nil; window.close() }
        try await settle(window)

        let changes: [(change: () -> Void, showsTerminal: Bool)] = [
            ({ views.flip(focusedAgentHasChat: true) }, false),
            ({ view.showTerminal(slot, reason: .chosen) }, true),
            ({ views.endVisit(entry.agentTab(slot)) }, false),
            ({ views.flip(focusedAgentHasChat: true) }, true),
        ]
        for (change, showsTerminal) in changes {
            moves = []
            change()
            try await settle(window)
            #expect(Set(moves) == (showsTerminal ? [slot] : []))
        }
        #expect(clicks.isEmpty)
        #expect(state.repos[0].worktrees[0].paneAttention[slot]?.text == "Tests passed")

        view.stageAgent(slot)
        #expect(clicks == [slot])
        #expect(state.repos[0].worktrees[0].paneAttention[slot] == nil)
    }

    @Test("@spec AGENT-6.489: When Chat becomes available for an agent whose terminal the user has been typing in, the Mac application shall keep that terminal in place, with the strip that offers Chat above it.")
    func chatArrivingWhileTypingLeavesTheTerminal() async throws {
        var (entry, slot) = worktree()
        entry.agents[0].providerSessionID = nil
        let model = PromptModel(entry), views = scratchAgentViews(.chat)
        let service = AgentChatService(storage: CodexAppServerSessionStorage(rootDirectory: FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-chat-arrives-\(UUID())")), state: { AppState() })
        let window = hosted(PromptPage(model: model, views: views)
            .environment(\.agentChatService, service).environment(\.accessibilityEnabled, true))
        defer { window.contentView = nil; window.close() }
        let strip = "Chat is ready. Other agents are in Chat."
        views.typed(in: entry.agentTab(slot))
        try await settle(window)
        #expect(!shows(strip, in: try #require(window.contentView)))

        model.entry.agents[0].providerSessionID = "thread-1"
        try await settle(window)
        #expect(shows(strip, in: try #require(window.contentView)))
        #expect(model.entry.visibleTerminalSlots(views: views.state) == [slot])

        views.endVisit(entry.agentTab(slot))
        try await settle(window)
        #expect(!shows(strip, in: try #require(window.contentView)))
        #expect(model.entry.visibleTerminalSlots(views: views.state).isEmpty)
    }

    private func shows(_ text: String, in element: NSObject) -> Bool {
        func value<T>(_ name: String) -> T? {
            let selector = NSSelectorFromString(name)
            guard element.responds(to: selector) else { return nil }
            return element.perform(selector)?.takeUnretainedValue() as? T
        }
        if ["accessibilityLabel", "accessibilityValue"].contains(where: { value($0) == text }) { return true }
        let children: [NSObject] = value("accessibilityChildren") ?? []
        return children.contains { shows(text, in: $0) }
    }

    @Test("@spec AGENT-6.485: When the user opens a terminal from a Chat prompt on Mac, the application shall report at once whether that agent waits for input, and report again whenever that changes.")
    func aPromptVisitFollowsTheAgentsPrompt() async throws {
        let (entry, slot) = worktree()
        let model = PromptModel(entry)
        model.entry.paneAttention[slot] = Attention(text: "Allow this command?", timestamp: Date(), source: .agentStop)
        try #require(model.entry.paneAttention[slot]?.awaitsAnswer == true)
        let views = scratchAgentViews(.chat)
        let page = PromptPage(model: model, views: views)
        let tab = model.entry.agentTab(slot)

        page.content.showTerminal(slot, reason: .prompt)
        #expect(views.state.visits[tab]?.phase == .asking)

        let window = hosted(page)
        defer { window.contentView = nil; window.close() }
        try await settle(window)
        model.entry.paneAttention[slot] = nil
        try await settle(window)
        guard case .cleared = views.state.visits[tab]?.phase else {
            Issue.record("The visit is \(String(describing: views.state.visits[tab]))")
            return
        }
    }

    /// A Mac terminal that shares its session with other devices.
    private func surface(_ slot: PaneSlotID, backend: FakeSurfaceHandleZmxBackend, terminal: SurfaceHandleTestHarness,
                         ownership: SessionDisplayOwnershipStore) -> SurfaceHandle? {
        let handle = SurfaceHandle(
            terminalID: slot, app: fakeApp(), worktreePath: "/repo/chat", socketPath: "/tmp/graftty.sock",
            zmxSpawnConfiguration: testSurfaceHandleSpawnConfiguration(), displayOwnershipStore: ownership,
            displayClientID: .init("mac"), surfaceFactory: terminal.factory, zmxBackendFactory: { _, _, _, _ in backend })
        // A mounted view must not ask Ghostty about a surface that does not exist.
        (handle?.view as? SurfaceNSView)?.surfaceOperations = .init(
            setSize: { _, _, _ in }, size: { _ in .zero }, refresh: { _ in }, setFocus: { _, _ in })
        return handle
    }

    @Test("@spec AGENT-6.537: While an agent shows Chat on Mac and another device controls its terminal, the application shall not show Take Control, and when the user sends a message, the application shall deliver it and leave control and the terminal's size as they were.")
    func sendingFromChatLeavesControlWithThePhone() async throws {
        let (entry, slot) = worktree()
        let agent = entry.agents[0], session = ZmxLauncher.sessionName(for: try #require(entry.paneSessions[slot]))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("graftty-chat-control-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = CodexAppServerSessionStorage(rootDirectory: directory), pid = ProcessInfo.processInfo.processIdentifier
        try storage.write(CodexAppServerSessionRecord(
            teamID: "/repo", worktree: entry.path, paneSessionName: session, socketPath: "/tmp/a.sock",
            realBinaryPath: "/usr/bin/codex", appServerPID: pid,
            appServerProcessStartTimeMicroseconds: ProcessIdentityReader.startTimeMicroseconds(ofPID: pid),
            registeredAt: Date(timeIntervalSince1970: 0), threadID: "thread-1"))
        let binding = AgentChatBinding(agentID: agent.id, assignmentID: agent.assignmentID.uuidString, conversationID: "thread-1")
        let provider = AcceptingChat(binding: binding)
        let state = AppState(repos: [RepoEntry(path: "/repo", displayName: "Repo", worktrees: [entry])])
        let service = AgentChatService(host: AgentChatHost(makeBackend: { _ in provider }), storage: storage, state: { state })

        let model = PromptModel(entry), views = scratchAgentViews(.chat), page = PromptPage(model: model, views: views)
        let ownership = SessionDisplayOwnershipStore(), backend = FakeSurfaceHandleZmxBackend()
        let terminal = SurfaceHandleTestHarness(surface: fakeSurface())
        let handle = try #require(surface(slot, backend: backend, terminal: terminal, ownership: ownership))
        page.manager.displayOwnershipStore = ownership
        page.manager.insertSurfaceForTesting(handle, for: slot)
        let name = try #require(handle.zmxSessionName), phone = DisplayClientID("phone"), grid = try DisplayGrid(cols: 73, rows: 29)
        _ = ownership.attachClient(sessionName: name, clientID: phone, kind: .ios, role: .interactive, visible: true, grid: grid)
        try #require(ownership.claimOwner(sessionName: name, clientID: phone, kind: .ios, grid: grid).accepted)
        try #require(handle.canTakeDisplayControl())
        let before = ownership.snapshot(sessionName: name)

        let chats = WorkspaceChatTab.makeStore()
        let chat = chats.model(for: .init(host: nil, worktreePath: entry.path, agentID: agent.id))
        let window = hosted(page.environment(\.agentChatService, service).environment(\.workspaceChatModels, chats)
            .environment(\.accessibilityEnabled, true))
        defer { window.contentView = nil; window.close() }
        for _ in 0..<100 where chat.snapshot == nil { try await Task.sleep(for: .milliseconds(30)) }
        try #require(chat.snapshot != nil)
        chat.draft = "Carry on"
        try await settle(window)
        let content = try #require(window.contentView)
        func offersControl() -> Bool {
            var found = false
            _ = press(content) { if $0.contains("Take Control") { found = true }; return false }
            return found
        }
        #expect(!offersControl())
        try #require(press(content) { $0 == "Send" })
        for _ in 0..<100 where await provider.received.isEmpty { try await Task.sleep(for: .milliseconds(30)) }
        try await settle(window)

        #expect(await provider.received == ["Carry on"])
        #expect(!offersControl())
        #expect(ownership.snapshot(sessionName: name) == before)
        #expect(backend.takeControlCount == 0 && backend.writes.isEmpty)
    }

    enum HistoryControl: CaseIterable { case line, button }
    /// What the window shows for the agent when the user asks for the message.
    enum HistoryStart: CaseIterable { case chat, terminalBehindAnother, terminalOnScreen }

    @Test("@spec AGENT-6.531: When the user chooses Show in terminal, or a message they sent, in a worktree's history on Mac while its agent shows Chat, the application shall open that agent's terminal as a visit, scroll it to the message once it is on screen, and keep the mode and control of the terminal. While the agent shows its terminal, the application shall open the agent without a visit if that terminal is not on screen, and then only scroll it.",
          arguments: HistoryControl.allCases, HistoryStart.allCases)
    func theHistoryShowsAMessageInTheTerminal(control: HistoryControl, start: HistoryStart) async throws {
        let mode: AgentViewMode = start == .chat ? .chat : .terminal
        // The asked agent is behind another one, so its visit begins before it is on stage.
        let front = PaneSlotID(), asked = PaneSlotID()
        var entry = WorktreeEntry(path: "/repo/chat", branch: "chat", state: .running,
                                  splitTree: SplitTree(root: .leaf(front)).inserting(asked, at: front, direction: .horizontal))
        entry.agents = [front, asked].map { slot in
            var agent = ManagedAgent(name: "Agent", provider: .codex, parent: nil)
            agent.paneSlotID = slot
            agent.providerSessionID = "thread-\(slot.id)"
            return agent
        }
        entry.paneSessions = [front: PaneSessionID(), asked: PaneSessionID()]
        let group = WorkspaceLayout<PaneSlotID>.Group(sessions: [front, asked], selected: front)
        entry.workspaceLayout = WorkspaceLayout(root: .group(group.id), groups: [group])
        entry.focusedPaneSlotID = front
        let suite = "GrafttyTests.HistoryVisit.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // No wait for the agent to arrive runs out, however slow the run is.
        let views = AgentViewStore(defaults: defaults, sleep: { _ in try await Task.sleep(for: .seconds(600)) })
        views.setMode(mode, focusedAgentHasChat: true)
        let model = PromptModel(entry), window = UUID(), terminal = FakeScrollback()
        let message = "Restore the scrollback after reconnecting"
        var history = WorktreeHistory()
        history.record(.init(text: control == .line ? message
            : "<graftty-peer-message agent=\"/repo/layout#claude\">\(message)</graftty-peer-message>", at: Date()))
        // Another device has control of the agent's terminal.
        let stage = PromptPage(model: model, views: views)
        let ownership = SessionDisplayOwnershipStore(), backend = FakeSurfaceHandleZmxBackend()
        let handle = try #require(surface(asked, backend: backend, terminal: SurfaceHandleTestHarness(surface: fakeSurface()), ownership: ownership))
        stage.manager.displayOwnershipStore = ownership
        stage.manager.insertSurfaceForTesting(handle, for: asked)
        let name = try #require(handle.zmxSessionName), phone = DisplayClientID("phone"), grid = try DisplayGrid(cols: 73, rows: 29)
        _ = ownership.attachClient(sessionName: name, clientID: phone, kind: .ios, role: .interactive, visible: true, grid: grid)
        try #require(ownership.claimOwner(sessionName: name, clientID: phone, kind: .ios, grid: grid).accepted)
        let before = ownership.snapshot(sessionName: name)
        var lookups = 0
        let actions = WorktreeContextActions(openWorktree: { _, _ in false }, revealInTerminal: { request in
            await MacMessageReveal.reveal(request, chatTab: model.entry.showsChat(in: asked, views: views.state) ? model.entry.agentTab(asked) : nil,
                views: views, window: window, openAgent: { _ = model.entry.showAgentTab(entry.agents[1].id) },
                // An agent that opens has its terminal on screen from the third look.
                terminal: { lookups += 1; return (terminal, start == .terminalOnScreen || lookups > 2) })
        })
        let page = hosted(VStack {
            WorktreeBriefContent(context: Self.context(path: entry.path, history: history)).frame(height: 300)
            stage
        }
        .onChange(of: model.entry.tabsOnStage, initial: true) { _, tabs in views.setStage(tabs, owner: window) }
        .environment(\.worktreeContextActions, actions).environment(\.accessibilityEnabled, true))
        defer { page.contentView = nil; page.close() }
        try await settle(page)
        let content = try #require(page.contentView)
        if control == .button {
            try #require(press(content) { $0.contains(message) })
            try await settle(page)
            try #require(press(content) { $0 == "Show in terminal" })
        } else {
            try #require(press(content) { $0 == message })
        }
        for _ in 0..<100 where terminal.scrolledTo == nil { try await Task.sleep(for: .milliseconds(30)) }
        try await settle(page)

        #expect(terminal.scrolledTo == 2)
        #expect(lookups == (start == .terminalOnScreen ? 1 : 3))
        #expect(views.state.mode == mode)
        #expect(views.state.visits.mapValues(\.reason) == (mode == .chat ? [model.entry.agentTab(asked): .chosen] : [:]))
        #expect(model.entry.workspaceLayout?.isOnStage(asked) == (start != .terminalOnScreen))
        #expect(model.entry.showsChat(in: asked, views: views.state) == false)
        #expect(ownership.snapshot(sessionName: name) == before)
        #expect(backend.takeControlCount == 0 && backend.writes.isEmpty)
    }

    @Test("@spec AGENT-6.542: If the Mac of a remote agent is no longer saved when the user chooses Show in terminal, or a message they sent, on Mac, then the application shall say at once that the message is not in the terminal's history, and shall open nothing and start no visit.",
          arguments: [false, true])
    func anAgentOfAForgottenMacHasNoTerminal(isSaved: Bool) async throws {
        func mac(_ name: String) throws -> RemoteMac {
            RemoteMac(id: .init(value: name), label: name, fingerprint: try .init(rawBytes: Data(repeating: 0x41, count: 32)))
        }
        let asked = try mac("studio"), views = scratchAgentViews(.chat), terminal = FakeScrollback()
        let identity = RemoteMacIdentity(asked)
        let worktree = Self.context(path: "/repo/chat", history: WorktreeHistory()).worktree
        let message = "Restore the scrollback after reconnecting"
        var opened: [String] = [], lookups = 0
        let found = await MacMessageReveal.reveal(
            .init(worktree: worktree, paneID: "asked", eventID: "event", messages: [.init(eventID: "event", kind: .input, text: message)]),
            chatTab: identity.agentTab(worktreePath: "/repo/chat", session: "asked"), views: views, window: UUID(),
            openAgent: MacMessageReveal.opener(agentID: "asked", worktreePath: "/repo/chat", remoteIdentity: identity,
                                               savedMacs: try [mac("other")] + (isSaved ? [asked] : []),
                                               open: { opened.append($0.remoteMac?.label ?? "this Mac") }),
            terminal: { lookups += 1; return opened.isEmpty ? nil : (terminal, true) })
        #expect(found == isSaved && opened == (isSaved ? ["studio"] : []))
        #expect(lookups == (isSaved ? 2 : 1))
        #expect(views.state.visits.isEmpty == !isSaved)
    }

    private static func context(path: String, history: WorktreeHistory) -> SidebarWorktreeContext {
        let leaf = PaneLayoutNode.leaf(sessionName: "asked", title: "Agent", attentionText: nil, isBusy: false, attentionSource: nil)
        let stop = SidebarAgentStop(agentName: "Agent", stoppedAt: Date(), recap: .init(title: "Agents", completed: "Ready", next: "Review"),
                                    paneSlotID: "slot", providerSessionKey: "key")
        let row = WorktreePanes(path: path, displayName: "chat", repoDisplayName: "Repo", displayBranch: "chat",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: leaf,
            sidebar: .init(id: path, projectID: "repo", paneIDs: ["asked": "slot"], lastAgentStop: stop, history: history),
            agents: [AgentSessionInfo(id: "asked", name: "Agent", provider: "codex", status: "running", sessionName: "asked", chatAvailable: true)])
        let suite = "GrafttyTests.History.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return SidebarNavigationState(prefix: "history", defaults: UserDefaults(suiteName: suite)!).worktreeContext(row)
    }

    /// Presses the hosted button whose label matches.
    private func press(_ element: NSObject, where matches: (String) -> Bool) -> Bool {
        func value<T>(_ name: String) -> T? {
            let selector = NSSelectorFromString(name)
            guard element.responds(to: selector) else { return nil }
            return element.perform(selector)?.takeUnretainedValue() as? T
        }
        let label: String? = value("accessibilityLabel"), role: String? = value("accessibilityRole")
        if let label, role == NSAccessibility.Role.button.rawValue, matches(label) {
            let selector = NSSelectorFromString("accessibilityPerformPress")
            typealias Press = @convention(c) (AnyObject, Selector) -> Bool
            return element.responds(to: selector) && unsafeBitCast(element.method(for: selector), to: Press.self)(element, selector)
        }
        let children: [NSObject] = value("accessibilityChildren") ?? []
        return children.contains { press($0, where: matches) }
    }

    @Test func aChatBehindAZoomedPaneIsNotOnStage() {
        let chat = PaneSlotID(), other = PaneSlotID()
        var entry = WorktreeEntry(path: "/repo/chat", branch: "chat", state: .running,
                                  splitTree: SplitTree(root: .leaf(chat)).inserting(other, at: chat, direction: .horizontal))
        entry.agents = [chat, other].map { slot in
            var agent = ManagedAgent(name: "Agent", provider: .codex, parent: nil)
            agent.paneSlotID = slot
            agent.providerSessionID = "thread-\(slot.id)"
            return agent
        }
        entry.paneSessions = [chat: PaneSessionID(), other: PaneSessionID()]
        let left = WorkspaceLayout<PaneSlotID>.Group(sessions: [chat], selected: chat)
        let right = WorkspaceLayout<PaneSlotID>.Group(sessions: [other], selected: other)
        entry.workspaceLayout = WorkspaceLayout(
            root: .split(vertical: false, ratio: 0.5, first: .group(left.id), second: .group(right.id)), groups: [left, right])
        entry.agents[1].providerSessionID = nil
        let views = scratchAgentViews(.chat).state
        func onStage(zoomed: PaneSlotID?) -> Set<PaneSlotID> {
            var shown = entry
            shown.splitTree = shown.splitTree.withZoom(zoomed)
            shown.focusedPaneSlotID = zoomed
            return shown.chatSlotsOnStage(views: views)
        }
        #expect(onStage(zoomed: nil) == [chat])
        #expect(onStage(zoomed: chat) == [chat])
        #expect(onStage(zoomed: other).isEmpty)
    }

    @Test("@spec LAYOUT-2.278: When a user picks the card of an agent that is off stage, the application shall put that agent on stage in the focused pane, in the current Chat or Terminal mode, and keep the stage's other panes and the mode.")
    func pickingAnOffStageCardStagesItsAgentInTheCurrentMode() {
        let a = PaneSlotID(), b = PaneSlotID(), c = PaneSlotID()
        var entry = WorktreeEntry(path: "/repo/chat", branch: "chat", state: .running,
                                  splitTree: SplitTree(root: .leaf(a)).inserting(b, at: a, direction: .horizontal)
                                      .inserting(c, at: b, direction: .horizontal))
        entry.agents = [a, b, c].map { slot in
            var agent = ManagedAgent(name: "Agent", provider: .codex, parent: nil)
            agent.paneSlotID = slot
            agent.providerSessionID = "thread-\(slot.id)"
            return agent
        }
        entry.paneSessions = [a: PaneSessionID(), b: PaneSessionID(), c: PaneSessionID()]
        let left = WorkspaceLayout<PaneSlotID>.Group(sessions: [a], selected: a)
        let right = WorkspaceLayout<PaneSlotID>.Group(sessions: [c, b], selected: c)
        var layout = WorkspaceLayout(root: .split(vertical: false, ratio: 0.5, first: .group(left.id), second: .group(right.id)),
                                     groups: [left, right])
        layout.select(a)
        entry.workspaceLayout = layout
        let views = scratchAgentViews(.terminal)
        var clears = 0
        var focused: [PaneSlotID] = []
        let view = WorkspaceContentView(
            terminalManager: TerminalManager(socketPath: "/tmp/graftty-chat-offstage-test.sock"),
            worktree: Binding(get: { entry }, set: { entry = $0 }), agentViews: views,
            onFocusTerminal: { focused.append($0) }, onNewTerminal: {}, onCloseTerminal: { _ in },
            onClearFocus: { clears += 1 }
        )

        view.stageAgent(b)
        #expect(focused == [b])
        #expect(clears == 0)
        #expect(entry.workspaceLayout?.isOnStage(b) == true)
        #expect(entry.workspaceLayout?.isOnStage(c) == true)
        #expect(entry.workspaceLayout?.isOnStage(a) == false)

        views.setMode(.chat, focusedAgentHasChat: true)
        view.stageAgent(a)
        #expect(entry.showsChat(in: a, views: views.state))
        #expect(entry.workspaceLayout?.isOnStage(a) == true)
        #expect(entry.workspaceLayout?.isOnStage(c) == true)
        #expect(focused == [b])
        #expect(clears == 1)
        #expect(views.state.mode == .chat)
    }

    @Test func aTabThatCannotAttachStaysInTerminal() {
        var (entry, slot) = worktree(provider: .claude)
        entry.agents[0].providerSessionID = nil
        #expect(!entry.showsChat(in: slot, views: scratchAgentViews(.chat).state))
    }

    @Test(arguments: [TeamHookRuntime.claude, .antigravity])
    func claudeAndAntigravityTabsOfferChat(_ provider: TeamHookRuntime) {
        let (entry, slot) = worktree(provider: provider)
        #expect(entry.showsChat(in: slot, views: scratchAgentViews(.chat).state))
    }
}

/// A terminal whose third row holds the message.
@MainActor
private final class FakeScrollback: TerminalScrollback {
    private(set) var scrolledTo: Int?

    func scrollbackRows(limit: Int) -> ScrollbackRows? {
        ScrollbackRows(rows: ["Working", "Working", "> Restore the scrollback after reconnecting", "Working"], firstRow: 0, totalRows: 4)
    }
    func captureScrollback(fromRow: Int, limit: Int) -> ScrollbackRowDecoder {
        let rows = scrollbackRows(limit: limit)
        return { rows }
    }
    func scrollbackState() -> ScrollbackState? { nil }
    func firstRowText() -> String? { "Working" }
    func scroll(toRow row: Int) { scrolledTo = row }
}

/// A provider that accepts every message.
private actor AcceptingChat: AgentChatBackend {
    private var feed: AgentChatBroadcaster
    private(set) var received: [String] = []
    init(binding: AgentChatBinding) { feed = AgentChatBroadcaster(binding: binding) }
    var snapshot: AgentChatSnapshot { feed.snapshot }
    func start() async throws {}
    func subscribe(features: AgentChatFeatures) -> (AgentChatSnapshot, AsyncStream<AgentChatUpdate>) { feed.subscribe(features: features) }
    func submit(_ submission: AgentChatSubmission, features: AgentChatFeatures) async -> AgentChatSubmissionResult {
        received.append(submission.text)
        return .accepted
    }
    func cancelQueued(submissionID: String) async -> Bool { false }
    func promoteQueued(submissionID: String, features: AgentChatFeatures) async -> Bool { false }
    func editQueued(submissionID: String, text: String) async -> Bool { false }
    func interrupt() async -> Bool { false }
    func answer(requestID: String, decision: AgentChatDecision) async -> Bool { false }
    func stop(reason: String) async { feed.finish(reason: reason) }
}

@MainActor @Observable
private final class PromptModel {
    var entry: WorktreeEntry
    init(_ entry: WorktreeEntry) { self.entry = entry }
}

private struct PromptPage: View {
    @Bindable var model: PromptModel
    let views: AgentViewStore
    let manager = TerminalManager(socketPath: "/tmp/graftty-prompt-visit-test.sock")

    var content: WorkspaceContentView {
        WorkspaceContentView(terminalManager: manager, worktree: $model.entry, agentViews: views,
                             onFocusTerminal: { _ in }, onNewTerminal: {}, onCloseTerminal: { _ in }, onClearFocus: {})
    }

    var body: some View { content }
}
