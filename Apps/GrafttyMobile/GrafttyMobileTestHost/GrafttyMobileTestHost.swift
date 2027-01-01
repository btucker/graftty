import SwiftUI
#if GRAFTTY_BROWSER_CONTROL_FIXTURE
import GrafttyProtocol
import GrafttyCommandUI
import UIKit
import GrafttyRemoteClient
import Observation
import GhosttyTerminal
@testable import GrafttyMobileKit
#endif

// UIKit and WebKit integration tests need UIApplicationMain and foreground
// events, without starting production pairing, session, or biometric state.
@main
struct GrafttyMobileTestHost: App {
    init() {
        #if GRAFTTY_BROWSER_CONTROL_FIXTURE
        if ProcessInfo.processInfo.arguments.contains("--reset-form-trial-host") {
            UserDefaults.standard.removeObject(forKey: AddWorktreeFixture.lastHostKey)
        }
        if Self.agentIntegrationEndpoint != nil { NotificationActivationFixture.installRestoredIfNeeded() }
        #endif
    }
    var body: some Scene {
        WindowGroup {
            #if GRAFTTY_BROWSER_CONTROL_FIXTURE
            if ProcessInfo.processInfo.arguments.contains("--form-trial") {
                AddWorktreeFixture()
            } else if ProcessInfo.processInfo.arguments.contains("--readability-fixture") {
                TerminalReadabilityFixture()
            } else if let endpoint = Self.agentIntegrationEndpoint {
                AgentIntegrationFixture(endpoint: endpoint).ignoresSafeArea()
            } else if ProcessInfo.processInfo.arguments.contains("--agent-view-fixture") {
                AgentViewFixture()
            } else if ProcessInfo.processInfo.arguments.contains("--ipad-workspace-fixture") {
                IPadWorkspaceFixture()
            } else if ProcessInfo.processInfo.arguments.contains("--recent-panes-fixture") {
                RecentPaneFixture()
            } else if ProcessInfo.processInfo.arguments.contains("--agent-menu-delay-fixture") {
                DelayedAgentMenuFixture()
            } else if ProcessInfo.processInfo.arguments.contains("--worktree-overview-fixture") {
                WorktreeOverviewFixture()
            } else if ProcessInfo.processInfo.arguments.contains("--scrollback-fixture") {
                ScrollbackFixture().ignoresSafeArea(.keyboard)
            } else if ProcessInfo.processInfo.arguments.contains("--side-rail-fixture") {
                SideRailFixture()
            } else if ProcessInfo.processInfo.arguments.contains("--chat-rail-fixture") {
                ChatRailFixture()
            } else if ProcessInfo.processInfo.arguments.contains("--transcript-map-fixture") {
                TranscriptMapFixture()
            } else if ProcessInfo.processInfo.arguments.contains("--image-controls-fixture") {
                ImageControlsFixture()
            } else if ProcessInfo.processInfo.arguments.contains("--worktree-delete-fixture") {
                WorktreeDeleteFixture()
            } else {
                BrowserControlFixture()
            }
            #else
            Color.clear
            #endif
        }
        #if GRAFTTY_BROWSER_CONTROL_FIXTURE
        .commands { CommandGroup(after: .textEditing) { MobileGhosttyCommandButtons() } }
        #endif
    }

    #if GRAFTTY_BROWSER_CONTROL_FIXTURE
    private static var agentIntegrationEndpoint: URL? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "--agent-integration-url"),
              arguments.indices.contains(index + 1) else {
            if arguments.contains(where: ["--readability-fixture", "--ipad-workspace-fixture", "--agent-view-fixture", "--recent-panes-fixture", "--worktree-overview-fixture", "--scrollback-fixture", "--side-rail-fixture", "--chat-rail-fixture", "--transcript-map-fixture",
                "--image-controls-fixture", "--worktree-delete-fixture", "--browser-control-fixture", "--agent-menu-delay-fixture", "--form-trial"].contains) { return nil }
            // A notification launches the executable through Springboard,
            // which does not retain XCUIApplication's launch arguments.
            return NotificationActivationFixture.restoredEndpoint
        }
        return URL(string: arguments[index + 1])
    }
    #endif
}

#if GRAFTTY_BROWSER_CONTROL_FIXTURE
/// Holds a real NewAgentMenu launch open while its other actions are exercised.
@MainActor
private struct DelayedAgentMenuFixture: View {
    @State private var started = false
    @State private var finishLaunch = false
    @State private var selectedAgent = false
    @State private var launchSelection = ""
    @State private var openedTerminal = false

    var body: some View {
        VStack(spacing: 20) {
            NewAgentMenu(menuContent: AnyView(Group {
                Button("Existing agent") { selectedAgent = true }
                Button("Terminal") { openedTerminal = true }
            }), label: AnyView(Text("Agent menu").frame(minWidth: 44, minHeight: 44)),
               loadModels: { ["sample-\($0.rawValue)"] }) { provider, model, _ in
                launchSelection = "\(provider ?? "default") / \(model ?? "default")"
                started = true
                while !finishLaunch { try await Task.sleep(for: .milliseconds(100)) }
            }
            if started { Text("Starting fixture agent"); Text(launchSelection) }
            if selectedAgent { Text("Selected existing agent") }
            if openedTerminal { Text("Opened Terminal") }
            Button("Finish launch") { finishLaunch = true }
        }
        .onDisappear { finishLaunch = true }
    }
}

/// Actual iPad workspace chrome and tab routing, without live remote dialing.
@MainActor
private struct IPadWorkspaceFixture: View {
    private let host = Host(label: "Studio", baseURL: URL(string: "https://fixture.invalid")!)
    @State private var state = MobileAppModel(defaults: UserDefaults(suiteName: "ipad-workspace-fixture-\(UUID())")!)
    @State private var coordinator = RemoteConnectionCoordinator()

    private var row: WorktreePanes {
        WorktreePanes(path: "/repo/workspace", displayName: "Workspace", repoDisplayName: "Project", displayBranch: "workspace",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: .split(direction: .horizontal, ratio: 0.5,
                left: .leaf(sessionName: "alpha", title: "Agent Alpha", attentionText: nil, isBusy: false, attentionSource: nil),
                right: .leaf(sessionName: "beta", title: "Agent Beta",
                             attentionText: ProcessInfo.processInfo.arguments.contains("--input-request") ? "Pick a color?" : nil,
                             isBusy: false,
                             attentionSource: ProcessInfo.processInfo.arguments.contains("--input-request") ? .agentStop : nil)),
            sidebar: .init(id: "workspace", projectID: "project",
                           brief: WorktreeBrief(recap: AttentionRecap(title: "Rethink panes and tabs", context: "Keep agent work easy to find",
                                                                      completed: "", next: ""), at: Date()),
                           emoji: "🧭"),
            agents: [.init(id: "alpha", name: "Alpha", provider: "codex", status: "running", sessionName: "alpha"),
                     .init(id: "beta", name: "Beta", provider: "claude", status: "running", sessionName: "beta")])
    }

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            Text("Worktrees").navigationTitle("Studio")
        } detail: {
            IPadDetailColumn(host: host, appState: state, paneEnvironment: .empty, previewTheme: state.theme,
                ghosttyCommandContext: .init(keybindingSet: .loading, perform: { _ in }, isEnabled: { _ in false }),
                onSelectPane: { state.focusedPaneId = $0 }, onBackToWorktrees: {})
                .overlay(alignment: .bottom) {
                    Text(state.focusedPaneId ?? "none").accessibilityIdentifier("workspace.focus")
                        .allowsHitTesting(false)
                }
        }
        .environment(\.remoteConnectionCoordinator, coordinator)
        .environment(\.scenePhase, .inactive)
        .preferredColorScheme(state.theme.isDark ? .dark : .light)
        .onAppear {
            state.selectedHostId = host.id
            state.latestWorktrees = [row]
            state.selectedWorktreePath = row.path
            state.focusedPaneId = "alpha"
        }
    }
}

