import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI
#if os(macOS)
import AppKit
import SwiftUI
#endif

@MainActor
struct WorktreeContextAskTests {
    private let pane = PaneLayoutNode.leaf(sessionName: "pane-1", title: "claude", attentionText: nil, isBusy: false, attentionSource: nil)

    private func worktree(stop: SidebarAgentStop?, layout: PaneLayoutNode? = nil,
                          agents: [AgentSessionInfo]? = nil) -> WorktreePanes {
        .init(path: "/wt", displayName: "task", repoDisplayName: "app", displayBranch: "task", state: .running,
              isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: layout ?? pane,
              sidebar: .init(id: "/wt", projectID: "p", paneIDs: ["pane-1": "slot"], unseenAgentStop: stop, lastAgentStop: stop),
              agents: agents)
    }

    private func stop(_ options: [AttentionRecap.Option]?, catchUp: String? = "0.8.0 carries the sidebar fix.") -> SidebarAgentStop {
        var recap = AttentionRecap(title: "Release", completed: "Found the crash.", next: "Decide.", need: "Hold or ship?")
        recap.options = options
        recap.catchUp = catchUp
        return .init(agentName: "Claude", stoppedAt: Date(timeIntervalSinceReferenceDate: 100), recap: recap,
                     paneSlotID: "slot", providerSessionKey: "agent")
    }

    private func context(_ worktree: WorktreePanes) -> SidebarWorktreeContext {
        SidebarNavigationState(prefix: "context-ask.\(UUID())").worktreeContext(worktree)
    }

    private let options: [AttentionRecap.Option] = [.init(label: "Hold", cost: "Sidebar fix waits", suggested: true),
                                                     .init(label: "Ship", cost: "Older macOS may crash")]

