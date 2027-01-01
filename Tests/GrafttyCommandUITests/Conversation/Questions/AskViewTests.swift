#if os(macOS)
import AppKit
import GrafttyProtocol
import GrafttyTestSupport
import SwiftUI
import Testing
@testable import GrafttyCommandUI

/// SwiftUI gives the controls in a scroll view no accessibility elements until an assistive app says it is there.
@MainActor func announceAssistiveApp(_ isThere: Bool) {
    NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: isThere, with: "AXEnhancedUserInterface")
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(2)))
struct AskViewTests {
    /// A conversation on screen whose ask arrives when the test says so.
    @MainActor private final class Chat {
        private final class Commands: @unchecked Sendable {
            private let lock = NSLock()
            private var _all: [ConversationCommand] = []
            var all: [ConversationCommand] { lock.withLock { _all } }
            func add(_ command: ConversationCommand) { lock.withLock { _all.append(command) } }
        }

        let model: ConversationModel
        let store = WorktreeDecisionStore()
        let window: NSWindow
        let host: NSView
        private(set) var inset: CGFloat = 0
        private let sent = Commands()
        private var deriver = ConversationDeriver()
        private var sequence = 0
        private let feed: AsyncStream<ConversationUpdate>.Continuation

        var commands: [ConversationCommand] { sent.all }
        var answers: [(decision: AgentChatDecision, mode: String?, note: String?)] {
            commands.compactMap { if case .answer(_, _, let decision, let mode, let note) = $0 { (decision, mode, note) } else { nil } }
        }

