#if os(macOS)
import AppKit
import GrafttyProtocol
import GrafttyTestSupport
import SwiftUI
import Testing
@testable import GrafttyCommandUI

/// SwiftUI gives the controls in a scroll view no accessibility elements until an assistive app says it is there.
@MainActor func announceAssistiveApp(_ isThere: Bool) {
    assistiveApps += isThere ? 1 : -1
    NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: assistiveApps > 0, with: "AXEnhancedUserInterface")
}

/// The setting belongs to the process, and suites run side by side.
@MainActor private var assistiveApps = 0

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
        let moment = Moment()
        let window: NSWindow
        private(set) var host: NSView
        private let show: (CGSize) -> Void
        private let mount: (CGSize) -> NSView
        private(set) var inset: CGFloat = 0
        private let sent = Commands()
        private let list = InsetReader()
        private var deriver = ConversationDeriver()
        private var sequence = 0
        private let feed: AsyncStream<ConversationUpdate>.Continuation

        var commands: [ConversationCommand] { sent.all }
        var answers: [(decision: AgentChatDecision, mode: String?, note: String?)] {
            commands.compactMap { if case .answer(_, _, let decision, let mode, let note) = $0 { (decision, mode, note) } else { nil } }
        }

        init(_ events: [ConversationEvent], size: CGSize, host agent: AskHost, readBack: CGFloat = 0, movesSlowly: Bool = false,
             theme: GhosttyThemeColors = .fallback, outcome: @escaping @Sendable (ConversationCommand) -> ConversationOutcome = { _ in .accepted }) async {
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
            let list = list
            let screen = ConversationScreen(model: model, slots: .init(
                list: { _ in AnyView(list.view(readBack: readBack)) }, question: { AnyView(AskView(model: $0, theme: theme)) },
                box: { AnyView(TestBox(model: $0)) }), theme: theme)
            let store = store, moment = moment
            func root(_ size: CGSize) -> some View {
                AtMoment(moment: moment, host: agent, screen: screen).environment(store).environment(\.accessibilityEnabled, true)
                    .environment(\._accessibilityReduceMotion, !movesSlowly)
                    .transaction { if movesSlowly { $0.animation = $0.animation?.speed(0.02) } }
                    .frame(width: size.width, height: size.height)
            }
            var hosting = NSHostingView(rootView: root(size))
            host = hosting
            show = { hosting.rootView = root($0) }
            mount = { hosting = NSHostingView(rootView: root($0)); return hosting }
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
            await wait { model.view == deriver.view }
            await settle()
        }

        func wait(_ condition: () -> Bool) async {
            for _ in 0..<250 {
                host.layoutSubtreeIfNeeded()
                if condition() { return }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }

        /// Nothing moves here, so a few rounds of layout are enough once an answer is on its way no longer.
        func settle() async {
            await layOut()
            guard isSending else { return }
            await wait { !isSending }
            await layOut()
        }

        private var isSending: Bool { says("Sending…") || says("Restarting") }

        private func layOut() async {
            for _ in 0..<5 {
                host.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(20))
            }
        }

        func resize(to size: CGSize) async {
            window.setContentSize(size)
            show(size)
            await settle()
        }

        /// As when the user looks at another agent in between.
        func leaveAndReturn(size: CGSize, meanwhile: () async -> Void = {}) async {
            window.contentView = nil
            host = NSView()
            await settle()
            await meanwhile()
            window.setContentSize(size)
            host = mount(size)
            window.contentView = host
            await settle()
        }

        func readBack(to distance: CGFloat) async {
            list.reader?.distance = distance
            await settle()
        }

        func press(_ id: String) async {
            #expect(accessibilityPress("conversation.ask.\(id)", in: host), "No \(id)")
            await settle()
        }

        func shows(_ id: String) -> Bool { frame(id) != nil }
        /// In the window, from its bottom left.
        func frame(_ id: String) -> CGRect? { accessibilityFrame("conversation.ask.\(id)", in: host).map(window.convertFromScreen) }

        func draws(_ color: Color, in frame: CGRect) throws -> Bool {
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width, wanted = try #require(NSColor(color).usingColorSpace(.sRGB))
            return (Int(frame.minX * scale)..<Int(frame.maxX * scale)).contains { x in
                (Int((host.bounds.height - frame.maxY) * scale)..<Int((host.bounds.height - frame.minY) * scale)).contains { y in
                    guard let drawn = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                    return abs(drawn.redComponent - wanted.redComponent) + abs(drawn.greenComponent - wanted.greenComponent)
                        + abs(drawn.blueComponent - wanted.blueComponent) < 0.1
                }
            }
        }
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

    /// Stands in for the strip of moments.
    @MainActor @Observable fileprivate final class Moment {
        var isEarlier = false
    }

    private struct AtMoment: View {
        let moment: Moment
        let host: AskHost
        let screen: ConversationScreen
        var body: some View {
            var host = host
            if moment.isEarlier { host.goToNow = { moment.isEarlier = false } }
            return screen.environment(\.askHost, host)
        }
    }

    /// Stands in for the list, and reports the height the sheet covers.
    @MainActor private final class InsetReader {
        var changed: (CGFloat) -> Void = { _ in }
        private(set) weak var reader: ConversationReadBack?
        func view(readBack: CGFloat) -> some View {
            Reader(changed: { [weak self] in self?.changed($0) }, found: { [weak self] in self?.reader = $0 }, readBack: readBack)
        }

        private struct Reader: View {
            let changed: (CGFloat) -> Void
            let found: (ConversationReadBack?) -> Void
            let readBack: CGFloat
            @Environment(\.conversationBottomInset) private var inset
            @Environment(ConversationReadBack.self) private var reader: ConversationReadBack?
            var body: some View {
                Color.clear.onChange(of: inset, initial: true) { changed(inset) }
                    .task {
                        found(reader)
                        if readBack > 0 { reader?.distance = readBack }
                    }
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
                          movesSlowly: Bool = false, theme: GhosttyThemeColors = .fallback,
                          outcome: @escaping @Sendable (ConversationCommand) -> ConversationOutcome = { _ in .accepted },
                          _ body: (Chat) async throws -> Void) async throws {
        let chat = await Chat(events, size: size, host: host, readBack: readBack, movesSlowly: movesSlowly, theme: theme, outcome: outcome)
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

    @Test("""
    @spec CHAT-6.15: While the user looks at an earlier moment, the application shall fold an open question to one line, and answering from that line \
    shall return to now and open the question as the user left it.
    """, arguments: [wide, narrow])
    func anEarlierMomentFoldsTheQuestion(size: CGSize) async throws {
        try await withChat(SampleConversation.question.events, size: size) { chat in
            await chat.press("choice.0.0")
            chat.moment.isEarlier = true
            await chat.settle()
            #expect(chat.shows("open") && !chat.shows("send"))
            #expect(chat.editor("Message") != nil)
            #expect(chat.inset == 0)
            await chat.press("open")
            #expect(!chat.moment.isEarlier)
            #expect(chat.says("Send “Merge”"))
        }
    }

    @Test(arguments: [wide, narrow]) func aLongQuestionFoldsToOneLineToo(size: CGSize) async throws {
        var places: [CGRect] = []
        for text in ["Now?", Array(repeating: "Should the release wait", count: 40).joined(separator: " ")] {
            try await withChat(ask(.init(kind: .question, questions: [.init(id: "q", text: text, options: [.init(label: "Yes")])])), size: size) { chat in
                chat.moment.isEarlier = true
                await chat.settle()
                places.append(try #require(chat.frame("open")))
            }
        }
        #expect(places[0] == places[1])
    }

    @Test func aQuestionTheUserFoldedStaysFoldedAfterAnEarlierMoment() async throws {
        try await withChat(SampleConversation.question.events) { chat in
            await chat.press("fold")
            for isEarlier in [true, false] {
                chat.moment.isEarlier = isEarlier
                await chat.settle()
                #expect(chat.shows("open") && !chat.shows("send"))
            }
            chat.moment.isEarlier = true
            await chat.settle()
            await chat.press("open")
            #expect(!chat.moment.isEarlier && chat.shows("send"))
        }
    }

    @Test(arguments: [wide, narrow]) func foldingAnAnswerThatWasSentGivesTheMessageBoxBack(size: CGSize) async throws {
        try await withChat(SampleConversation.question.events, size: size) { chat in
            await chat.press("choice.0.0")
            await chat.press("send")
            await chat.press("fold")
            #expect(chat.editor("Message") != nil)
            #expect(chat.shows("open") && !chat.shows("send"))
        }
    }

    @Test("""
    @spec CHAT-6.13: If another device already answered a question, then the application shall show that answer and shall not say that the user's own was sent.
    """, arguments: [wide, narrow])
    func anAnswerFromAnotherDeviceIsNotCalledSent(size: CGSize) async throws {
        try await withChat(SampleConversation.question.events, size: size, outcome: { _ in .alreadyAnswered(summary: "Not yet, says the iPhone") }) { chat in
            await chat.press("choice.0.0")
            await chat.press("send")
            #expect(chat.says("Not yet, says the iPhone"))
            #expect(!chat.says("Sent"))
        }
    }

    @Test("@spec CHAT-6.14: When the agent asks an answered question again, the application shall let the user answer it again.")
    func aQuestionThatComesBackCanBeAnsweredAgain() async throws {
        let question = ConversationAsk(kind: .question, questions: [.init(id: "q", text: "Now?", options: [.init(label: "Yes"), .init(label: "No")])])
        try await withChat(ask(question)) { chat in
            await chat.press("choice.0.1")
            await chat.press("send")
            var interrupted = question
            interrupted.state = .interrupted
            for state in [interrupted, question] {
                await chat.arrives(.record(.init(id: "ask", turnID: "turn-1", actor: .agent, body: .ask(state))))
            }
            #expect(chat.says("Send “No”"))
            await chat.press("send")
            #expect(chat.answers.count == 2)
        }
    }

    @Test func anAnswerThatWasSentStaysSentWhenTheUserReturns() async throws {
        try await withChat(SampleConversation.question.events) { chat in
            await chat.press("choice.0.0")
            await chat.press("send")
            await chat.leaveAndReturn(size: Self.wide)
            #expect(chat.says("Sent") && !chat.says("Send “Merge”"))
        }
    }

    @Test func aQuestionThatComesBackAfterARestartCanBeAnsweredAgainWhereverTheUserWas() async throws {
        let host = AskHost(agentName: "Claude", restart: { _ in .accepted })
        func question(_ state: ConversationAsk.State) -> ConversationEvent {
            .record(.init(id: "ask", turnID: "turn-1", actor: .agent, body: .ask(
                .init(kind: .question, state: state, questions: [.init(id: "q", text: "Now?", options: [.init(label: "Yes")])]))))
        }
        try await withChat(SampleConversation.approval.events.dropLast() + [question(.open)], host: host, outcome: { _ in .refused("No.") }) { chat in
            await chat.press("choice.0.0")
            for _ in 0..<3 { await chat.press("send") }
            #expect(chat.says("Sent"))
            await chat.leaveAndReturn(size: Self.wide) {
                await chat.arrives(question(.interrupted))
                await chat.arrives(question(.open))
            }
            #expect(chat.says("Send “Yes”"))
        }
    }

    @Test func aChatThatClosesLeavesTheControlsOfAnother() async throws {
        let question = ask(.init(kind: .question, questions: [.init(id: "q", text: "Now?", options: [.init(label: "Yes"), .init(label: "No")])]))
        try await withChat(question) { chat in
            let other = await Chat(question, size: Self.wide, host: .init(agentName: "Claude"))
            await chat.leaveAndReturn(size: Self.wide) { other.close() }
            await chat.press("choice.0.1")
            await chat.press("send")
            #expect(chat.answers.count == 1)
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

    @Test func theOfferIsAtTheLeadingEdgeOfAWideWindow() async throws {
        let host = AskHost(agentName: "Claude", next: .init(name: "main", question: "Clear the build files?"), openNext: {})
        let question = ask(.init(kind: .question, questions: [.init(id: "q", text: "Now?", options: [.init(label: "Yes")])]))
        try await withChat(question, size: .init(width: 1440, height: 700), host: host) { chat in
            await chat.press("choice.0.0")
            await chat.press("send")
            await chat.arrives(.record(.init(id: "ask", turnID: "turn-1", actor: .agent, body: .ask(.init(kind: .question, state: .answered(summary: "Yes"))))))
            let end = try #require(chat.frame("next.dismiss")).maxX
            #expect(end <= ConversationMetrics.maximumBoxWidth)
        }
    }

    @Test(arguments: [wide, narrow]) func aLongQuestionOfTheNextAgentTakesOneLine(size: CGSize) async throws {
        let question = ask(.init(kind: .question, questions: [.init(id: "q", text: "Now?", options: [.init(label: "Yes")])]))
        var places: [CGRect] = []
        for text in ["Now?", Array(repeating: "Should the release wait", count: 40).joined(separator: " ")] {
            try await withChat(question, size: size, host: .init(agentName: "Claude", next: .init(name: "main", question: text), openNext: {})) { chat in
                await chat.press("choice.0.0")
                await chat.press("send")
                await chat.arrives(.record(.init(id: "ask", turnID: "turn-1", actor: .agent, body: .ask(.init(kind: .question, state: .answered(summary: "Yes"))))))
                places.append(try #require(chat.frame("next.dismiss")))
            }
        }
        #expect(places[0] == places[1])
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

    @Test func theMessageOfARestartKeepsTheOffer() async throws {
        let host = AskHost(agentName: "Claude", next: .init(name: "main", question: "Clear the build files?"), openNext: {}, restart: { _ in .accepted })
        func question(_ state: ConversationAsk.State) -> ConversationAsk {
            .init(kind: .question, state: state, questions: [.init(id: "q", text: "Now?", options: [.init(label: "Yes")])])
        }
        try await withChat(ask(question(.open)), host: host, outcome: { _ in .refused("Claude isn’t answering.") }) { chat in
            await chat.press("choice.0.0")
            for _ in 0..<3 { await chat.press("send") }
            await chat.arrives(.record(.init(id: "ask", turnID: "turn-1", actor: .agent, body: .ask(question(.interrupted)))))
            await chat.arrives(.record(.init(id: "restart", actor: .user, body: .message(.init(text: "Yes")))))
            #expect(chat.shows("next"))
            await chat.arrives(.record(.init(id: "new", actor: .user, body: .message(.init(text: "And the docs")))))
            #expect(!chat.shows("next"))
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

    @Test func aRevisedPlanTakesThePlaceOfTheOneItFollows() async throws {
        func plan(_ id: String, _ state: ConversationAsk.State = .open) -> ConversationEvent {
            .record(.init(id: id, turnID: "turn-1", actor: .agent, body: .ask(.init(kind: .plan, state: state, plan: "# \(id)"))))
        }
        try await withChat(ask(.init(kind: .plan, plan: "# first"), id: "first")) { chat in
            #expect(chat.model.panel == .plan("first"))
            await chat.arrives(plan("first", .answered(summary: "Ask for changes")))
            await chat.arrives(plan("second"))
            #expect(chat.model.panel == .plan("second"))
            chat.model.panel = .plan("first")
            await chat.arrives(plan("second", .answered(summary: "Ask for changes")))
            await chat.arrives(plan("third"))
            #expect(chat.model.panel == .plan("first"), "The user opened this one")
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

    @Test func aDiffWithWindowsLineEndingsShowsItsLines() async throws {
        let added = (1...50).map { "+line \($0)\r\n" }.joined()
        try await withChat(ask(.init(kind: .approval, diff: "@@ -1 +1,50 @@\n-old line\r\n" + added))) { chat in
            #expect(chat.says("old line") && !chat.says("<U+D>"))
            #expect(chat.says("Show all 53 lines") && !chat.says("line 50"))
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

    @Test(arguments: [wide, narrow]) func returnInTheAnswerToAQuestionWithoutChoicesSendsIt(size: CGSize) async throws {
        try await withChat(ask(.init(kind: .question, questions: [.init(id: "name", text: "Name?")])), size: size) { chat in
            let field = try #require(chat.editor("Write your answer"))
            chat.window.makeFirstResponder(field)
            field.insertText("Sky", replacementRange: field.selectedRange())
            try chat.pressReturn()
            await chat.wait { !chat.answers.isEmpty }
            #expect(chat.answers.map(\.decision) == [.answers(["name": ["Sky"]])])
        }
    }

    @Test("@spec CHAT-6.36: While an optional question has no answer, the application shall not send the other answers on Return, but only with the button.", arguments: [wide, narrow])
    func returnWaitsForTheOptionalQuestions(size: CGSize) async throws {
        let content = ConversationAsk(kind: .question, questions: [
            .init(id: "color", text: "Color?", options: [.init(label: "Red")], isOptional: true), .init(id: "team", text: "Team?")])
        try await withChat(ask(content), size: size) { chat in
            let field = try #require(chat.editor("Write your answer"))
            chat.window.makeFirstResponder(field)
            field.insertText("Blue", replacementRange: field.selectedRange())
            await chat.settle()
            try chat.pressReturn()
            await chat.settle()
            #expect(chat.commands.isEmpty)
            await chat.press("send")
            await chat.wait { !chat.answers.isEmpty }
            #expect(chat.answers.map(\.decision) == [.answers(["team": ["Blue"]])])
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

    @Test("@spec CHAT-6.34: When the user starts to type a note, the application shall move the picked choice's name into the chip, unless Reduce Motion is on or the name is scrolled out of view.",
          arguments: [true, false])
    func thePickMovesIntoTheChip(moves: Bool) async throws {
        try await withChat(SampleConversation.question.events, size: Self.narrow, movesSlowly: moves) { chat in
            await chat.press("choice.0.0")
            let choice = try #require(chat.frame("choice.0.0"))
            chat.window.makeFirstResponder(chat.editor("Add a note"))
            await chat.wait { chat.shows("chip") }
            let start = try #require(chat.frame("chip"))
            #expect(choice.intersects(start) == moves, "The chip starts at \(start), and the choice is at \(choice)")
        }
    }

    @Test func aPickThatIsScrolledAwayAppearsInTheMessageBox() async throws {
        let limits = (1...60).map { "Limit number \($0) of the choice" }
        let question = ask(.init(kind: .question, questions: [.init(id: "q", text: "Now?", options: [.init(label: "Yes")])], effects: ["Yes": .init(limits: limits)]))
        try await withChat(question, size: Self.narrow, movesSlowly: true) { chat in
            await chat.press("choice.0.0")
            let scroll = try #require(chat.views(NSScrollView.self).max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) })
            scroll.contentView.scroll(to: .init(x: 0, y: 600))
            scroll.reflectScrolledClipView(scroll.contentView)
            await chat.settle()
            let note = try #require(chat.editor("Add a note"))
            chat.window.makeFirstResponder(note)
            await chat.wait { chat.shows("chip") }
            let start = try #require(chat.frame("chip")), field = note.convert(note.bounds, to: nil)
            #expect(abs(start.minY - field.maxY) < 30, "The chip starts at \(start), and the note is at \(field)")
        }
    }

    @Test func theButtonThatRaisesThePlanHasTheColorOfALink() async throws {
        let theme = GhosttyThemeColors(backgroundRGB: .init(r: 0.25, g: 0.25, b: 0.25), foregroundRGB: .init(r: 1, g: 1, b: 1))
        try await withChat(SampleConversation.plan.events, size: Self.narrow, theme: theme) { chat in
            let isLink = try chat.draws(ConversationPalette(theme: theme).link, in: #require(chat.frame("lift")))
            #expect(isLink)
        }
    }

    @Test func theButtonThatSendsAgainStaysInsideTheMessageBox() async throws {
        try await withChat(SampleConversation.question.events, size: Self.narrow, outcome: { _ in .refused("No.") }) { chat in
            await chat.press("choice.0.0")
            let arrow = try #require(chat.frame("send"))
            await chat.press("send")
            await chat.wait { chat.says("Not sent.") && (chat.frame("send")?.width ?? 0) > arrow.width }
            let words = try #require(chat.frame("send")), blue = ConversationPalette(theme: .fallback).yours
            let isInTheButton = try chat.draws(blue, in: words)
            let isAtTheEdge = try chat.draws(blue, in: words.divided(atDistance: 4, from: .maxXEdge).slice)
            #expect(words.width > arrow.width && isInTheButton)
            #expect(!isAtTheEdge)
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

    @Test func aSheetRaisedWhileReadingBackStaysUntilTheUserReadsFurtherBack() async throws {
        try await withChat(SampleConversation.question.events, size: Self.narrow, readBack: 400) { chat in
            await chat.wait { !chat.shows("choice.0.0") }
            await chat.press("lift")
            await chat.readBack(to: 390)
            #expect(chat.shows("choice.0.0"))
            await chat.readBack(to: 450)
            #expect(chat.shows("choice.0.0"))
            await chat.readBack(to: 451)
            #expect(!chat.shows("choice.0.0"))
        }
    }

    @Test func aPlanThatArrivedInTheSheetMovesToThePanelWhenThereIsRoom() async throws {
        try await withChat(SampleConversation.plan.events, size: Self.narrow) { chat in
            let id = try #require(chat.model.openAsk).id
            for _ in 0..<2 {
                await chat.resize(to: Self.wide)
                #expect(chat.model.panel == .plan(id))
                await chat.resize(to: Self.narrow)
                #expect(chat.model.panel == nil)
            }
        }
    }

    @Test func aPlanFromTheSidePanelDoesNotOpenOverTheSheetsConversation() async throws {
        try await withChat(SampleConversation.plan.events) { chat in
            let id = try #require(chat.model.openAsk).id
            #expect(chat.model.panel == .plan(id))
            await chat.leaveAndReturn(size: Self.narrow)
            #expect(chat.shows("lift") && chat.model.panel == nil)
            await chat.leaveAndReturn(size: Self.wide)
            #expect(chat.model.panel == .plan(id))
        }
    }

    @Test func raisingThePlanWhileTypingLeavesTheNote() async throws {
        try await withChat(SampleConversation.plan.events, size: Self.narrow) { chat in
            let note = try #require(chat.editor("Add a note"))
            chat.window.makeFirstResponder(note)
            await chat.settle()
            await chat.press("lift")
            #expect(chat.window.firstResponder !== note)
            #expect(chat.says("Measure with 1,000 files.") && chat.shows("choice.0.0"))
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
        #expect(AskDetail.visible("make\u{3164} a\u{034F}b\u{FE0F}") == "make<U+3164> a<U+34F>b<U+FE0F>")
        #expect(AskDetail.visible("echo ⚠\u{FE0F}") == "echo ⚠\u{FE0F}")
    }
}
#endif