/// The whole iPad layout over live terminals and Chat, with a preview and a web
/// page to open. Nothing is dialed.
@MainActor
private struct AgentViewFixture: View {
    private static let arguments = ProcessInfo.processInfo.arguments
    private static let suite = "agent-view-fixture-\(UUID())"
    private static let defaults = UserDefaults(suiteName: suite)!
    private static let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    private static let host = Host(label: "Studio", baseURL: URL(string: "https://fixture.invalid")!, remoteDeviceID: .init(value: "studio"))
    /// Every window shares it, as in the app.
    private static let agentViews = AgentViewStore(defaults: defaults)
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var path = NavigationPath()
    @State private var sizeClasses: [String] = []
    @State private var store = HostStore(storeURL: folder.appendingPathComponent("hosts-\(UUID()).json"))
    @State private var state = MobileAppModel(defaults: defaults, agentViews: agentViews)
    @State private var coordinator = RemoteConnectionCoordinator(directory: folder, connectionsAllowedInitially: false)
    @State private var feed = MultiHostFeed(coordinator: nil)
    @State private var gate = BiometricGate()
    @State private var pool = RetainedPaneClientPool<RetainedMobilePane>()
    private static let theme = GhosttyThemeColors(parsingConfigText: arguments.contains("--light")
        ? "background = #fafafa\nforeground = #282a30" : "background = #22252b\nforeground = #e6e6e6")

    private var row: WorktreePanes {
        func leaf(_ id: String, _ title: String) -> PaneLayoutNode {
            .leaf(sessionName: id, title: title, attentionText: nil, isBusy: false, attentionSource: nil)
        }
        var agents = [AgentSessionInfo(id: "agent", name: "Sample agent", provider: "claude", status: "running", sessionName: "agent",
                                       chatAvailable: !Self.arguments.contains("--no-chat"))]
        if Self.arguments.contains("--finished") {
            agents.append(AgentSessionInfo(id: "done", name: "Finished agent", provider: "codex", status: "closed", sessionName: nil,
                                           completionID: "c", result: "Done.", retainedSessionName: "done"))
        }
        let name = Self.arguments.contains("--long-name") ? "sample-worktree-with-a-rather-long-name" : "Workspace"
        return WorktreePanes(path: "/repo/sample", displayName: name, repoDisplayName: "Sample", displayBranch: name,
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: .split(direction: .horizontal, ratio: 0.5, left: leaf("agent", "Sample agent"), right: leaf("shell", "zsh")),
            sidebar: .init(id: "sample", projectID: "sample", emoji: "🧭"), agents: agents)
    }

    /// The app's root view makes the same choice, so a change of size class mounts another layout.
    /// The simulator can deliver a whole launch's keys without their modifiers.
    /// This chord is the fixture's own, so a test can tell that from a fault.
    @State private var chordsArrive = false

    @ViewBuilder private var root: some View {
        switch sizeClass {
        case .regular: IPadRootLayout(hostStore: store, appState: state)
        case _ where UIDevice.current.userInterfaceIdiom == .phone: phoneSession
        default: Text("Compact")
        }
    }

    /// The session screen the app pushes for an agent, a shell or a finished agent.
    private var phoneSession: some View {
        NavigationStack(path: $path) {
            Text("Worktrees").navigationDestination(for: SessionStep.self) { step in
                SingleSessionView(step: step, navigationPath: $path, retainedPanes: pool, attentionWorktrees: [row],
                                  agentViews: Self.agentViews)
                    .id(step.paneIdentity)
            }
        }
        .onChange(of: state.focusedPaneId, initial: true) { _, session in
            guard let session else { return }
            path = NavigationPath([SessionStep(host: Self.host, worktreePath: row.path, sessionName: session, title: session,
                                               continuesWorktreeVisit: true)])
        }
    }

