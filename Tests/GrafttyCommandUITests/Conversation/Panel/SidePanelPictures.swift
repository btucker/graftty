#if os(macOS)
import AppKit
@testable import GrafttyProtocol
import GrafttyTestSupport
import SwiftUI
import Testing
import WebKit
@testable import GrafttyCommandUI

/// Draws the whole screen with each thing the panel can show, for a comparison by eye.
@MainActor struct SidePanelPictures {
    private nonisolated static let directory = ProcessInfo.processInfo.environment["GRAFTTY_TEST_SCREENSHOT_DIR"]

    private nonisolated static let diff = """
    --- a/Sources/Importer.swift
    +++ b/Sources/Importer.swift
    @@ -38,4 +38,5 @@ final class Importer {
         private let queue: Queue
    -    func start() { queue.add(read) }
    +    let firstRead = Signal()
    +    func start() { queue.add { self.read(); self.firstRead.send() } }

         func read() {
    --- a/Tests/ImporterTests.swift
    +++ b/Tests/ImporterTests.swift
    @@ -12,3 +12,3 @@
         importer.start()
    -    try await Task.sleep(for: .seconds(1))
    +    await importer.firstRead.wait(for: "the first read, which a slow computer can take longer than one second to finish")
         #expect(importer.count == 1)
    """

    private static func svg(_ second: String, planned: Bool) -> String {
        """
        <svg viewBox="0 0 800 450"><g fill="none" stroke="#1d1f21" stroke-width="3"><rect x="60" y="165" width="220" height="120" rx="14"/>
        <rect x="520" y="165" width="220" height="120" rx="14" \(planned ? "stroke=\"#2f6fab\" stroke-dasharray=\"12 8\"" : "")/><path d="M280 225h236"/></g>
        <g font-family="Helvetica" font-size="26" text-anchor="middle"><text x="170" y="234">Site</text><text x="630" y="234">\(second)</text></g></svg>
        """
    }

    private static let ask = ConversationAsk(
        kind: .question, why: "Search takes four seconds on the largest site.",
        questions: [.init(id: "q", text: "Where should search read from?", options: [
            .init(label: "An index", description: "Fast, and a little behind"), .init(label: "The database", description: "As today"),
        ])],
        effects: ["An index": .init(limits: ["Results can be 30 seconds old"], isReversible: true), "The database": .init(keeps: ["Everything as it is"], isReversible: true)],
        picture: .init(start: .init(title: "The site asks the database", status: "Works today", isPlanned: false, svg: svg("Database", planned: false)),
                       states: ["An index": .init(title: "The site asks an index", status: "Proposed, nothing built yet", isPlanned: true, svg: svg("Index", planned: true))]))

    private static func client(_ name: String) -> ConversationClient {
        let sample: SampleConversation = name == "plan" ? .plan : .ordinary
        var events = sample.events
        if name.hasPrefix("picture") {
            events = Array(SampleConversation.approval.events.dropLast()) + [.record(.init(id: "ask", turnID: "turn-1", actor: .agent, body: .ask(ask)))]
        }
        let client = SampleConversation.client(events: events)
        return .init(open: client.open, perform: client.perform, detail: { id, offset in
            id.hasSuffix("-results") ? (offset == 0 ? Data(diff.utf8) : Data()) : await client.detail(id, offset)
        })
    }

    /// WebKit does not draw in a window that it takes for covered.
    private final class UncoveredWindow: UnanimatedTestWindow {
        override var occlusionState: NSWindow.OcclusionState { .visible }
    }

    private struct Place { let name: String, size: CGSize, window: CGFloat? }

    @Test(.enabled(if: directory != nil)) func drawsEachThing() async throws {
        let directory = URL(filePath: try #require(Self.directory)), theme = GhosttyThemeColors.fallback
        let code = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".swift")
        try Data("import Foundation\n\n/// Reads each file once.\nfinal class Importer {\n    private let queue: Queue\n    let firstRead = Signal()\n}\n".utf8).write(to: code)
        announceAssistiveApp(true)
        defer {
            announceAssistiveApp(false)
            try? FileManager.default.removeItem(at: code)
        }
        for place in [Place(name: "1440", size: .init(width: 1208, height: 900), window: 1440), Place(name: "900-of-1800", size: .init(width: 900, height: 900), window: 1800),
                      Place(name: "narrow", size: .init(width: 393, height: 852), window: nil)] {
            for name in ["picture-today", "picture-picked", "plan", "diff", "results", "file", "image", "failed"] {
                let model = ConversationModel(client: Self.client(name)), sent = SentState(), list = ConversationPlace()
                await model.open()
                let host = NSHostingView(rootView: ConversationScreen(model: model, slots: .init(
                    list: { AnyView(ConversationList(model: $0, theme: theme, agentName: "Claude", place: list, openTerminal: {})) },
                    question: { AnyView(AskView(model: $0, theme: theme)) },
                    box: { AnyView(MessageBox(model: $0, sent: sent, style: .init(theme: theme, isPhone: place.window == nil), agentName: "Claude", openTerminal: {}, restart: {})) },
                    panel: { AnyView(SidePanel(model: $0, theme: theme, agentName: "Claude")) },
                    moments: { AnyView(MomentsRow(model: $0, place: list, theme: theme)) }), theme: theme)
                    .environment(WorktreeDecisionStore())
                    .environment(\.conversationWindowWidth, place.window)
                    .environment(\.accessibilityEnabled, true)
                    .environment(\.conversationPanelHost, .init(load: { $0 == .file("/work/sample/Importer.swift") ? code : nil })))
                host.sizingOptions = []
                let window = UncoveredWindow(contentRect: .init(origin: .init(x: -10_000, y: -10_000), size: place.size), styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.orderFront(nil)
                func settle() async throws {
                    for _ in 0 ..< 60 {
                        host.layoutSubtreeIfNeeded()
                        try await Task.sleep(for: .milliseconds(10))
                    }
                }
                try await settle()
                if place.window == nil, name.hasPrefix("picture") {
                    #expect(accessibilityPress("conversation.ask.lift", in: host))
                    try await settle()
                }
                switch name {
                case "picture-picked": #expect(accessibilityPress("conversation.ask.choice.0.0", in: host))
                case "diff": model.panel = model.view.requests.flatMap(\.rows).first { $0.id.hasSuffix("-results") }.map { .diff($0.id) }
                case "results": model.panel = .results
                case "file": model.panel = .file("/work/sample/Importer.swift")
                case "image": model.panel = .image("screenshots/home.png")
                case "failed": model.panel = .file("/work/sample/Gone.swift")
                default: break
                }
                try await settle()
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try await Self.addDrawings(of: host, to: bitmap)
                try #require(bitmap.representation(using: .png, properties: [:])).write(to: directory.appending(path: "\(place.name)-\(name).png"))
                window.contentView = nil
                window.close()
            }
        }
    }

    /// A web view draws in its own process, so the view's own picture leaves it out.
    private static func addDrawings(of host: NSView, to bitmap: NSBitmapImageRep) async throws {
        func drawings(_ view: NSView) -> [PanelDrawing] { (view as? PanelDrawing).map { [$0] } ?? view.subviews.flatMap(drawings) }
        for drawing in drawings(host) {
            let image = try await drawing.takeSnapshot(configuration: nil)
            var frame = drawing.convert(drawing.bounds, to: host)
            if host.isFlipped { frame.origin.y = host.bounds.height - frame.maxY }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            image.draw(in: frame)
            NSGraphicsContext.restoreGraphicsState()
        }
    }
}
#endif
