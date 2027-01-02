#if os(macOS)
import AppKit
import Observation
import SwiftUI
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

/// A question that arrives in a long conversation, in the Chat pane of a small or a normal window.
@MainActor
struct AgentChatQuestionLayoutTests {
    /// The Chat pane that a 1400 x 900 and a 900 x 600 window leave between the sidebars.
    nonisolated static let paneSizes = [CGSize(width: 780, height: 800), CGSize(width: 420, height: 500)]

    private static let binding = AgentChatBinding(agentID: "claude-1", assignmentID: "A", conversationID: "C")

    private static let request = AgentChatPendingRequest(id: "q", questions: [
        AgentChatQuestion(id: "store", text: "Which store should the importer write to?", header: "Storage", options: [
            .init(label: "SQLite", description: "One file, no server. Good for a single user and simple backups."),
            .init(label: "Postgres", description: "Handles many writers. Needs a server in every environment."),
            .init(label: "Flat files", description: "Easy to read and compare. Slow once there are many records."),
            .init(label: "Keep both", description: "Write to the old and the new store until the next release."),
        ]),
    ])

    /// Two turns fit the larger pane until the question takes part of it. Ten never fit.
    nonisolated static let layouts = [(paneSizes[0], 2), (paneSizes[1], 10)]

    private static let reply = """
    The importer stopped because the store was missing.

    ## What changed

    - `import.js` checks the store first

    | Case | Before | After |
    | --- | --- | --- |
    | No store | Crash | Message |

    ```js
    const store = open(path) ?? create(path)
    ```

    One test still fails. Which store should it use?
    """

    private static func conversation(turns: Int = 10) -> AgentChatSnapshot {
        AgentChatSnapshot(binding: binding, items: (1...turns).flatMap { turn in
            [AgentChatItem(id: "u-\(turn)", turnID: "t-\(turn)", kind: .user, text: "Request \(turn)", isComplete: true),
             AgentChatItem(id: "a-\(turn)", turnID: "t-\(turn)", kind: .agent, text: reply, isComplete: true)]
        }, turnState: .active)
    }

    private struct Chat {
        let host: NSView
        let window: NSWindow
        let model: AgentChatModel
        let store: WorktreeDecisionStore
        let updates: AsyncStream<AgentChatUpdate>.Continuation

        @MainActor func views<View: NSView>(_ type: View.Type) -> [View] {
            func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
            return descendants(host).compactMap { $0 as? View }
        }

        /// The conversation is above the question and the message box.
        @MainActor var transcript: NSScrollView? {
            // A code block has a scroll view of its own inside the conversation.
            views(NSScrollView.self).filter { $0.enclosingScrollView == nil }
                .max { $0.convert($0.bounds, to: nil).maxY < $1.convert($1.bounds, to: nil).maxY }
        }

        @MainActor var distanceFromLatest: CGFloat {
            guard let transcript, let document = transcript.documentView else { return .infinity }
            return document.bounds.height - transcript.documentVisibleRect.maxY
        }

        @MainActor var showsQuestion: Bool {
            // The form's Other reply is the only text field in Chat.
            !views(NSTextField.self).filter(\.isEditable).isEmpty
        }

