#if os(macOS)
import AppKit
import GrafttyProtocol
import GrafttyTestSupport
import os
import SwiftUI
import Testing
@testable import GrafttyCommandUI

/// Stays at its start until the test lets it end, so a slow computer cannot miss it.
private struct HeldMovement: CustomAnimation {
    final class Hold: Sendable {
        private let isOver = OSAllocatedUnfairLock(initialState: false)
        func release() { isOver.withLock { $0 = true } }
        var isReleased: Bool { isOver.withLock { $0 } }
    }

    let hold: Hold

    static func == (one: Self, other: Self) -> Bool { one.hold === other.hold }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(hold)) }

    func animate<V: VectorArithmetic>(value: V, time: TimeInterval, context: inout AnimationContext<V>) -> V? { hold.isReleased ? nil : .zero }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(2)))
struct SidePanelTests {
    /// WebKit does not draw in a window that it takes for covered.
    private final class UncoveredWindow: UnanimatedTestWindow {
        override var occlusionState: NSWindow.OcclusionState { .visible }
        override var canBecomeKey: Bool { true }
    }

    /// The screen with the real panel and question, and a stand-in for the list.
    @MainActor private final class Chat {
        let model: ConversationModel
        let window: NSWindow
        private let host: NSHostingView<AnyView>
        private(set) var list = CGRect.zero
        private(set) var panel = CGRect.zero

        init(_ client: ConversationClient, size: CGSize, windowWidth: CGFloat? = nil, safeBottom: CGFloat = 0, loader: ConversationPanelHost,
             movement: HeldMovement.Hold? = nil, reducesMotion: Bool? = nil) async {
            _ = NSApplication.shared
            announceAssistiveApp(true)
            model = ConversationModel(client: client)
            await model.open()
            window = UncoveredWindow(contentRect: NSRect(origin: .init(x: -10_000, y: -10_000), size: size), styleMask: .borderless,
                                          backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            host = NSHostingView(rootView: AnyView(EmptyView()))
            let theme = GhosttyThemeColors.fallback
            let screen = ConversationScreen(model: model, slots: .init(
                list: { [weak self] _ in AnyView(Color.clear.background(Self.place { self?.list = $0 })) },
                question: { AnyView(AskView(model: $0, theme: theme)) },
                box: { _ in AnyView(Color.clear.frame(height: 40)) },
                panel: { [weak self] in AnyView(SidePanel(model: $0, theme: theme, agentName: "Claude").background(Self.place { self?.panel = $0 })) }), theme: theme)
            host.rootView = AnyView(screen
                .environment(WorktreeDecisionStore())
                .environment(\.conversationWindowWidth, windowWidth)
                .environment(\.conversationPanelHost, loader)
                .environment(\.accessibilityEnabled, true)
                .environment(\._accessibilityReduceMotion, reducesMotion ?? (movement == nil))
                .environment(\.conversationPanelMovement, movement.map { Animation(HeldMovement(hold: $0)) } ?? EnvironmentValues().conversationPanelMovement)
                .safeAreaPadding(.bottom, safeBottom)
                .frame(width: size.width, height: size.height))
            host.sizingOptions = []
            window.contentView = host
            window.orderFront(nil)
            await settle()
        }

        private static func place(_ changed: @escaping @MainActor (CGRect) -> Void) -> some View {
            GeometryReader { geometry in
                Color.clear.onChange(of: geometry.frame(in: .global), initial: true) { changed($1) }
            }
        }

        func close() {
            announceAssistiveApp(false)
            window.contentView = nil
            window.close()
        }

        func wait(_ condition: () -> Bool) async -> Bool {
            for _ in 0..<250 {
                host.layoutSubtreeIfNeeded()
                if condition() { return true }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return false
        }

        func settle() async {
            for _ in 0..<5 {
                host.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(20))
            }
        }

        func open(_ item: ConversationPanelItem?) async {
            model.panel = item
            await settle()
        }

        var closeButtonEdge: CGFloat? { accessibilityFrame("conversation.panel.close", in: host)?.maxX }

        /// Whether the drawing shows its dark ink in its top left corner.
        func drawsInk() async throws -> Bool {
            func drawing(_ view: NSView) -> PanelDrawing? { view as? PanelDrawing ?? view.subviews.lazy.compactMap(drawing).first }
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                if let image = try await drawing(host)?.takeSnapshot(configuration: nil), let data = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: data),
                   let color = bitmap.colorAt(x: bitmap.pixelsWide / 20, y: bitmap.pixelsHigh / 20)?.usingColorSpace(.sRGB), color.brightnessComponent < 0.3 { return true }
                try await Task.sleep(for: .milliseconds(50))
            }
            return false
        }

