import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

@MainActor
@Suite("A request of a Claude in Chat follows what its helper reports")
struct ClaudeChatPromptRecordTests {
    private typealias Platform = ControlRequestCoreTests.RecordingPlatform

    private let start = Date(timeIntervalSince1970: 2_000_000)

    private func slot(_ platform: Platform) throws -> PaneSlotID {
        try #require(platform.state.repos[0].worktrees[0].splitTree.allLeaves.first)
    }

    private func shown(_ platform: Platform) throws -> Attention? {
        try platform.state.repos[0].worktrees[0].paneAttention[slot(platform)]
    }

    private func isWaiting(_ platform: Platform) throws -> Bool {
        try platform.state.repos[0].worktrees[0].promptOwnsInput(in: slot(platform))
    }

    private func read(_ waiting: [ClaudeChatPrompts.Request], isInChat: Bool = true, at seconds: TimeInterval, on platform: Platform) {
        ControlRequestCore.applyChatPrompts(.init(panes: [.init(
            paneSessionName: platform.paneSession, sessionID: "main", waiting: waiting, isInChat: isInChat, readAt: start + seconds)],
            liveSessions: nil), platform: platform)
    }

    private func sweep(live: Set<String>, on platform: Platform) {
        ControlRequestCore.applyChatPrompts(.init(panes: [], liveSessions: live), platform: platform)
    }

    private func hook(_ reason: AgentHookAttentionReason, call: String, subagent: String? = nil, action: String? = nil,
                      at seconds: TimeInterval, on platform: Platform) {
        if let notification = platform.state.recordAgentAttention(
            callerPath: "/repo", callerAgentID: nil, runtime: .claude, reason: reason, sessionID: "main",
            paneSessionName: platform.paneSession, subagentID: subagent, toolCall: call, action: action, now: start + seconds) {
            platform.notifications.append(notification)
        }
    }

    private let approval = ClaudeChatPrompts.Request(id: "a-approval", reason: .permission)
    private let question = ClaudeChatPrompts.Request(id: "q", reason: .question)

    @Test("@spec CHAT-2.50: When a Claude in Chat waits for an answer to a question, a plan or an approval, the application shall show the request once in Needs Attention until the request is no longer open.",
          arguments: [AgentHookAttentionReason.permission, .question, .planReview])
    func anOpenRequestIsReportedOnce(reason: AgentHookAttentionReason) throws {
        let platform = try Platform()
        let request = ClaudeChatPrompts.Request(id: "r", reason: reason)
        read([request], at: 0, on: platform)
        #expect(try isWaiting(platform))
        #expect(try shown(platform)?.text == AgentStopNotification.attentionText(runtime: .claude, reason: reason, action: nil))

        let changes = platform.stateChanges
        read([request], at: 1, on: platform)
        #expect(platform.stateChanges == changes)
        #expect(platform.notifications.count == 1)

        read([], at: 2, on: platform)
        #expect(try !isWaiting(platform))
        #expect(try shown(platform) == nil)
    }

    @Test func oneAnsweredRequestLeavesTheOther() throws {
        let platform = try Platform()
        read([approval], at: 0, on: platform)
        read([approval, question], at: 1, on: platform)
        read([approval], at: 2, on: platform)
        #expect(try shown(platform)?.text == AgentStopNotification.attentionText(runtime: .claude, reason: .permission, action: nil))
        read([], at: 3, on: platform)
        #expect(try !isWaiting(platform))
    }

    @Test("@spec CHAT-2.51: When Graftty starts again while a Claude in Chat still waits for an answer, the application shall show the request and shall not notify the user of it a second time.")
    func aRestartKeepsTheRequest() throws {
        let platform = try Platform()
        read([approval], at: 0, on: platform)
        platform.state = try JSONDecoder().decode(AppState.self, from: JSONEncoder().encode(platform.state))
        read([approval], at: 60, on: platform)
        #expect(try isWaiting(platform))
        #expect(platform.notifications.count == 1)
        read([], at: 61, on: platform)
        #expect(try !isWaiting(platform))
    }

