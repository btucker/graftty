import Testing
import SwiftUI
import UserNotifications
import GrafttyKit
import GrafttyProtocol
@testable import Graftty

@MainActor
struct AgentRecapNotificationTests {
    @Test("@spec NOTIF-1.6: While Graftty is active, agent Attention notifications shall display native banners and sounds using the user's macOS notification settings.")
    func foregroundAgentNotificationsAreVisible() {
        #expect(AgentNotificationRouter.foregroundPresentationOptions(kind: "agent_stop") == [.banner, .sound])
        #expect(AgentNotificationRouter.foregroundPresentationOptions(kind: "remote_attention") == [.banner, .sound])
        #expect(AgentNotificationRouter.foregroundPresentationOptions(kind: nil).isEmpty)
    }

    @Test("@spec NOTIF-1.7: When a stopped turn reaches Graftty through the hook or file handoff, the application shall retain its completion and post a desktop notification once for an ask or explicit notice, ignore duplicate deliveries, and ignore ordinary stops older than recorded activity or provider progress.")
    func recordingAStoppedRecapPostsOnce() {
        var state = AppState(repos: [RepoEntry(path: "/repo", displayName: "Repo",
            worktrees: [WorktreeEntry(path: "/repo/sidebar", branch: "sidebar")])])
        let binding = Binding<AppState>(get: { state }, set: { state = $0 })
        let manager = TerminalManager(socketPath: "/tmp/graftty-recap-notification-test.sock")
        let recap = AttentionRecap(title: "Attention queue", completed: "Tests passed.", next: "Review.", need: "Approve the queue?", emoji: "📥")
        var notifications: [AgentStopNotificationContent] = []
        func record(_ time: Double, recap: AttentionRecap?) {
            GrafttyApp.recordStoppedTurn(callerPath: "/repo/sidebar", runtime: .codex,
                callerAgentID: "agent", sessionID: "session", paneSessionName: nil, recap: recap,
                stoppedAt: Date(timeIntervalSince1970: time), appState: binding, terminalManager: manager,
                postNotification: { notifications.append($0) })
        }
        record(100, recap: recap)
        record(100, recap: recap)
        record(90, recap: recap)
        #expect(notifications.count == 1)
        if let notification = notifications.first {
            let request = AgentNotificationRouter.request(for: notification)
            #expect(request.identifier == notification.identifier)
            #expect(request.content.title == recap.title)
            #expect(request.content.subtitle == "📥 sidebar")
            #expect(request.content.body == recap.need)
            #expect(request.content.sound != nil)
            #expect(request.content.userInfo["worktree_path"] as? String == "/repo/sidebar")
        }
        #expect(state.repos[0].worktrees[0].unseenAgentStop?.stoppedAt == Date(timeIntervalSince1970: 100))
        record(200, recap: recap)
        #expect(notifications.count == 2)
        #expect(notifications[0].identifier == notifications[1].identifier)
        var routineRecap = recap
        routineRecap.need = nil
        routineRecap.completed = "A teammate finished."
        record(250, recap: routineRecap)
        #expect(notifications.count == 2)
        #expect(state.repos[0].worktrees[0].unseenAgentStop?.recap == state.repos[0].worktrees[0].brief?.snapshot(attentionFrom: routineRecap))
        #expect(state.repos[0].worktrees[0].brief?.completed == routineRecap.completed)
        record(300, recap: nil)
        #expect(notifications.count == 2)
        #expect(state.repos[0].worktrees[0].lastAgentStop?.stoppedAt == Date(timeIntervalSince1970: 300))
        state.repos[0].worktrees[0].clearAgentStopAttention(
            providerSessionKey: "codex:session:session", progressedAt: Date(timeIntervalSince1970: 400))
        record(350, recap: recap)
        #expect(notifications.count == 2)
        #expect(state.repos[0].worktrees[0].unseenAgentStop == nil)
        record(450, recap: recap)
        #expect(notifications.count == 3)
    }

    /// Without the link, every client falls back to a document made from the question itself.
    @Test func stoppedQuestionsGainTheirDocument() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("The plan".utf8).write(to: root.appendingPathComponent("plan.md"))
        var state = AppState(repos: [RepoEntry(path: root.path, displayName: "Repo",
            worktrees: [WorktreeEntry(path: root.path, branch: "main")])])
        let binding = Binding<AppState>(get: { state }, set: { state = $0 })
        var recap = AttentionRecap(title: "Plan", completed: "Ready", next: "Build", need: "Approve the plan?")
        recap.files = ["plan.md"]
        let stoppedAt = Date()
        GrafttyApp.recordStoppedTurn(callerPath: root.path, runtime: .codex, callerAgentID: "agent", sessionID: "session",
            paneSessionName: "pane", recap: recap, stoppedAt: stoppedAt, appState: binding,
            terminalManager: TerminalManager(socketPath: "/tmp/graftty-question-document-test.sock"), postNotification: { _ in })
        let stop = try #require(state.repos[0].worktrees[0].unseenAgentStop)
        let request = try #require(QuestionPreview.request(in: state.repos[0].worktrees[0], stoppedAt: stoppedAt,
            paneSessionName: "pane", agentID: "agent", sessionID: "session", finalMessage: nil))
        let store = RemoteOpenStore()
        await GrafttyApp.publishQuestionPreview(request, for: stop.occurrence, appState: binding, store: store,
                                                reload: FilePreviewLiveReload(store: store)).value
        let id = try #require(state.repos[0].worktrees[0].unseenAgentStop?.questionPreviewID)
        let linked = await store.list(worktree: root.path, now: Date()).filter { $0.previewGroupID == id }
        #expect(linked.map(\.filename) == ["plan.md"])
    }
}
