#if os(macOS)
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

@MainActor
struct AgentChatRenderingTests {
    @Test func whyDeckRendersAtDepthAndReturnsToThePassage() async throws {
        let reply = AgentChatItem(id: "r", turnID: "turn", kind: .agent,
                                  text: "The phone uses a separate terminal layer.", isComplete: true)
        let context = try #require(FiveWhysContext(reply: reply, passage: nil, items: [reply]))
        let answers = [
            "Building the terminal and the rest of the session at once exhausted the main thread stack.",
            "SwiftUI nested each layer’s setup on the same call stack before returning to the run loop.",
            "The previous view built the workspace, session controls and terminal inside a single body pass."
        ]
        let prompts = [
            "Why did building both views exhaust the stack?",
            "Why did the setup run on a single call stack?",
            "Which part of the view can wait until the next run loop?"
        ]
        let history = FiveWhysHistory { question in
            let index = question.depth - 1
            return .answer(answers[index], nextQuestion: prompts[index])
        }
        let trail = history.open(context, binding: Self.snapshot.binding)
        for _ in answers { await trail.advance() }
        #expect(trail.draftQuestion == prompts.last)
        let deck = FiveWhysView(trail: trail, needsApproval: false, close: {})
            .environment(\.colorScheme, .dark).frame(width: 540, height: 520)
        let host = NSHostingView(rootView: deck)
        let window = NSWindow(contentRect: .init(x: -10000, y: -10000, width: 540, height: 520),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        let rendered = try bitmap(of: host)
        #expect(rendered.pixelsWide >= 540)
        let png = try #require(rendered.representation(using: .png, properties: [:]))
        try png.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("graftty-why-deck.png"))
        trail.select(0)
        host.layoutSubtreeIfNeeded()
        #expect(trail.depth == 0)
        #expect(trail.answers == answers)
    }