    var body: some View {
        root
            .onChange(of: sizeClass, initial: true) { _, size in sizeClasses.append(size == .regular ? "regular" : "compact") }
            .overlay(alignment: .bottom) {
                HStack {
                    Text(state.focusedPaneId ?? "none").accessibilityIdentifier("workspace.focus").allowsHitTesting(false)
                    AgentViewWindowStatus(visits: Self.agentViews.state.visits.map { "\($0.key.session):\($0.value.reason)" }.sorted(),
                                          sizeClasses: sizeClasses)
                    if UIDevice.current.userInterfaceIdiom == .phone {
                        Button(chordsArrive ? "Chords arrive" : "No chord yet") { chordsArrive = true }
                            .keyboardShortcut("y", modifiers: [.control, .command])
                            .allowsHitTesting(false)
                    }
                }
                .font(.caption2).opacity(0.02)
            }
            .environment(\.multiHostFeed, feed)
            .environment(\.retainedMobilePanes, pool)
            .environment(\.remoteConnectionCoordinator, coordinator)
            .environment(\.biometricGate, gate)
            .environment(\.mobileAgentChatConnection, { agent in
                let items: [AgentChatItem] = [
                    .init(id: "u", turnID: "t", kind: .user, text: "Tidy the sample settings screen", isComplete: true),
                    .init(id: "a", turnID: "t", kind: .agent, text: "The settings are grouped by topic now.", isComplete: true)]
                let snapshot = AgentChatSnapshot(binding: .init(agentID: agent.id, assignmentID: "A", conversationID: "C"), items: items)
                let (updates, _) = AsyncStream<AgentChatUpdate>.makeStream()
                return AgentChatConnection(open: { .attached(snapshot, updates) }, submit: { _ in .accepted }, answer: { _, _, _ in true })
            })
            .environment(\.scenePhase, .active)
            .onAppear(perform: start)
            .task {
                // The app resolves a host's theme once it is selected; this one has none to offer.
                while !Task.isCancelled {
                    if state.theme != Self.theme { state.theme = Self.theme }
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            .task {
                guard Self.arguments.contains("--second-window"), UIApplication.shared.connectedScenes.count == 1 else { return }
                try? await Task.sleep(for: .seconds(2))
                // In front of this window, so both stay on screen.
                let options = UIWindowScene.ActivationRequestOptions()
                options.placement = UIWindowSceneProminentPlacement.prominent()
                UIApplication.shared.requestSceneSessionActivation(nil, userActivity: nil, options: options) { print("Second window: \($0)") }
            }
            .task {
                // A visit lasts only while its agent is on stage, so it waits for the first layout.
                guard Self.arguments.contains("--visit") else { return }
                try? await Task.sleep(for: .seconds(1))
                Self.agentViews.visit(.init(hostID: Self.host.id, worktreePath: row.path, session: "agent"), reason: .chosen, needsInput: false)
            }
            .task {
                guard Self.arguments.contains("--resources") else { return }
                try? await Task.sleep(for: .seconds(2))
                let offers = [RemoteOpenOffer(id: UUID(), filename: "sample.png", byteCount: 10, previewKind: "image"),
                              RemoteOpenOffer(id: UUID(), filename: "localhost:3000", byteCount: 0, url: URL(string: "http://localhost:3000"))]
                await coordinator.resourceOfferPolls.watch(ResourceOfferPolls.key(hostID: Self.host.id, worktree: row.path)) { offers }
            }
    }

    private func start() {
        gate.savedHostsChanged(.empty)
        _ = try? store.add(Self.host)
        feed.setHosts([Self.host])
        for session in ["agent", "shell"] {
            let client = SessionClient(sessionName: session, webSocketFactory: { SideRailSocket() })
            client.start()
            _ = pool.acquire(.init(hostID: Self.host.id, sessionName: session)) { RetainedMobilePane(client: client) }
            client.session.receive(Data("\u{1B}[1m> Tidy the sample settings screen\u{1B}[0m\r\n\r\nDone.\r\n\r\n> ".utf8))
        }
        let row = row
        feed.receive(.frame(.snapshot([row], sidebar: SidebarSnapshot(projects: []))), from: Self.host)
        state.latestWorktrees = [row]
        state.columnVisibility = Self.arguments.contains("--hide-list") ? .detailOnly : .all
        let focused = Self.arguments.contains("--finished") ? "done" : Self.arguments.contains("--shell") ? "shell" : "agent"
        state.workspaceStore.update(hostID: Self.host.id, worktree: row) { layout in
            if focused == "done" { layout.addAgent("done") }
            layout.stage(focused)
        }
        if Self.arguments.contains("--chat") { state.agentViews.setMode(.chat, focusedAgentHasChat: true) }
        if let width = Self.arguments.first(where: { $0.hasPrefix("--list-width=") })?.split(separator: "=").last.flatMap({ Double($0) }) {
            state.sidebarWidth = width
        }
        if Self.arguments.contains("--pasteboard") { UIPasteboard.general.string = "pasted" }
        state.select(hostID: Self.host.id, worktreePath: row.path, paneID: focused)
    }
}

/// What a test reads about one window: whether it is active, what has its
/// keyboard, the size classes it has had, and the terminals being visited.
private struct AgentViewWindowStatus: View {
    let visits: [String]
    let sizeClasses: [String]
    @State private var window = Reference()

    @MainActor final class Reference {
        weak var view: UIView?
        /// How often the window has gone to the background.
        var departures = 0
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.2)) { _ in
            Text(status).accessibilityIdentifier("workspace.window").allowsHitTesting(false)
        }
        .background { Finder(window: window) }
        .onReceive(NotificationCenter.default.publisher(for: UIScene.didEnterBackgroundNotification)) {
            if $0.object as? UIScene === window.view?.window?.windowScene { window.departures += 1 }
        }
    }

    private var status: String {
        let departures = window.departures
        guard let window = window.view?.window else { return "no window" }
        func holder(in view: UIView) -> UIView? { view.isFirstResponder ? view : view.subviews.lazy.compactMap(holder).first }
        let keyboard = holder(in: window).map { $0 is UITextView ? "message" : "terminal" } ?? "nothing"
        let state = window.windowScene?.activationState == .foregroundActive ? "active" : "inactive"
        return "\(state) key=\(window.isKeyWindow) appearance=\(window.traitCollection.activeAppearance.rawValue) keyboard=\(keyboard) departures=\(departures) sizes=\(sizeClasses.joined(separator: ">")) visits=\(visits.joined(separator: ","))"
    }

    private struct Finder: UIViewRepresentable {
        let window: Reference
        func makeUIView(context: Context) -> UIView { let view = UIView(); window.view = view; return view }
        func updateUIView(_ view: UIView, context: Context) {}
    }
}

/// The phone worktree screen with agents in every state. No live dialing.
private struct WorktreeOverviewFixture: View {
    private let host = Host(label: "Studio", baseURL: URL(string: "https://fixture.invalid")!)
    private let row: WorktreePanes = {
        func leaf(_ session: String, _ title: String, busy: Bool = true, stop: String? = nil) -> PaneLayoutNode {
            .leaf(sessionName: session, title: title, attentionText: stop, isBusy: busy, attentionSource: stop == nil ? nil : .agentStop)
        }
        let leaves = [leaf("claude", "Mobile regressions in branch",
                           stop: "The shared Mac test run passed all 43 tests in 7 suites. Should I push PR 806 now?"),
                      leaf("codex", "Reimagine agent-centric UI"), leaf("old", "Fix sidebar fixtures"),
                      leaf("shell", "./scripts/bundle.sh install")]
        let layout = leaves.dropFirst().reduce(leaves[0]) { PaneLayoutNode.split(direction: .horizontal, ratio: 0.5, left: $0, right: $1) }
        let brief = WorktreeBrief(recap: AttentionRecap(title: "Agent workspaces, tabs and sidebar",
            context: "Make the current worktree recognizable at a glance", completed: "", next: ""), at: Date())
        return WorktreePanes(path: "/repo/reconsider-pans-tabs-sidebar", displayName: "reconsider-pans-tabs-sidebar",
            repoDisplayName: "graftty", displayBranch: "reconsider-pans-tabs-sidebar", state: .running, isMainCheckout: false,
            prBadge: nil, stats: nil, attentionText: nil, layout: layout,
            sidebar: .init(id: "wt", projectID: "graftty", brief: brief, emoji: "🧭"),
            agents: [
                .init(id: "1", name: "Codex", provider: "codex", status: "running", sessionName: "codex"),
                .init(id: "2", name: "Claude", provider: "claude", status: "running", sessionName: "claude"),
                .init(id: "3", name: "Codex", provider: "codex", status: "closed", sessionName: nil, completionID: "c",
                      result: "Corrected stale sidebar and attention fixtures; 2,261 Mac tests pass.", retainedSessionName: "old"),
            ])
    }()
    @State private var selected = "none"

    var body: some View {
        NavigationStack {
            WorktreeDetailView(host: host, worktree: row) { selected = $0 }
                .overlay(alignment: .bottom) { Text("Selected \(selected)").font(.caption2).accessibilityIdentifier("Overview selection") }
        }
        .environment(\.scenePhase, .inactive)
    }
}