    @Test("@spec AGENT-6.254: While a stopped turn asks for input, Chat shall show the Needs Attention question and shared draft only in the asking pane and defer to any live provider prompt.")
    func chatQuestionRouting() throws {
        let ask = context(worktree(stop: stop(options)))
        let store = WorktreeDecisionStore()
        let chat = try #require(ask.chatAsk(session: "pane-1", snapshot: .init(binding: binding)))
        store.model(for: ask)?.edit("Ship tomorrow")
        #expect(store.model(for: chat)?.answer == "Ship tomorrow")
        #expect(ask.chatAsk(session: "pane-2", snapshot: .init(binding: binding)) == nil)
        #expect(ask.chatAsk(session: "pane-1", snapshot: .init(binding: binding, terminalDraft: "draft in progress")) == nil)
        let claude = context(worktree(stop: stop(options), agents: [
            .init(id: "a", name: "Claude", provider: "claude", status: "running", sessionName: "pane-1", chatAvailable: true)
        ]))
        #expect(claude.chatAsk(session: "pane-1", snapshot: .init(binding: binding)) == nil)
        #expect(claude.chatAsk(session: "pane-1", snapshot: .init(binding: binding, terminalDraft: "")) != nil)
        #expect(ask.chatAsk(session: "pane-1", snapshot: .init(binding: binding, turnState: .waitingOnRequest)) == nil)
        #expect(ask.chatAsk(session: "pane-1", snapshot: .init(binding: binding, requests: [
            .init(id: "r", kind: .other, summary: "Review", canAnswerInChat: false)
        ])) == nil)
    }

    private let binding = AgentChatBinding(agentID: "a", assignmentID: "b", conversationID: "c")

    @Test("@spec AGENT-6.255: While Chat and the Needs Attention agent card show the same provider request, they shall share choices and typed replies, require every answer before sending, and keep subsequent requests separate.")
    func providerQuestionDrafts() throws {
        let questions = [
            AgentChatQuestion(id: "platform", text: "Targets?", options: [.init(label: "Mac"), .init(label: "iOS")], multiSelect: true),
            AgentChatQuestion(id: "date", text: "When?", options: [.init(label: "Today")])
        ]
        let request = AgentChatPendingRequest(id: "r", questions: questions)
        let store = WorktreeDecisionStore()
        let snapshot = AgentChatSnapshot(binding: binding, requests: [request], sessionToken: "one")
        let form = store.form(for: request, in: snapshot)
        #expect(AgentChatView.approvalDecisions(for: request).isEmpty)
        form.toggle("iOS", for: questions[0])
        form.toggle("Mac", for: questions[0])
        #expect(form.decision == nil)
        form.edit(" Tomorrow ", for: questions[1])
        #expect(form.decision == .answers(["platform": ["Mac", "iOS"], "date": ["Tomorrow"]]))
        form.toggle("Today", for: questions[1])
        // A field ending editing may write its last value back after
        // the user has already selected a preset.
        form.edit(" Tomorrow ", for: questions[1])
        #expect(form.decision == .answers(["platform": ["Mac", "iOS"], "date": ["Today"]]))
        form.chooseReply(for: questions[1])
        #expect(form.decision == .answers(["platform": ["Mac", "iOS"], "date": ["Tomorrow"]]))
        #expect(store.form(for: request, in: snapshot) === form)
        #expect(store.form(for: request, in: .init(binding: binding, sessionToken: "two")).decision == nil)
    }

    @Test("@spec CONTEXT-61: While an agent has stopped with a question, Context on Mac and mobile shall end with the question under a Waiting for you label, one row per reported option showing its cost and marking the suggested one, the reason inline before the choices, and an editable reply below them, and shall offer only Answer in the agent's terminal for a harness prompt without a live Chat question or when the host cannot be answered from here.")
    func affordancesFollowTheKindOfQuestion() throws {
        let stopped = WorktreeContextAsk.Affordances(context(worktree(stop: stop(options))), canSend: true)
        #expect(stopped.question == "Hold or ship?")
        #expect(stopped.options.map(\.label) == ["Hold", "Ship"])
        #expect(stopped.options.first?.suggested == true)
        #expect(stopped.catchUp == "0.8.0 carries the sidebar fix.")
        #expect(stopped.showsReply)
        #expect(QuestionChoices.replyLabel(for: stopped.options) == "Other")
        let suppliedOther = stop([options[0], .init(label: " OTHER ")])
        let colliding = WorktreeContextAsk.Affordances(context(worktree(stop: suppliedOther)), canSend: true)
        #expect(QuestionChoices.replyLabel(for: colliding.options) == "Other reply")
        #expect(!stopped.answerInTerminal)
        let target = try #require(stopped.target)
        #expect(target.paneID == "pane-1")
        #expect(target.occurrence == stop(options).occurrence)

        let open = WorktreeContextAsk.Affordances(context(worktree(stop: stop(nil))), canSend: true)
        #expect(open.options.isEmpty)
        #expect(open.showsReply, "A question without options still takes a typed reply")

        let harness = WorktreeContextAsk.Affordances(context(worktree(stop: nil, layout: .leaf(sessionName: "pane-1", title: "claude",
            attentionText: "Claude needs your permission", isBusy: false, attentionSource: .agentStop))), canSend: true)
        #expect(harness.question == "Claude needs your permission")
        #expect(harness.options.isEmpty)
        #expect(!harness.showsReply)
        #expect(harness.answerInTerminal)

        let readOnly = WorktreeContextAsk.Affordances(context(worktree(stop: stop(options))), canSend: false)
        #expect(readOnly.options.map(\.label) == ["Hold", "Ship"], "Options still explain the choice")
        #expect(!readOnly.showsReply)
        #expect(readOnly.answerInTerminal)
    }

    @Test("@spec CONTEXT-62: When the user confirms a selected option or a typed reply with Send in Context, the application shall send it to the asking agent, disable the question while sending, show Sent until the question changes, and show the host's message and re-enable on failure.")
    func sendingMovesThroughSentAndFailed() async throws {
        let affordances = WorktreeContextAsk.Affordances(context(worktree(stop: stop(options))), canSend: true)
        let target = try #require(affordances.target)
        let store = WorktreeDecisionStore()
        var model = try #require(store.model(for: context(target.worktree)))
        var sent: [AttentionAnswer] = []
        var reply: String? = nil
        let send: @MainActor (AttentionAnswer) async -> String? = { answer in
            sent.append(answer)
            #expect(model.state == .sending, "The question is disabled while sending")
            return reply
        }

        await model.send("Hold", to: target, using: send)
        #expect(sent.map(\.text) == ["Hold"])
        #expect(sent.first?.paneID == "pane-1")
        #expect(model.state == .sent)
        await model.send("Ship", to: target, using: send)
        #expect(sent.count == 1, "A sent question takes no second answer")

        var newer = stop(options)
        newer.timestamp += 1
        let pending = context(worktree(stop: newer))
        let later = try #require(WorktreeContextAsk.Affordances(pending, canSend: true).target)
        model = try #require(store.model(for: pending))
        #expect(model.state == .idle, "A new question can be answered again")

        var returnedToHome = false
        reply = "This request has changed or already cleared."
        await model.send("Ship", to: later, onAnswered: { returnedToHome = true }, using: send)
        #expect(!returnedToHome)
        #expect(model.state == .failed("This request has changed or already cleared."))
        reply = nil
        await model.send("Ship", to: later, onAnswered: { returnedToHome = true }, using: send)
        #expect(returnedToHome)
        #expect(model.state == .sent, "A failure re-enables the question")

        model = WorktreeContextAskModel()
        await model.send("   ", to: target, using: send)
        #expect(model.state == .idle, "An empty reply is not sent")
    }

    /// A snapshot that re-resolves the asking pane still asks the same question, so an
    /// answer that was sent, or is in flight, must not reopen it for a second answer.
    @Test func reResolvedPaneKeepsTheAnswerState() async throws {
        let target = try #require(WorktreeContextAsk.Affordances(context(worktree(stop: stop(options))), canSend: true).target)
        let moved = WorktreePanes(path: "/wt", displayName: "task", repoDisplayName: "app", displayBranch: "task",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: .leaf(sessionName: "pane-2", title: "claude", attentionText: nil, isBusy: false, attentionSource: nil),
            sidebar: .init(id: "/wt", projectID: "p", paneIDs: ["pane-2": "slot"], unseenAgentStop: stop(options)))
        let store = WorktreeDecisionStore()
        let model = try #require(store.model(for: context(target.worktree)))
        let rerouted = context(moved)
        #expect(rerouted.questionPaneID == "pane-2")
        await model.send("Hold", to: target) { _ in
            #expect(store.model(for: rerouted)?.state == .sending)
            return nil
        }
        #expect(store.model(for: rerouted)?.state == .sent)
        #expect(!model.acceptsAnswer)
    }

    @Test("@spec CONTEXT-121: When a worktree opens with a pending agent question, the application shall show the question with its document, in the preview window on Mac without taking keyboard focus and in the decision view on mobile, unless closed for that question in this window, allow reopening from the sidebar question or terminal banner, and leave new arrivals in the banner during the same visit.")
    func decisionsOpenOnEntryOnly() throws {
        let pending = context(worktree(stop: stop(options)))
        let empty = context(worktree(stop: nil))
        let provider = context(worktree(stop: nil, layout: .leaf(sessionName: "pane-1", title: "claude",
            attentionText: "Permission?", isBusy: false, attentionSource: .agentStop)))
        let presentation = WorktreeDecisionPresentation()
        presentation.update(pending)
        #expect(presentation.isPresented)
        #expect(presentation.opening?.byUser == false)
        presentation.hide()
        presentation.update(pending)
        #expect(!presentation.isPresented)
        presentation.show()
        #expect(presentation.isPresented)
        let first = presentation.opening
        #expect(first?.byUser == true)
        presentation.show()
        #expect(presentation.opening != first, "Asking again brings an open question forward")
        presentation.update(empty)
        #expect(!presentation.isPresented)
        presentation.update(pending)
        #expect(!presentation.isPresented)
        presentation.update(nil)
        presentation.update(pending)
        #expect(!presentation.isPresented)
        var newer = stop(options)
        newer.timestamp = 200
        presentation.update(nil)
        presentation.update(context(worktree(stop: newer)))
        #expect(presentation.isPresented)
        presentation.update(nil)
        let switchedPane = WorktreeDecisionPresentation()
        switchedPane.update(pending, automaticallyPresent: false)
        #expect(!switchedPane.isPresented)
        switchedPane.show()
        #expect(switchedPane.isPresented)
        // A window outlives the visit that opened it. Closing it must not close another question.
        presentation.update(context(worktree(stop: newer)))
        presentation.show()
        presentation.close(pending)
        #expect(presentation.isPresented)
        presentation.update(provider)
        presentation.show()
        #expect(!presentation.isPresented)
    }

    @Test("@spec CONTEXT-122: While a question is pending, the application shall preserve the user's draft across option changes and visits to the terminal, share it with the agent card, and keep it separate from other questions.")
    func draftSurvivesHidingAndChangingChoices() throws {
        let pending = context(worktree(stop: stop(options)))
        let store = WorktreeDecisionStore()
        let model = try #require(store.model(for: pending))
        #expect(model.answer.isEmpty)
        model.edit("  Slide the icons as I drag.  ")
        model.select("Hold")
        #expect(model.answer == "Hold")
        #expect(model.draft == "  Slide the icons as I drag.  ")
        let reopened = try #require(store.model(for: pending))
        #expect(model === reopened)
        reopened.select(nil)
        #expect(reopened.answer == "Slide the icons as I drag.")
        reopened.select("Ship")
        reopened.edit("Different idea")
        #expect(reopened.answer == "Different idea")
        var later = stop(options)
        later.timestamp = 200
        let another = try #require(store.model(for: context(worktree(stop: later))))
        #expect(another.draft.isEmpty)
        #expect(another.answer.isEmpty)
        #expect(store.model(for: context(worktree(stop: nil))) == nil)
    }

    @Test("@spec CONTEXT-127: When the user selects an option in Needs Attention on Mac or mobile, the application shall keep that first selection even if the reply field writes back its unchanged draft as it loses focus.", arguments: ["", "Wait until tomorrow"])
    func firstChoiceSurvivesReplyFieldBlur(draft: String) {
        let model = WorktreeContextAskModel()
        model.edit(draft)
        model.select("Hold")
        model.edit(draft)
        #expect(model.selection == "Hold")
        #expect(model.answer == "Hold")
        #expect(model.draft == draft)

        model.edit("Changed reply")
        #expect(model.selection == nil)
        #expect(model.answer == "Changed reply")
    }

    @Test func hostResponsesBecomeMessages() {
        #expect(AttentionAnswer.failureMessage(for: .ok) == nil)
        #expect(AttentionAnswer.failureMessage(for: .error(code: "malformed-request", message: "x", forceAllowed: false, shortStatus: nil))
            == "Update Graftty on the host to answer from here.")
        #expect(AttentionAnswer.failureMessage(for: .error(code: "occurrence-changed", message: "This request has changed or already cleared.",
            forceAllowed: false, shortStatus: nil)) == "This request has changed or already cleared.")
        #expect(AttentionAnswer.failureMessage(for: .icon(nil)) == "The host couldn't deliver this answer.")
    }

    @Test func answerBecomesTheHostRequest() {
        let occurrence = stop(options).occurrence
        let answer = AttentionAnswer(worktree: worktree(stop: stop(options)), paneID: "pane-1", occurrence: occurrence, text: "Hold")
        #expect(answer.request == .answerRequest(worktreeID: "/wt", paneID: "pane-1", occurrence: occurrence, text: "Hold"))
    }

    #if os(macOS)
    @Test("@spec CONTEXT-123: When a question accepts a typed answer, Mac and mobile shall show a three-line reply field that grows with the text, inside an Other option if the agent supplied choices and on its own otherwise.")
    func otherKeepsAnExpandableReplyVisible() async throws {
        _ = NSApplication.shared
        let store = WorktreeDecisionStore()
        let actions = WorktreeContextActions(openWorktree: { _, _ in false }, answerQuestion: { _ in nil })
        func view(_ pending: SidebarWorktreeContext) -> some View {
            WorktreeContextAsk(context: pending, secondary: .secondary)
                .environment(store)
                .environment(\.worktreeContextActions, actions)
                .frame(width: 320).fixedSize(horizontal: false, vertical: true)
                .environment(\.accessibilityEnabled, true)
        }
        let pending = context(worktree(stop: stop(options)))
        let model = try #require(store.model(for: pending))
        let host = NSHostingView(rootView: view(pending))
        let window = NSWindow(contentRect: .init(x: -10000, y: -10000, width: 320, height: 600),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        func height() -> CGFloat {
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }
        func waitForLayout(_ ready: () -> Bool) async throws {
            for _ in 0..<60 {
                host.layoutSubtreeIfNeeded()
                if ready() { return }
                try await Task.sleep(for: .milliseconds(30))
            }
            try #require(ready())
        }
        try await waitForLayout { accessibilityContainsText("Other", in: host) }
        let initial = height()
        model.edit("One\nTwo\nThree")
        try await waitForLayout { accessibilityContainsText("Three", in: host) }
        #expect(height() == initial)
        let draft = "One\nTwo\nThree\nFour"
        model.edit(draft)
        try await waitForLayout { height() > initial }
        #expect(accessibilityPress("worktree.context.ask.option.Hold", in: host))
        #expect(model.answer == "Hold")
        #expect(accessibilityPress("worktree.context.ask.other", in: host))
        #expect(model.answer == draft)
        await Task.yield()
        try #require(accessibilityPress("worktree.context.ask.option.Hold", in: host))
        await Task.yield()
        #expect(model.answer == "Hold")
        #expect(model.draft == draft)
        #expect(model.state == .idle)
        host.rootView = view(context(worktree(stop: stop(nil))))
        try await waitForLayout {
            !accessibilityContainsText("Other", in: host) && accessibilityContainsText("Four", in: host)
        }
    }

    @Test func openingHidingAndReopeningTheDecision() async throws {
        _ = NSApplication.shared
        let pending = context(worktree(stop: stop(options)))
        let store = WorktreeDecisionStore()
        let model = try #require(store.model(for: pending))
        let actions = WorktreeContextActions(openWorktree: { _, _ in false }, answerQuestion: { _ in nil })
        let host = NSHostingView(rootView:
            WorkspaceInputRequest(context: pending, selectedSession: "pane-1", onSelect: { _ in })
                .frame(width: 720, height: 780)
                .worktreeDecision(nil) { WorktreeDecisionView(context: $0, hide: $1) } // An embedded iPad pane inherits its workspace presenter.
                .worktreeDecision(pending) { WorktreeDecisionView(context: $0, hide: $1) }
                .environment(store)
                .environment(\.worktreeContextActions, actions)
                .environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: .init(x: -10000, y: -10000, width: 720, height: 780),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }
        func sheetContent() async throws -> NSView {
            for _ in 0..<60 {
                if let root = window.attachedSheet?.contentView,
                   accessibilityFrame("worktree.decision.hide", in: root) != nil { return root }
                try await Task.sleep(for: .milliseconds(30))
            }
            return try #require(window.attachedSheet?.contentView)
        }
        let first = try await sheetContent()
        #expect(accessibilityContainsText("Close decision", in: first))
        model.edit("Only ship to testers")
        #expect(accessibilityPress("worktree.decision.hide", in: first))
        for _ in 0..<60 where window.attachedSheet != nil { try await Task.sleep(for: .milliseconds(30)) }
        try #require(window.attachedSheet == nil)
        let replacement = NSHostingView(rootView: host.rootView)
        window.contentView = replacement
        for _ in 0..<60 where accessibilityFrame("worktree.decision.open", in: replacement) == nil {
            try await Task.sleep(for: .milliseconds(30))
        }
        try #require(accessibilityFrame("worktree.decision.open", in: replacement) != nil)
        #expect(window.attachedSheet == nil)
        store.openFromSidebar(try #require(pending.questionItem))
        let fromSidebar = try await sheetContent()
        #expect(accessibilityPress("worktree.decision.hide", in: fromSidebar))
        for _ in 0..<60 where window.attachedSheet != nil { try await Task.sleep(for: .milliseconds(30)) }
        try #require(window.attachedSheet == nil)
        #expect(accessibilityPress("worktree.decision.open", in: replacement))
        let reopened = try await sheetContent()
        for _ in 0..<30 where !accessibilityContainsText("Only ship to testers", in: reopened) {
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(accessibilityContainsText("Only ship to testers", in: reopened))
        #expect(model.state == .idle)
    }

    /// Snapshots refresh while a question waits; an answer goes to the pane the latest one names.
    @Test func answersFollowTheAskingPaneAcrossSnapshots() async throws {
        let asked = stop(options)
        let moved = WorktreePanes(path: "/wt", displayName: "task", repoDisplayName: "app", displayBranch: "task", state: .running,
            isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: .leaf(sessionName: "pane-2", title: "claude", attentionText: nil, isBusy: false, attentionSource: nil),
            sidebar: .init(id: "/wt", projectID: "p", paneIDs: ["pane-2": "slot"], unseenAgentStop: asked, lastAgentStop: asked))
        var sent: [AttentionAnswer] = []
        let actions = WorktreeContextActions(openWorktree: { _, _ in false }, answerQuestion: { answer in
            sent.append(answer)
            return nil
        })
        func view(_ worktree: WorktreePanes) -> some View {
            WorktreeContextAsk(context: context(worktree), secondary: .secondary)
                .environment(\.worktreeContextActions, actions)
                .frame(width: 320).fixedSize(horizontal: false, vertical: true)
                .environment(\.accessibilityEnabled, true)
        }
        let host = NSHostingView(rootView: view(worktree(stop: asked)))
        let window = NSWindow(contentRect: .init(x: -10000, y: -10000, width: 320, height: 600),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        func settle() async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(150))
            host.layoutSubtreeIfNeeded()
        }
        try await settle()
        host.rootView = view(moved)
        try await settle()
        #expect(accessibilityContainsText("0.8.0 carries the sidebar fix.", in: host))
        #expect(accessibilityContainsText("Hold or ship?", in: host))
        #expect(accessibilityFrame("worktree.context.ask.option.Hold", in: host) != nil)
        #expect(accessibilityFrame("worktree.context.ask.option.Ship", in: host) != nil)
        #expect(accessibilityPress("worktree.context.ask.option.Hold", in: host))
        try await settle()
        #expect(sent.isEmpty)
        #expect(accessibilityPress("worktree.context.ask.send", in: host))
        try await settle()
        #expect(sent.map(\.text) == ["Hold"])
        #expect(sent.map(\.paneID) == ["pane-2"])
    }
    #endif
}
