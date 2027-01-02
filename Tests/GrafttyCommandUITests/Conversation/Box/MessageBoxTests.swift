#if os(macOS)
import AppKit
@testable import GrafttyProtocol
import GrafttyTestSupport
import SwiftUI
import Testing
@testable import GrafttyCommandUI

@MainActor struct MessageBoxTests {
    private static let guess = "Also add the release notes"

    @MainActor private struct Box {
        let model: ConversationModel
        let sent = SentState()
        let host: NSHostingView<AnyView>
        let updates: AsyncStream<ConversationUpdate>.Continuation
        var editor: AgentChatPasteTextView.Editor? {
            func find(_ view: NSView) -> AgentChatPasteTextView.Editor? { (view as? AgentChatPasteTextView.Editor) ?? view.subviews.lazy.compactMap(find).first }
            return find(host)
        }

        func settles(_ isTrue: @MainActor () -> Bool) async -> Bool {
            await looksUntil {
                host.layoutSubtreeIfNeeded()
                return isTrue()
            }
        }

        func says(_ words: String) async -> Bool { await settles { accessibilityContainsText(words, in: host) } }

        func type(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: host.window?.windowNumber ?? 0,
                                                      context: nil, characters: [36: "\r", 48: "\t"][code] ?? "", charactersIgnoringModifiers: [36: "\r", 48: "\t"][code] ?? "",
                                                      isARepeat: false, keyCode: code))
            try #require(editor).keyDown(with: event)
        }
    }

    private func view(_ sample: SampleConversation = .ordinary, _ change: (inout ConversationView) -> Void = { _ in }) async -> ConversationView {
        let model = ConversationModel(client: sample.client())
        await model.open()
        var view = model.view
        change(&view)
        return view
    }

    private func hosted(_ view: ConversationView, isPhone: Bool = false, menu: MessageBoxMenu.Kind? = nil, draft: String = "",
                        outcome: ConversationOutcome = .accepted, client: ConversationClient? = nil, _ check: (Box) async throws -> Void) async throws {
        let page = ConversationPage(view: view, cursor: .init(binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"), sequence: 0, token: "t"))
        let updates = AsyncStream<ConversationUpdate>.makeStream()
        let model = ConversationModel(client: client ?? .init(open: { _ in .attached(page, updates.stream) }, perform: { _ in outcome }))
        await model.open()
        model.draft.text = draft
        let window = UnanimatedTestWindow(contentRect: .init(x: -10_000, y: -10_000, width: isPhone ? 393 : 860, height: 640), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: AnyView(EmptyView())), box = Box(model: model, host: host, updates: updates.continuation)
        host.rootView = AnyView(VStack(spacing: 0) {
            Spacer(minLength: 0)
            MessageBox(model: model, sent: box.sent, style: .init(theme: .fallback, isPhone: isPhone), agentName: "Claude", menu: menu, openTerminal: {}, restart: {})
        }.background(GhosttyThemeColors.fallback.background).environment(\.accessibilityEnabled, true))
        host.sizingOptions = []
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.close() }
        #expect(await box.settles { box.editor != nil })
        try await check(box)
        withExtendedLifetime(updates.continuation) {}
    }

    private func guessed(_ view: inout ConversationView) { view.settings.suggestion = .init(text: Self.guess, turnID: "t") }

    @Test("""
    @spec CHAT-7.20: While the message box is empty and the agent has suggested the next message, the application shall show the suggestion as quiet text.
    """, arguments: [false, true])
    func showsTheSuggestion(isPhone: Bool) async throws {
        try await hosted(view(.ordinary, guessed), isPhone: isPhone) { box in
            #expect(await box.says("Suggestion: \(Self.guess)"))
            box.model.draft.text = "x"
            #expect(await box.settles { !accessibilityContainsText(Self.guess, in: box.host) })
        }
    }

    @Test func aTurnAQuestionOrADraftRemovesTheSuggestion() async {
        func shows(_ sample: SampleConversation, isTurnRunning: Bool? = nil, draft: String = "") async -> Bool {
            var view = await view(sample, guessed)
            if let isTurnRunning { view.isTurnRunning = isTurnRunning }
            let page = ConversationPage(view: view, cursor: .init(binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"), sequence: 0, token: "t"))
            let updates = AsyncStream<ConversationUpdate>.makeStream()
            let model = ConversationModel(client: .init(open: { _ in .attached(page, updates.stream) }, perform: { _ in .accepted }))
            await model.open()
            model.draft.text = draft
            return model.suggestion != nil
        }
        #expect(await shows(.ordinary))
        #expect(await !shows(.ordinary, isTurnRunning: true))
        #expect(await !shows(.ordinary, draft: "x"))
        #expect(await !shows(.question))
        #expect(await !shows(.working))
        #expect(await !shows(.working, isTurnRunning: false))
        #expect(await !shows(.failure))
    }

    @Test("""
    @spec CHAT-7.21: When the user takes the suggestion, the application shall put it in the message box without sending it.
    """)
    func takingFillsTheBox() async throws {
        for code: UInt16 in [48, 124] {
            try await hosted(view(.ordinary, guessed)) { box in
                #expect(await box.says(Self.guess))
                try box.type(36)
                #expect(box.model.draft.isEmpty && box.sent.unsettled.isEmpty)
                try box.type(code)
                #expect(box.model.draft.text == Self.guess && box.sent.unsettled.isEmpty)
            }
        }
        for isPhone in [false, true] {
            try await hosted(view(.ordinary, guessed), isPhone: isPhone) { box in
                #expect(await box.settles { accessibilityPress("conversation.box.take", in: box.host) })
                #expect(box.model.draft.text == Self.guess && box.sent.unsettled.isEmpty)
            }
        }
    }

    @Test func returnSendsAndShiftReturnAddsALine() async throws {
        try await hosted(view(), draft: "Hi") { box in
            let editor = try #require(box.editor)
            #expect(await box.settles { editor.string == "Hi" })
            editor.setSelectedRange(.init(location: 2, length: 0))
            try box.type(36, .shift)
            #expect(box.model.draft.text == "Hi\n")
            try box.type(36)
            #expect(box.model.draft.isEmpty)
        }
    }

    @Test func returnWhileComposingDoesNothing() async throws {
        try await hosted(view(), draft: "Hi") { box in
            let editor = try #require(box.editor)
            #expect(await box.settles { editor.string == "Hi" })
            editor.setMarkedText("に", selectedRange: .init(location: 1, length: 0), replacementRange: .init(location: 2, length: 0))
            try box.type(36)
            #expect(box.sent.unsettled.isEmpty && !box.model.draft.isEmpty)
        }
    }

    @Test func aSlashListsCommandsAndReturnFillsTheFirst() async throws {
        try await hosted(view()) { box in
            box.model.draft.text = "/"
            #expect(await box.says("/review"))
            #expect(await box.says("Open in terminal"))
            try box.type(36)
            #expect(box.model.draft.text == "/review ")
            #expect(box.sent.unsettled.isEmpty)
        }
    }

    @Test func escapeClosesTheCommandsAndKeepsTheSlash() async throws {
        try await hosted(view(), draft: "/") { box in
            #expect(await box.says("/review"))
            try box.type(53)
            #expect(await box.settles { !accessibilityContainsText("/review", in: box.host) })
            #expect(box.model.draft.text == "/")
        }
    }

    @Test func returnInASettingsMenuPicksOnlyWhatIsHighlighted() async throws {
        try await hosted(view { $0.settings.capabilities = ["setMode"]; $0.settings.modes = [.init(id: "a", label: "First"), .init(id: "b", label: "Second")]; $0.settings.mode = "b" }, menu: .mode) { box in
            #expect(await box.says("First"))
            try box.type(36)
            #expect(box.sent.choices.isEmpty)
            try box.type(125)
            try box.type(36)
            #expect(box.sent.choices == [.mode: "a"])
        }
    }

    @Test func aTurnThatTheListHidesCanBeStopped() async throws {
        try await hosted(view { $0.isTurnRunning = true }) { box in
            @MainActor func hasStop() -> Bool { accessibilityFrame("conversation.box.stop", in: box.host) != nil }
            #expect(await box.settles(hasStop))
            box.updates.yield(.init(sequence: 1, change: .init(isTurnRunning: false)))
            #expect(await box.settles { !hasStop() })
        }
    }

    @Test("""
    @spec CHAT-7.9: While a usage limit with a known reset time stops an agent that can continue by itself, the application shall offer above the message box to continue at that time, and once this is planned, say so and offer to cancel it.
    """, arguments: [false, true])
    func continuingAfterALimitCanBePlannedAndCancelled(isPhone: Bool) async throws {
        let events = SampleConversation.failure.events.map { event -> ConversationEvent in
            guard case .record(var record) = event, record.failureCause != nil else { return event }
            record.failureCause = .usageLimit(resetsAt: Date(timeIntervalSinceNow: 86_400))
            return .record(record)
        }
        try await hosted(.init(), isPhone: isPhone, client: SampleConversation.client(events: events)) { box in
            func press() async -> Bool { await box.settles { accessibilityPress("conversation.box.notice.action", in: box.host) } }
            #expect(await box.says("Usage limit reached"))
            #expect(await press())
            #expect(await box.says("Claude continues"))
            #expect(box.model.view.settings.continuesAt != nil)
            #expect(await press())
            #expect(await box.says("Usage limit reached"))
            #expect(box.model.view.settings.continuesAt == nil)
        }
    }

    @Test func aRefusalToContinueIsShown() async throws {
        let limited = ConversationView(requests: [.init(id: "q", state: .failed(""), failureCause: .usageLimit(resetsAt: .distantFuture), origin: .user, rows: [])],
                                       settings: .init(capabilities: [ConversationSettings.continueAfterLimit]))
        for (outcome, words) in [(ConversationOutcome.refused("Not now."), "Not now."), (.uncertain, "It’s not known whether that worked.")] {
            try await hosted(limited, outcome: outcome) { box in
                #expect(await box.settles { accessibilityPress("conversation.box.notice.action", in: box.host) })
                #expect(await box.says(words))
                #expect(accessibilityFrame("conversation.box.notice.action", in: box.host) != nil)
            }
        }
    }

    @Test func aPlanOfUnknownFateCanBeCancelledOnceItIsReported() async throws {
        let resetsAt = Date(timeIntervalSinceNow: 86_400), able = ConversationSettings(capabilities: [ConversationSettings.continueAfterLimit])
        let limited = ConversationView(requests: [.init(id: "q", state: .failed(""), failureCause: .usageLimit(resetsAt: resetsAt), origin: .user, rows: [])], settings: able)
        try await hosted(limited, outcome: .uncertain) { box in
            box.sent.continueAfterLimit(true, in: box.model)
            #expect(await box.says("It’s not known whether that worked."))
            var planned = able
            planned.continuesAt = resetsAt
            box.updates.yield(.init(sequence: 1, change: .init(settings: planned)))
            #expect(await box.says("Claude continues"))
            #expect(!accessibilityContainsText("It’s not known whether that worked.", in: box.host))
            #expect(accessibilityFrame("conversation.box.notice.action", in: box.host) != nil)
        }
    }

    @Test func aTurnThatTheListHidesIsNotCalledStopped() async throws {
        let stopped = ConversationRequest(id: "q", state: .stopped, origin: .user, rows: [])
        try await hosted(.init(requests: [stopped], isTurnRunning: true)) { box in
            #expect(await box.settles { accessibilityFrame("conversation.box.stop", in: box.host) != nil })
            #expect(!accessibilityContainsText("Claude is stopped", in: box.host))
            box.updates.yield(.init(sequence: 1, change: .init(isTurnRunning: false)))
            #expect(await box.says("Claude is stopped"))
        }
    }

    @Test func theLineChangesWhenTheLimitResets() async throws {
        let resetsAt = Date(timeIntervalSinceNow: 3)
        try await hosted(.init(requests: [.init(id: "q", state: .failed(""), failureCause: .usageLimit(resetsAt: resetsAt), origin: .user, rows: [])])) { box in
            #expect(await box.says("The usage limit has reset"))
            #expect(Date() >= resetsAt)
        }
    }

    @Test func stopThenForceStop() async throws {
        try await hosted(view(.working), draft: "Wait") { box in
            #expect(await box.settles { accessibilityFrame("conversation.box.stop", in: box.host) != nil })
            #expect(accessibilityFrame("conversation.box.send", in: box.host) != nil)
            box.sent.stop(box.model, at: Date(timeIntervalSinceNow: -4.5))
            #expect(await box.says("Stopping Claude"))
            #expect(await box.says("Claude hasn’t stopped yet"))
            #expect(accessibilityFrame("conversation.box.stop", in: box.host) == nil)
            #expect(box.model.draft.text == "Wait")
        }
    }

    @Test("""
    @spec CHAT-7.8: The application shall keep an agent's unsent text, attachments and unanswered actions while another agent shows, when the mode changes and when the connection is lost.
    """)
    func theOwnerKeepsTheDraft() async throws {
        let first = await view()
        try await hosted(first, draft: "Keep me") { box in
            #expect(await box.settles { box.editor?.string == "Keep me" })
            let root = box.host.rootView
            box.model.draft.images = [Data([1])]
            box.host.rootView = AnyView(EmptyView())
            #expect(await box.settles { box.editor == nil })
            box.host.rootView = root
            #expect(await box.settles { box.editor?.string == "Keep me" })
            box.sent.choose(.mode, "plan", in: box.model)
            #expect(box.model.draft == .init(text: "Keep me", images: [Data([1])]))
        }
    }

    @Test func aPickThatWasNeverReportedEndsWhenTheBoxComesBack() async throws {
        try await hosted(view { $0.settings.mode = "ask" }) { box in
            let root = box.host.rootView
            box.host.rootView = AnyView(EmptyView())
            #expect(await box.settles { box.editor == nil })
            box.sent.choose(.mode, "plan", in: box.model)
            try await Task.sleep(for: .milliseconds(50))
            box.host.rootView = root
            #expect(await box.settles { box.editor != nil })
            #expect(await box.settles { box.sent.choices.isEmpty })
        }
    }

    @Test func aMessageThatTheListHasShownStaysSettled() async throws {
        try await hosted(view(), draft: "Ship it", outcome: .uncertain) { box in
            box.sent.send(in: box.model)
            #expect(await box.says("This may not have arrived"))
            let id = try #require(box.sent.unsettled.first?.id)
            let record = ConversationRecord(id: "r", actor: .user, body: .message(.init(text: "Ship it", submissionID: id, delivery: .sent)))
            box.updates.yield(.init(sequence: 1, change: .init(requests: [.init(id: "new", state: .working, origin: .user, rows: [.upsert(.init(id: "r", content: .message(record)), after: nil)])])))
            #expect(await box.settles { box.sent.unsettled.isEmpty })
        }
    }

    @Test func aWideScrollerTakesNoRoomUntilTheTextScrolls() async throws {
        try await hosted(view()) { box in
            let scroll = try #require(box.editor?.enclosingScrollView)
            scroll.scrollerStyle = .legacy
            scroll.tile()
            #expect(scroll.contentView.frame.width == scroll.bounds.width)
        }
    }

    /// The colors from the top of the window to its bottom at `x`, each with its height in points.
    private func stripes(in host: NSView, x: CGFloat) throws -> [CGFloat] {
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsHigh) / host.bounds.height
        var stripes: [(color: NSColor, height: CGFloat)] = []
        for y in 0 ..< bitmap.pixelsHigh {
            let color = try #require(bitmap.colorAt(x: Int(x * scale), y: y))
            if stripes.last?.color == color { stripes[stripes.count - 1].height += 1 / scale } else { stripes.append((color, 1 / scale)) }
        }
        return stripes.map(\.height)
    }

    @Test(arguments: [false, true]) func anAttachmentKeepsClearOfTheEdgeOfTheBox(isPhone: Bool) async throws {
        try await hosted(view(), isPhone: isPhone) { box in
            box.model.draft.files = [.init(name: "report.pdf", data: Data(count: 9))]
            let besideTheIcon: CGFloat = isPhone ? 37 : 53
            #expect(await box.settles {
                let stripes = (try? stripes(in: box.host, x: besideTheIcon)) ?? []
                return stripes.dropFirst().first { $0 > 2 }.map { $0 < 16 } == true
            })
        }
    }

    @Test func sendingRemovesTheErrorOfAnAttachment() async throws {
        try await hosted(view(), draft: "Hi") { box in
            let paste = try #require(box.editor?.pasteImages)
            paste([NSItemProvider()])
            #expect(await box.says("could not be prepared"))
            box.sent.send(in: box.model)
            #expect(await box.settles { !accessibilityContainsText("could not be prepared", in: box.host) })
        }
    }

    @Test func aFileWithoutAnExtensionIsAttached() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), url = folder.appending(path: "Makefile")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("all:".utf8).write(to: url)
        try await hosted(view()) { box in
            let paste = try #require(box.editor?.pasteImages)
            paste([MessageBoxAttachment.provider(url)])
            #expect(await box.settles { box.sent.preparation.isLoading == false && !box.model.draft.files.isEmpty })
            #expect(box.model.draft.files == [.init(name: "Makefile", data: Data("all:".utf8))])
        }
    }

    @Test func aFileWithoutAnExtensionIsRefusedByAnOlderHost() async throws {
        let model = ConversationModel(client: SampleConversation.ordinary.client()), sent = SentState()
        let draft = Bindable(model).draft, preparation = Bindable(sent).preparation
        let editor = AgentChatPasteTextView(text: draft.text, focus: .constant(false), foreground: .primary) { _, _ in false }
        let host = NSHostingView(rootView: AnyView(WorktreePromptImages(images: draft.images, documents: draft.files, preparation: preparation, acceptsDocuments: false) { editor }
            .environment(\.accessibilityEnabled, true)))
        let window = UnanimatedTestWindow(contentRect: .init(x: -10_000, y: -10_000, width: 400, height: 300), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.close() }
        let box = Box(model: model, host: host, updates: AsyncStream<ConversationUpdate>.makeStream().continuation)
        #expect(await box.settles { box.editor?.pasteImages != nil })
        let provider = NSItemProvider(item: Data("all:".utf8) as NSData, typeIdentifier: "public.data")
        box.editor?.pasteImages?([provider])
        #expect(await box.says("Update the host to paste documents in Chat."))
        #expect(model.draft.isEmpty)
    }

    @Test func aHugeFileIsNotReadWhole() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).mov")
        try Data(count: AgentChatDocument.maximumBytes * 2).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let provider = MessageBoxAttachment.provider(url), type = try #require(provider.registeredTypeIdentifiers.first)
        let count: Int? = await withCheckedContinuation { done in
            _ = provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in done.resume(returning: data?.count) }
        }
        #expect(count == AgentChatDocument.maximumBytes + 1)
    }

    @Test func theBoxGrowsAndThenScrolls() async throws {
        try await hosted(view()) { box in
            @MainActor func height() -> CGFloat { box.editor?.enclosingScrollView?.frame.height ?? 0 }
            #expect(await box.settles { abs(height() - 20) <= 1 })
            box.model.draft.text = "1\n2\n3"
            #expect(await box.settles { abs(height() - 60) <= 2 })
            box.model.draft.text = (1 ... 80).map(String.init).joined(separator: "\n")
            #expect(await box.settles { height() == MessageBoxStyle(theme: .fallback).maximumTextHeight })
        }
    }

    @Test func aChosenFileIsAttachedWhole() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).txt")
        try Data("words".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let provider = MessageBoxAttachment.provider(url), type = try #require(provider.composerDocumentType)
        let document = await WorktreePromptImages<EmptyView>.document(from: provider, type: type)
        #expect(document == .init(name: url.lastPathComponent, data: Data("words".utf8)))
    }
}
#endif