/// Uses the production terminal container and recognizers with deterministic
/// output. No pairing or network timing is involved in these gesture probes.
private struct ScrollbackFixture: UIViewControllerRepresentable {
    var colors = ""
    func makeUIViewController(context: Context) -> ScrollbackFixtureController {
        let controller = ScrollbackFixtureController()
        controller.colors = colors
        return controller
    }
    func updateUIViewController(_ controller: ScrollbackFixtureController, context: Context) {}
}

/// Use the live rail host so the fixture exercises theme changes and message lookup.
private final class TranscriptMapTerminal: ObservableObject, TerminalScrollback {
    @Published var requestedRow = -1
    let timeline: WorktreeTimeline
    let snapshot: ScrollbackRows
    lazy var model = ScrollbackMapModel(terminal: self, debounce: .zero)

    init() {
        var history = WorktreeHistory()
        var rows = Array(repeating: "", count: 1000)
        let start = Date.now.addingTimeInterval(-3600)
        for (row, text) in [(230, "Earlier prompt"), (760, "Earlier in the group"), (800, "Later prompt")] {
            rows[row] = text
            history.record(.init(text: text, at: start.addingTimeInterval(Double(row))))
        }
        rows[500] = "Middle reply"
        history.record(.init(id: "middle", text: rows[500], at: start.addingTimeInterval(500), runtime: "codex"))
        timeline = WorktreeTimeline(history: history, brief: nil)
        snapshot = ScrollbackRows(rows: rows, firstRow: 0, totalRows: rows.count)
    }

    func scrollbackRows(limit: Int) -> ScrollbackRows? { snapshot }
    func firstRowText() -> String? { snapshot.rows.first }
    func scroll(toRow row: Int) { requestedRow = row }
}

private struct TranscriptMapFixture: View {
    @StateObject private var terminal = TranscriptMapTerminal()
    private let colors = ProcessInfo.processInfo.arguments.contains("--light-terminal")
        ? "background = #f5f5f5\nforeground = #282a30" : "background = #282a30\nforeground = #f5f5f5"

    var body: some View {
        let theme = GhosttyThemeColors(parsingConfigText: colors)
        ScrollbackFixture(colors: colors)
            .overlay(alignment: .topTrailing) {
                ScrollbackMapOverlayHost(model: terminal.model, timeline: terminal.timeline, terminalTheme: theme)
                    .padding(.top, 110)
            }
            .overlay(alignment: .bottomLeading) {
                Text("\(terminal.requestedRow)")
                    .foregroundStyle(theme.foreground)
                    .accessibilityIdentifier("transcript-map.requested-row")
            }
            .preferredColorScheme(theme.isDark ? .light : .dark)
            .onAppear { terminal.model.update(viewport: .init(offset: 960, length: 40, total: 1000)) }
    }
}

private final class ScrollbackFixtureController: UIViewController {
    var colors = ""
    let container = TerminalInputContainerView()
    let session = InMemoryTerminalSession(write: { _ in }, resize: { _ in })
    let status = UILabel()
    var timer: Timer?
    var nextRow = 0
    var follower = ProcessInfo.processInfo.arguments.contains("--follower")

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        container.terminalView.controller = MobileTerminalControllerFactory.make(configText: "font-size = 14\nscrollback-limit = 10000000\n" + colors)
        container.terminalView.configuration = .init(backend: .inMemory(session))
        // Fullscreen panes install this recognizer even when the test does not
        // navigate back, so exercise its competition with vertical drags.
        container.onBackRequested = {}
        container.accessibilityIdentifier = "Scrollback terminal"
        view.addSubview(container)
        status.accessibilityIdentifier = "Scrollback status"
        status.textColor = .white
        status.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        status.numberOfLines = 3
        view.addSubview(status)
        let controls = UIStackView()
        controls.axis = .horizontal
        controls.distribution = .fillEqually
        for (title, action) in [("Append", #selector(appendOutput)), ("Stream", #selector(streamOutput)), ("Switch owner", #selector(switchOwner)), ("Top", #selector(top)), ("Bottom", #selector(bottom))] {
            let button = UIButton(type: .system)
            button.setTitle(title, for: .normal)
            button.addTarget(self, action: action, for: .touchUpInside)
            controls.addArrangedSubview(button)
        }
        controls.tag = 123
        view.addSubview(controls)
        Task { @MainActor in
            self.view.layoutIfNeeded()
            if self.follower {
                let renderer = MobilePagedTerminalRenderer(session: self.session) { cols, rows in
                    self.container.authoritativeGrid = .init(cols: cols, rows: rows)
                    self.container.layoutIfNeeded()
                }
                try await renderer.resize(cols: 80, rows: 24)
                self.container.snapshotScrollView.showsAdditionalHistory = true
            }
            self.appendRows(500)
            try await MobilePagedTerminalRenderer(session: self.session, prepareGrid: { _, _ in }).flushOutput()
            self.timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateStatus() }
            }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let area = view.safeAreaLayoutGuide.layoutFrame
        status.frame = CGRect(x: area.minX, y: area.minY, width: area.width, height: 50)
        view.viewWithTag(123)?.frame = CGRect(x: area.minX, y: status.frame.maxY, width: area.width, height: 44)
        container.frame = CGRect(x: area.minX, y: status.frame.maxY + 44, width: area.width, height: max(1, area.height - 94))
    }

    func appendRows(_ count: Int) {
        let lines = (nextRow..<(nextRow + count)).map { String(format: "ROW-%06d", $0) }
        nextRow += count
        session.receive(lines.joined(separator: "\r\n") + "\r\n")
    }
    @objc func appendOutput() { appendRows(50) }
    @objc func streamOutput() {
        Task { @MainActor in
            for _ in 0..<150 {
                self.appendRows(1)
                try await Task.sleep(for: .milliseconds(30))
            }
        }
    }
    @objc func bottom() { _ = container.terminalView.surface?.performAction("scroll_to_bottom") }
    @objc func top() { _ = container.terminalView.surface?.scrollToRow(5) }
    @objc func switchOwner() {
        follower.toggle()
        container.authoritativeGrid = follower ? .init(cols: 80, rows: 24) : nil
        container.snapshotScrollView.showsAdditionalHistory = follower
        container.layoutIfNeeded()
    }
    func updateStatus() {
        guard let bar = container.snapshotScrollView.scrollbar else { return }
        let first = session.readViewportText()?.split(separator: "\n").first.map(String.init) ?? ""
        let scroll = container.snapshotScrollView
        let firstFrame = scroll.additionalHistoryFrameForTesting ?? container.terminalView.frame
        let gap = max(0, firstFrame.minY - scroll.contentOffset.y)
        let value = "\(follower ? "follower" : "leader") offset=\(bar.offset) total=\(bar.total) len=\(bar.len) gap=\(Int(gap)) width=\(Int(container.bounds.width)) height=\(Int(container.bounds.height)) first=\(first)"
        status.text = value
        status.accessibilityValue = value
    }
    deinit { timer?.invalidate() }
}

