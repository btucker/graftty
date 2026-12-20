import Foundation
import Testing
@testable import GrafttyMobileKit

#if canImport(UIKit) && !targetEnvironment(macCatalyst)
import GrafttyCommandUI
import GrafttyProtocol
import GrafttyRemoteClient
import SwiftUI
import UIKit

@MainActor
struct QuestionKeyboardTests {
    @Test("@spec IOS-4.81: While a stopped-turn question is presented on iPhone, the application shall keep the terminal from taking keyboard focus or resizing for the reply field.")
    func questionKeyboard() async throws {
        let socket = QuestionSocket()
        let client = SessionClient(sessionName: "viewport", webSocketFactory: { socket })
        defer { client.stop() }
        var recap = AttentionRecap(title: "Testing", completed: "Built the app.", next: "Run tests.", need: "Which tests should run?")
        recap.catchUp = "The build is ready. Choose the test coverage before publishing the next version."
        recap.files = ["One.swift", "Two.swift", "Three.swift", "Four.swift"]
        recap.options = ["Unit", "Integration", "Both"].map { .init(label: $0, cost: "Run tests") }
        let stop = SidebarAgentStop(agentName: "Agent", stoppedAt: Date(), recap: recap,
                                    paneSlotID: "slot", providerSessionKey: "agent")
        let row = WorktreePanes(path: "/repo", displayName: "Testing", repoDisplayName: "Repo", displayBranch: "test",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: .leaf(sessionName: "viewport", title: "Agent", attentionText: nil, isBusy: false, attentionSource: nil),
            sidebar: .init(id: "repo", projectID: "project", paneIDs: ["viewport": "slot"], unseenAgentStop: stop, lastAgentStop: stop),
            agents: [.init(id: "agent", name: "Agent", provider: "codex", status: "running", sessionName: "viewport")])
        let mac = Host(label: "Mac", baseURL: URL(string: "https://mac.local")!)
        let project = SidebarProject(id: "project", repositoryID: "/repo", name: "Repo")
        let feed = MultiHostFeed(coordinator: nil)
        feed.setHosts([mac])
        feed.receive(.frame(.snapshot([row], sidebar: SidebarSnapshot(projects: [project]))), from: mac)
        let step = SessionStep(host: mac, worktreePath: row.path, sessionName: "viewport", title: "Agent", worktreeProject: project)
        let path = Binding.constant(NavigationPath([step]))
        let navigation = SidebarNavigationState(prefix: "decision.\(UUID())")
        let controller = MobileTerminalControllerFactory.make(configText: "font-size = 14")
        let root = NavigationStack(path: path) {
            Color.clear.navigationDestination(for: SessionStep.self) { step in
                SingleSessionView(step: step, navigationPath: path, showsProjectRail: true,
                    sidebarNavigation: navigation, attentionWorktrees: [row], initialClient: client, initialController: controller,
                    previewManagementTransport: { _, _ in .openResource(.offers([])) })
            }
        }
        .environment(WorktreeDecisionStore())
        .environment(\.worktreeContextActions, .init(openWorktree: { _, _ in false }, answerQuestion: { _ in nil }))
        .environment(\.multiHostFeed, feed)
        .environment(\.remoteConnectionCoordinator, RemoteConnectionCoordinator())
        .environment(\.scenePhase, .active)
        let host = UIHostingController(rootView: root)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        try await awaitCommittedLayout("question sheet") {
            host.presentedViewController?.view.window != nil && host.presentedViewController?.isBeingPresented == false
        }
        let sheet = try #require(host.presentedViewController)
        let container = try #require(descendants(of: host.view).compactMap { $0 as? TerminalInputContainerView }.first)
        let bounds = container.bounds
        try #require(bounds.height > 0)
        let reply = try #require(descendants(of: sheet.view).first { $0 is UITextView || $0 is UITextField })
        #expect(!reply.isFirstResponder)

        // The attachment finishes after the stopped turn has opened the sheet.
        client.start()
        try await awaitCommittedLayout("hello") { socket.clientID != nil }
        let snapshot = try DisplayOwnershipSnapshot(sessionName: "viewport", ownerClientID: socket.clientID,
            ownerKind: .ios, grid: DisplayGrid(cols: 80, rows: 24), epoch: 1, revision: 0)
        client.handleTextFrame(WebControlEnvelope.ownership(snapshot).encoded())
        try await awaitCommittedLayout("ownership") { client.isOwner }
        #expect(!container.terminalView.isKeyboardInputEnabled)
        #expect(!container.terminalView.isFirstResponder)
        try #require(reply.becomeFirstResponder())
        try await awaitCommittedLayout("focused reply") { reply.isFirstResponder }
        // Hardware keyboards may give the reply focus without a software keyboard frame.
        func postKeyboardFrame(height: CGFloat) {
            let screen = scene.screen.bounds
            let frame = CGRect(x: 0, y: screen.maxY - height, width: screen.width, height: 300)
            NotificationCenter.default.post(name: UIResponder.keyboardWillChangeFrameNotification, object: nil,
                userInfo: [UIResponder.keyboardFrameEndUserInfoKey: NSValue(cgRect: frame)])
        }
        postKeyboardFrame(height: 300)
        defer { postKeyboardFrame(height: 0) }
        let heights = try await observeNaturalLayouts { Int(container.bounds.height) }
        #expect(heights.allSatisfy { $0 == Int(bounds.height) })
        #expect(reply.isFirstResponder)

        // Dismissing a second sheet asks UIKit to restore the reply keyboard.
        let cover = UIViewController()
        cover.modalPresentationStyle = .pageSheet
        await withCheckedContinuation { done in sheet.present(cover, animated: true) { done.resume() } }
        // UIKit can retain the reply as first responder while hiding its input views.
        await withCheckedContinuation { done in cover.dismiss(animated: true) { done.resume() } }
        try await awaitCommittedLayout("restored reply") { reply.isFirstResponder }
        #expect(container.bounds == bounds)
        #expect(container.window === window)
        reply.resignFirstResponder()
        sheet.dismiss(animated: true)
        try await awaitCommittedLayout("terminal keyboard eligibility") {
            host.presentedViewController == nil && container.terminalView.isKeyboardInputEnabled
        }
        postKeyboardFrame(height: 300)
        try await awaitCommittedLayout("terminal reserves the keyboard again") {
            container.bounds.height < bounds.height - 250
        }
    }

    private func descendants(of root: UIView) -> [UIView] {
        [root] + root.subviews.flatMap { descendants(of: $0) }
    }
}

private final class QuestionSocket: WebSocketClient, @unchecked Sendable {
    var supportsWebControlTextFrames: Bool { true }
    @MainActor var clientID: DisplayClientID?
    func sendHello(clientID: DisplayClientID, kind: DisplayClientKind, role: DisplayClientRole, visible: Bool,
                   cols: Int, rows: Int) async {
        await MainActor.run { self.clientID = clientID }
    }
    func send(_ frame: WebSocketFrame) async throws {}
    func receive() async throws -> WebSocketFrame {
        try await Task.sleep(for: .seconds(30))
        throw CancellationError()
    }
    func close() {}
}

#endif