        func pressEscape() async throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                      context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
            window.sendEvent(event)
            await settle()
        }

        /// Counts from the top left corner.
        func color(x: CGFloat, y: CGFloat) throws -> NSColor {
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
            return try #require(bitmap.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB))
        }

        func says(_ text: String) -> Bool { accessibilityContainsText(text, in: host) }
        func explains(_ text: String) -> Bool { accessibilityContainsHelp(text, in: host) }
        func shows(_ id: String) -> Bool { accessibilityFrame(id, in: host) != nil }
        func press(_ id: String) async {
            #expect(accessibilityPress(id, in: host), "No \(id)")
            await settle()
        }
    }

    private nonisolated static let wide = CGSize(width: 1208, height: 800), narrow = CGSize(width: 393, height: 800)

    private func withChat(_ sample: SampleConversation = .ordinary, client: ConversationClient? = nil, size: CGSize = wide, windowWidth: CGFloat? = nil,
                          safeBottom: CGFloat = 0, loader: ConversationPanelHost = .init(),
                          movement: HeldMovement.Hold? = nil, reducesMotion: Bool? = nil, _ body: (Chat) async throws -> Void) async throws {
        let chat = await Chat(client ?? sample.client(), size: size, windowWidth: windowWidth, safeBottom: safeBottom, loader: loader, movement: movement, reducesMotion: reducesMotion)
        defer { chat.close() }
        try await body(chat)
    }

    private static let svg = "<svg viewBox='0 0 80 45'><rect width='9' height='9'/></svg>"
    private static let illustrated = ConversationAsk(
        kind: .question, questions: [.init(id: "q", text: "Move the index?", options: [.init(label: "Move"), .init(label: "Keep")])],
        effects: ["Move": .init(limits: ["Results can be 30 seconds old"])],
        picture: .init(start: .init(title: "The site asks the database", status: "Works today", svg: svg),
                       states: ["Move": .init(title: "The site asks an index", status: "Proposed, not built", isPlanned: true, svg: svg, about: "Two boxes"),
                                "Keep": .init(title: "Nothing changes", svg: "<svg><script/></svg>", about: "One box")]))

    private func client(_ ask: ConversationAsk) -> ConversationClient {
        var deriver = ConversationDeriver()
        _ = deriver.apply(SampleConversation.approval.events.dropLast() + [.record(.init(id: "ask", turnID: "turn-1", actor: .agent, body: .ask(ask)))])
        let page = ConversationPage(view: deriver.view, cursor: .init(
            binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"), sequence: 0, token: "t"))
        return .init(open: { _ in .attached(page, AsyncStream { _ in }) }, perform: { _ in .accepted })
    }

    private func resultsRowID(_ model: ConversationModel) throws -> String {
        try #require(model.view.requests.flatMap(\.rows).first { if case .results = $0.content { true } else { false } }).id
    }

    @Test func theAppSaysHowWideTheWindowIs() async throws {
        try await withChat(windowWidth: 1440) { chat in
            #expect(chat.list.width == 1208)
            await chat.open(.results)
            #expect(abs(chat.list.width - 436.3) < 0.5 && abs(chat.panel.width - 771.7) < 0.5)
        }
        try await withChat(size: .init(width: 900, height: 700), windowWidth: 1800) { chat in
            await chat.open(.results)
            #expect(chat.list.width == 420 && chat.panel.width == 480)
        }
    }

    @Test("""
    @spec CHAT-8.2: When something opens in the side panel, the application shall slide the panel in over 200 ms from 48 points away, \
    while the conversation keeps its left edge and becomes narrower at once.
    """)
    func thePanelSlidesInBesideTheConversation() async throws {
        #expect(EnvironmentValues().conversationPanelMovement == .easeOut(duration: 0.2))
        let movement = HeldMovement.Hold()
        var end: CGFloat?
        try await withFullMotion {
            try await withChat(movement: movement) { chat in
                #expect(chat.list.minX == 0)
                await chat.open(.results)
                #expect(await chat.wait { chat.closeButtonEdge != nil })
                let start = try #require(chat.closeButtonEdge)
                #expect(chat.list.minX == 0 && chat.list.width == 380)
                movement.release()
                #expect(await chat.wait { chat.closeButtonEdge.map { abs(start - $0 - 48) < 0.5 } == true }, "\(start) to \(chat.closeButtonEdge ?? 0)")
                #expect(chat.list.minX == 0 && chat.list.width == 380)
                end = chat.closeButtonEdge
            }
        }
        try await withChat(movement: .init(), reducesMotion: true) { chat in
            await chat.open(.results)
            #expect(await chat.wait { chat.closeButtonEdge != nil })
            #expect(chat.closeButtonEdge == end)
        }
    }

    @Test("""
    @spec CHAT-8.3: While a question has a picture, the application shall show in the side panel the picture of the picked choice, with its \
    limits in words beneath, and the picture of today while nothing is picked.
    """)
    func thePickedChoiceShowsItsPicture() async throws {
        try await withChat(client: client(Self.illustrated)) { chat in
            #expect(chat.model.panel == .ask("ask"))
            #expect(chat.says("The site asks the database") && chat.says("Works today"))
            let isDrawn = try await chat.drawsInk()
            #expect(isDrawn)
            await chat.press("conversation.ask.choice.0.0")
            #expect(chat.says("The site asks an index") && chat.says("Proposed, not built") && chat.says("Two boxes"))
            #expect(chat.shows("conversation.panel.limits"))
            await chat.press("conversation.ask.choice.0.1")
            #expect(chat.says("Nothing changes") && chat.says("This picture can’t be shown safely.") && chat.says("One box"))
            await chat.press("conversation.panel.close")
            #expect(chat.model.panel == nil)
            await chat.press("conversation.ask.panel")
            #expect(chat.model.panel == .ask("ask"))
        }
    }

    @Test("""
    @spec CHAT-8.13: While there is no room for the side panel, the application shall show a question's picture above its choices when the \
    user raises the question's sheet.
    """)
    func withoutRoomTheQuestionsSheetHoldsItsPicture() async throws {
        try await withChat(client: client(Self.illustrated), size: Self.narrow) { chat in
            #expect(chat.model.panel == nil && !chat.says("The site asks the database"))
            await chat.press("conversation.ask.lift")
            #expect(chat.says("The site asks the database") && chat.says("Works today"))
            let isDrawn = try await chat.drawsInk()
            #expect(isDrawn)
            await chat.press("conversation.ask.choice.0.0")
            #expect(chat.says("The site asks an index") && chat.says("Proposed, not built") && chat.shows("conversation.panel.limits"))
        }
    }

    @Test func anAnsweredQuestionShowsThePictureOfItsAnswer() async throws {
        var ask = Self.illustrated
        ask.state = .answered(summary: "Move")
        try await withChat(client: client(ask)) { chat in
            await chat.open(.ask("ask"))
            #expect(chat.says("From an earlier question") && chat.says("The site asks an index"))
            chat.model.choice = .init(askID: "ask", answers: ["q": ["Keep"]])
            await chat.settle()
            #expect(chat.says("The site asks an index"), "Another device answered")
        }
    }

    @Test(arguments: [nil, .results] as [ConversationPanelItem?])
    func aSheetReachesTheBottomOfTheScreen(panel: ConversationPanelItem?) async throws {
        try await withChat(panel == nil ? .question : .ordinary, size: Self.narrow, safeBottom: 34) { chat in
            await chat.open(panel)
            let conversation = try chat.color(x: 4, y: 4), sheet = try chat.color(x: 4, y: Self.narrow.height - 40)
            #expect(sheet != conversation)
            #expect(try chat.color(x: 4, y: Self.narrow.height - 4) == sheet)
        }
    }

    @Test func aProposedChangeSpellsOutCharactersThatHide() async throws {
        let lines = (0..<60).map { "+line \($0)" } + ["+let isAdmin = \u{202E}false"]
        let change = ConversationAsk(kind: .approval, diff: "--- a/B.swift\n+++ b/B.swift\n@@\n" + lines.joined(separator: "\n"))
        try await withChat(client: client(change), size: .init(width: 1208, height: 2400)) { chat in
            #expect(!chat.says("isAdmin"), "The card shows only the beginning")
            await chat.open(.diff("ask"))
            #expect(await chat.wait { chat.says("isAdmin") })
            #expect(chat.says("let isAdmin = <U+202E>false"))
        }
    }

    @Test func thePictureIsOfThePickedChoiceThatHasOne() async throws {
        var ask = Self.illustrated
        ask.questions.insert(.init(id: "when", text: "When?", options: [.init(label: "Today"), .init(label: "Later")]), at: 0)
        try await withChat(client: client(ask)) { chat in
            chat.model.choice = .init(askID: "ask", answers: ["when": ["Today"], "q": ["Move"]])
            await chat.open(.ask("ask"))
            #expect(chat.says("The site asks an index") && chat.shows("conversation.panel.limits"))
        }
        ask.state = .answered(summary: "Today, Move")
        try await withChat(client: client(ask)) { chat in
            await chat.open(.ask("ask"))
            #expect(chat.says("The site asks an index"))
        }
    }

    private func withFile(_ name: String, _ text: String, _ body: (URL) async throws -> Void) async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + name)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(text.utf8).write(to: file)
        try await body(file)
    }

    @Test("@spec CHAT-8.14: When the user opens a link in a Markdown file that the side panel shows, the application shall look for the linked file from that file's folder.")
    func aLinkInAFileLeadsFromItsFolder() async throws {
        try await withFile(".md", "[Setup](../setup.md)") { file in
            try await withChat(loader: .init(load: { _ in file })) { chat in
                for item in [ConversationPanelItem.file("docs/guide/README.md"), .preview("docs/guide/README.md")] {
                    await chat.open(item)
                    #expect(await chat.wait { chat.explains("“Setup” leads to docs/setup.md") })
                }
            }
        }
    }

    @Test("@spec CHAT-8.15: When the user opens what the side panel already shows, the application shall load it again.")
    func openingAFileAgainShowsWhatIsInItNow() async throws {
        try await withFile(".txt", "First draft") { file in
            try await withChat(loader: .init(load: { _ in file })) { chat in
                await chat.open(.file("notes.txt"))
                #expect(await chat.wait { chat.says("First draft") })
                try Data("Second draft".utf8).write(to: file)
                await chat.open(.file("notes.txt"))
                #expect(await chat.wait { chat.says("Second draft") })
            }
        }
    }

    @Test func aPictureFromTheHostThatIsTooLargeIsNotAFailedLoad() async throws {
        let sample = SampleConversation.ordinary.client()
        let client = ConversationClient(open: sample.open, perform: sample.perform, detail: { _, _ in Data(count: 5_000_000) })
        try await withChat(client: client) { chat in
            await chat.open(.image("screenshots/wall.png"))
            #expect(await chat.wait { chat.says("too large to show here") })
            #expect(!chat.shows("conversation.panel.retry"))
        }
    }

    @Test func aLongFileDrawsOnlyWhatIsNear() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let guide = folder.appending(path: "guide.md"), bundle = folder.appending(path: "app.js")
        try Data((0..<2000).map { "Paragraph \($0) of the guide." }.joined(separator: "\n\n").utf8).write(to: guide)
        try Data(String(repeating: "x", count: 300_000).utf8).write(to: bundle)
        try await withChat(loader: .init(load: { $0 == .file("guide.md") ? guide : bundle })) { chat in
            await chat.open(.file("guide.md"))
            #expect(await chat.wait { chat.says("Paragraph 0 of") })
            #expect(!chat.says("Paragraph 1999 of"))
            await chat.open(.file("app.js"))
            #expect(await chat.wait { chat.says("Show all \(300_000.formatted()) characters") })
        }
    }

    @Test("""
    @spec CHAT-8.6: When the user opens a plan, a diff, a file, an image, a preview or the results, the application shall show it in the side panel \
    under its own title.
    """)
    func eachThingOpens() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let code = folder.appending(path: "Importer.swift"), guide = folder.appending(path: "guide.md")
        try Data("let count = 41\n".utf8).write(to: code)
        try Data("# Guide\n\nWait for the signal.".utf8).write(to: guide)
        let loader = ConversationPanelHost(load: { item in
            switch item {
            case .file("/w/Importer.swift"): code
            case .preview("docs/guide.md"): guide
            default: nil
            }
        })
        let sample = SampleConversation.ordinary.client()
        let client = ConversationClient(open: sample.open, perform: sample.perform, detail: { id, offset in
            if id.hasSuffix(".png") { return await sample.detail(id, offset) }
            return offset == 0 ? Data("--- a/A.swift\n+++ b/A.swift\n@@ -1 +1 @@\n-old words\n+new words\n".utf8) : Data()
        })
        try await withChat(client: client, loader: loader) { chat in
            await chat.open(.diff(try resultsRowID(chat.model)))
            #expect(await chat.wait { chat.says("1 file changed") && chat.says("+1 −1") && chat.says("A.swift") && chat.says("Added: new words") })
            #expect(chat.says("PR #12"))
            await chat.open(.file("/w/Importer.swift"))
            #expect(await chat.wait { chat.says("Importer.swift") && chat.says("let count = 41") })
            await chat.open(.preview("docs/guide.md"))
            #expect(await chat.wait { chat.says("guide.md") && chat.says("Wait for the signal.") })
            await chat.open(.image("screenshots/home.png"))
            #expect(await chat.wait { chat.says("home.png") && chat.shows("conversation.panel.image") })
            await chat.open(.results)
            #expect(chat.says("Results") && chat.says("Newest first") && chat.says("Wait for the importer's signal"))
        }
        try await withChat(.plan) { chat in
            #expect(chat.says("Read each file once") && chat.says("Proposed, nothing built yet") && chat.says("Measure with 1,000 files."))
        }
        let change = ConversationAsk(kind: .approval, diff: "--- a/B.swift\n+++ b/B.swift\n@@\n+one line")
        try await withChat(client: self.client(change)) { chat in
            await chat.open(.diff("ask"))
            #expect(await chat.wait { chat.says("Proposed change") && chat.says("B.swift") && chat.says("Added: one line") })
        }
    }

    @Test("""
    @spec CHAT-8.7: If something cannot be loaded into the side panel, then the application shall say so and offer to try again, \
    and shall offer that only where trying again can help.
    """)
    func aFailedLoadCanBeTriedAgain() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".txt")
        try Data("here now".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        var calls = 0
        try await withChat(loader: .init(load: { _ in calls += 1; return calls == 1 ? nil : file })) { chat in
            await chat.open(.file("/w/a.txt"))
            #expect(await chat.wait { chat.says("This file couldn’t be loaded.") })
            await chat.press("conversation.panel.retry")
            #expect(await chat.wait { chat.says("here now") })
            #expect(calls == 2)
        }
        try await withChat { chat in
            await chat.open(.file("/w/a.txt"))
            #expect(await chat.wait { chat.says("This file can’t be shown here.") })
            #expect(!chat.shows("conversation.panel.retry"))
            await chat.open(.diff("gone"))
            #expect(await chat.wait { chat.says("This diff couldn’t be loaded.") && chat.shows("conversation.panel.retry") })
        }
    }

    @Test("""
    @spec CHAT-8.9: While there is no room for the side panel, the application shall open its content in a sheet over the conversation, \
    as high as the content needs, with Done to close it and a way back to the results it was opened from.
    """)
    func withoutRoomThePanelIsASheet() async throws {
        try await withChat(size: Self.narrow) { chat in
            await chat.open(.results)
            #expect(chat.list.width == Self.narrow.width && chat.panel.width == Self.narrow.width)
            #expect(chat.panel.height < 500 && abs(chat.panel.maxY - Self.narrow.height) < 1)
            #expect(!chat.shows("conversation.panel.back"))
            await chat.open(.file("/w/a.txt"))
            await chat.press("conversation.panel.back")
            #expect(chat.model.panel == .results)
            await chat.press("conversation.panel.close")
            #expect(chat.model.panel == nil)
            await chat.open(.file("/w/a.txt"))
            #expect(!chat.shows("conversation.panel.back"))
        }
    }

    @Test("""
    @spec CHAT-8.12: When the user opens something in the side panel, the application shall move the keyboard there, and Escape shall close the panel.
    """)
    func escapeClosesThePanel() async throws {
        try await withChat { chat in
            chat.window.makeKey()
            await chat.open(.results)
            try await chat.pressEscape()
            #expect(chat.model.panel == nil)
        }
    }

    @Test("""
    @spec CHAT-8.10: When the user opens the results, the application shall list every result that is loaded, newest first, with its time and \
    only the latest state of each pull request, link and preview.
    """)
    func resultsAreNewestFirst() {
        func request(_ id: String, at seconds: Double, _ results: [ConversationResult]) -> ConversationRequest {
            .init(id: id, state: .done, origin: .user, rows: [
                .init(id: id + "-m", content: .message(.init(id: id + "-m", actor: .agent, at: Date(timeIntervalSinceReferenceDate: seconds), body: .message(.init(text: "Done"))))),
                .init(id: id + "-r", content: .results(results)),
            ])
        }
        let entries = PanelResults.entries(in: .init(requests: [
            request("one", at: 1, [.init(kind: .files, title: "1 file", target: "a"), .init(kind: .pullRequest, title: "Fix", target: "u/1", state: "open")]),
            request("two", at: 2, [.init(kind: .files, title: "2 files", target: "a"), .init(kind: .pullRequest, title: "Fix", target: "u/1", state: "merged")]),
        ]))
        #expect(entries.map(\.result.title) == ["Fix", "2 files", "1 file"])
        #expect(entries[0].result.state == "merged")
        #expect(entries.map(\.rowID) == ["two-r", "two-r", "one-r"])
        #expect(entries.map { $0.at?.timeIntervalSinceReferenceDate } == [2, 2, 1])
    }
}
#endif