private final class SideRailSocket: WebSocketClient, @unchecked Sendable {
    func send(_ frame: WebSocketFrame) async throws {
        // An SGR mouse report, such as ESC [ < 0 ; 40 ; 12 M.
        guard case .binary(let data) = frame, String(decoding: data, as: UTF8.self).contains("\u{1B}[<") else { return }
        await MainActor.run { SideRailMouse.shared.reports += 1 }
    }
    func receive() async throws -> WebSocketFrame {
        try await Task.sleep(for: .seconds(86_400))
        throw CancellationError()
    }
    func close() {}
}

/// Counts the clicks that reach a program tracking the mouse, with `--mouse-program`.
@MainActor @Observable
private final class SideRailMouse {
    static let shared = SideRailMouse()
    static let isTracked = ProcessInfo.processInfo.arguments.contains("--mouse-program")
    var reports = 0
}

/// The production phone session screen, with a long agent conversation, its scrollback rail and the agents sidebar.
@MainActor
private struct SideRailFixture: View {
    @State private var client = SessionClient(sessionName: "lead", webSocketFactory: { SideRailSocket() })
    @State private var controller = MobileTerminalControllerFactory.make(configText: "font-size = 12\nscrollback-limit = 10000000\nbackground = #282c34\nforeground = #dddddd\n")
    @State private var coordinator = RemoteConnectionCoordinator(
        directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), connectionsAllowedInitially: false)
    @State private var path = NavigationPath()
    private static let prompts = ["Fix the login timeout on slow networks", "Can you also cover the retry path?",
        "Why did the snapshot test change?", "Rename the helper and rerun the tests", "Split the settings screen into two files",
        "Check the iPad layout too", "Write the release note", "Open a draft pull request"]
    private let host = Host(label: "Studio", baseURL: URL(string: "https://fixture.invalid")!)
    private let start = Date.now.addingTimeInterval(-7200)

    private var row: WorktreePanes {
        var history = WorktreeHistory()
        for (index, prompt) in Self.prompts.enumerated() {
            history.record(.init(text: prompt, at: start.addingTimeInterval(Double(index) * 800)))
        }
        func leaf(_ id: String, _ title: String) -> PaneLayoutNode {
            .leaf(sessionName: id, title: title, attentionText: nil, isBusy: false, attentionSource: nil)
        }
        return WorktreePanes(path: "/repo/login", displayName: "login-timeout", repoDisplayName: "Sample", displayBranch: "login-timeout",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: .split(direction: .horizontal, ratio: 0.5, left: leaf("lead", "Lead"),
                right: .split(direction: .vertical, ratio: 0.5, left: leaf("reviewer", "Reviewer"), right: leaf("tester", "Tester"))),
            sidebar: .init(id: "login", projectID: "sample",
                brief: WorktreeBrief(recap: AttentionRecap(title: "Fix login timeouts", context: "Slow networks sign people out",
                    completed: "Retry path covered", next: "Open the pull request"), at: Date()), history: history, emoji: "🔑"),
            agents: [.init(id: "lead", name: "Lead", provider: "claude", status: "running", sessionName: "lead"),
                     .init(id: "reviewer", name: "Reviewer", provider: "codex", status: "running", sessionName: "reviewer"),
                     .init(id: "tester", name: "Tester", provider: "claude", status: "running", sessionName: "tester")])
    }

    private var transcript: Data {
        var lines: [String] = []
        for (index, prompt) in Self.prompts.enumerated() {
            lines.append("\u{1B}[1m> \(prompt)\u{1B}[0m")
            lines.append("")
            for line in 1...45 { lines.append("  \(index + 1).\(line)  edited Sources/Login/File\(line).swift +\(line)") }
            lines.append("")
        }
        return Data((lines.joined(separator: "\r\n") + "\r\n> ").utf8)
    }

    var body: some View {
        NavigationStack(path: $path) {
            List { Button("login-timeout") { open() } }
                .navigationTitle("Worktrees")
                .navigationDestination(for: SessionStep.self) { step in
                    SingleSessionView(step: step, navigationPath: $path, isFullScreen: true,
                                      attentionWorktrees: [row], initialClient: client, initialController: controller)
                }
        }
        .environment(\.remoteConnectionCoordinator, coordinator)
        .preferredColorScheme(.dark)
        .overlay(alignment: .top) {
            if SideRailMouse.isTracked {
                Text("\(SideRailMouse.shared.reports)").font(.caption2)
                    .accessibilityIdentifier("side-rail.mouse-reports").allowsHitTesting(false)
            }
        }
        .task {
            client.start()
            open()
            // Wait for the first grid so the transcript wraps at the phone's width.
            try? await Task.sleep(for: .seconds(2))
            client.session.receive(transcript)
            if SideRailMouse.isTracked { client.session.receive(Data("\u{1B}[?1000h\u{1B}[?1006h".utf8)) }
        }
    }

    private func open() {
        path.append(SessionStep(host: host, worktreePath: "/repo/login", sessionName: "lead", title: "Lead"))
    }
}

/// A long Agent Chat transcript, whose rail shares the terminal's touch handling.
private struct ChatRailFixture: View {
    @State private var model = AgentChatModel(retryDelays: [])
    private let connection: AgentChatConnection = {
        let items = (1...12).flatMap { turn -> [AgentChatItem] in
            [.init(id: "u-\(turn)", turnID: "t-\(turn)", kind: .user, text: "Sample request \(turn)", isComplete: true),
             .init(id: "a-\(turn)", turnID: "t-\(turn)", kind: .agent,
                   text: String(repeating: "Reply \(turn) explains the change. ", count: 25), isComplete: true)]
        }
        let snapshot = AgentChatSnapshot(binding: .init(agentID: "lead", assignmentID: "A", conversationID: "C"), items: items)
        let (updates, _) = AsyncStream<AgentChatUpdate>.makeStream()
        return AgentChatConnection(open: { .attached(snapshot, updates) }, submit: { _ in .accepted }, answer: { _, _, _ in true })
    }()

    var body: some View {
        AgentChatView(model: model, tabID: "chat-rail", agentName: "Lead", connection: connection,
                      theme: .fallback, showTerminal: nil)
    }
}

private struct BrowserControlFixture: View {
    @State private var activated = false
    var body: some View {
        VStack(spacing: 24) {
            RemoteOpenButton.floatingControl(availableCount: 1, isBusy: false) { activated = true }
                .padding(14)
            Text(activated ? "Activated" : "Idle")
        }
        .preferredColorScheme(.light)
    }
}