    @Test func aDismissedRequestIsNotReportedAgain() throws {
        let platform = try Platform()
        read([approval], at: 0, on: platform)
        let pane = try slot(platform)
        _ = platform.state.repos[0].worktrees[0].dismissShownAttention(pane: pane)
        #expect(try shown(platform) == nil)
        read([approval], at: 1, on: platform)
        #expect(try shown(platform) == nil)
        #expect(try isWaiting(platform))
        #expect(platform.notifications.count == 1)
        read([], at: 2, on: platform)
        #expect(try !isWaiting(platform))
    }

    @Test("@spec CHAT-2.52: When a hook and the helper report the same request of a Claude in Chat, the application shall show one item and notify the user once.",
          arguments: [true, false])
    func aHookDoesNotDoubleTheRequest(hookIsFirst: Bool) throws {
        let platform = try Platform()
        if hookIsFirst { hook(.permission, call: "Bash", at: 0, on: platform) }
        read([approval], at: 1, on: platform)
        if !hookIsFirst { hook(.permission, call: "Bash", at: 2, on: platform) }
        #expect(platform.notifications.count == 1)
        #expect(try shown(platform)?.openItems.count == 1)
        read([], at: 10, on: platform)
        #expect(try !isWaiting(platform))
    }

    @Test(arguments: [true, false])
    func aHookDoesNotDoubleTheRequestOfASubagent(hookIsFirst: Bool) throws {
        let platform = try Platform()
        let request = ClaudeChatPrompts.Request(id: "a-approval", reason: .permission, subagentID: "sub")
        if hookIsFirst { hook(.permission, call: "Bash", subagent: "sub", at: 0, on: platform) }
        read([request], at: 1, on: platform)
        if !hookIsFirst { hook(.permission, call: "Bash", subagent: "sub", at: 2, on: platform) }
        read([request], at: 3, on: platform)
        #expect(platform.notifications.count == 1)
        #expect(try shown(platform)?.openItems.count == 1)
        read([], at: 4, on: platform)
        #expect(try !isWaiting(platform))
    }

    @Test func aSubagentAndItsParentWaitApart() throws {
        let platform = try Platform()
        let request = ClaudeChatPrompts.Request(id: "a-approval", reason: .permission, subagentID: "sub")
        read([request, question], at: 0, on: platform)
        #expect(platform.notifications.count == 2)
        #expect(try shown(platform)?.openItems.count == 2)
        read([request], at: 1, on: platform)
        #expect(try shown(platform)?.openItems.map(\.isSubagentPrompt) == [true])
        sweep(live: [], on: platform)
        #expect(try !isWaiting(platform))
    }

    @Test func aReportKeepsWhatTheHookSaid() throws {
        let platform = try Platform()
        hook(.permission, call: "first", action: "run make", at: 0, on: platform)
        read([approval], at: 1, on: platform)
        #expect(try shown(platform)?.text == "Claude wants to run make")

        let second = ClaudeChatPrompts.Request(id: "b-approval", reason: .permission)
        hook(.permission, call: "second", action: "run ls", at: 2, on: platform)
        read([approval, second], at: 3, on: platform)
        #expect(try shown(platform)?.text == "Claude wants to run ls")
        read([approval], at: 4, on: platform)
        #expect(try shown(platform)?.text == "Claude wants to run make")
    }

    @Test func twoHooksKeepTheirOwnRequests() throws {
        let platform = try Platform()
        let second = ClaudeChatPrompts.Request(id: "b-approval", reason: .permission)
        hook(.permission, call: "first", action: "run make", at: 0, on: platform)
        hook(.permission, call: "second", action: "run ls", at: 0.1, on: platform)
        read([approval, second], at: 1, on: platform)
        read([approval], at: 2, on: platform)
        #expect(try shown(platform)?.text == "Claude wants to run make")
    }

    @Test func anAnswerEndsTheRequestThatAHookRaised() throws {
        let platform = try Platform()
        hook(.permission, call: "Bash", at: 0, on: platform)
        read([approval], at: 1, on: platform)
        read([], at: 2, on: platform)
        #expect(try !isWaiting(platform))
    }

    @Test(arguments: [true, false])
    func aRequestAfterAnAnswerNotifies(isReportedAtOnce: Bool) throws {
        let platform = try Platform()
        hook(.permission, call: "first", at: 0, on: platform)
        read([approval], at: 1, on: platform)
        hook(.question, call: "AskUserQuestion", at: 1.5, on: platform)
        if !isReportedAtOnce { read([], at: 2, on: platform) }
        read([question], at: 3, on: platform)
        #expect(platform.notifications.count == 2)
        #expect(try shown(platform)?.openItems.count == 1)
        #expect(try shown(platform)?.text == AgentStopNotification.attentionText(runtime: .claude, reason: .question, action: nil))
    }