        init(_ events: [ConversationEvent], size: CGSize, host agent: AskHost, readBack: CGFloat = 0,
             outcome: @escaping @Sendable (ConversationCommand) -> ConversationOutcome = { _ in .accepted }) async {
            _ = NSApplication.shared
            announceAssistiveApp(true)
            _ = deriver.apply(events)
            let (updates, feed) = AsyncStream<ConversationUpdate>.makeStream()
            self.feed = feed
            let page = ConversationPage(view: deriver.view, cursor: .init(
                binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"), sequence: 0, token: "t"))
            let sent = sent
            model = ConversationModel(client: .init(open: { _ in .attached(page, updates) }, perform: { sent.add($0); return outcome($0) }))
            await model.open()
            window = NSWindow(contentRect: NSRect(origin: .init(x: -10000, y: -10000), size: size), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let list = InsetReader()
            let screen = ConversationScreen(model: model, slots: .init(
                list: { _ in AnyView(list.view(readBack: readBack)) }, question: { AnyView(AskView(model: $0, theme: .fallback)) },
                box: { AnyView(TestBox(model: $0)) }), theme: .fallback)
            host = NSHostingView(rootView: screen.environment(store).environment(\.askHost, agent).environment(\.accessibilityEnabled, true)
                .frame(width: size.width, height: size.height))
            window.contentView = host
            window.orderFront(nil)
            list.changed = { [weak self] in self?.inset = $0 }
            await settle()
        }

        func close() {
            announceAssistiveApp(false)
            feed.finish()
            window.contentView = nil
            window.close()
        }

        func arrives(_ event: ConversationEvent) async {
            sequence += 1
            feed.yield(.init(sequence: sequence, change: deriver.apply([event])))
            await settle()
        }

        func wait(_ condition: () -> Bool) async {
            for _ in 0..<250 {
                host.layoutSubtreeIfNeeded()
                if condition() { return }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }

        func settle() async {
            for _ in 0..<20 {
                host.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(20))
            }
        }

        func press(_ id: String) async {
            #expect(accessibilityPress("conversation.ask.\(id)", in: host), "No \(id)")
            await settle()
        }

        func shows(_ id: String) -> Bool { accessibilityFrame("conversation.ask.\(id)", in: host) != nil }
        func says(_ text: String) -> Bool { accessibilityContainsText(text, in: host) }

        func views<View: NSView>(_ type: View.Type) -> [View] {
            func all(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + all($0) } }
            return all(host).compactMap { $0 as? View }
        }
        func editor(_ label: String) -> NSTextView? { views(NSTextView.self).first { $0.accessibilityLabel() == label } }

        func pressReturn() throws {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                window.sendEvent(try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                    context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)))
            }
        }
    }

    /// Stands in for the list, and reports the height the sheet covers.
    @MainActor private final class InsetReader {
        var changed: (CGFloat) -> Void = { _ in }
        func view(readBack: CGFloat) -> some View { Reader(changed: { [weak self] in self?.changed($0) }, readBack: readBack) }

        private struct Reader: View {
            let changed: (CGFloat) -> Void
            let readBack: CGFloat
            @Environment(\.conversationBottomInset) private var inset
            @Environment(ConversationReadBack.self) private var reader: ConversationReadBack?
            var body: some View {
                Color.clear.onChange(of: inset, initial: true) { changed(inset) }
                    .task { if readBack > 0 { reader?.distance = readBack } }
            }
        }
    }

    /// Stands in for the message box. Return sends the draft.
    private struct TestBox: View {
        @Bindable var model: ConversationModel
        @State private var isFocused = true
        var body: some View {
            AgentChatPasteTextView(text: $model.draft.text, focus: $isFocused, foreground: .primary, editorLabel: "Message") { key, _ in
                guard key == .return else { return false }
                Task { _ = await model.perform(.send(id: "m", text: model.draft.text, files: [], images: [], afterThisTurn: false)) }
                return true
            }
            .frame(height: 40)
        }
    }

    private nonisolated static let wide = CGSize(width: 1000, height: 700), narrow = CGSize(width: 393, height: 700)

    private func withChat(_ events: [ConversationEvent], size: CGSize = wide, host: AskHost = .init(agentName: "Claude"), readBack: CGFloat = 0,
                          outcome: @escaping @Sendable (ConversationCommand) -> ConversationOutcome = { _ in .accepted },
                          _ body: (Chat) async throws -> Void) async throws {
        let chat = await Chat(events, size: size, host: host, readBack: readBack, outcome: outcome)
        defer { chat.close() }
        try await body(chat)
    }

    private func ask(_ ask: ConversationAsk, id: String = "ask") -> [ConversationEvent] {
        SampleConversation.approval.events.dropLast() + [.record(.init(id: id, turnID: "turn-1", actor: .agent, body: .ask(ask)))]
    }

    @Test("""
    @spec CHAT-6.5: When a question arrives while the user is typing, the application shall keep the draft and shall not send an answer on the next Return.
    """)
    func aQuestionThatArrivesWhileTypingIsNotAnswered() async throws {
        let harmless = ConversationAsk(kind: .question, questions: [.init(id: "q", text: "Look first?", options: [.init(label: "Yes (Recommended)")])],
                                       effects: ["Yes (Recommended)": .init(isReversible: true)])
        try await withChat(Array(SampleConversation.approval.events.dropLast())) { chat in
            let box = try #require(chat.editor("Message"))
            chat.window.makeFirstResponder(box)
            box.insertText("Also check the docs", replacementRange: box.selectedRange())
            await chat.arrives(.record(.init(id: "ask", turnID: "turn-1", actor: .agent, body: .ask(harmless))))
            #expect(chat.model.openAsk != nil)
            #expect(chat.model.choice?.answers == ["q": ["Yes (Recommended)"]], "The Return must be harmless even with a choice preselected")
            try chat.pressReturn()
            await chat.settle()
            #expect(chat.commands.isEmpty)
            #expect(chat.model.draft.text == "Also check the docs")
            #expect(chat.editor("Add a note")?.string == "")
        }
    }

    @Test("""
    @spec CHAT-6.6: When the user chooses to write a message instead of answering, the application shall fold the question to one line \
    and give the message box back without answering.
    """)
    func writingAMessageFoldsTheQuestion() async throws {
        try await withChat(SampleConversation.question.events) { chat in
            #expect(chat.editor("Message") == nil)
            await chat.press("choice.0.0")
            await chat.press("fold")
            #expect(chat.model.isQuestionFolded)
            #expect(chat.editor("Message") != nil)
            #expect(chat.shows("open") && !chat.shows("send"))
            #expect(chat.commands.isEmpty)
            await chat.press("open")
            #expect(chat.says("Send “Merge”"))
            #expect(chat.editor("Message") == nil)
        }
    }

    @Test("@spec CHAT-6.11: After the user answers, the application shall offer the next agent that needs the user until the user opens it, writes a message or dismisses it.")
    func theNextAgentIsOffered() async throws {
        var opened = 0
        let host = AskHost(agentName: "Claude", next: .init(name: "main", question: "Clear the build files?"), openNext: { opened += 1 })
        func answered(_ chat: Chat) async {
            await chat.press("choice.0.1")
            await chat.press("send")
            #expect(chat.answers.count == 1)
            await chat.arrives(.record(.init(id: "ask", turnID: "turn-1", actor: .agent, body: .ask(.init(kind: .question, state: .answered(summary: "No"))))))
        }
        let question = ask(.init(kind: .question, questions: [.init(id: "q", text: "Now?", options: [.init(label: "Yes"), .init(label: "No")])]))
        try await withChat(question, host: host) { chat in
            #expect(!chat.shows("next"))
            await answered(chat)
            #expect(chat.model.openAsk == nil)
            #expect(chat.says("Clear the build files?"))
            await chat.press("next")
            #expect(opened == 1 && !chat.shows("next"))
        }
        try await withChat(question, host: host) { chat in
            await answered(chat)
            await chat.press("next.dismiss")
            #expect(!chat.shows("next"))
        }
        try await withChat(question, host: host) { chat in
            await answered(chat)
            await chat.arrives(.record(.init(id: "new", actor: .user, body: .message(.init(text: "And the docs")))))
            #expect(!chat.shows("next"))
        }
    }

    @Test(arguments: [wide, narrow]) func aFailedAnswerOffersARestartAsAMessage(size: CGSize) async throws {
        var messages: [String] = []
        let host = AskHost(agentName: "Claude", restart: { messages.append($0); return .accepted })
        try await withChat(SampleConversation.question.events, size: size, host: host, outcome: { _ in .refused("Claude isn’t answering.") }) { chat in
            await chat.press("choice.0.0")
            await chat.press("send")
            #expect(chat.says("Not sent.") && chat.says("Send “Merge” again"))
            await chat.press("send")
            #expect(chat.says("Restart and send as a message"))
            await chat.press("send")
            #expect(messages == ["Merge"])
            #expect(chat.answers.count == 2)
        }
    }

    @Test("""
    @spec CHAT-6.10: While the limits of a picked choice need more room than the question has, the application shall let them scroll, keep the send \
    button on screen, and leave a third of the height to the conversation.
    """)
    func limitsScrollAndAreNeverCut() async throws {
        let limits = (1...60).map { "Limit number \($0) of the choice" }
        let question = ask(.init(kind: .question, questions: [.init(id: "q", text: "Now?", options: [.init(label: "Yes")])], effects: ["Yes": .init(limits: limits)]))
        try await withChat(question) { chat in
            await chat.press("choice.0.0")
            let scroll = try #require(chat.views(NSScrollView.self).max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) })
            #expect(scroll.documentView?.frame.height ?? 0 > 60 * 18, "All sixty are in the scrolling part")
            #expect(chat.says(limits[59]))
            let send = chat.window.convertFromScreen(try #require(accessibilityFrame("conversation.ask.send", in: chat.host)))
            #expect(send.minY >= 0)
            let card = chat.window.convertFromScreen(try #require(accessibilityFrame("conversation.ask", in: chat.host)))
            #expect(card.maxY <= Self.wide.height * 2 / 3 + 1)
        }
    }

    @Test("""
    @spec CHAT-6.20: When a plan waits for approval beside a side panel that is free, the application shall open the whole plan there once, \
    and shall not replace what the user opened.
    """)
    func aPlanOpensInTheSidePanel() async throws {
        try await withChat(Array(SampleConversation.plan.events)) { chat in
            let id = try #require(chat.model.openAsk).id
            #expect(chat.model.panel == .plan(id))
            #expect(chat.says("Ask for changes") && chat.says("Approve and accept edits"))
            chat.model.panel = nil
            await chat.settle()
            await chat.press("fold")
            await chat.press("open")
            #expect(chat.model.panel == nil)
        }
        let events = SampleConversation.plan.events
        try await withChat(Array(events.dropLast())) { chat in
            chat.model.panel = .results
            await chat.arrives(try #require(events.last))
            #expect(chat.model.openAsk != nil && chat.model.panel == .results)
        }
    }

    @Test("""
    @spec CHAT-6.22: While an approval is open, the application shall show its reason, its command or diff, and its folder, with Approve and Decline.
    """)
    func anApprovalShowsWhatItAllows() async throws {
        try await withChat(SampleConversation.approval.events) { chat in
            for text in ["Uploads the package to the test server", "make upload SERVER=test", "/work/sample"] { #expect(chat.says(text)) }
            await chat.press("decline")
            #expect(chat.answers.map(\.decision) == [.decline])
        }
        try await withChat(ask(.init(kind: .approval, diff: "--- a/x\n+++ b/x\n@@ -1 +1 @@\n-old line\n+new line"))) { chat in
            #expect(chat.says("old line") && chat.says("new line"))
            await chat.press("approve")
            #expect(chat.answers.map(\.decision) == [.accept])
        }
    }

    @Test("""
    @spec CHAT-6.23: The application shall offer to allow an approval for the session only while the agent names the exact rule, and shall show that rule.
    """, arguments: [wide, narrow])
    func theSessionRuleIsNamed(size: CGSize) async throws {
        try await withChat(SampleConversation.approval.events, size: size) { chat in
            #expect(chat.says("Bash(make upload:*)"))
            await chat.press("session")
            #expect(chat.answers.map(\.decision) == [.acceptForSession])
        }
        try await withChat(ask(.init(kind: .approval, command: "make")), size: size) { chat in
            #expect(chat.shows("approve") && !chat.shows("session"))
        }
    }

    @Test func returnInTheNoteOfAnApprovalSendsNothing() async throws {
        try await withChat(SampleConversation.approval.events) { chat in
            let note = try #require(chat.editor("Add a note"))
            chat.window.makeFirstResponder(note)
            note.insertText("Fine", replacementRange: note.selectedRange())
            try chat.pressReturn()
            await chat.settle()
            #expect(chat.commands.isEmpty)
        }
    }

    @Test func returnInTheNoteSendsTheAnswer() async throws {
        try await withChat(SampleConversation.question.events) { chat in
            let note = try #require(chat.editor("Add a note"))
            chat.window.makeFirstResponder(note)
            note.insertText("After lunch", replacementRange: note.selectedRange())
            try chat.pressReturn()
            await chat.wait { !chat.answers.isEmpty }
            #expect(chat.answers.map(\.note) == ["After lunch"])
        }
    }

    @Test func anAskForTheTerminalOnlyOffersIt() async throws {
        var opened = 0
        let host = AskHost(agentName: "Codex", openTerminal: { opened += 1 })
        for size in [Self.wide, Self.narrow] {
            try await withChat(ask(.init(kind: .plan, plan: "# Build it", answerableInChat: false)), size: size, host: host) { chat in
                #expect(chat.shows("elsewhere") && !chat.shows("send") && !chat.shows("choice.0.0"))
                await chat.press("terminal")
            }
        }
        #expect(opened == 2)
    }

    @Test("""
    @spec CHAT-6.32: While the question is a sheet over the conversation, the application shall leave room for the covered height under the conversation's last text.
    """)
    func theSheetLeavesRoomUnderTheList() async throws {
        try await withChat(SampleConversation.question.events, size: Self.narrow) { chat in
            #expect(chat.inset > 100 && chat.inset <= Self.narrow.height * 2 / 3 + 1)
            await chat.press("fold")
            #expect(chat.inset == 0)
        }
        try await withChat(SampleConversation.question.events) { chat in #expect(chat.inset == 0) }
    }

    @Test("""
    @spec CHAT-6.33: While the user types a note in the question's sheet, the application shall show the picked choice as a chip in the message box.
    """)
    func theChoiceIsAChipWhileTyping() async throws {
        try await withChat(SampleConversation.question.events, size: Self.narrow) { chat in
            await chat.press("choice.0.0")
            #expect(!chat.shows("chip"))
            chat.window.makeFirstResponder(chat.editor("Add a note"))
            await chat.wait { chat.shows("chip") }
            #expect(chat.shows("chip"))
            chat.window.makeFirstResponder(nil)
            await chat.wait { !chat.shows("chip") }
            #expect(!chat.shows("chip"))
        }
    }

    @Test func readingBackLowersTheSheetToItsTitle() async throws {
        try await withChat(SampleConversation.question.events, size: Self.narrow, readBack: 400) { chat in
            await chat.wait { !chat.shows("choice.0.0") }
            #expect(!chat.shows("choice.0.0"))
            await chat.press("lift")
            #expect(chat.shows("choice.0.0"))
        }
    }

    @Test func aPlanInTheSheetShowsItselfAndOpensNoPanel() async throws {
        try await withChat(SampleConversation.plan.events, size: Self.narrow) { chat in
            #expect(chat.model.panel == nil)
            await chat.press("lift")
            #expect(chat.says("Measure with 1,000 files."))
            #expect(chat.shows("choice.0.0"))
        }
    }

    @Test func commandsSpellOutCharactersThatHide() {
        #expect(AskDetail.visible("make\n\ttest é 日本") == "make\n\ttest é 日本")
        #expect(AskDetail.visible("rm \u{202E}txt\u{200B}") == "rm <U+202E>txt<U+200B>")
    }
}
#endif