/// Launch-only interaction fixture for the production clipped-pane controls.
private struct ImageControlsFixture: View {
    private var wide: Bool { ProcessInfo.processInfo.arguments.contains("--wide-controls") }
    private var previewsHTML: Bool { ProcessInfo.processInfo.arguments.contains("--preview-html") }
    @State private var coordinator = RemoteConnectionCoordinator(
        directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
        connectionsAllowedInitially: false)
    @State private var host = Host(label: "Fixture Mac", baseURL: URL(string: "https://host.invalid")!)
    @State private var offers: [RemoteOpenOffer] = []
    @State private var selectionWord = "sample" + UUID().uuidString.prefix(8).lowercased()
    @State private var pastedSelection = false
    private let device = RemoteDeviceID(value: "fixture-phone")
    private var markdown: Data { Data("# Notes \(selectionWord)".utf8) }
    private var bytes: Data {
        if previewsHTML {
            let title = ProcessInfo.processInfo.arguments.contains("--preview-collection") ? "<h1>Résumé — preview</h1>" : ""
            return Data("<!doctype html><meta name='viewport' content='width=device-width'><style>p { -webkit-user-select: none }</style>\(title)<p>\(selectionWord) in this passage</p>".utf8)
        }
        return UIGraphicsImageRenderer(size: CGSize(width: 160, height: 120)).pngData { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 160, height: 120))
        }
    }

    var body: some View {
        if previewsHTML {
            VStack {
                pane
                PasteButton(payloadType: String.self) { pastedSelection = $0 == [selectionWord] }
                if pastedSelection { Text("Pasted the selected word") }
            }
        } else if wide {
            VStack(spacing: 0) { pane; Spacer(minLength: 0) }
                .frame(maxWidth: .infinity).background(.black)
                .preferredColorScheme(.dark)
        } else { pane }
    }

    private var pane: some View {
        Color.black.frame(width: wide ? 360 : 78, height: wide ? 520 : 78)
            .overlay(alignment: .topLeading) {
                if wide {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("~/projects/graftty").foregroundStyle(.secondary)
                        Text("$ swift test").foregroundStyle(.green)
                        Text("Build complete.")
                        Text("All tests passed.").foregroundStyle(.green)
                    }
                    .font(.system(size: 16, design: .monospaced))
                    .foregroundStyle(.white).padding(.top, 100).padding(.leading, 12)
                }
            }
            .overlay(alignment: .topLeading) {
                if wide {
                    TerminalFloatingGlyphButton(systemName: "chevron.left", accessibilityLabel: "Back", action: {})
                        .modifier(TerminalFloatingControlPlacement())
                }
            }
            .overlay(alignment: .topTrailing) {
                RemoteOpenButton(host: host, worktree: "/fixture", coordinator: coordinator, sessionName: "pane",
                    ownerDeviceID: device, isActive: true, managementTransport: { request, _ in
                        if case .openResource(_, .read(let id, _)) = request {
                            let data = offers.first(where: { $0.id == id })?.filename == "notes.md" ? markdown : bytes
                            return .openResource(.chunk(data))
                        }
                        return .openResource(.offers(offers))
                    }, browserConnectionReady: true, isPaneFocused: true, hasOwnershipSnapshot: true,
                    isPaneOwner: { true }, canPresentAuthentication: { true }, terminalRequest: .constant(nil))
                    .modifier(TerminalFloatingControlPlacement()).padding(.trailing, 12)
            }
            .clipped()
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Image pane")
            .accessibilityIdentifier("Image pane")
            .preferredColorScheme(wide ? .dark : .light)
            .onAppear {
                guard offers.isEmpty else { return }
                let group = UUID()
                if ProcessInfo.processInfo.arguments.contains("--preview-collection") {
                    offers.append(RemoteOpenOffer(id: UUID(), filename: "notes.md", byteCount: markdown.count,
                        paneSessionName: "pane", previewKind: "file", previewOwnerDeviceID: device, previewGroupID: group))
                }
                offers.append(RemoteOpenOffer(id: UUID(), filename: previewsHTML ? "report.html" : "image.png", byteCount: bytes.count,
                    paneSessionName: "pane", previewKind: previewsHTML ? "file" : "image", previewOwnerDeviceID: device, previewGroupID: group))
            }
    }
}


/// Uses real mobile Back chrome, target resolution, SessionStep routing, and
/// terminal views. Only the remote snapshot and byte stream are deterministic.
@MainActor
private struct RecentPaneFixture: View {
    @State private var model = RecentPaneFixtureModel()
    @State private var keyboardTop: CGFloat = 0
    /// The agent workspace's top-right controls need a coordinator.
    @State private var coordinator: RemoteConnectionCoordinator? =
        ProcessInfo.processInfo.arguments.contains("--agent-workspace") ? RemoteConnectionCoordinator() : nil
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        NavigationStack(path: $model.path) {
            picker
                .navigationDestination(for: Host.self) { _ in picker }
                .navigationDestination(for: ProjectStep.self) { _ in picker }
                .navigationDestination(for: SessionStep.self) { step in
                    let key = step.host.id.uuidString + step.sessionName
                    SingleSessionView(step: step, navigationPath: $model.path,
                        isFullScreen: sizeClass != .regular, showsProjectRail: false,
                        isEmbeddedPane: sizeClass == .regular,
                        onBackToWorktrees: {
                            RootView.applyCompactBack(step: step, appState: model.state,
                                navigationPath: &model.path, showsProjectRail: false)
                        }, retainedPanes: model.pool, attentionWorktrees: model.rows,
                        initialClient: model.clients[key], initialController: model.controllers[key])
                        .id(step.paneIdentity)
                        .task(id: key) { await model.feedAttachedPane(step) }
                        .overlay(alignment: .bottom) {
                            TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                                Text("\(step.host.label) | \(step.worktreePath ?? "") | \(step.sessionName) | "
                                    + (model.clients[key]?.session.readViewportText() ?? ""))
                                    .font(.caption2).accessibilityIdentifier("Recent pane rendered target")
                            }.allowsHitTesting(false)
                            Text(String(Double(keyboardTop)))
                                .font(.caption2).accessibilityIdentifier("Recent pane keyboard top")
                                .allowsHitTesting(false)
                        }
                }
        }
        .environment(\.recentPaneActions, .init(history: model.state.recentPanes, open: { entry in
            Task { await model.open(entry) }
        }))
        .environment(\.remoteConnectionCoordinator, coordinator)
        // Prevent unrelated live dialing in this deterministic fixture.
        .environment(\.scenePhase, .inactive)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { notification in
            if let value = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue {
                keyboardTop = value.cgRectValue.minY
            }
        }
        .alert("Could not open pane", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") { model.error = nil }
        } message: { Text(model.error ?? "") }
    }

    private var picker: some View {
        List {
            ForEach(model.rows, id: \.path) { row in
                Button("Open \(row.displayName)") { model.select(row) }
            }
        }.navigationTitle("Recent pane worktrees")
    }
}

@MainActor @Observable
private final class RecentPaneFixtureModel {
    let host = Host(label: "Studio", baseURL: URL(string: "https://fixture.invalid")!)
    let state = MobileAppModel(defaults: UserDefaults(suiteName: "recent-pane-fixture-\(UUID())")!)
    let feed = MultiHostFeed(coordinator: nil)
    var path = NavigationPath()
    var error: String?
    var clients: [String: SessionClient] = [:]
    var controllers: [String: TerminalController] = [:]
    var rows: [WorktreePanes] = []
    let pool = RetainedPaneClientPool<RetainedMobilePane>()
    private var fedPanes: Set<String> = []
    var generation = 0

