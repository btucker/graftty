#if os(macOS)
import AppKit
import GrafttyProtocol
import GrafttyTestSupport
import SwiftUI
import Testing
@testable import GrafttyCommandUI

/// Draws each state of the box, for a comparison by eye.
@MainActor struct MessageBoxPictures {
    private nonisolated static let directory = ProcessInfo.processInfo.environment["GRAFTTY_TEST_SCREENSHOT_DIR"]

    @MainActor private struct Picture {
        let name: String
        var draft = ConversationDraft()
        var menu: MessageBoxMenu.Kind?
        var cause: ConversationFailureCause?
        var state = ConversationRequestState.done
        var connection: ConversationFeed?
        var outcome = ConversationOutcome.accepted
        var settings: (inout ConversationSettings) -> Void = { _ in }
        var act: (ConversationModel, SentState) -> Void = { _, _ in }
    }

    private static let limitResetsAt = Calendar.current.nextDate(after: Date(), matching: .init(hour: 14), matchingPolicy: .nextTime)!

    private static let pictures: [Picture] = [
        .init(name: "empty"),
        .init(name: "draft", draft: .init(text: "Run the tests again")),
        .init(name: "long", draft: .init(text: (1 ... 16).map { "Line \($0) of a long message" }.joined(separator: "\n"))),
        .init(name: "suggestion", settings: { $0.suggestion = .init(text: "Also add the release notes", turnID: "t") }),
        .init(name: "working", state: .working),
        .init(name: "working-draft", draft: .init(text: "Then update the docs"), state: .working),
        .init(name: "stopping", state: .working, act: { $1.stop($0) }),
        .init(name: "force-stop", draft: .init(text: "Wait"), state: .working, act: { $1.stop($0, at: .distantPast) }),
        .init(name: "limit", cause: .usageLimit(resetsAt: limitResetsAt), state: .failed("")),
        .init(name: "limit-known", cause: .usageLimit(resetsAt: limitResetsAt), state: .failed(""), settings: { $0.capabilities.insert(ConversationSettings.continueAfterLimit) }),
        .init(name: "limit-planned", cause: .usageLimit(resetsAt: limitResetsAt), state: .failed(""), settings: { $0.continuesAt = limitResetsAt }),
        .init(name: "limit-over", cause: .usageLimit(resetsAt: .distantPast), state: .failed("")),
        .init(name: "signed-out", cause: .signedOut, state: .failed("")),
        .init(name: "not-responding", cause: .notResponding, state: .failed("")),
        .init(name: "failed", state: .failed("The disk is full")),
        .init(name: "stopped", state: .stopped),
        .init(name: "offline", draft: .init(text: "First this"), connection: .unavailable("The Mac is asleep."), act: { $1.send(in: $0); $0.draft.text = "And then" }),
        .init(name: "lost", draft: .init(text: "And then"),
              connection: .attached(.init(view: .init(), cursor: .init(binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"), sequence: 0, token: "t")), AsyncStream { $0.finish() })),
        .init(name: "uncertain", draft: .init(text: "Ship it"), outcome: .uncertain, act: { $1.send(in: $0) }),
        .init(name: "refused", draft: .init(text: "Ship it"), outcome: .refused("The agent is gone."), act: { $1.send(in: $0) }),
        .init(name: "attachments", draft: .init(text: "See these", files: [.init(name: "report.pdf", data: Data(count: 90_000))])),
        .init(name: "menu-add", menu: .add),
        .init(name: "menu-commands", menu: .commands),
        .init(name: "menu-typed", draft: .init(text: "/")),
        .init(name: "menu-none", draft: .init(text: "/nothing")),
        .init(name: "menu-mode", menu: .mode),
        .init(name: "menu-model", menu: .model),
        .init(name: "menu-shared", menu: .model, settings: { $0.capabilities.insert("settingsApplyInTerminal") }),
        .init(name: "menu-context", menu: .context),
        .init(name: "context-full", settings: { $0.contextUsed = 0.86 }),
        .init(name: "read-only", settings: { $0.capabilities = [] }),
        .init(name: "nothing-reported", settings: { $0 = .init() }),
    ]

    @Test(.enabled(if: directory != nil), arguments: [false, true])
    func drawsEachState(isPhone: Bool) async throws {
        let directory = URL(filePath: try #require(Self.directory))
        for picture in Self.pictures {
            var settings = ConversationSettings(model: "l", effort: "high", mode: "ask",
                                                models: [.init(id: "l", label: "Large", about: "For complex work", efforts: ["low", "medium", "high"]), .init(id: "s", label: "Small", about: "Fast, for simple tasks")],
                                                modes: [.init(id: "ask", label: "Ask first", about: "Asks before each edit"), .init(id: "edits", label: "Accept edits"), .init(id: "plan", label: "Plan first")],
                                                contextUsed: 0.62,
                                                commands: [.init(name: "compact", description: "Shorten the conversation"), .init(name: "review", description: "Review the changes")],
                                                terminalOnlyCommands: [.init(name: "login", description: "Sign in")],
                                                capabilities: ["setModel", "setEffort", "setMode"])
            picture.settings(&settings)
            let view = ConversationView(requests: [.init(id: "q", state: picture.state, failureCause: picture.cause, origin: .user, rows: [])], settings: settings, isTurnRunning: picture.state == .working)
            let page = ConversationPage(view: view, cursor: .init(binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"), sequence: 0, token: "t"))
            let updates = AsyncStream<ConversationUpdate>.makeStream(), feed = picture.connection ?? .attached(page, updates.stream), outcome = picture.outcome
            let model = ConversationModel(client: .init(open: { _ in feed }, perform: { _ in outcome })), sent = SentState()
            await model.open()
            model.draft = picture.draft
            picture.act(model, sent)
            let style = MessageBoxStyle(theme: .fallback, isPhone: isPhone)
            let box = MessageBox(model: model, sent: sent, style: style, agentName: "Claude",
                                 menu: isPhone ? nil : picture.menu, openTerminal: {}, restart: {})
            let sheet = isPhone ? picture.menu.map { MessageBoxMenuSheet(menu: box.content($0), style: style, pick: { _ in }, close: {}).background(style.palette.raised) } : nil
            let size = NSSize(width: isPhone ? 393 : 860, height: 560)
            let window = UnanimatedTestWindow(contentRect: .init(origin: .init(x: -10_000, y: -10_000), size: size), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: VStack(spacing: 0) {
                Spacer(minLength: 0)
                if let sheet { sheet } else { box }
            }.background(GhosttyThemeColors.fallback.background))
            host.sizingOptions = []
            window.contentView = host
            window.orderFront(nil)
            for _ in 0 ..< 40 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try #require(bitmap.representation(using: .png, properties: [:])).write(to: directory.appending(path: "\(isPhone ? "phone" : "mac")-\(picture.name).png"))
            window.orderOut(nil)
            window.close()
            updates.continuation.finish()
        }
    }
}
#endif