        @MainActor func wait(_ condition: () -> Bool) async {
            for _ in 0..<150 {
                host.layoutSubtreeIfNeeded()
                if condition() { return }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }

        /// A click at a point in window coordinates.
        @MainActor func click(_ point: NSPoint) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try #require(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1,
                    pressure: type == .leftMouseDown ? 1 : 0)))
            }
        }

        /// Waits for a time, not a number of steps: a step takes several times longer on a busy CI runner.
        @MainActor func settle(for time: Duration = .milliseconds(300)) async throws {
            let end = ContinuousClock.now + time
            var steps = 0
            while steps < 5 || ContinuousClock.now < end {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
                steps += 1
            }
        }
    }

    private func withChat(
        _ snapshot: AgentChatSnapshot, size: CGSize, showTerminal: ((AgentTerminalVisit.Reason) -> Void)? = { _ in },
        onAnswer: @escaping @MainActor (AgentChatDecision) -> Void = { _ in },
        _ body: @MainActor (Chat) async throws -> Void
    ) async throws {
        _ = NSApplication.shared
        let model = AgentChatModel(retryDelays: [])
        let store = WorktreeDecisionStore()
        let (updates, continuation) = AsyncStream<AgentChatUpdate>.makeStream()
        let connection = AgentChatConnection(open: { .attached(snapshot, updates) }, submit: { _ in .accepted },
                                             answer: { _, _, decision in await onAnswer(decision); return true })
        let host = NSHostingView(rootView: AgentChatView(
            model: model, tabID: "question", agentName: "Claude", connection: connection, theme: .fallback,
            showTerminal: showTerminal
        )
        .environment(store)
        .environment(\.accessibilityEnabled, true)
        .frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: NSRect(origin: .init(x: -10000, y: -10000), size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { continuation.finish(); window.contentView = nil; window.close() }
        let chat = Chat(host: host, window: window, model: model, store: store, updates: continuation)
        await chat.wait { model.snapshot != nil && (chat.transcript?.documentView?.bounds.height ?? 0) > 100 }
        try await chat.settle()
        try await body(chat)
    }

    @Test("@spec AGENT-6.422: While Chat shows one question, the application shall keep its Send button on screen above the message box and scroll the choices when they do not fit.", arguments: paneSizes)
    func sendStaysClickableAboveTheComposer(size: CGSize) async throws {
        var answers: [AgentChatDecision] = []
        try await withChat(Self.conversation(), size: size, onAnswer: { answers.append($0) }) { chat in
            chat.updates.yield(.init(sequence: 1, event: .requestOpened(Self.request)))
            chat.updates.yield(.init(sequence: 2, event: .turnState(.waitingOnRequest)))
            await chat.wait { chat.showsQuestion }
            try #require(chat.showsQuestion)
            try await chat.settle()
            let snapshot = try #require(chat.model.snapshot)
            let form = chat.store.form(for: Self.request, in: snapshot)
            form.toggle("Postgres", for: try #require(Self.request.questions?.first))
            try await chat.settle()

            let send = chat.window.convertFromScreen(try #require(accessibilityFrame("agent.chat.questions.send", in: chat.host)))
            let composer = try #require(chat.views(AgentChatPasteTextView.Editor.self).first)
            let editor = composer.convert(composer.bounds, to: nil)
            // Window coordinates start at the bottom.
            #expect(send.minY >= editor.maxY, "Send \(send) is below the top of the message box \(editor)")
            #expect(send.maxY <= size.height)

            try chat.click(NSPoint(x: send.midX, y: send.midY))
            await chat.wait { !answers.isEmpty }
            #expect(answers == [.answers(["store": ["Postgres"]])])
        }
    }

    @Test("@spec AGENT-6.425: When a provider request arrives while Chat shows the latest message, Chat shall keep the latest message in view, and shall keep the reader's place when they have scrolled up.", arguments: layouts)
    func theConversationStaysAtTheLatestMessage(size: CGSize, turns: Int) async throws {
        try await withChat(Self.conversation(turns: turns), size: size) { chat in
            #expect(chat.distanceFromLatest < 60)
            // Claude reports that it waits before its hook offers the question, so the pane shrinks twice.
            chat.updates.yield(.init(sequence: 1, event: .item(.init(
                id: "ask", turnID: "next", kind: .tool, text: "Asked a question", isComplete: false))))
            chat.updates.yield(.init(sequence: 2, event: .turnState(.waitingOnRequest)))
            chat.updates.yield(.init(sequence: 3, event: .requestOpened(Self.request)))
            await chat.wait { chat.showsQuestion }
            try #require(chat.showsQuestion)
            try await chat.settle()
            #expect(chat.distanceFromLatest < 60, "Chat is \(chat.distanceFromLatest) points from the latest message")
        }
    }

    @Test(arguments: layouts)
    func openingChatOnAQuestionShowsTheLatestMessage(size: CGSize, turns: Int) async throws {
        var snapshot = Self.conversation(turns: turns)
        snapshot.requests = [Self.request]
        snapshot.turnState = .waitingOnRequest
        try await withChat(snapshot, size: size) { chat in
            await chat.wait { chat.showsQuestion }
            try #require(chat.showsQuestion)
            try await chat.settle()
            #expect(chat.distanceFromLatest < 60, "Chat is \(chat.distanceFromLatest) points from the latest message")
        }
    }

    /// SwiftUI can apply a request for a fixed offset after more messages have arrived. That
    /// must not leave the view at the old end of the conversation (AGENT-6.425).
    @Test(arguments: [false, true])
    func aBurstOfMessagesKeepsTheLatestMessage(asks: Bool) async throws {
        try await withChat(Self.conversation(turns: 1), size: Self.paneSizes[0]) { chat in
            for number in 1...22 {
                if asks, number == 10 {
                    chat.updates.yield(.init(sequence: number, event: .requestOpened(Self.request)))
                }
                chat.updates.yield(.init(sequence: asks && number >= 10 ? number + 1 : number, event: .item(.init(
                    id: "burst-\(number)", turnID: "burst-\(number)", kind: number.isMultiple(of: 2) ? .agent : .user,
                    text: number.isMultiple(of: 2) ? Self.reply : "Follow-up \(number)", isComplete: true))))
            }
            try await chat.settle(for: .milliseconds(700))
            #expect(chat.distanceFromLatest < 2)
        }
    }

    @Test func aReaderWhoScrolledUpKeepsTheirPlace() async throws {
        try await withChat(Self.conversation(), size: Self.paneSizes[0]) { chat in
            let transcript = try #require(chat.transcript)
            let rail = chat.window.convertFromScreen(try #require(accessibilityFrame("agent.chat.scrollbackMap", in: chat.host)))
            try chat.click(NSPoint(x: rail.midX, y: rail.minY + rail.height * 0.6))
            await chat.wait { chat.distanceFromLatest > 200 }
            try #require(chat.distanceFromLatest > 200)
            try await chat.settle()
            let place = transcript.documentVisibleRect.minY
            chat.updates.yield(.init(sequence: 1, event: .requestOpened(Self.request)))
            chat.updates.yield(.init(sequence: 2, event: .turnState(.waitingOnRequest)))
            await chat.wait { chat.showsQuestion }
            try #require(chat.showsQuestion)
            try await chat.settle()
            #expect(abs(transcript.documentVisibleRect.minY - place) < 2)
        }
    }

    @MainActor @Observable final class Pane { var banner = false; var height: CGFloat = 780 }
    /// Chat with the request banner over it, laid out as TerminalContentView does.
    private struct PaneView: View {
        let pane: Pane; let model: AgentChatModel; let connection: AgentChatConnection; let store: WorktreeDecisionStore; let width: CGFloat
        @State private var bannerHeight: CGFloat = 0
        var body: some View {
            AnyView(VStack(spacing: 0) {
                AnyView(AgentChatView(model: model, tabID: "question", agentName: "Claude", connection: connection, theme: .fallback, showTerminal: { _ in }))
                    .padding(.top, bannerHeight)
                    .overlay(alignment: .top) {
                        if pane.banner {
                            Text("Claude has a question").padding(12).frame(maxWidth: .infinity)
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bannerHeight = $0 }
                        }
                    }
                    .clipped()
            })
            .environment(store).environment(\.accessibilityEnabled, true).frame(width: width, height: pane.height)
        }
    }

    private func withPane(size: CGSize, _ body: @MainActor (Chat, Pane) async throws -> Void) async throws {
        _ = NSApplication.shared
        var idle = Self.conversation()
        idle.turnState = .idle
        let snapshot = idle
        let model = AgentChatModel(retryDelays: []), store = WorktreeDecisionStore(), pane = Pane()
        pane.height = size.height
        let (updates, continuation) = AsyncStream<AgentChatUpdate>.makeStream()
        let connection = AgentChatConnection(open: { .attached(snapshot, updates) }, submit: { _ in .accepted }, answer: { _, _, _ in true })
        let host = NSHostingView(rootView: PaneView(pane: pane, model: model, connection: connection, store: store, width: size.width))
        let window = NSWindow(contentRect: NSRect(origin: .init(x: -10000, y: -10000), size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { continuation.finish(); window.contentView = nil; window.close() }
        let chat = Chat(host: host, window: window, model: model, store: store, updates: continuation)
        await chat.wait { model.snapshot != nil && (chat.transcript?.documentView?.bounds.height ?? 0) > 100 }
        try await chat.settle()
        try await body(chat, pane)
    }

    /// The notice, the question and the banner each shrink the conversation, `gap` milliseconds apart.
    private func ask(_ chat: Chat, _ pane: Pane, gap: Int, bannerFirst: Bool = false) async throws {
        func pause() async throws {
            for _ in 0..<(gap / 10) {
                chat.host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        chat.model.draft = "Ask me something"
        await chat.model.send()
        chat.updates.yield(.init(sequence: 1, event: .item(.init(
            id: "sent", turnID: "sent", kind: .user, text: "Ask me something", isComplete: true))))
        chat.updates.yield(.init(sequence: 2, event: .turnState(.active)))
        try await chat.settle()
        chat.updates.yield(.init(sequence: 3, event: .item(.init(
            id: "ask", turnID: "sent", kind: .tool, text: "Asked a question", isComplete: false))))
        chat.updates.yield(.init(sequence: 4, event: .turnState(.waitingOnRequest)))
        try await pause()
        if bannerFirst {
            pane.banner = true
            try await pause()
        }
        chat.updates.yield(.init(sequence: 5, event: .requestOpened(Self.request)))
        try await pause()
        pane.banner = true
        await chat.wait { chat.showsQuestion }
        try #require(chat.showsQuestion)
        // Longer than Chat waits for its layout to settle.
        try await chat.settle(for: .milliseconds(700))
    }

    /// Three resizes in a row, with their moves mixed in any order (AGENT-6.425).
    @Test(arguments: [(10, true), (120, false)])
    func aQuestionAfterASentMessageKeepsTheLatestMessage(gap: Int, bannerFirst: Bool) async throws {
        try await withPane(size: CGSize(width: 760, height: 780)) { chat, pane in
            try await ask(chat, pane, gap: gap, bannerFirst: bannerFirst)
            #expect(chat.distanceFromLatest < 60, "Chat is \(chat.distanceFromLatest) points from the latest message")
        }
    }

    @Test("@spec AGENT-6.426: While Chat shows one question in a pane too short for the question and the conversation, the application shall give the question the conversation's space.")
    func aShortPaneShowsTheQuestion() async throws {
        // What a 900 x 600 window leaves with the terminal drawer open.
        try await withPane(size: CGSize(width: 480, height: 280)) { chat, pane in
            try await ask(chat, pane, gap: 20)
            let fields = chat.views(NSTextField.self).filter(\.isEditable)
            let field: NSView = try #require(fields.first)
            // The field can have a scroll view of its own inside the choices.
            let scrollViews = sequence(first: field, next: \.superview).compactMap { $0 as? NSScrollView }
            let choices = try #require(scrollViews.last)
            #expect(choices.documentVisibleRect.height >= 90, "The choices have \(choices.documentVisibleRect.height) points")
            let send = chat.window.convertFromScreen(try #require(accessibilityFrame("agent.chat.questions.send", in: chat.host)))
            let composer = try #require(chat.views(AgentChatPasteTextView.Editor.self).first)
            #expect(send.minY >= composer.convert(composer.bounds, to: nil).maxY)
            #expect(composer.convert(composer.bounds, to: nil).minY >= 0)
        }
    }

    @Test("@spec AGENT-6.548: While Chat shows one question and has room for some of the conversation but not for both in full, the application shall give the question all but the last lines of the conversation.")
    func aQuestionTakesAllButTheLastLines() async throws {
        // What a large iPhone leaves above its keyboard.
        try await withChat(Self.conversation(), size: CGSize(width: 420, height: 470)) { chat in
            chat.updates.yield(.init(sequence: 1, event: .requestOpened(Self.request)))
            chat.updates.yield(.init(sequence: 2, event: .turnState(.waitingOnRequest)))
            await chat.wait { chat.showsQuestion }
            try await chat.settle(for: .milliseconds(700))
            let fields = chat.views(NSTextField.self).filter(\.isEditable)
            let field: NSView = try #require(fields.first)
            let scrollViews = sequence(first: field, next: \.superview).compactMap { $0 as? NSScrollView }
            let choices = try #require(scrollViews.last)
            #expect(choices.documentVisibleRect.height >= 190, "The choices have \(choices.documentVisibleRect.height) points")
            let conversation = try #require(chat.transcript).documentVisibleRect.height
            #expect(conversation >= 80, "The conversation has \(conversation) points")
            #expect(chat.distanceFromLatest < 60)
        }
    }

    /// A cloud agent has no terminal, so its approval is in a scroll view that fills what it is offered.
    @Test func aShortPaneKeepsTheConversationAboveASmallApproval() async throws {
        try await withChat(Self.conversation(), size: CGSize(width: 480, height: 380), showTerminal: nil) { chat in
            chat.updates.yield(.init(sequence: 1, event: .requestOpened(.init(
                id: "approve", kind: .commandApproval, summary: "git status", canAnswerInChat: true))))
            chat.updates.yield(.init(sequence: 2, event: .turnState(.waitingOnRequest)))
            await chat.wait { chat.model.snapshot?.requests.isEmpty == false }
            try #require(chat.model.snapshot?.requests.isEmpty == false)
            try await chat.settle()
            let height = try #require(chat.transcript).documentVisibleRect.height
            #expect(height >= 90, "The conversation has \(height) points")
        }
    }

    @Test(arguments: [false, true])
    func aQuestionInAShortPaneLeavesTheDraftItsSpace(expanded: Bool) async throws {
        try await withChat(Self.conversation(), size: CGSize(width: 480, height: 380)) { chat in
            chat.model.draft = "one\ntwo\nthree\nfour"
            chat.model.isDraftExpanded = expanded
            try await chat.settle()
            @MainActor func editorHeight() throws -> CGFloat {
                try #require(chat.views(AgentChatPasteTextView.Editor.self).first?.enclosingScrollView).bounds.height
            }
            let before = try editorHeight()
            chat.updates.yield(.init(sequence: 1, event: .requestOpened(Self.request)))
            chat.updates.yield(.init(sequence: 2, event: .turnState(.waitingOnRequest)))
            await chat.wait { chat.showsQuestion }
            try #require(chat.showsQuestion)
            try await chat.settle()
            let after = try editorHeight()
            #expect(after >= 60, "The draft went from \(before) to \(after) points")
        }
    }

    @Test func theJumpButtonStaysInsideAHiddenConversation() async throws {
        try await withChat(Self.conversation(), size: CGSize(width: 480, height: 280)) { chat in
            let rail = chat.window.convertFromScreen(try #require(accessibilityFrame("agent.chat.scrollbackMap", in: chat.host)))
            try chat.click(NSPoint(x: rail.midX, y: rail.minY + rail.height * 0.6))
            await chat.wait { accessibilityContainsText("Jump to latest", in: chat.host) }
            try #require(accessibilityContainsText("Jump to latest", in: chat.host))
            let place = try #require(chat.transcript).documentVisibleRect.minY
            chat.updates.yield(.init(sequence: 1, event: .requestOpened(Self.request)))
            chat.updates.yield(.init(sequence: 2, event: .turnState(.waitingOnRequest)))
            await chat.wait { chat.showsQuestion }
            try #require(chat.showsQuestion)
            try await chat.settle()
            // The button was drawn above the pane, over the controls there.
            #expect(try #require(chat.transcript).documentVisibleRect.height < 40)
            #expect(!accessibilityContainsText("Jump to latest", in: chat.host))

            chat.updates.yield(.init(sequence: 3, event: .requestResolved(id: "q")))
            chat.updates.yield(.init(sequence: 4, event: .turnState(.active)))
            await chat.wait { !chat.showsQuestion }
            try await chat.settle()
            #expect(accessibilityContainsText("Jump to latest", in: chat.host))
            #expect(abs(try #require(chat.transcript).documentVisibleRect.minY - place) < 2)
        }
    }
}
#endif