    init() {
        for name in ["alpha", "beta", "removed"] {
            let route = "pane-\(name)"
            let leaf = PaneLayoutNode.leaf(sessionName: route, title: "Terminal \(name)", attentionText: nil, isBusy: false, attentionSource: nil)
            let layout: PaneLayoutNode = name == "beta" ? .split(direction: .horizontal, ratio: 0.5,
                left: .leaf(sessionName: "pane-decoy", title: "Decoy", attentionText: nil, isBusy: false, attentionSource: nil), right: leaf) : leaf
            let paneIDs = Dictionary(uniqueKeysWithValues: layout.leaves.map { ($0.sessionName, "slot-" + $0.sessionName) })
            let row = WorktreePanes(path: "/repo/\(name)", displayName: name, repoDisplayName: "Project", displayBranch: name,
                state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
                layout: layout, sidebar: .init(id: name, projectID: "project", paneIDs: paneIDs, paneSlotIDs: Array(paneIDs.values)),
                // Hosts with managed-agent support send an empty list for
                // worktrees that have never run an agent.
                agents: ProcessInfo.processInfo.arguments.contains("--agent-workspace")
                    ? [.init(id: "agent-\(name)", name: "Codex \(name)", provider: "codex", status: "running", sessionName: route)]
                    : ProcessInfo.processInfo.arguments.contains("--empty-agent-list") ? [] : nil)
            state.recentPanes.record(hostID: host.id, hostLabel: host.label, worktree: row, sessionName: route)
            guard name != "removed" else { continue }
            rows.append(row)
            for pane in layout.leaves {
                let client = SessionClient(sessionName: pane.sessionName, webSocketFactory: { RecentPaneFixtureSocket() })
                _ = pool.acquire(.init(hostID: host.id, sessionName: pane.sessionName)) { RetainedMobilePane(client: client) }
                client.start()
                clients[host.id.uuidString + pane.sessionName] = client
                controllers[host.id.uuidString + pane.sessionName] = MobileTerminalControllerFactory.make(configText: "font-size = 14")
            }
        }
    }

    func feedAttachedPane(_ step: SessionStep) async {
        let key = step.host.id.uuidString + step.sessionName
        guard !fedPanes.contains(key) else { return }
        for _ in 0..<100 {
            guard !Task.isCancelled else { return }
            if pool.cached(.init(hostID: step.host.id, sessionName: step.sessionName))?.container?.terminalView.surface != nil {
                let marker = step.sessionName.replacingOccurrences(of: "pane-", with: "").uppercased()
                clients[key]?.session.receive(Data("VISIBLE_\(marker)\r\n".utf8))
                fedPanes.insert(key)
                return
            }
            do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
        }
    }

    func select(_ row: WorktreePanes) {
        generation += 1
        guard let pane = row.layout?.leaves.first else { return }
        select(.init(rows: rows, worktree: row, pane: pane))
    }

    private func select(_ target: MobileNotificationActivation.Target) {
        RootView.applyActivationTarget(target, host: host, feed: feed, to: state)
        state.recentPanes.record(hostID: host.id, hostLabel: host.label, worktree: target.worktree, sessionName: target.pane.sessionName)
        path = RootView.compactSelection(appState: state, hosts: [host], showsProjectRail: false)!.path
    }

    func open(_ entry: MobileRecentPanes.Entry) async {
        generation += 1
        let captured = generation
        let oldPath = path
        do {
            let target = try await MobileRecentPanes.resolve(entry, fetch: { self.rows }, reopen: { _ in },
                isCurrent: { self.generation == captured && self.path == oldPath })
            select(target)
        } catch { state.recentPanes.forget(entry); self.error = "This pane is no longer available." }
    }
}

private final class RecentPaneFixtureSocket: WebSocketClient, @unchecked Sendable {
    func send(_ frame: WebSocketFrame) async throws {}
    func receive() async throws -> WebSocketFrame {
        try await Task.sleep(for: .seconds(30))
        throw CancellationError()
    }
    func close() {}
}

#endif

#if GRAFTTY_BROWSER_CONTROL_FIXTURE
/// Disposable output and file I/O; keyboard, scrolling, chrome and Quick Look
/// use the production SingleSessionView and terminal renderer.
private final class ReadabilitySocket: WebSocketClient, @unchecked Sendable {
    let stream: AsyncStream<WebSocketFrame>
    let continuation: AsyncStream<WebSocketFrame>.Continuation
    private let lock = NSLock()
    private var revision: UInt64 = 0
    var supportsWebControlTextFrames: Bool { true }
    init() {
        (stream, continuation) = AsyncStream.makeStream()
    }
    func send(_ frame: WebSocketFrame) async throws {}
    func receive() async throws -> WebSocketFrame {
        for await frame in stream { return frame }
        throw CancellationError()
    }
    func close() { continuation.finish() }
    func sendHello(clientID: DisplayClientID, kind: DisplayClientKind, role: DisplayClientRole,
                   visible: Bool, cols: Int, rows: Int) async {
        await ownerResize(clientID: clientID, epoch: 1, cols: cols, rows: rows)
    }
    func ownerResize(clientID: DisplayClientID, epoch: UInt64, cols: Int, rows: Int) async {
        let next = lock.withLock { revision += 1; return revision }
        guard let grid = try? DisplayGrid(cols: UInt16(clamping: cols), rows: UInt16(clamping: rows)),
              let snapshot = try? DisplayOwnershipSnapshot(sessionName: "readability", ownerClientID: clientID,
                ownerKind: .ios, grid: grid, epoch: 1, revision: next, ownerIdentity: "ssh-device:integration-phone") else { return }
        continuation.yield(.text(WebControlEnvelope.ownership(snapshot).encoded()))
    }
}