    @Test func aRequestDismissedBeforeItsReportStaysDismissed() throws {
        let platform = try Platform()
        hook(.permission, call: "Bash", at: 0, on: platform)
        let pane = try slot(platform)
        _ = platform.state.repos[0].worktrees[0].dismissShownAttention(pane: pane)
        read([approval], at: 1, on: platform)
        #expect(try shown(platform) == nil)
        #expect(platform.notifications.count == 1)
        read([], at: 2, on: platform)
        #expect(try !isWaiting(platform))
    }

    /// A tool can finish before the next read shows that its approval was answered.
    @Test func progressInChatMakesThePaneBusy() async throws {
        let platform = try Platform()
        hook(.permission, call: "Bash", at: 0, on: platform)
        read([approval], at: 1, on: platform)
        _ = await ControlRequestCore.handleRequest(.teamHook(
            callerWorktree: "/repo", callerAgentID: nil, runtime: .claude, event: .postToolUse, sessionID: "main",
            paneSessionName: platform.paneSession, attentionReason: nil, stopHookActive: true, toolCall: "Bash"), platform: platform)
        #expect(platform.liveness.map(\.0) == [.postToolUse])
    }

    /// Claude runs the hook before it asks the helper.
    @Test func aHookThatIsAheadOfTheHelperKeepsItsRequest() throws {
        let platform = try Platform()
        hook(.question, call: "AskUserQuestion", at: 0, on: platform)
        read([], at: 1, on: platform)
        #expect(try isWaiting(platform))
        read([question], at: 2, on: platform)
        #expect(platform.notifications.count == 1)
    }

    @Test("@spec CHAT-2.53: When Claude moves to its terminal, the application shall remove the requests that Claude made in Chat and keep the ones that it makes in the terminal.")
    func aMoveEndsOnlyTheRequestsOfChat() throws {
        let platform = try Platform()
        read([approval], at: 0, on: platform)
        read([], isInChat: false, at: 1, on: platform)
        #expect(try !isWaiting(platform))

        hook(.permission, call: "Bash", at: 2, on: platform)
        read([], isInChat: false, at: 60, on: platform)
        sweep(live: ["main"], on: platform)
        #expect(try isWaiting(platform))
        #expect(platform.notifications.count == 2)
    }

    @Test("@spec CHAT-2.54: When the helper of a Claude in Chat ends, the application shall remove the requests that the helper reported.")
    func anEndedHelperHasNoRequests() throws {
        let platform = try Platform()
        read([approval], at: 0, on: platform)
        sweep(live: ["main"], on: platform)
        #expect(try isWaiting(platform))
        sweep(live: [], on: platform)
        #expect(try !isWaiting(platform))

        hook(.permission, call: "Bash", at: 2, on: platform)
        sweep(live: [], on: platform)
        #expect(try isWaiting(platform))
    }

    /// Claude's own status names only dialogs in its terminal, and a background agent can ask while Claude is idle.
    @Test func claudesOwnStatusDoesNotEndARequestInChat() throws {
        let platform = try Platform()
        read([approval], at: 0, on: platform)
        _ = platform.state.endPrompts(observed: ["claude:session:main": .dialogClosed(at: start + 5)])
        #expect(try isWaiting(platform))
        _ = platform.state.endPrompts(observed: ["claude:session:main": .processEnded(at: start + 6)])
        #expect(try !isWaiting(platform))
    }

    /// A background agent can wait while the user sends Claude a message, and after Claude's turn ends.
    @Test(arguments: [TeamHookEvent.userPromptSubmit, .stop, .postToolUse])
    func aHookDoesNotEndARequestInChat(event: TeamHookEvent) async throws {
        let platform = try Platform()
        read([approval], at: 0, on: platform)
        _ = await ControlRequestCore.handleRequest(.teamHook(
            callerWorktree: "/repo", callerAgentID: nil, runtime: .claude, event: event, sessionID: "main",
            paneSessionName: platform.paneSession, attentionReason: nil, stopHookActive: true, toolCall: nil), platform: platform)
        #expect(try isWaiting(platform))
        read([approval], at: 1, on: platform)
        #expect(platform.notifications.count == 1)
    }