    @Test func nativeEditorPastesImageBytesAndFallsBackForText() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let view = AgentChatPasteTextView.Editor()
        var received: [NSItemProvider] = []
        view.pasteImages = { received = $0 }
        pasteboard.setData(Data([1, 2, 3]), forType: .png)
        #expect(view.readSelection(from: pasteboard))
        #expect(received.count == 1)
        #expect(view.string.isEmpty)
        pasteboard.clearContents()
        pasteboard.setString("plain text", forType: .string)
        #expect(view.readSelection(from: pasteboard))
        #expect(view.string == "plain text")
    }

    @Test func editorPastesFinderFilesAndPDFDataWithoutEatingOrdinaryText() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let view = AgentChatPasteTextView.Editor()
        var received: [NSItemProvider] = []
        view.pasteImages = { received = $0 }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Report \(UUID()).txt")
        let data = Data("Notes".utf8)
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        pasteboard.writeObjects([url as NSURL])
        #expect(view.readSelection(from: pasteboard))
        let provider = try #require(received.first)
        let type = try #require(provider.composerDocumentType)
        let file = await WorktreePromptImages<EmptyView>.document(from: provider, type: type)
        #expect(file == .init(name: url.lastPathComponent, data: data))
        pasteboard.clearContents()
        let pdf = Data("%PDF-1.5".utf8)
        pasteboard.setData(pdf, forType: .pdf)
        #expect(view.readSelection(from: pasteboard))
        let other = try #require(received.first)
        #expect(other.composerDocumentType == .pdf)
        let loaded = await WorktreePromptImages<EmptyView>.document(from: other, type: .pdf)
        #expect(loaded?.data == pdf)
        #expect(view.string.isEmpty)
        #expect(NSItemProvider(object: "Hello" as NSString).composerDocumentType == nil)
    }

    @Test("@spec AGENT-6.200: When a viewer opens agent Chat, the application shall render the conversation with the viewer's Ghostty background and foreground and use its readable ANSI blue for links.")
    func conversationFitsWideAndNarrowPanes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("graftty-agent-chat-renders")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let themes = [
            GhosttyThemeColors(backgroundRGB: .init(r: 0.95, g: 0.91, b: 0.80),
                foregroundRGB: .init(r: 0.13, g: 0.28, b: 0.19), paletteBlueRGB: .init(r: 0.48, g: 0.12, b: 0.58)),
            GhosttyThemeColors(backgroundRGB: .init(r: 0.09, g: 0.13, b: 0.21),
                foregroundRGB: .init(r: 0.96, g: 0.84, b: 0.68), paletteBlueRGB: .init(r: 0.25, g: 0.88, b: 0.78))
        ]
        for width in [390.0, 1000.0] {
            for theme in themes {
                let model = AgentChatModel()
                let (updates, continuation) = AsyncStream<AgentChatUpdate>.makeStream()
                var fixture = Self.snapshot
                fixture.supportsImages = true
                let snapshot = fixture
                let connection = AgentChatConnection(open: { .attached(snapshot, updates) },
                    submit: { _ in .accepted }, answer: { _, _, _ in true })
                let view = AgentChatView(model: model, tabID: "preview", agentName: "Codex",
                    connection: connection, theme: theme, showTerminal: { _ in })
                    .environment(\.accessibilityEnabled, true)
                    .frame(width: width, height: 850)
                let host = NSHostingView(rootView: view)
                let window = NSWindow(contentRect: .init(x: -10000, y: -10000, width: width, height: 850),
                    styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.orderFront(nil)
                defer { continuation.finish(); window.close() }
                for _ in 0..<30 where model.snapshot == nil { try await Task.sleep(for: .milliseconds(20)) }
                try #require(model.snapshot != nil)
                try await Task.sleep(for: .milliseconds(200))
                host.layoutSubtreeIfNeeded()
                func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
                let views = descendants(host)
                let scrollViews = views.compactMap { $0 as? NSScrollView }
                // Exercise both supported scroller styles without changing the user's preferences.
                for scroll in scrollViews { scroll.scrollerStyle = theme.isDark ? .legacy : .overlay }
                host.layoutSubtreeIfNeeded()
                let editor = try #require(views.compactMap { $0 as? AgentChatPasteTextView.Editor }.first?.enclosingScrollView)
                let editorFrame = editor.convert(editor.bounds, to: host)
                let column = min(width - 40, 760)
                // The single-row composer places the `/` and Send controls inline beside the editor.
                #expect(editorFrame.width >= column - 110 && editorFrame.width <= column)
                #expect(abs(editorFrame.midX - host.bounds.midX) < 8)
                // A legacy scrollbar takes space inside the scroll view on some Macs.
                let transcript = try #require(scrollViews.max { $0.bounds.height < $1.bounds.height })
                let viewport = transcript.contentView.convert(transcript.contentView.bounds, to: host)
                let colors = try referenceColors(for: theme, in: host)
                let bitmap = try bitmap(of: host)
                let margin = try #require(bitmap.colorAt(x: 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
                #expect(Self.matches(margin, colors.background))

                // The middle of this conversation contains the reply and its only link.
                // Exclude the composer so its insertion point cannot satisfy the accent check.
                var linkPixels = 0, textPixels = 0
                var firstTextX = bitmap.pixelsWide, lastTextX = 0
                let scale = CGFloat(bitmap.pixelsWide) / width
                let step = max(1, Int(scale))
                for y in stride(from: bitmap.pixelsHigh / 4, to: bitmap.pixelsHigh * 3 / 4, by: step) {
                    for x in stride(from: Int(viewport.minX * scale), to: Int(viewport.maxX * scale), by: step) {
                        guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                        // SwiftUI adjusts the link tint slightly in light appearance.
                        if Self.matches(pixel, colors.link, tolerance: 0.10) { linkPixels += 1 }
                        if Self.matches(pixel, colors.foreground) {
                            textPixels += 1
                            firstTextX = min(firstTextX, x)
                            lastTextX = max(lastTextX, x)
                        }
                    }
                }
                #expect(linkPixels >= 4, "The reply's link should use this theme's ANSI blue")
                #expect(textPixels >= 8, "Reply text should use this theme's foreground")
                let transcriptWidth = min(viewport.width - 40, 760)
                let leading = viewport.midX - transcriptWidth / 2
                #expect(CGFloat(firstTextX) / scale >= leading - 4)
                #expect(CGFloat(firstTextX) / scale <= leading + 28)
                #expect(CGFloat(lastTextX) / scale < leading + transcriptWidth + 1)
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: directory.appendingPathComponent("\(Int(width))-\(theme.isDark ? "dark" : "light").png"))
            }
        }
    }

    private func waitForLayout(in host: NSView, _ stage: String, _ ready: () -> Bool) async throws {
        // Allow SwiftUI to lay out selectable text and update accessibility after a model change.
        for _ in 0..<120 {
            try await Task.sleep(for: .milliseconds(30))
            host.layoutSubtreeIfNeeded()
            if ready() { return }
        }
        try #require(ready(), "Timed out waiting for \(stage)")
    }

    private struct QuestionList: View {
        let model: AgentChatModel
        var body: some View {
            if let snapshot = model.snapshot {
                ForEach(snapshot.requests) { request in
                    AgentChatQuestionsView(model: model, snapshot: snapshot, request: request)
                }
            }
        }
    }

    @Test func liveQuestionCanBeSelectedAndSentInANarrowForm() async throws {
        _ = NSApplication.shared
        let model = AgentChatModel()
        let store = WorktreeDecisionStore()
        let question = AgentChatQuestion(id: "mode", text: "When should the digest arrive?", header: "Schedule",
            options: [.init(label: "Morning", description: "Start the day with a summary"),
                      .init(label: "Evening", description: "Catch up after work")])
        let request = AgentChatPendingRequest(id: "q", questions: [question])
        let snapshot = AgentChatSnapshot(binding: Self.snapshot.binding, turnState: .waitingOnRequest, requests: [request])
        let (updates, continuation) = AsyncStream<AgentChatUpdate>.makeStream()
        let connection = AgentChatConnection(open: { .attached(snapshot, updates) },
            submit: { _ in .rejected(.busy) }, answer: { binding, id, reply in
                binding == snapshot.binding && id == "q" && reply == .answers(["mode": ["Morning"]])
            })
        let feed = Task { await model.run(connection) }
        defer { feed.cancel() }
        let view = QuestionList(model: model)
            .environment(store)
            .padding(14)
            .frame(width: 350, height: 600)
            .environment(\.accessibilityEnabled, true)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: .init(origin: .init(x: -10000, y: -10000), size: host.fittingSize),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { continuation.finish(); window.close() }
        let form = store.form(for: request, in: snapshot)
        try await waitForLayout(in: host, "the prompt") { accessibilityContainsText(question.text, in: host) }
        #expect(!accessibilityContainsText("Approve", in: host))
        #expect(accessibilityContainsText("Other", in: host))
        // Seed the shared draft as if it were typed in the agent card.
        // Avoid mutating the model underneath an active AppKit field editor.
        form.edit("After lunch", for: question)
        try await waitForLayout(in: host, "the written reply") { accessibilityContainsText("After lunch", in: host) }
        try #require(accessibilityPress("agent.chat.mode.option.Morning", in: host))
        try await waitForLayout(in: host, "the selection") { form.decision == .answers(["mode": ["Morning"]]) }
        #expect(form.state == .idle)
        #expect(accessibilityPress("agent.chat.questions.send", in: host))
        try await waitForLayout(in: host, "the provider reply") { form.state == .sent }
        continuation.yield(.init(sequence: 1, event: .requestResolved(id: request.id)))
        try await waitForLayout(in: host, "the host to resolve the prompt") {
            model.snapshot?.requests.isEmpty == true && !accessibilityContainsText(question.text, in: host)
        }
    }

    @Test func automatedMessagesInOneInputShareALeadingEdge() throws {
        let text = """
        <graftty-system-message>
        Joined.
        </graftty-system-message>
        <graftty-forge-message provider="github">
        PR #1227 mergeability: mergeable → conflicting
        </graftty-forge-message>
        """
        let snapshot = AgentChatSnapshot(binding: Self.snapshot.binding, items: [
            AgentChatItem(id: "u", turnID: nil, kind: .user, text: text, isComplete: true)
        ])
        let view = NSHostingView(rootView: AgentChatTranscriptView(
            snapshot: snapshot, presentation: .init(snapshot, worktreePath: nil), markdown: .init(),
            explanations: FiveWhysHistory { _ in .unavailable }, theme: .fallback
        ).background(Color.black).environment(\.colorScheme, .dark).frame(width: 560))
        view.frame.size = view.fittingSize
        view.layoutSubtreeIfNeeded()
        let image = try bitmap(of: view)
        let scale = CGFloat(image.pixelsWide) / view.bounds.width
        // The first lit pixel of each line of text, in points.
        var edges: [CGFloat] = []
        var inLine = false
        for y in 0..<image.pixelsHigh {
            let x = (0..<image.pixelsWide).first { (image.colorAt(x: $0, y: y)?.brightnessComponent ?? 0) > 0.2 }
            if let x {
                let edge = CGFloat(x) / scale
                if inLine { edges[edges.count - 1] = min(edges[edges.count - 1], edge) } else { edges.append(edge) }
            }
            inLine = x != nil
        }
        try #require(edges.count == 2)
        #expect(abs(edges[0] - edges[1]) < 6)
    }

    private func bitmap(of view: NSView) throws -> NSBitmapImageRep {
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap
    }

    /// AppKit renders through the window's display profile. Sample opaque reference
    /// colors through that same window before comparing them with the chat pixels.
    private func referenceColors(for theme: GhosttyThemeColors, in host: NSView) throws
        -> (background: NSColor, foreground: NSColor, link: NSColor) {
        let blue = try #require(theme.paletteBlueRGB)
        func swatch(_ rgb: GhosttyThemeColors.RGB) -> Color {
            Color(.sRGB, red: rgb.r, green: rgb.g, blue: rgb.b)
        }
        let swatches = NSHostingView(rootView: HStack(spacing: 0) {
            swatch(theme.backgroundRGB)
            swatch(theme.foregroundRGB)
            swatch(blue)
        }.frame(width: 60, height: 20))
        swatches.frame = NSRect(x: 0, y: 0, width: 60, height: 20)
        host.addSubview(swatches)
        defer { swatches.removeFromSuperview() }
        swatches.layoutSubtreeIfNeeded()
        let image = try bitmap(of: swatches)
        func sample(_ index: Int) throws -> NSColor {
            try #require(image.colorAt(x: (2 * index + 1) * image.pixelsWide / 6,
                                       y: image.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        }
        return try (sample(0), sample(1), sample(2))
    }

    private static func matches(_ pixel: NSColor, _ color: NSColor, tolerance: Double = 0.035) -> Bool {
        abs(pixel.redComponent - color.redComponent) < tolerance
            && abs(pixel.greenComponent - color.greenComponent) < tolerance
            && abs(pixel.blueComponent - color.blueComponent) < tolerance
    }

    @Test("@spec AGENT-6.202: While the Work details disclosure is enabled in agent Chat, the application shall render its label with at least 4.5:1 contrast against the viewer's theme background.")
    func workDetailsLabelContrast() throws {
        let themes: [GhosttyThemeColors] = [
            .fallback,
            .init(backgroundRGB: .init(r: 1, g: 1, b: 1), foregroundRGB: .init(r: 0.15, g: 0.15, b: 0.15)),
            .init(backgroundRGB: .init(r: 0.6, g: 0.6, b: 0.6), foregroundRGB: .init(r: 0.7, g: 0.7, b: 0.7)),
            .init(backgroundRGB: .init(r: 0.2, g: 0.2, b: 0.2), foregroundRGB: .init(r: 0.3, g: 0.3, b: 0.3))
        ]
        let row = AgentChatPresentation.rows(Self.snapshot.items)[1]
        for theme in themes {
            let view = AgentChatActivityRow(row: row, disclosureForeground: theme.chatDisclosureForeground)
                .foregroundStyle(theme.foreground).background(theme.background)
                .environment(\.colorScheme, theme.isDark ? .dark : .light)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 3
            let image = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
            func luminance(x: Int, y: Int) throws -> Double {
                let rgb = try #require(image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
                return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
            }
            let background = try luminance(x: 0, y: 0)
            var readablePixels = 0
            // The middle third falls inside “Work details”, clear of the chevron and step count.
            for y in 0..<image.pixelsHigh {
                for x in image.pixelsWide / 3 ..< image.pixelsWide / 2 {
                    let ink = try luminance(x: x, y: y)
                    if (max(ink, background) + 0.05) / (min(ink, background) + 0.05) >= 4.5 {
                        readablePixels += 1
                    }
                }
            }
            #expect(readablePixels >= 20, "Expected readable glyphs against \(theme.backgroundRGB)")
        }
    }

    @Test("@spec AGENT-6.291: When the user expands command or tool output inside Agent Chat, the application shall cap the inline output height and provide copy and full-output inspection controls so long output does not expand the transcript unboundedly.")
    func longOutputShowsTheTailAndKeepsFullInspectionControls() async throws {
        let output = (1...200).map { "Output line \($0)" }.joined(separator: "\n")
        let view = AgentChatOutputView(text: output)
        let host = NSHostingView(rootView: view.frame(width: 350).fixedSize(horizontal: false, vertical: true)
            .environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: .init(origin: .zero, size: host.fittingSize), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        try await waitForLayout(in: host, "the last line of output") {
            accessibilityContainsText("Output line 200", in: host)
        }
        #expect(host.fittingSize.height <= 200)
        #expect(accessibilityContainsText("Full output", in: host))
        #expect(accessibilityContainsText("Copy", in: host))
    }

    @Test("@spec AGENT-6.198: When the user expands work details and command output in agent Chat, the application shall reveal the retained activity and output while keeping the conversation within the pane width.")
    func workDetailsRevealCommandOutput() async throws {
        let row = AgentChatPresentation.rows(Self.snapshot.items)[1]
        let host = NSHostingView(rootView: AgentChatActivityRow(row: row, disclosureForeground: .black).padding(20).frame(width: 390)
            .fixedSize(horizontal: false, vertical: true).foregroundStyle(.black).background(.white)
            .environment(\.colorScheme, .light).environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: .init(origin: .init(x: -10000, y: -10000), size: host.fittingSize),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(200))
        host.layoutSubtreeIfNeeded()
        let collapsed = host.fittingSize.height
        #expect(accessibilityFrame("agent.chat.output.command.expand", in: host) == nil)
        try #require(accessibilityPress("agent.chat.activity.reason", in: host))
        try await Task.sleep(for: .milliseconds(150))
        window.setContentSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.height > collapsed + 40)
        let detailsHeight = host.fittingSize.height
        try #require(accessibilityPress("agent.chat.output.command.expand", in: host))
        try await Task.sleep(for: .milliseconds(150))
        window.setContentSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        #expect(accessibilityContainsText("All 14 tests passed.", in: host))
        #expect(host.fittingSize.height > detailsHeight + 20)
        #expect(host.fittingSize.width <= 390)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("graftty-agent-chat-renders")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try #require(bitmap.representation(using: .png, properties: [:]))
            .write(to: directory.appendingPathComponent("work-details.png"))
    }

    @Test("@spec AGENT-6.199: When a user message in agent Chat exceeds nine rendered lines, the application shall offer Show more and Show less without offering expansion for text that already fits.")
    func longMessagesExpandOnlyWhenTheyWrap() async throws {
        for width in [350.0, 1000.0] {
            let text = String(repeating: "Keep the draft when switching hosts. ", count: 20)
            let host = NSHostingView(rootView: AgentChatUserMessage(id: "long", text: text)
                .font(.system(size: 15)).frame(width: width).fixedSize(horizontal: false, vertical: true)
                .environment(\.accessibilityEnabled, true))
            let window = NSWindow(contentRect: .init(origin: .init(x: -10000, y: -10000), size: host.fittingSize),
                styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFront(nil)
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(200))
            host.layoutSubtreeIfNeeded()
            let collapsed = host.fittingSize.height
            if width == 1000 {
                #expect(accessibilityFrame("agent.chat.message.long.expand", in: host) == nil)
            } else {
                try #require(accessibilityPress("agent.chat.message.long.expand", in: host))
                try await Task.sleep(for: .milliseconds(150))
                host.layoutSubtreeIfNeeded()
                #expect(host.fittingSize.height > collapsed + 100)
                try #require(accessibilityPress("agent.chat.message.long.expand", in: host))
                try await Task.sleep(for: .milliseconds(150))
                host.layoutSubtreeIfNeeded()
                #expect(abs(host.fittingSize.height - collapsed) < 1)
            }
        }
    }

    @Test("@spec AGENT-6.316: While Agent Chat renders Messages-style user and agent bubbles, the user bubble foreground shall maintain at least 4.5:1 contrast against its theme-derived fill across light and dark Ghostty themes, and expandable file diff cards shall reveal colored diff lines within the pane width.")
    func userBubbleContrastAndExpandableDiffCard() async throws {
        let themes: [GhosttyThemeColors] = [
            .fallback,
            .init(backgroundRGB: .init(r: 0.96, g: 0.95, b: 0.92), foregroundRGB: .init(r: 0.14, g: 0.15, b: 0.17),
                  paletteBlueRGB: .init(r: 0.15, g: 0.45, b: 0.85)),
            .init(backgroundRGB: .init(r: 0.16, g: 0.17, b: 0.20), foregroundRGB: .init(r: 0.92, g: 0.92, b: 0.92),
                  paletteBlueRGB: .init(r: 0.51, g: 0.64, b: 0.75)),
            .init(backgroundRGB: .init(r: 0.08, g: 0.10, b: 0.14), foregroundRGB: .init(r: 0.95, g: 0.95, b: 0.95),
                  paletteBlueRGB: .init(r: 0.90, g: 0.92, b: 0.98)),
        ]
        for theme in themes {
            let ratio = GhosttyThemeColors.contrastRatio(theme.chatUserBubbleForegroundRGB, theme.chatUserBubbleBackgroundRGB)
            #expect(ratio >= 4.5, "User bubble contrast \(ratio) below 4.5 for \(theme.chatUserBubbleBackgroundRGB)")
        }

        let diffText = " func hello() {\n-    print(\"old\")\n+    print(\"new\")\n+    return\n }"
        let summary = AgentChatPresentation.FileDiffSummary(
            id: "diff-1", title: "Sources/Hello.swift",
            diff: AgentChatDiff.parse(diffText), rawDiff: diffText
        )
        let host = NSHostingView(rootView: AgentChatDiffCard(summary: summary, theme: .fallback)
            .padding(14).frame(width: 390).fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(GhosttyThemeColors.fallback.foreground)
            .background(GhosttyThemeColors.fallback.background)
            .environment(\.colorScheme, .dark).environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: .init(origin: .init(x: -10000, y: -10000), size: host.fittingSize),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
        let collapsed = host.fittingSize.height
        try #require(accessibilityPress("agent.chat.diff.diff-1", in: host))
        try await Task.sleep(for: .milliseconds(150))
        window.setContentSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.height > collapsed + 30)
        #expect(host.fittingSize.width <= 390)
        #expect(accessibilityContainsText("+    print(\"new\")", in: host))
    }

    private static var snapshot: AgentChatSnapshot {
        let binding = AgentChatBinding(agentID: "preview", assignmentID: "preview", conversationID: "preview")
        func item(_ id: String, _ kind: AgentChatItem.Kind, _ text: String, detail: String? = nil) -> AgentChatItem {
            .init(id: id, turnID: "turn", kind: kind, text: text, detail: detail, isComplete: true)
        }
        return AgentChatSnapshot(binding: binding, items: [
            item("user", .user, "Polish the Add Worktree form. Keep host selection available after an error, and make Done dismiss the keyboard."),
            item("reason", .reasoning, "I'll check the shared form and its submission behavior."),
            item("command", .command, "scripts/swiftpm test --filter AddWorktree", detail: "All 14 tests passed."),
            item("files", .fileChange, "Sources/GrafttyMobileKit/UI/AddWorktreeSheetView.swift"),
            item("reply", .agent, """
            Updated the shared form and verified both flows.

            - **Host recovery.** The Host picker and Retry stay available after a load error. Switching hosts preserves your draft.
            - **Keyboard Done.** Done dismisses the keyboard. Create remains the only submission action.

            The focused tests passed. [Review the changes](https://example.com/review).

            ```swift
            form.dismissKeyboard()
            ```
            """)
        ], commands: [.init(name: "review", description: "Review changes"), .init(name: "compact", description: "Compact the conversation")])
    }
}
#endif