@MainActor
private struct TerminalReadabilityFixture: View {
    @State private var fixture: AgentPreviewFixture
    init() {
        let socket = ReadabilitySocket()
        let client = SessionClient(sessionName: "readability", webSocketFactory: { socket })
        _fixture = State(initialValue: AgentPreviewFixture(client: client,
            host: Host(label: "Disposable Mac", baseURL: URL(string: "https://fixture.invalid")!),
            worktree: "/disposable/readability", retained: true, embedded: false, channel: PreviewChannelProbe()))
    }
    private var row: WorktreePanes {
        WorktreePanes(path: fixture.worktree, displayName: "Readable output", repoDisplayName: "Trial",
            displayBranch: "readability", state: .running, isMainCheckout: false,
            prBadge: nil, stats: nil, attentionText: nil,
            layout: .leaf(sessionName: "readability", title: "Readable output", attentionText: nil, isBusy: false, attentionSource: nil),
            agents: [.init(id: "readability", name: "Readable output", provider: "codex", status: "running", sessionName: "readability")])
    }
    var body: some View {
        SingleSessionView(step: SessionStep(host: fixture.host, worktreePath: fixture.worktree,
            sessionName: "readability", title: "Readable output"), navigationPath: .constant(NavigationPath()),
            showsProjectRail: false, retainedPanes: fixture.pool, attentionWorktrees: [row],
            initialClient: fixture.client, initialController: fixture.controller,
            previewManagementTransport: fixture.management)
        .environment(\.remoteConnectionCoordinator, fixture.coordinator)
        .environment(\.biometricGate, fixture.gate)
        .environment(\.scenePhase, .active)
        .task {
            fixture.gate.applicationWillEnterForeground()
            await fixture.gate.authenticate()
            fixture.client.start()
            // Wait for the real keyboard to open before printing. Isolated
            // synthetic host output avoids touching any user's shell session.
            try? await Task.sleep(for: .seconds(5))
            let args = ProcessInfo.processInfo.arguments
            let requested = args.firstIndex(of: "--rows").map { Int(args[$0 + 1]) ?? 2 } ?? 2
            let count = requested > 0 ? requested : Int(MobileTerminalRegistry.shared.container(hostID: fixture.host.id, sessionName: "readability")?.terminalGridMetrics?.rows ?? 20)
            let words = ["APRICOT", "BANANA", "COCONUT", "DRAGONFRUIT", "ELDERBERRY"]
            let text = (0..<count).map { "\(words[$0 % words.count])\(String(format: "%02d", $0 + 1)) readable row" }.joined(separator: "\r\n")
            fixture.client.session.receive(Data(("\u{1b}[3J\u{1b}[2J\u{1b}[H" + text).utf8))
        }
    }
}

@MainActor
private final class WorktreeDeleteFixtureModel {
    let project = SidebarProject(id: "studio:repo", repositoryID: "/repo", name: "graftty")
    let suite: String
    let defaults: UserDefaults
    let feed: MultiHostFeed
    let navigation: SidebarNavigationState

    init() {
        let suite = "worktree-delete-fixture-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(true, forKey: SidebarLayoutPolicy.projectRailSettingKey)
        self.suite = suite
        self.defaults = defaults
        var blocked = SidebarWorktreeMetadata(id: "studio:repo:ci", projectID: project.id, emoji: "🛰️")
        var check = WorktreeBlocker(reason: "Waiting for CI", interval: 300, now: .now)
        check.lastChecked = Date().addingTimeInterval(-180)
        check.result = "Four of six jobs passed"
        blocked.queue = .blocked(check)
        let waiting = ProcessInfo.processInfo.arguments.contains("--waiting-pin")
        let stop = waiting ? SidebarAgentStop(agentName: "Codex", stoppedAt: .now,
            recap: .init(title: "Ready", completed: "Built", next: "Review", need: "Ship this?")) : nil
        let rows: [WorktreePanes] = [
            WorktreePanes(path: "/repo", displayName: "graftty", repoDisplayName: "graftty", repositoryID: "/repo",
                displayBranch: "main", state: .running, isMainCheckout: true, prBadge: nil, stats: nil,
                attentionText: nil, layout: nil, sidebar: .init(id: "studio:repo:main", projectID: project.id, isPinned: true)),
            WorktreePanes(path: "/repo/merged-wt", displayName: "merged-wt", repoDisplayName: "graftty", repositoryID: "/repo",
                displayBranch: "merged-wt", state: .running, isMainCheckout: false,
                prBadge: .init(number: 42, state: .merged, checks: .success, url: URL(string: "https://example.com/pull/42")!),
                stats: .init(ahead: 9, behind: 0, hasUncommittedChanges: false, baseRef: "main"),
                attentionText: nil, layout: nil,
                sidebar: .init(id: "studio:repo:merged", projectID: project.id, isPinned: false)),
            WorktreePanes(path: "/repo/feature-wt", displayName: "feature-wt", repoDisplayName: "graftty", repositoryID: "/repo",
                displayBranch: "feature-wt", state: .running, isMainCheckout: false, prBadge: nil,
                stats: .init(ahead: 3, behind: 2, hasUncommittedChanges: true, baseRef: "main"),
                attentionText: nil, layout: nil,
                sidebar: .init(id: "studio:repo:feature", projectID: project.id, unseenAgentStop: stop,
                               lastAgentStop: stop, isPinned: waiting)),
            WorktreePanes(path: "/repo/stale-wt", displayName: "stale-wt", repoDisplayName: "graftty", repositoryID: "/repo",
                displayBranch: "stale-wt", state: .stale, isMainCheckout: false, prBadge: nil, stats: nil,
                attentionText: nil, layout: nil,
                sidebar: .init(id: "studio:repo:stale", projectID: project.id, isPinned: false)),
            WorktreePanes(path: "/repo/ci", displayName: "ci-watch", repoDisplayName: "graftty", repositoryID: "/repo",
                displayBranch: "ci", state: .running, isMainCheckout: false, prBadge: nil, stats: nil,
                attentionText: nil, layout: nil, sidebar: blocked),
        ]
        let frames = AsyncStream<RemoteWorktreeUpdate>.makeStream()
        frames.continuation.yield(.frame(.snapshot(rows, sidebar: SidebarSnapshot(projects: [project]))))
        frames.continuation.finish()
        let host = Host(label: "Studio", baseURL: URL(string: "https://fixture.invalid")!)
        let feed = MultiHostFeed(coordinator: nil, updates: { _ in frames.stream })
        feed.setHosts([host])
        let nav = SidebarNavigationState(prefix: "delete-fixture", defaults: defaults, collapsed: true)
        nav.selectedProjectID = project.id
        self.feed = feed
        self.navigation = nav
    }

    deinit {
        defaults.removePersistentDomain(forName: suite)
    }
}

@MainActor
private struct WorktreeDeleteFixture: View {
    @State private var model = WorktreeDeleteFixtureModel()
    @State private var openedPath: String?
    private let theme = GhosttyThemeColors(backgroundRGB: .init(r: 0.1, g: 0.2, b: 0.4),
                                          foregroundRGB: .init(r: 1, g: 1, b: 1))

    var body: some View {
        Group {
            if UIDevice.current.userInterfaceIdiom == .pad {
                RegularSplitView(columnVisibility: .constant(.all), minSidebarWidth: 285,
                                 idealSidebarWidth: 360, maxSidebarWidth: 676, isDarkTheme: theme.isDark) {
                    WorktreeListContent(feed: model.feed, isSidebar: true, theme: theme, onSelect: { _, row in openedPath = row.path }, onSelectPane: { _, row, _ in openedPath = row.path },
                        navigation: model.navigation)
                        .themedSidebarSurface(theme)
                } detail: {
                    Text("Detail")
                }
                .preferredColorScheme(.dark)
            } else {
                NavigationStack {
                    WorktreeListContent(feed: model.feed, isSidebar: false, onSelect: { _, row in openedPath = row.path }, onSelectPane: { _, row, _ in openedPath = row.path },
                        navigation: model.navigation, project: model.project)
                }
            }
        }
        .overlay { if let openedPath { Text("Worktree opened").accessibilityValue(openedPath) } }
        .defaultAppStorage(model.defaults)
        .task { await model.feed.observe() }
    }
}
#endif