    private func hookPrompt(_ runtime: TeamHookRuntime, call: String, at seconds: TimeInterval, on platform: Platform) {
        _ = platform.state.recordAgentAttention(
            callerPath: "/repo", callerAgentID: nil, runtime: runtime, reason: .permission, sessionID: "main",
            paneSessionName: platform.paneSession, toolCall: call, now: start + seconds)
    }

    @Test(arguments: [(TeamHookRuntime.codex, Attention.codexServerCall), (.codex, "shell"), (.claude, "Bash")])
    func requestsOfOtherAgentsDoNotChange(runtime: TeamHookRuntime, call: String) throws {
        let platform = try Platform()
        hookPrompt(runtime, call: call, at: 0, on: platform)
        let before = platform.state
        sweep(live: [], on: platform)
        sweep(live: ["other"], on: platform)
        read([], isInChat: false, at: 60, on: platform)
        #expect(platform.state == before)

        platform.state.endPrompts(.all, callerAgentID: nil, runtime: runtime, sessionID: "main", at: start + 61)
        #expect(try !isWaiting(platform))
    }

    @Test func aStateSavedByAnOlderVersionStillLoads() throws {
        let saved = #"""
        {"text":"Claude needs permission","timestamp":1000,"source":"agentStop","providerSessionKey":"claude:session:main",
         "promptCalls":[{"toolCall":"Bash","reason":"permission","text":"Claude needs permission","askedAt":1000}],
         "covered":[{"text":"Codex needs approval","timestamp":900,"source":"agentStop","providerSessionKey":"codex:session:c",
                     "promptCalls":[{"toolCall":"codex-app-server","text":"Codex needs approval","askedAt":900}]}]}
        """#
        let attention = try JSONDecoder().decode(Attention.self, from: Data(saved.utf8))
        #expect(attention.openItems.map(\.text) == ["Claude needs permission", "Codex needs approval"])
        #expect(attention.openItems.allSatisfy { $0.chatCalls.isEmpty })
        #expect(attention.waits(forCall: "Bash"))
        #expect(attention.ending(.all, of: { _ in true }, at: .distantFuture) == nil)
    }

    /// An iPhone with an older app knows only what hooks report.
    @Test func thePhoneGetsTheSameItemAsForAHook() throws {
        func sent(_ report: (Platform) -> Void) throws -> Data {
            let platform = try Platform()
            report(platform)
            let repo = platform.state.repos[0]
            let row = WorktreePanes(entry: repo.worktrees[0], repo: repo, inputs: .init(
                origin: nil, projectID: "p", displayName: "repo", liveness: [platform.paneSession: .idle]))
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let text = String(decoding: try encoder.encode(row), as: UTF8.self)
            return Data(text.replacing(platform.paneSession, with: "pane")
                .replacing(repo.worktrees[0].id.uuidString, with: "worktree")
                .replacing(try slot(platform).id.uuidString, with: "slot").utf8)
        }
        let fromHelper = try sent { read([approval], at: 0, on: $0) }, fromHook = try sent { hookPrompt(.claude, call: "Bash", at: 0, on: $0) }
        #expect(String(decoding: fromHelper, as: UTF8.self) == String(decoding: fromHook, as: UTF8.self))
        #expect(String(decoding: fromHelper, as: UTF8.self).contains("agentStop"))
    }

    /// Needs you skips busy panes.
    @Test func aRequestShowsItsBusyPaneAsWaiting() throws {
        let platform = try Platform()
        func pane() throws -> SidebarActivityItem {
            let repo = platform.state.repos[0]
            let row = WorktreePanes(entry: repo.worktrees[0], repo: repo, inputs: .init(
                origin: nil, projectID: "p", displayName: "repo", liveness: [platform.paneSession: .busy]))
            return try #require(SidebarProjection.activity([row]).first { $0.paneID == platform.paneSession })
        }
        read([approval], at: 0, on: platform)
        #expect(try pane().needsAttention)
        #expect(try !pane().isBusy)
        read([], at: 1, on: platform)
        #expect(try pane().isBusy)
    }
}
